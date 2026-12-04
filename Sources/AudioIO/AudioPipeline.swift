import AVFoundation
import CallCore
import Synchronization

/// Duck-gain control shared between the render callback and the control
/// plane (A6 tentative barge-in). `Atomic` is not copyable, so the atomic
/// lives behind a stable reference the closures can capture.
private final class DuckGain: @unchecked Sendable {
    private let value = Atomic<Float32>(1.0)

    func set(decibels: Double) {
        value.store(Float32(pow(10.0, decibels / 20.0)), ordering: .releasing)
    }

    func restore() {
        value.store(1.0, ordering: .releasing)
    }

    /// Render-thread read (relaxed load; audio-rate precision is irrelevant).
    func load() -> Float32 {
        value.load(ordering: .relaxed)
    }
}

/// First-render stamp (issue #35 latency): when the render callback first
/// PLAYED samples of the live epoch, it records the wall-clock time and the
/// epoch id here — once per epoch, atomically, from the real-time thread.
/// `Atomic` is not copyable, so the atomics live behind a stable reference the
/// render closure can capture. Zero means "nothing rendered yet".
private final class FirstRenderStamp: @unchecked Sendable {
    let milliseconds = Atomic<Int64>(0)
    let epoch = Atomic<Int32>(0)
}

/// Single funnel for `AudioEvent` emission: yields into the stream and keeps
/// a total count. One object so the capture chain, the drain detection, and
/// the route-change rebuild all report through the same path.
private final class EventEmitter: @unchecked Sendable {
    private let continuation: AsyncStream<AudioEvent>.Continuation
    private let count = Atomic<Int64>(0)

    init(continuation: AsyncStream<AudioEvent>.Continuation) {
        self.continuation = continuation
    }

    func emit(_ event: AudioEvent) {
        count.wrappingAdd(1, ordering: .relaxed)
        continuation.yield(event)
    }

    var emittedEventCount: Int64 {
        count.load(ordering: .relaxed)
    }

    func finish() {
        continuation.finish()
    }
}

/// Production audio pipeline (requirements A6, issue #14): one `AVAudioEngine`
/// with VoiceProcessingIO AEC, epoch-gated playback through `EpochPlayer` +
/// `AVAudioSourceNode` (I1/I3/I4), capture converted to 24 kHz mono PCM16 by
/// `PCMConverter`, local VAD + two-stage barge-in analysis, and a clean
/// `AVAudioEngineConfigurationChange` teardown/rebuild path that emits
/// `.routeChanged`.
///
/// Conforms to `CallCore.AudioEngineProtocol` (the audio control-plane seam;
/// real-time frames never cross it). Normalized `AudioEvent`s are the only
/// output — consumed by `CallCore` through the `events` stream.
///
/// Run modes:
/// - `.live`: hardware engine (needs microphone permission). The input tap
///   feeds the capture analysis chain; a drain-watch task detects playback
///   completion.
/// - `.offline`: manual-rendering engine that never touches `inputNode` or
///   `outputNode`, so the full playback + analysis pipeline runs on headless
///   CI (macos-15 without audio hardware). Tests drive render cycles via
///   `renderCycle()` and captured frames via `ingestCapturedFrame(_:)`.
///
/// An optional `onCapturedFrame` sink receives every converted capture frame
/// (24 kHz mono PCM16) so a voice provider can buffer microphone PCM between
/// VAD onset and end; the sink runs on the capture thread and must stay
/// bounded (the default wiring appends into a small lock-guarded buffer).
///
/// Real-time discipline: the render callback is strictly lock-free and
/// allocation-free (atomics + the SPSC ring only). The capture tap runs the
/// bounded, deterministic analysis chain and delivers events through the
/// stream continuation; it takes no locks and touches no engine state.
public final class AudioPipeline: AudioEngineProtocol, @unchecked Sendable {

    public enum Mode: Sendable, Equatable {
        case live
        case offline
    }

