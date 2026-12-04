import Testing
import AVFoundation
@testable import AudioIO
import CallCore

/// Hardware-free tests of the M4 production components (requirements A6/A7,
/// issue #14). Everything here is deterministic: `LocalVAD`,
/// `BargeInDetector`, and `AudioCheckEvaluator` are pure, and `AudioPipeline`
/// runs in `.offline` manual-rendering mode — no microphone, no speakers, so
/// these pass on headless CI (macos-15 without audio hardware).

// MARK: - Fixtures

private let sampleRate = 24_000.0

/// 10 ms of 440 Hz sine at `amplitude` (linear, full scale = 1). A full-wave
/// sine's RMS is amplitude / sqrt(2), independent of phase alignment.
private func speechFrame(amplitude: Double) -> [Int16] {
    (0..<240).map { i in
        Int16(max(-32000, min(32000, amplitude * 32_768 * sin(2 * .pi * 440 * Double(i) / sampleRate))))
    }
}

/// 10 ms of near-silence at `amplitude`.
private func quietFrame(amplitude: Double = 0.0008) -> [Int16] {
    (0..<240).map { i in
        Int16(max(-32000, min(32000, amplitude * 32_768 * sin(2 * .pi * 440 * Double(i) / sampleRate))))
    }
}

private func frames(_ count: Int, amplitude: Double) -> [[Int16]] {
    (0..<count).map { _ in speechFrame(amplitude: amplitude) }
}

/// Reference box so a child task can pull from a single-consumer
/// `AsyncStream` iterator (the iterator itself is not Sendable).
final class EventBox: @unchecked Sendable {
    var iterator: AsyncStream<AudioEvent>.Iterator

    init(_ iterator: AsyncStream<AudioEvent>.Iterator) {
        self.iterator = iterator
    }
}

@Suite struct LocalVADTests {

    // Silence rejection: a full second of quiet capture never fires.
    @Test func silenceIsRejected() {
        var vad = LocalVAD()
        for _ in 0..<100 {
            #expect(vad.process(quietFrame()).isEmpty)
        }
        #expect(!vad.isSpeechActive)
        #expect(vad.phase == .idle)
    }

    // Sustained speech onset fires only after the onset window (30 ms).
    @Test func sustainedSpeechOnset() {
        var vad = LocalVAD()
        // 2 frames = 20 ms: below the 30 ms onset window.
        #expect(vad.process(speechFrame(amplitude: 0.05)).isEmpty)
        #expect(vad.process(speechFrame(amplitude: 0.05)).isEmpty)
        #expect(!vad.isSpeechActive)
        // 3rd frame crosses 30 ms.
        #expect(vad.process(speechFrame(amplitude: 0.05)) == [.speechOnset])
        #expect(vad.isSpeechActive)
    }

