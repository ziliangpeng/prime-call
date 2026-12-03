import Foundation
import AVFoundation
import Synchronization
import AudioIO

/// `prime-call-probe audio-spike <mode>` — spike S3 measurements for
/// requirements A6 (issue #4).
///
/// - `formats`: input-node formats before/after `setVoiceProcessingEnabled(true)`
///   plus converter feasibility. Non-interactive; queries formats only, so it
///   needs no microphone permission and never starts the engine.
/// - `flush`: offline manual-rendering measurement of atomic-epoch flush
///   latency, epoch gating (I1), and exact played-sample counting (I4).
///   Hardware-free, fully non-interactive, deterministic.
/// - `route-change [--seconds N]`: LIVE engine with VoiceProcessingIO; prints
///   and rebuilds the graph on `AVAudioEngineConfigurationChange`. Interactive:
///   needs microphone permission; switch devices while it runs.
/// - `speaker-echo [--seconds N]`: LIVE engine; plays a chirp on the current
///   output device while capturing the post-VPIO microphone, and reports the
///   residual echo floor per 500 ms window. Interactive: set system volume,
///   keep speakers audible, needs microphone permission.
enum AudioSpike {

    static func run(_ arguments: [String]) -> Int32 {
        guard let mode = arguments.first?.lowercased() else {
            print(usage)
            return 2
        }
        var seconds = 8.0
        var rest = Array(arguments.dropFirst())
        if let i = rest.firstIndex(of: "--seconds"), i + 1 < rest.count, let s = Double(rest[i + 1]), s > 0 {
            seconds = min(s, 600)
            rest.removeSubrange(i...i + 1)
        }
        switch mode {
        case "formats": return formats()
        case "flush": return flushMeasurement()
        case "route-change": return routeChange(seconds: seconds)
        case "speaker-echo": return speakerEcho(seconds: seconds)
        default:
            print("audio-spike: unknown mode '\(mode)'")
            print(usage)
            return 2
        }
    }

    private static var usage: String {
        """
        audio-spike <mode> [--seconds N]

        Modes:
          formats        Inspect input formats before/after VoiceProcessingIO (non-interactive).
          flush          Offline epoch-flush latency measurement (hardware-free, non-interactive).
          route-change   Live configuration-change rebuild probe (interactive; needs mic access).
          speaker-echo   Live residual-echo measurement on speakers (interactive; needs mic access).
        """
    }

    // MARK: - formats

    private static func describe(_ format: AVAudioFormat?) -> String {
        guard let format, format.sampleRate > 0, format.channelCount > 0 else { return "<no device>" }
        let name: String
        switch format.commonFormat {
        case .pcmFormatFloat32: name = "Float32"
        case .pcmFormatInt16: name = "Int16"
        case .pcmFormatInt32: name = "Int32"
        default: name = "\(format.commonFormat)"
        }
        return "\(name) \(Int(format.sampleRate)) Hz \(format.channelCount) ch " +
            (format.isInterleaved ? "interleaved" : "non-interleaved")
    }

    private static func formats() -> Int32 {
        print("== audio-spike formats: VoiceProcessingIO input format inspection ==")
        let engine = AVAudioEngine()
        let input = engine.inputNode

        print("input hw format (before VPIO):  \(describe(input.inputFormat(forBus: 0)))")
        print("engine tap format (before VPIO): \(describe(input.outputFormat(forBus: 0)))")

        do {
            try input.setVoiceProcessingEnabled(true)
        } catch {
            print("inputNode.setVoiceProcessingEnabled(true) FAILED: \(error.localizedDescription)")
        }
        print("inputNode.isVoiceProcessingEnabled = \(input.isVoiceProcessingEnabled)")
        print("input hw format (after VPIO):   \(describe(input.inputFormat(forBus: 0)))")
        print("engine tap format (after VPIO):  \(describe(input.outputFormat(forBus: 0)))")

        do {
            try engine.outputNode.setVoiceProcessingEnabled(true)
        } catch {
            print("outputNode.setVoiceProcessingEnabled(true) FAILED: \(error.localizedDescription)")
        }
        print("outputNode.isVoiceProcessingEnabled = \(engine.outputNode.isVoiceProcessingEnabled)")
        print("engine output format:            \(describe(engine.outputNode.outputFormat(forBus: 0)))")

        let tapFormat = input.outputFormat(forBus: 0)
        if let converter = PCMConverter(source: tapFormat) {
            let ratio = PCMCaptureTarget.sampleRate / tapFormat.sampleRate
            print("PCMConverter: OK \(describe(tapFormat)) -> \(describe(converter.targetFormat)) " +
                  "(ratio \(String(format: "%.4f", ratio)))")
        } else {
            print("PCMConverter: UNAVAILABLE for tap format \(describe(tapFormat))")
        }
        print("(formats mode queries formats only; the engine is never started)")
        return 0
    }