    public enum PipelineError: Error, Equatable, Sendable {
        /// The VoiceProcessingIO tap format cannot be converted to the
        /// capture target (carries a format description for diagnostics).
        case unsupportedTapFormat(String)
        /// An offline-only API was called on a live pipeline.
        case notOffline
        /// Offline rendering failed (carries the engine status).
        case renderFailed(AVAudioEngineManualRenderingStatus)
    }

    public struct Config: Sendable {
        public var mode: Mode
        /// Frames per offline render cycle (512 @ 24 kHz ≈ 21.3 ms, the I3
        /// flush budget unit).
        public var cycleFrames: AVAudioFrameCount
        /// `EpochPlayer` ring capacity in Int16 samples.
        public var ringCapacitySamples: Int
        public var vad: LocalVAD.Config
        public var bargeIn: BargeInDetector.Profile

        public init(
            mode: Mode = .live,
            cycleFrames: AVAudioFrameCount = 512,
            ringCapacitySamples: Int = 1 << 16,
            vad: LocalVAD.Config = .init(),
            bargeIn: BargeInDetector.Profile = .headphones
        ) {
            self.mode = mode
            self.cycleFrames = cycleFrames
            self.ringCapacitySamples = ringCapacitySamples
            self.vad = vad
            self.bargeIn = bargeIn
        }
    }

    // MARK: Fixed at init

    public let mode: Mode
    /// Frames per render cycle (offline rendering and the live render path
    /// both pull in units of this).
    public let cycleFrames: AVAudioFrameCount
    let player: EpochPlayer

    private let engine = AVAudioEngine()
    private let sourceNode: AVAudioSourceNode
    private let sourceFormat: AVAudioFormat
    private let offlineBuffer: AVAudioPCMBuffer?
    private let duck = DuckGain()
    /// First-render stamp (issue #35 latency), reset by the control plane on
    /// every `setPlaybackEpoch`.
    private let firstRender = FirstRenderStamp()
    /// Whether agent playback is live (epoch set, not flushed/drained); arms
    /// the barge-in detector. Held by the capture chain; read on the frame
    /// thread, written from the control plane.
    private let captureChain: CaptureChain
    private let emitter: EventEmitter
    private let rebuildQueue = DispatchQueue(label: "prime-call.audioio.rebuild")
    private nonisolated(unsafe) var routeObserver: (any NSObjectProtocol)?

    /// Normalized audio events (A6). Single-consumer stream.
    public let events: AsyncStream<AudioEvent>

    // MARK: Control-plane state (never touched from real-time callbacks)

    private struct State {
        var epochByUtterance: [String: Int32] = [:]
        var nextEpoch: Int32 = 0
        var activeUtterance: UtteranceID?
        /// `EpochPlayer.playedSamples` when the current epoch began; per-
        /// utterance played time is the delta (I4, `cancel(playedMs)`).
        var playedBase: Int64 = 0
        /// Set by `endUtterance`; cleared when the drain is detected (I4) or
        /// by a flush (interrupted playback never reports drained).
        var drainWatch: UtteranceID?
        var captureRunning = false
        var tapInstalled = false
        var drainTask: Task<Void, Never>?
    }

    private let state = Mutex(State())

    // MARK: Init

    /// Captured-frame sink (24 kHz mono PCM16): every converted capture frame is
    /// handed to this closure in addition to the analysis chain, so a voice
    /// provider can buffer microphone PCM between VAD onset and end. Called on
    /// the capture thread (live) or the ingest caller's thread (offline).
    private let onCapturedFrame: (@Sendable ([Int16]) -> Void)?

    public init(
        config: Config = .init(),
        onCapturedFrame onCapturedFrameSink: (@Sendable ([Int16]) -> Void)? = nil
    ) throws {
        onCapturedFrame = onCapturedFrameSink
        mode = config.mode
        cycleFrames = config.cycleFrames
        player = EpochPlayer(capacitySamples: config.ringCapacitySamples)
        sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: PCMCaptureTarget.sampleRate,
            channels: 1,
            interleaved: false
        )!