    // Onset hysteresis: a level that is loud enough to continue speech is
    // not loud enough to start it.
    @Test func onsetHysteresis() {
        let config = LocalVAD.Config(onsetThreshold: 0.010, continuationThreshold: 0.006)
        var vad = LocalVAD(config: config)
        // RMS ~0.008 (amplitude 0.0114): between the two thresholds.
        let between = speechFrame(amplitude: 0.0114)
        for _ in 0..<50 {
            #expect(vad.process(between).isEmpty, "must not trigger onset")
        }
        #expect(vad.phase == .idle)
        // Sustained loud speech starts it (30 ms), then the same between
        // level sustains the speech.
        for _ in 0..<2 { #expect(vad.process(speechFrame(amplitude: 0.05)).isEmpty) }
        #expect(vad.process(speechFrame(amplitude: 0.05)) == [.speechOnset])
        for _ in 0..<20 {
            #expect(vad.process(between).isEmpty, "between-threshold level sustains speech")
        }
        #expect(vad.isSpeechActive)
    }

    // Hangover: brief inter-word pauses do not end speech.
    @Test func hangoverBridgesInterWordPauses() {
        var vad = LocalVAD()
        var onsetEvents: [LocalVAD.Output] = []
        for _ in 0..<20 { onsetEvents += vad.process(speechFrame(amplitude: 0.05)) }
        #expect(onsetEvents == [.speechOnset])
        #expect(vad.isSpeechActive)
        // 300 ms pause: shorter than the 600 ms hangover.
        for _ in 0..<30 { #expect(vad.process(quietFrame()).isEmpty) }
        #expect(vad.isSpeechActive, "300 ms pause stays inside the hangover")
        // Speech resumes.
        for _ in 0..<20 { _ = vad.process(speechFrame(amplitude: 0.05)) }
        #expect(vad.isSpeechActive)
        // 600 ms of silence ends speech, exactly once.
        var endings = 0
        for _ in 0..<60 {
            let out = vad.process(quietFrame())
            endings += out.filter { $0 == .speechEnded }.count
        }
        #expect(endings == 1, "one clean speech end")
        #expect(!vad.isSpeechActive)
    }

    // Clean speech end: silence past the hangover ends speech once.
    @Test func cleanSpeechEnd() {
        var vad = LocalVAD()
        for _ in 0..<10 { _ = vad.process(speechFrame(amplitude: 0.05)) }
        #expect(vad.isSpeechActive)
        var events: [LocalVAD.Output] = []
        for _ in 0..<200 { events += vad.process(quietFrame()) }
        #expect(events == [.speechEnded])
        #expect(vad.phase == .idle)
        // And the VAD re-arms for the next utterance.
        for _ in 0..<2 { #expect(vad.process(speechFrame(amplitude: 0.05)).isEmpty) }
        #expect(vad.process(speechFrame(amplitude: 0.05)) == [.speechOnset])
    }

    @Test func frameDecisionsAreExposed() {
        var vad = LocalVAD()
        _ = vad.process(quietFrame())
        #expect(vad.lastDecision == .silence)
        _ = vad.process(speechFrame(amplitude: 0.05))
        #expect(vad.lastDecision == .speech)
        vad.reset()
        #expect(vad.lastDecision == nil)
        #expect(vad.phase == .idle)
    }
}

@Suite struct BargeInDetectorTests {

    private let loud = speechFrame(amplitude: 0.05) // RMS ~0.035

    // Transient pops/clicks shorter than the tentative window are ignored.
    @Test func transientClickIsIgnored() {
        var detector = BargeInDetector(profile: .headphones)
        // 70 ms of loud audio (7 frames), then silence: below 80 ms.
        for _ in 0..<7 {
            #expect(detector.process(loud, agentSpeaking: true).isEmpty)
        }
        for _ in 0..<20 {
            #expect(detector.process(quietFrame(), agentSpeaking: true).isEmpty)
        }
        #expect(detector.stage == .idle)
    }

    // Tentative fires at the sustained-speech window (~80 ms, headphones).
    @Test func tentativeAtEightyMilliseconds() {
        var detector = BargeInDetector(profile: .headphones)
        for frame in 0..<7 {
            #expect(detector.process(loud, agentSpeaking: true).isEmpty, "frame \(frame)")
        }
        #expect(detector.process(loud, agentSpeaking: true) == [.bargeInTentative])
        #expect(detector.stage == .tentative)
    }

    // Confirmed fires at the sustained-speech window; ~150 ms on the
    // headphones profile, ~220 ms with a custom profile, ~300 ms on speakers.
    @Test func confirmedAtHundredFiftyMilliseconds() {
        var detector = BargeInDetector(profile: .headphones)
        var outputs: [BargeInDetector.Output] = []
        for _ in 0..<14 { outputs += detector.process(loud, agentSpeaking: true) }
        #expect(outputs == [.bargeInTentative], "tentative at 80 ms; 140 ms is below confirmed")
        #expect(detector.stage == .tentative)
        #expect(detector.process(loud, agentSpeaking: true) == [.bargeInConfirmed])
        #expect(detector.stage == .confirmed)
    }

    @Test func confirmedWithCustomTwoHundredTwentyMillisecondProfile() {
        var detector = BargeInDetector(profile: .init(tentativeMs: 80, confirmedMs: 220))
        var outputs: [BargeInDetector.Output] = []
        for _ in 0..<22 { outputs += detector.process(loud, agentSpeaking: true) }
        #expect(outputs.filter { $0 == .bargeInTentative }.count == 1)
        #expect(outputs.last == .bargeInConfirmed, "confirmed exactly at 220 ms")
        #expect(detector.stage == .confirmed)
    }

    @Test func speakersProfileIsSlower() {
        var detector = BargeInDetector(profile: .speakers)
        var outputs: [BargeInDetector.Output] = []
        for _ in 0..<12 { outputs += detector.process(loud, agentSpeaking: true) }
        #expect(outputs == [.bargeInTentative], "tentative at 120 ms on speakers")
        outputs = []
        for _ in 0..<18 { outputs += detector.process(loud, agentSpeaking: true) }
        #expect(outputs.last == .bargeInConfirmed, "confirmed at 300 ms on speakers")
    }

    // Drop-back between the stages cancels the tentative duck without a
    // false interrupt.
    @Test func dropBackCancelsTentativeWithoutFalseInterrupt() {
        var detector = BargeInDetector(profile: .headphones)
        for _ in 0..<8 { _ = detector.process(loud, agentSpeaking: true) }
        #expect(detector.stage == .tentative)
        // Silence beyond the 30 ms drop grace cancels the tentative stage.
        var outputs: [BargeInDetector.Output] = []
        for _ in 0..<3 { outputs += detector.process(quietFrame(), agentSpeaking: true) }
        #expect(outputs == [.tentativeCancelled])
        #expect(detector.stage == .idle)
        // Re-sustained speech must pass through tentative again — never a
        // direct confirmed (no false interrupt).
        outputs = []
        for _ in 0..<10 { outputs += detector.process(loud, agentSpeaking: true) }
        #expect(outputs == [.bargeInTentative])
        #expect(detector.stage == .tentative)
        outputs = []
        for _ in 0..<5 { outputs += detector.process(loud, agentSpeaking: true) }
        #expect(outputs == [.bargeInConfirmed], "confirmed at 150 ms cumulative")
    }

    // Reset on speech end returns to idle and re-arms the detector.
    @Test func resetOnSpeechEnd() {
        var detector = BargeInDetector(profile: .headphones)
        for _ in 0..<15 { _ = detector.process(loud, agentSpeaking: true) }
        #expect(detector.stage == .confirmed)
        detector.reset()
        #expect(detector.stage == .idle)
        var outputs: [BargeInDetector.Output] = []
        for _ in 0..<8 { outputs += detector.process(loud, agentSpeaking: true) }
        #expect(outputs == [.bargeInTentative], "fresh run after reset")
    }

    // Disarmed while the agent is not speaking: no events, and a pending
    // tentative duck is released.
    @Test func disarmedWhenAgentNotSpeaking() {
        var detector = BargeInDetector(profile: .headphones)
        for _ in 0..<5 {
            #expect(detector.process(loud, agentSpeaking: false).isEmpty)
        }
        #expect(detector.stage == .idle)
        for _ in 0..<8 { _ = detector.process(loud, agentSpeaking: true) }
        #expect(detector.stage == .tentative)
        #expect(detector.process(quietFrame(), agentSpeaking: false) == [.tentativeCancelled])
        #expect(detector.stage == .idle)
    }
}

@Suite struct AudioCheckEvaluatorTests {

    // Clean, quiet capture with negligible residual echo passes and allows
    // speaker mode.
    @Test func cleanQuietCapturePasses() throws {
        var evaluator = AudioCheckEvaluator()
        for _ in 0..<20 { evaluator.addBaselineFrame(quietFrame(amplitude: 0.0003)) }
        for _ in 0..<20 { evaluator.addPlaybackFrame(quietFrame(amplitude: 0.0006)) }
        let report = evaluator.evaluate()
        #expect(report.verdict == .pass)
        #expect(report.recommendation == .speakers)
        #expect(report.noiseFloorDbFS < -55)
        #expect(report.clippingPercent == 0)
        #expect(report.peakDbFS < -50)
        let rise = try #require(report.echoRiseDb)
        #expect(rise < 10)
    }

    // High residual echo during playback warns and recommends headphones.
    @Test func highResidualEchoWarnsAndRecommendsHeadphones() throws {
        var evaluator = AudioCheckEvaluator()
        for _ in 0..<20 { evaluator.addBaselineFrame(quietFrame(amplitude: 0.0003)) }
        for _ in 0..<20 { evaluator.addPlaybackFrame(speechFrame(amplitude: 0.1)) }
        let report = evaluator.evaluate()
        #expect(report.verdict == .warning)
        #expect(report.recommendation == .headphones)
        let rise = try #require(report.echoRiseDb)
        #expect(rise > 10)
        #expect(report.findings.contains { $0.contains("speaker mode is not viable") })
    }

    // Clipping triggers a warning.
    @Test func clippingTriggersWarning() {
        var evaluator = AudioCheckEvaluator()
        for _ in 0..<20 { evaluator.addBaselineFrame(quietFrame(amplitude: 0.0003)) }
        // Half the samples pinned at full scale.
        let clipped = (0..<240).map { i -> Int16 in i % 2 == 0 ? 32_767 : -32_767 }
        for _ in 0..<10 { evaluator.addPlaybackFrame(clipped) }
        let report = evaluator.evaluate()
        #expect(report.verdict == .warning)
        // 10 fully-clipped frames among 30 total frames -> ~33% of samples.
        #expect(report.clippingPercent > 30)
        #expect(report.peakDbFS > -0.5)
        #expect(report.findings.contains { $0.contains("Clipping") })
    }

    // A noisy baseline alone fails the check.
    @Test func noisyBaselineWarns() {
        var evaluator = AudioCheckEvaluator()
        for _ in 0..<20 { evaluator.addBaselineFrame(speechFrame(amplitude: 0.01)) }
        let report = evaluator.evaluate()
        #expect(report.verdict == .warning)
        #expect(report.noiseFloorDbFS > -55)
        #expect(report.residualEchoDbFS == nil)
    }

    @Test func resetClearsEverything() {
        var evaluator = AudioCheckEvaluator()
        for _ in 0..<10 { evaluator.addBaselineFrame(speechFrame(amplitude: 0.01)) }
        _ = evaluator.evaluate()
        evaluator.reset()
        let report = evaluator.evaluate()
        #expect(report.verdict == .warning) // no baseline frames at all
        #expect(report.noiseFloorDbFS <= -200) // deterministic silence floor
        #expect(report.clippingPercent == 0)
    }
}


// MARK: - AudioPipeline (offline manual rendering)

@Suite struct ProductionAudioPipelineTests {

    private func makePipeline(
        vad: LocalVAD.Config = .init(),
        bargeIn: BargeInDetector.Profile = .headphones
    ) throws -> AudioPipeline {
        try AudioPipeline(
            config: .init(mode: .offline, ringCapacitySamples: 1 << 16, vad: vad, bargeIn: bargeIn)
        )
    }

    /// Pulls the next buffered event. Offline, the pipeline emits only from
    /// the test thread's own synchronous calls, so every expected event is
    /// already buffered when this runs — a plain pull suffices, and the
    /// consumer is never cancelled (cancelling a suspended
    /// `AsyncStream.next()` terminates the stream).
    ///
    /// Negative checks ("no event fired") use `emittedEventCount` instead —
    /// exact and sleep-free.
    private func nextEvent(_ box: EventBox) async -> AudioEvent? {
        await box.iterator.next()
    }

    private func pcm(_ samples: Int, amplitude: Int16) -> [Int16] {
        Array(repeating: amplitude, count: samples)
    }

    // I1: the pipeline accepts playback frames only for the active epoch.
    @Test func epochGatingThroughPipeline() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())
        let u1 = UtteranceID("utt-1")

        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(64, amplitude: 1000)) == 0,
                "no epoch set yet")

        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: UtteranceID("stale"), pcm: pcm(64, amplitude: 1000)) == 0,
                "stale utterance rejected (I1)")
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(512, amplitude: 12000)) == 512)

        let cycle = try pipeline.renderCycle()
        #expect(cycle.count == 512)
        #expect(cycle.allSatisfy { abs($0 - 12000.0 / 32768.0) < 0.001 })
        #expect(pipeline.playedMilliseconds(utteranceID: u1) > 20.0)
        #expect(pipeline.emittedEventCount == 0, "no event from plain playback")
    }

    // I3/I4: exact played milliseconds, and playbackDrained only after the
    // last queued sample has actually been rendered.
    @Test func exactPlayedMsAndDrainedOnlyAfterLastSample() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())
        let u1 = UtteranceID("utt-drain")

        await pipeline.setPlaybackEpoch(utteranceID: u1)
        // 2400 samples @ 24 kHz = exactly 100 ms.
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(2400, amplitude: 8000)) == 2400)
        pipeline.endUtterance(utteranceID: u1)

        _ = try pipeline.renderCycles(2) // 1024 samples played
        let playedMs = pipeline.playedMilliseconds(utteranceID: u1)
        #expect(abs(playedMs - 1024.0 / 24.0) < 0.01, "exact partial played ms")
        #expect(pipeline.emittedEventCount == 0,
                "drained must not fire while 1376 samples are still queued")

        _ = try pipeline.renderCycles(3) // 2560 >= 2400: fully consumed
        #expect(abs(pipeline.playedMilliseconds(utteranceID: u1) - 100.0) < 0.001,
                "exact played ms after drain")
        let event = await nextEvent(box)
        #expect(event == .playbackDrained(utteranceID: u1),
                "drained fires only after the last rendered sample (I4)")
    }

    // Issue #35 latency stamps: the first-render stamp records the render
    // call that first PLAYED samples of the live epoch — nil before any
    // render, set after the first cycle, unchanged by later cycles, and reset
    // for the next epoch.
    @Test func firstRenderedStampTracksTheLiveEpoch() async throws {
        let pipeline = try makePipeline()
        let u1 = UtteranceID("utt-first")

        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(2400, amplitude: 8000)) == 2400)
        pipeline.endUtterance(utteranceID: u1)
        // Samples queued but nothing rendered yet: no stamp.
        #expect(pipeline.firstRenderedMilliseconds(utteranceID: u1) == nil)

        _ = try pipeline.renderCycles(1)
        let first = try #require(pipeline.firstRenderedMilliseconds(utteranceID: u1))
        #expect(first > 0)
        // Later cycles do not move the stamp.
        _ = try pipeline.renderCycles(2)
        #expect(pipeline.firstRenderedMilliseconds(utteranceID: u1) == first)

        // A new epoch resets the stamp: the old utterance has none, the new
        // one gets its own on its first rendered cycle.
        let u2 = UtteranceID("utt-second")
        await pipeline.setPlaybackEpoch(utteranceID: u2)
        #expect(pipeline.firstRenderedMilliseconds(utteranceID: u2) == nil)
        #expect(pipeline.firstRenderedMilliseconds(utteranceID: u1) == nil, "the old epoch's stamp was reset")
        #expect(pipeline.enqueue(utteranceID: u2, pcm: pcm(512, amplitude: 8000)) == 512)
        pipeline.endUtterance(utteranceID: u2)
        _ = try pipeline.renderCycles(2)
        #expect(pipeline.firstRenderedMilliseconds(utteranceID: u2) != nil)
    }

    // I3: an interrupted (flushed) utterance never reports drained.
    @Test func flushedUtteranceNeverReportsDrained() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())
        let u1 = UtteranceID("utt-flush")

        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(2048, amplitude: 8000)) == 2048)
        pipeline.endUtterance(utteranceID: u1)
        _ = try pipeline.renderCycles(1)

        await pipeline.flushPlayback(utteranceID: u1)
        _ = try pipeline.renderCycles(8) // everything consumed silently
        #expect(pipeline.player.snapshot().isDrained)
        #expect(pipeline.emittedEventCount == 0,
                "an interrupted utterance never reports playbackDrained (I4)")
    }

    // I3: the flush lands within one render cycle; stale samples never
    // reach the output.
    @Test func flushLandsWithinOneRenderCycleThroughPipeline() async throws {
        let pipeline = try makePipeline()
        let u1 = UtteranceID("utt-old")
        let u2 = UtteranceID("utt-new")

        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(4096, amplitude: 16000)) == 4096)
        _ = try pipeline.renderCycles(3)
        #expect(pipeline.player.playedSamples == 1536)

        await pipeline.flushPlayback(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(64, amplitude: 16000)) == 0,
                "flushed utterance no longer accepted (I1)")

        await pipeline.setPlaybackEpoch(utteranceID: u2)
        #expect(pipeline.enqueue(utteranceID: u2, pcm: pcm(512, amplitude: -16000)) == 512)
        let flushCycle = try pipeline.renderCycle()
        #expect(flushCycle.allSatisfy { abs($0 + 16000.0 / 32768.0) < 0.001 },
                "the first cycle after the flush carries only fresh-epoch audio")

        let snap = pipeline.player.snapshot()
        #expect(snap.skipped == 2560, "the 2560 stale samples are consumed silently")
        #expect(snap.played == 1536 + 512)
    }

    // Tentative barge-in duck: the render gain scales the output.
    @Test func duckPlaybackScalesRenderedOutput() async throws {
        let pipeline = try makePipeline()
        let u1 = UtteranceID("utt-duck")

        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(512, amplitude: 16000)) == 512)

        await pipeline.duckPlayback(decibels: -20)
        let ducked = try pipeline.renderCycle()
        let expected = 0.1 * 16000.0 / 32768.0 // -20 dB
        #expect(ducked.allSatisfy { abs($0 - Float32(expected)) < 0.001 })

        await pipeline.duckPlayback(decibels: 0)
        let restored = try pipeline.renderCycle()
        // Only silence remains; unity gain is a no-op on it.
        #expect(restored.allSatisfy { $0 == 0 })
    }

    // Regression (review B1): after a confirmed barge-in (duck -> confirmed
    // -> flush), the next utterance must render at unity gain, not at the
    // leftover -12 dB duck. The confirmed stage latches, so no
    // tentativeCancelled ever releases the duck — the flush and the fresh
    // epoch are the release points.
    @Test func confirmedBargeInReleasesDuckForNextUtterance() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())
        let loud = speechFrame(amplitude: 0.05)

        try await pipeline.startCapture()
        let u1 = UtteranceID("utt-ducked")
        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(1024, amplitude: 16000)) == 1024)

        // The reducer ducks on the tentative stage.
        await pipeline.duckPlayback(decibels: -12)
        let duckedCycle = try pipeline.renderCycle()
        let duckedAmplitude = pow(10.0, -12.0 / 20.0) * 16000.0 / 32768.0
        #expect(duckedCycle.allSatisfy { abs($0 - Float32(duckedAmplitude)) < 0.001 },
                "the tentative duck scales the in-flight utterance")

        // Speech sustains to confirmed barge-in.
        for _ in 0..<3 { pipeline.ingestCapturedFrame(loud) }
        #expect(await nextEvent(box) == .speechOnset)
        for _ in 0..<5 { pipeline.ingestCapturedFrame(loud) }
        #expect(await nextEvent(box) == .bargeInTentative)
        for _ in 0..<7 { pipeline.ingestCapturedFrame(loud) }
        #expect(await nextEvent(box) == .bargeInConfirmed)

        // The reducer flushes on confirmed barge-in.
        await pipeline.flushPlayback(utteranceID: u1)

        // The next utterance plays at full unity amplitude: the 512 stale
        // u1 samples are skipped silently in the same cycle (I3).
        let u2 = UtteranceID("utt-fresh")
        await pipeline.setPlaybackEpoch(utteranceID: u2)
        #expect(pipeline.enqueue(utteranceID: u2, pcm: pcm(512, amplitude: 16000)) == 512)
        let freshCycle = try pipeline.renderCycle()
        #expect(freshCycle.allSatisfy { abs($0 - 16000.0 / 32768.0) < 0.001 },
                "no leftover duck after a confirmed barge-in flush")
        // 512 ducked u1 samples played before the flush; 512 stale ones were
        // skipped silently; then 512 u2 samples played at unity gain.
        #expect(pipeline.player.playedSamples == 1024)
        #expect(pipeline.player.skippedSamples == 512)
    }

    // Route-change recovery: a real configuration-change notification
    // rebuilds the engine and emits .routeChanged without crashing, and the
    // pipeline keeps rendering afterwards.
    @Test func routeChangeRecoveryEmitsEventAndKeepsRendering() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())

        _ = try pipeline.renderCycle() // engine works before the change
        pipeline.simulateRouteChange()

        let event = await nextEvent(box)
        #expect(event == .routeChanged, "clean routeChanged emission")

        // The rebuilt graph still plays: enqueue, render, exact accounting.
        let u1 = UtteranceID("utt-after-route")
        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(512, amplitude: 9000)) == 512)
        let cycle = try pipeline.renderCycle()
        #expect(cycle.allSatisfy { abs($0 - 9000.0 / 32768.0) < 0.001 })
        #expect(pipeline.player.playedSamples == 512)
    }

    // The offline capture path runs the same analysis chain as the live
    // input tap: VAD transitions and two-stage barge-in while the agent is
    // speaking.
    @Test func captureAnalysisEmitsVADAndBargeInEvents() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())
        let loud = speechFrame(amplitude: 0.05)

        try await pipeline.startCapture()
        let u1 = UtteranceID("utt-agent")
        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(2048, amplitude: 8000)) == 2048)

        // 30 ms of speech: VAD onset.
        for _ in 0..<3 { pipeline.ingestCapturedFrame(loud) }
        #expect(await nextEvent(box) == .speechOnset)

        // 80 ms cumulative: tentative barge-in.
        for _ in 0..<5 { pipeline.ingestCapturedFrame(loud) }
        #expect(await nextEvent(box) == .bargeInTentative)

        // 150 ms cumulative: confirmed barge-in.
        for _ in 0..<7 { pipeline.ingestCapturedFrame(loud) }
        #expect(await nextEvent(box) == .bargeInConfirmed)

        // Speech ends after the hangover; the barge-in cycle resets, so a
        // new loud run re-triggers the VAD onset and then goes through
        // tentative again (never straight to confirmed).
        for _ in 0..<60 { pipeline.ingestCapturedFrame(quietFrame()) }
        #expect(await nextEvent(box) == .speechEnded)
        for _ in 0..<8 { pipeline.ingestCapturedFrame(loud) }
        #expect(await nextEvent(box) == .speechOnset)
        #expect(await nextEvent(box) == .bargeInTentative)
    }

    // Without capture started, ingested frames are ignored (I11 spirit: no
    // analysis outside an active voice segment).
    @Test func ingestionRequiresStartedCapture() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())
        for _ in 0..<20 { pipeline.ingestCapturedFrame(speechFrame(amplitude: 0.05)) }
        #expect(pipeline.emittedEventCount == 0, "capture not started: frames ignored")

        try await pipeline.startCapture()
        pipeline.ingestCapturedFrame(speechFrame(amplitude: 0.05))
        #expect(pipeline.emittedEventCount == 0, "one frame is below onset")
        for _ in 0..<2 { pipeline.ingestCapturedFrame(speechFrame(amplitude: 0.05)) }
        #expect(await nextEvent(box) == .speechOnset)

        await pipeline.stopCapture()
        for _ in 0..<40 { pipeline.ingestCapturedFrame(speechFrame(amplitude: 0.05)) }
        #expect(pipeline.emittedEventCount == 1,
                "stopped capture swallows frames and resets the chain")
    }

    // Drain detection is idempotent: exactly one playbackDrained per
    // utterance, however many cycles render afterwards.
    @Test func drainedFiresExactlyOnce() async throws {
        let pipeline = try makePipeline()
        let box = EventBox(pipeline.events.makeAsyncIterator())
        let u1 = UtteranceID("utt-once")

        await pipeline.setPlaybackEpoch(utteranceID: u1)
        #expect(pipeline.enqueue(utteranceID: u1, pcm: pcm(1024, amplitude: 500)) == 1024)
        pipeline.endUtterance(utteranceID: u1)
        _ = try pipeline.renderCycles(10)

        #expect(await nextEvent(box) == .playbackDrained(utteranceID: u1))
        _ = try pipeline.renderCycles(4)
        #expect(pipeline.emittedEventCount == 1,
                "no second playbackDrained for the same utterance")
    }
}