    // MARK: - flush (offline, hardware-free)

    private static func flushMeasurement() -> Int32 {
        print("== audio-spike flush: offline manual-rendering epoch flush measurement ==")
        let cycleFrames: AVAudioFrameCount = 512
        let cycleMs = Double(cycleFrames) / PCMCaptureTarget.sampleRate * 1000.0
        print("render cycle: \(cycleFrames) frames @ 24000 Hz = \(String(format: "%.2f", cycleMs)) ms")

        let player = EpochPlayer(capacitySamples: 1 << 16)
        guard let harness = try? ManualRenderHarness(player: player, cycleFrames: cycleFrames) else {
            print("FAIL: manual rendering harness did not initialize")
            return 1
        }

        // Phase 1: utterance 7 (audible ramp pattern) plays for 8 cycles.
        player.beginUtterance(7)
        let phase1 = (0..<8192).map { Int16((($0 % 16000) - 8000)) }
        for start in stride(from: 0, to: phase1.count, by: 1024) {
            let n = min(1024, phase1.count - start)
            player.push(uttId: 7, Array(phase1[start..<start + n]))
        }
        player.endStream()
        guard let _ = try? harness.renderCycles(8) else {
            print("FAIL: offline rendering error")
            return 1
        }
        let playedBeforeFlush = player.playedSamples

        // I1 check: a stale-epoch push is rejected outright.
        let staleAppended = player.push(uttId: 3, [Int16](repeating: 0, count: 64))

        // Phase 2: barge-in. Flush (epoch -> 0), open epoch 9, push fresh audio.
        player.flush()
        player.beginUtterance(9)
        let phase2 = [Int16](repeating: -12000, count: 4096)
        for start in stride(from: 0, to: phase2.count, by: 1024) {
            let n = min(1024, phase2.count - start)
            player.push(uttId: 9, Array(phase2[start..<start + n]))
        }
        player.endStream()

        // The first render cycle after the flush must contain zero epoch-7
        // samples (old ramp values live in [-8000, 8000); epoch 9 is -12000).
        guard let firstCycle = try? harness.renderCycle() else {
            print("FAIL: offline rendering error")
            return 1
        }
        let oldLeak = firstCycle.filter { $0 > -0.3 && $0 < 0.3 }.count
        let freshInCycle = firstCycle.filter { $0 <= -0.3 }.count
        let skippedInCycle = Int(player.skippedSamples)

        // Drain epoch 9.
        var guardCounter = 0
        while !player.snapshot().isDrained && guardCounter < 100 {
            _ = try? harness.renderCycle()
            guardCounter += 1
        }

        let snap = player.snapshot()
        print("")
        print("-- results --")
        print("I1 stale push rejected:            appended \(staleAppended) of 64 (expect 0)")
        print("played before flush (epoch 7):     \(playedBeforeFlush) samples (expect 4096)")
        print("skipped stale samples total:       \(snap.skipped) (expect 4096)")
        print("first cycle after flush:           old-epoch samples \(oldLeak) (expect 0), " +
              "fresh \(freshInCycle) (expect 512), skipped \(skippedInCycle) (expect 4096)")
        print("played total (epoch 7 + 9):        \(snap.played) (expect 8192)")
        print("drained:                           \(snap.isDrained)")

        let pass = staleAppended == 0 && playedBeforeFlush == 4096 && snap.skipped == 4096
            && oldLeak == 0 && freshInCycle == 512 && snap.played == 8192 && snap.isDrained
        let latencyCycles = oldLeak == 0 ? 1 : 99
        print("flush latency:                     \(latencyCycles) render cycle(s) = " +
              "\(String(format: "%.2f", cycleMs * Double(latencyCycles))) ms " +
              "(budget: 1 cycle / 100 ms -> \(pass ? "PASS" : "FAIL"))")
        print("")
        print("note: engine-side flush latency only; the hardware output buffer and any output "
            + "device latency add on top in a live call.")
        return pass ? 0 : 1
    }

    // MARK: - live engine (route-change, speaker-echo)