        let duck = self.duck
        let player = self.player
        let firstRender = self.firstRender
        sourceNode = AVAudioSourceNode(format: sourceFormat) { _, _, frameCount, ioData in
            let buffers = UnsafeMutableAudioBufferListPointer(ioData)
            guard buffers.count == 1, let data = buffers[0].mData else {
                return kAudioUnitErr_InvalidParameter
            }
            let out = data.assumingMemoryBound(to: Float32.self)
            let played = player.render(into: out, count: Int(frameCount))
            // First-render stamp (issue #35): the render call that first
            // PLAYED samples of the live epoch records the wall-clock time and
            // the epoch id — once per epoch, two atomic stores, no locks, no
            // allocation (a `Date` is a Double wrapper).
            if played > 0, firstRender.milliseconds.load(ordering: .relaxed) == 0 {
                firstRender.epoch.store(player.currentEpoch, ordering: .relaxed)
                firstRender.milliseconds.store(
                    Int64(Date.now.timeIntervalSince1970 * 1000),
                    ordering: .releasing
                )
            }
            // Tentative barge-in duck (A6): a plain gain multiply keeps this
            // path allocation- and lock-free.
            let gain = duck.load()
            if gain != 1 {
                for i in 0..<Int(frameCount) { out[i] *= gain }
            }
            return noErr
        }

        let (stream, continuation) = AsyncStream<AudioEvent>.makeStream()
        events = stream
        let emitter = EventEmitter(continuation: continuation)
        self.emitter = emitter

        engine.attach(sourceNode)
        engine.connect(sourceNode, to: engine.mainMixerNode, format: sourceFormat)