    /// Rolling capture statistics in 500 ms windows at 24 kHz.
    private final class CaptureStats: @unchecked Sendable {
        struct Window: Sendable { var energy: Double; var frames: Int }
        private let windowFrames = 12_000 // 500 ms @ 24 kHz
        private let mutex = Mutex<[[Window]]>([[]])

        func add(_ samples: [Int16]) {
            mutex.withLock { windows in
                var energy: Double = 0
                var count = 0
                for s in samples {
                    energy += Double(s) * Double(s)
                    count += 1
                    if count == windowFrames {
                        windows[0].append(Window(energy: energy, frames: count))
                        energy = 0
                        count = 0
                    }
                }
                if count > 0 {
                    windows[0].append(Window(energy: energy, frames: count))
                }
            }
        }

        func windows() -> [Window] {
            mutex.withLock { $0[0] }
        }

        func totals() -> (frames: Int, energy: Double) {
            mutex.withLock { list in
                (list[0].reduce(0) { $0 + $1.frames }, list[0].reduce(0) { $0 + $1.energy })
            }
        }

        func reset() {
            mutex.withLock { $0[0] = [] }
        }
    }

    /// Live single-`AVAudioEngine` voice harness: VoiceProcessingIO input,
    /// tap -> 24 kHz Int16 stats, source-node playback from the EpochPlayer,
    /// and an `AVAudioEngineConfigurationChange` rebuild path (requirements A6).
    private final class LiveVoiceEngine: @unchecked Sendable {
        let engine = AVAudioEngine()
        let player = EpochPlayer(capacitySamples: 1 << 16)
        let stats = CaptureStats()
        private(set) var rebuilds = 0
        private var running = false

        private let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: PCMCaptureTarget.sampleRate,
            channels: 1, interleaved: false
        )!
        private lazy var sourceNode = AVAudioSourceNode(format: sourceFormat) { [player] _, _, frameCount, ioData in
            let buffers = UnsafeMutableAudioBufferListPointer(ioData)
            if let data = buffers[0].mData {
                player.render(into: data.assumingMemoryBound(to: Float32.self), count: Int(frameCount))
            }
            return noErr
        }
        private var observer: (any NSObjectProtocol)?
        private let rebuildQueue = DispatchQueue(label: "audio-spike.rebuild")

        var inputFormatDescription: String {
            describe(engine.inputNode.outputFormat(forBus: 0))
        }

        func start() -> Bool {
            engine.attach(sourceNode)
            rebuild()
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.rebuildQueue.async { self.rebuild() }
            }
            return running
        }

        /// Tears down and rebuilds the graph: the A6 route-change recipe.
        func rebuild() {
            engine.stop()
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            do {
                try input.setVoiceProcessingEnabled(true)
                let tapFormat = input.outputFormat(forBus: 0)
                guard let converter = PCMConverter(source: tapFormat) else {
                    print("rebuild: no converter for tap format \(describe(tapFormat))")
                    return
                }
                let stats = self.stats
                input.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { buffer, _ in
                    if let samples = try? converter.convert(buffer) {
                        stats.add(samples)
                    }
                }
                engine.connect(sourceNode, to: engine.mainMixerNode, format: sourceFormat)
                try engine.start()
                running = true
                rebuilds += 1
                print("[\(elapsed())] graph rebuilt (#\(rebuilds)); tap format: \(describe(tapFormat)); engine running")
            } catch {
                running = false
                print("[\(elapsed())] rebuild FAILED: \(error.localizedDescription)")
            }
        }

        func stop() {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        private let startTime = Date()
        private func elapsed() -> String {
            String(format: "%5.1fs", -startTime.timeIntervalSinceNow)
        }
    }

    private static func printMicHint() {
        print("note: live modes capture the microphone. The first run of the built binary needs")
        print("      microphone permission (a macOS prompt); run it directly from a Terminal.")
        print("      If no input device exists, this probe cannot run.")
    }

    // MARK: route-change

    private static func routeChange(seconds: Double) -> Int32 {
        print("== audio-spike route-change: live AVAudioEngineConfigurationChange rebuild probe ==")
        print("duration: \(String(format: "%.0f", seconds)) s")
        print("during the run: unplug/plug headphones, connect AirPods, or switch the default")
        print("input/output device. Each change must print a rebuild line and capture must resume.")
        printMicHint()
        print("")

        let live = LiveVoiceEngine()
        guard live.start() else {
            print("FAIL: engine did not start (see note above)")
            return 1
        }
        print("[  0.0s] engine started; tap format: \(live.inputFormatDescription)")

        var lastFrames = 0
        var elapsed = 0.0
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 1.0)
            elapsed += 1.0
            let (frames, _) = live.stats.totals()
            print(String(
                format: "[%5.1fs] captured %d frames (+%d), rebuilds %d",
                elapsed, frames, frames - lastFrames, live.rebuilds
            ))
            lastFrames = frames
        }

        live.stop()
        let (frames, _) = live.stats.totals()
        print("")
        print("-- results --")
        print("configuration-change rebuilds: \(max(0, live.rebuilds - 1)) (1 initial build excluded)")
        print("total 24 kHz frames captured:  \(frames)")
        print("record: whether every rebuild line was followed by frames increasing again.")
        return 0
    }

    // MARK: speaker-echo

    private static func speakerEcho(seconds: Double) -> Int32 {
        print("== audio-spike speaker-echo: post-VPIO residual echo floor ==")
        print("protocol: 2.0 s silence baseline, then \(String(format: "%.0f", seconds)) s chirp playback")
        print("(200 Hz -> 6 kHz sweep at full scale) while the post-VPIO microphone is captured.")
        print("set the SYSTEM output volume BEFORE running: 50% for the first run, 100% for the second.")
        print("headphones baseline: run the same command with headphones selected as output.")
        printMicHint()
        print("")

        let live = LiveVoiceEngine()
        guard live.start() else {
            print("FAIL: engine did not start (see note above)")
            return 1
        }
        print("[  0.0s] engine started; tap format: \(live.inputFormatDescription)")

        // Baseline: 2 s of silence (player empty -> source node renders silence).
        Thread.sleep(forTimeInterval: 2.0)
        let baselineWindows = live.stats.windows()
        live.stats.reset()

        // Playback: chirp via the EpochPlayer (epoch 1).
        let total = Int(PCMCaptureTarget.sampleRate * seconds)
        var chirp = [Int16]()
        chirp.reserveCapacity(total)
        let f0 = 200.0, f1 = 6000.0
        for i in 0..<total {
            let t = Double(i) / PCMCaptureTarget.sampleRate
            let phase = 2.0 * .pi * (f0 * t + (f1 - f0) * t * t / (2.0 * seconds))
            chirp.append(Int16(0.8 * 32767.0 * sin(phase)))
        }
        live.player.beginUtterance(1)
        for start in stride(from: 0, to: chirp.count, by: 4096) {
            let n = min(4096, chirp.count - start)
            live.player.push(uttId: 1, Array(chirp[start..<start + n]))
        }
        live.player.endStream()

        Thread.sleep(forTimeInterval: seconds + 0.5)
        let echoWindows = live.stats.windows()
        live.stop()

        func rmsDb(_ w: CaptureStats.Window) -> Double {
            guard w.frames > 0 else { return -200 }
            return 20.0 * log10(sqrt(w.energy / Double(w.frames)) / 32768.0)
        }
        func meanDb(_ ws: [CaptureStats.Window]) -> Double {
            let valid = ws.filter { $0.frames > 0 }
            guard !valid.isEmpty else { return -200 }
            return valid.map(rmsDb).reduce(0, +) / Double(valid.count)
        }

        print("")
        print("-- residual echo (post-VPIO input RMS while the chirp plays) --")
        print("window   baseline dBFS   during dBFS")
        for i in 0..<max(baselineWindows.count, echoWindows.count) {
            let b = i < baselineWindows.count ? String(format: "%8.1f", rmsDb(baselineWindows[i])) : "      --"
            let e = i < echoWindows.count ? String(format: "%9.1f", rmsDb(echoWindows[i])) : "       --"
            print(String(format: "%5d   %@   %@", i + 1, b, e))
        }
        let baselineMean = meanDb(baselineWindows)
        let duringMean = meanDb(echoWindows)
        let peak = echoWindows.map(rmsDb).max() ?? -200
        print("")
        print("baseline mean: \(String(format: "%.1f", baselineMean)) dBFS")
        print("during-playback mean: \(String(format: "%.1f", duringMean)) dBFS (residual echo floor)")
        print("during-playback peak: \(String(format: "%.1f", peak)) dBFS")
        print("echo suppression (mean): \(String(format: "%.1f", duringMean - baselineMean)) dB above baseline")
        print("")
        print("record these numbers at 50% and 100% system volume, and once on headphones,")
        print("in docs/spike-s3-audio.md (section: speaker residual echo).")
        return 0
    }
}