        if mode == .offline {
            let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: cycleFrames)!
            try engine.enableManualRenderingMode(
                .offline, format: sourceFormat, maximumFrameCount: cycleFrames
            )
            offlineBuffer = buffer
            engine.prepare()
            try engine.start()
        } else {
            offlineBuffer = nil
        }

        // The chain's closures capture only Sendable references (the emitter
        // and the duck-gain control), never self.
        captureChain = CaptureChain(
            vadConfig: config.vad,
            bargeInProfile: config.bargeIn,
            emit: { event in emitter.emit(event) },
            releaseDuck: { duck.restore() }
        )

        // Route changes (device plug/unplug, default-device switch) rebuild
        // the graph (A6). Offline, the handler runs synchronously on the
        // posting thread — `simulateRouteChange()` makes recovery fully
        // deterministic for tests. Live notifications arrive on an audio
        // queue thread, so the rebuild hops to a serial queue.
        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] note in
            guard let self, note.object as? AVAudioEngine === self.engine else { return }
            if self.mode == .offline {
                self.rebuild()
            } else {
                self.rebuildQueue.async { self.rebuild() }
            }
        }
    }

    deinit {
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
        state.withLock { $0.drainTask?.cancel() }
        emitter.finish()
    }

    // MARK: Playback producer side (voice provider, M5)

    /// Appends playback PCM16 for `utteranceID`. Returns the number of
    /// samples actually accepted: 0 for any utterance other than the active
    /// epoch (I1) or when the ring is full (caller-owned backpressure).
    @discardableResult
    public func enqueue(utteranceID: UtteranceID, pcm: [Int16]) -> Int {
        let epoch: Int32? = state.withLock { s in
            guard s.activeUtterance == utteranceID else { return nil }
            return s.epochByUtterance[utteranceID.rawValue]
        }
        guard let epoch else { return 0 }
        return player.push(uttId: epoch, pcm)
    }

    /// True when `utteranceID` is the active playback epoch (the I1 gate a
    /// producer can query before buffering frames for an utterance whose
    /// Floor epoch has not been set yet).
    public func isActiveUtterance(_ utteranceID: UtteranceID) -> Bool {
        state.withLock { $0.activeUtterance == utteranceID }
    }

    /// The utterance currently owning the playback epoch, if any (segment
    /// teardown, issue #34).
    public var activePlaybackUtterance: UtteranceID? {
        state.withLock { $0.activeUtterance }
    }

    /// Producer end-of-stream for `utteranceID`. The pipeline reports
    /// `.playbackDrained(utteranceID:)` only after the last queued sample has
    /// actually been rendered (I4).
    public func endUtterance(utteranceID: UtteranceID) {
        let shouldWatch = state.withLock { s -> Bool in
            guard s.activeUtterance == utteranceID, s.drainWatch == nil else { return false }
            s.drainWatch = utteranceID
            return true
        }
        guard shouldWatch else { return }
        player.endStream()
        if mode == .live {
            startDrainWatch()
        }
    }

    /// Exact played time of `utteranceID` in milliseconds (I3/I4:
    /// `cancel(playedMs)` truncation and the delivered check).
    public func playedMilliseconds(utteranceID: UtteranceID) -> Double {
        state.withLock { s in
            guard s.activeUtterance == utteranceID else { return 0 }
            let played = player.playedSamples - s.playedBase
            return AudioMath.milliseconds(
                sampleCount: Int(max(played, 0)), sampleRate: PCMCaptureTarget.sampleRate
            )
        }
    }

    // MARK: AudioEngineProtocol (control plane)

    public func startCapture() async throws {
        state.withLock { $0.captureRunning = true }
        guard mode == .live else { return }
        try installCaptureTap()
        engine.prepare()
        try engine.start()
    }

    public func stopCapture() async {
        state.withLock { $0.captureRunning = false }
        guard mode == .live else {
            captureChain.reset()
            return
        }
        // The tap block is never invoked again once removal returns, so the
        // chain can then be reset safely from this (control) thread.
        engine.inputNode.removeTap(onBus: 0)
        state.withLock { s in
            s.tapInstalled = false
            s.drainTask?.cancel()
            s.drainTask = nil
        }
        engine.stop()
        captureChain.reset()
    }

    public func duckPlayback(decibels: Double) async {
        duck.set(decibels: decibels)
    }

    public func flushPlayback(utteranceID: UtteranceID) async {
        let flushed = state.withLock { s -> Bool in
            guard s.activeUtterance == utteranceID else { return false }
            player.flush()
            s.activeUtterance = nil
            s.drainWatch = nil
            s.drainTask?.cancel()
            s.drainTask = nil
            return true
        }
        if flushed {
            // An interrupted utterance never reports drained (I4); the
            // barge-in detector disarms with nothing to barge into.
            captureChain.agentSpeaking.store(false, ordering: .releasing)
            // A confirmed barge-in latches the detector, so the tentative
            // duck can never be released through a `.tentativeCancelled`;
            // the flush itself is the release point.
            duck.restore()
        }
    }

    public func setPlaybackEpoch(utteranceID: UtteranceID) async {
        let epoch = state.withLock { s -> Int32 in
            s.nextEpoch &+= 1
            let epoch = s.nextEpoch
            s.epochByUtterance[utteranceID.rawValue] = epoch
            s.activeUtterance = utteranceID
            s.playedBase = player.playedSamples
            s.drainWatch = nil
            return epoch
        }
        // New epoch: the next played sample is this utterance's first frame
        // (issue #35 latency stamp).
        firstRender.epoch.store(0, ordering: .relaxed)
        firstRender.milliseconds.store(0, ordering: .relaxed)
        player.beginUtterance(epoch)
        captureChain.agentSpeaking.store(true, ordering: .releasing)
        // Defense in depth: a fresh utterance always plays at unity gain,
        // never at a duck left over from a previous barge-in cycle.
        duck.restore()
    }

    /// When the first sample of `utteranceID` actually rendered, in wall-clock
    /// milliseconds (issue #35 latency stamps) — `nil` while nothing of it has
    /// rendered, or once a newer epoch took over. Read after
    /// `playbackDrained` for the `ttsFirstByte -> firstFrame` stage.
    public func firstRenderedMilliseconds(utteranceID: UtteranceID) -> Int64? {
        let stamp = firstRender.milliseconds.load(ordering: .acquiring)
        let epoch = firstRender.epoch.load(ordering: .relaxed)
        guard stamp > 0, epoch != 0 else { return nil }
        return state.withLock { s in
            guard s.epochByUtterance[utteranceID.rawValue] == epoch else { return nil }
            return stamp
        }
    }

    // MARK: Offline test surface

    /// Renders one offline cycle (length `cycleFrames`) and returns the
    /// Float32 samples the source node emitted. Offline pipelines only.
    @discardableResult
    public func renderCycle() throws -> [Float32] {
        guard mode == .offline, let buffer = offlineBuffer else {
            throw PipelineError.notOffline
        }
        let status = try engine.renderOffline(cycleFrames, to: buffer)
        guard status == .success, buffer.frameLength > 0 else {
            throw PipelineError.renderFailed(status)
        }
        checkDrain()
        guard let data = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }

    /// Renders `cycles` offline cycles, returning concatenated output.
    @discardableResult
    public func renderCycles(_ cycles: Int) throws -> [Float32] {
        var out: [Float32] = []
        out.reserveCapacity(cycles * Int(cycleFrames))
        for _ in 0..<max(0, cycles) { out.append(contentsOf: try renderCycle()) }
        return out
    }

    /// Feeds one captured 24 kHz mono PCM16 frame through the same analysis
    /// chain the live input tap uses (VAD + barge-in). Offline pipelines
    /// only; requires `startCapture()` first.
    public func ingestCapturedFrame(_ samples: [Int16]) {
        guard mode == .offline else { return }
        guard state.withLock({ $0.captureRunning }) else { return }
        captureChain.process(samples)
        onCapturedFrame?(samples)
    }

    /// Posts a real `AVAudioEngineConfigurationChange` for this engine — the
    /// same path a device switch takes live — so route-change recovery is
    /// testable without hardware.
    public func simulateRouteChange() {
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }

    // MARK: Route-change rebuild (A6)

    /// The teardown/rebuild recipe (A6): stop, remove the input tap, re-enable
    /// voice processing on the new device format, re-install the tap,
    /// reconnect the source node, restart, emit `.routeChanged`.
    ///
    /// Offline, the graph is left connected across the restart: the source
    /// node's connection survives stop/start, and disconnecting it leaves
    /// the mixer at a measured −3 dB in manual rendering (the spike-table
    /// live measurements must confirm whether a live reconnect shows the
    /// same effect).
    private func rebuild() {
        engine.stop()
        if mode == .live {
            if state.withLock({ $0.tapInstalled }) {
                engine.inputNode.removeTap(onBus: 0)
                state.withLock { $0.tapInstalled = false }
            }
            engine.disconnectNodeOutput(sourceNode)
            engine.connect(sourceNode, to: engine.mainMixerNode, format: sourceFormat)
            // A converter failure leaves capture dead but playback alive;
            // the rebuild still completes and reports the route change.
            _ = try? installCaptureTap()
        }
        engine.prepare()
        _ = try? engine.start()
        emit(.routeChanged)
    }

    // MARK: Live capture (VoiceProcessingIO, A6)

    private func installCaptureTap() throws {
        let input = engine.inputNode
        if state.withLock({ $0.tapInstalled }) {
            input.removeTap(onBus: 0)
            state.withLock { $0.tapInstalled = false }
        }
        try input.setVoiceProcessingEnabled(true)
        let tapFormat = input.outputFormat(forBus: 0)
        guard let converter = PCMConverter(source: tapFormat) else {
            throw PipelineError.unsupportedTapFormat(String(describing: tapFormat))
        }
        let chain = captureChain
        let onCapturedFrame = self.onCapturedFrame
        input.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { buffer, _ in
            guard let samples = try? converter.convert(buffer), !samples.isEmpty else { return }
            chain.process(samples)
            onCapturedFrame?(samples)
        }
        state.withLock { $0.tapInstalled = true }
    }

    // MARK: Drain detection (I4)

    /// Emits `.playbackDrained` for the watched utterance once every queued
    /// sample has actually been rendered. Called after each offline render
    /// cycle and by the live drain-watch task.
    private func checkDrain() {
        guard let watched = state.withLock({ $0.drainWatch }) else { return }
        guard player.snapshot().isDrained else { return }
        let drained = state.withLock { s -> UtteranceID? in
            guard s.drainWatch == watched else { return nil }
            s.drainWatch = nil
            s.drainTask?.cancel()
            s.drainTask = nil
            return watched
        }
        guard let utteranceID = drained else { return }
        captureChain.agentSpeaking.store(false, ordering: .releasing)
        emit(.playbackDrained(utteranceID: utteranceID))
    }

    private func startDrainWatch() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000)
                guard let self else { return }
                self.checkDrain()
                if self.state.withLock({ $0.drainWatch == nil }) { return }
            }
        }
        state.withLock { s in
            s.drainTask?.cancel()
            s.drainTask = task
        }
    }

    // MARK: Events

    /// Total `AudioEvent`s emitted since init (diagnostics and deterministic
    /// tests: an unchanged count proves no event fired, without racing a
    /// stream consumer against a timeout).
    public var emittedEventCount: Int64 {
        emitter.emittedEventCount
    }

    private func emit(_ event: AudioEvent) {
        emitter.emit(event)
    }
}

/// Capture-side analysis chain: local VAD + two-stage barge-in over 24 kHz
/// mono PCM16 frames, emitting normalized `AudioEvent`s. One instance is
/// owned by whichever single thread feeds frames — the live input tap or the
/// offline test driver — so the plain struct state needs no locking.
private final class CaptureChain: @unchecked Sendable {
    /// Whether agent playback is live (epoch set, not flushed/drained); arms
    /// the barge-in detector. Read on the frame thread, written from the
    /// control plane.
    let agentSpeaking = Atomic<Bool>(false)

    private var vad: LocalVAD
    private var bargeIn: BargeInDetector
    private let emitEvent: @Sendable (AudioEvent) -> Void
    private let releaseDuck: @Sendable () -> Void

    init(
        vadConfig: LocalVAD.Config,
        bargeInProfile: BargeInDetector.Profile,
        emit: @escaping @Sendable (AudioEvent) -> Void,
        releaseDuck: @escaping @Sendable () -> Void
    ) {
        vad = LocalVAD(config: vadConfig)
        bargeIn = BargeInDetector(profile: bargeInProfile)
        emitEvent = emit
        self.releaseDuck = releaseDuck
    }

    func process(_ samples: [Int16]) {
        let agentSpeaking = self.agentSpeaking.load(ordering: .relaxed)
        for output in vad.process(samples) {
            switch output {
            case .speechOnset:
                emitEvent(AudioEvent.speechOnset)
            case .speechEnded:
                // A finished user utterance ends any barge-in cycle.
                bargeIn.reset()
                emitEvent(AudioEvent.speechEnded)
            }
        }
        for output in bargeIn.process(samples, agentSpeaking: agentSpeaking) {
            switch output {
            case .bargeInTentative:
                emitEvent(AudioEvent.bargeInTentative)
            case .bargeInConfirmed:
                emitEvent(AudioEvent.bargeInConfirmed)
            case .tentativeCancelled:
                // The reducer has no duck-release event yet (AudioEvent
                // vocabulary, CallCore); the pipeline restores unity gain
                // itself so a cancelled tentative duck never sticks.
                releaseDuck()
            }
        }
    }

    func reset() {
        vad.reset()
        bargeIn.reset()
    }
}
