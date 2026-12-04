import Foundation
import Testing

import CallCore

@testable import AudioIO
@testable import PrimeCall

// MARK: - Fixtures

/// 10 s of never-silent PCM (24 kHz mono): a rolling pattern whose value is
/// always >= 1000, so an exact 0.0 in the rendered output can only be an
/// underrun silence slot, never a pattern sample.
private func patternPCM(_ count: Int, offset: Int = 0) -> [Int16] {
    (0..<count).map { Int16(1_000 + ((offset + $0) % 20_000)) }
}

private func expectedRendered(_ samples: [Int16]) -> [Float32] {
    samples.map { Float32($0) * (1.0 / 32768.0) }
}

/// Reference box so the test thread can pull buffered pipeline events from the
/// single-consumer stream (offline, events are emitted synchronously by the
/// test thread's own `renderCycle` calls, so a plain pull suffices).
private final class PipelineEventBox: @unchecked Sendable {
    var iterator: AsyncStream<AudioEvent>.Iterator

    init(_ iterator: AsyncStream<AudioEvent>.Iterator) {
        self.iterator = iterator
    }
}

// MARK: - Tests

/// Playback wiring tests (issue #34, PR-A item 1): the per-utterance playback
/// FIFO between the providers and the `EpochPlayer` ring. The ring holds only
/// 2.73 s (65,536 samples at 24 kHz), so a full TTS reply must be buffered and
/// fed as render space frees — never pushed in one call, never dropped.
/// Everything runs on the offline manual-rendering pipeline (no hardware) with
/// synthetic PCM patterns only.
@Suite struct VoiceAudioWiringTests {

    /// The PR-A core regression: 10 s of PCM handed to the wiring in ONE call
    /// (exactly what the F2 provider's `synthesize` does) must render every
    /// sample in order, and `playbackDrained` must fire exactly once, only
    /// after the last sample has actually rendered (I4).
    @Test func tenSecondPCMLoopedIntoOneCallRendersEverySampleInOrder() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let utterance = UtteranceID("utt-fifo-10s")
        let samples = patternPCM(240_000)
        let box = PipelineEventBox(wiring.pipeline.events.makeAsyncIterator())

        await wiring.setPlaybackEpoch(utteranceID: utterance)
        let accepted = wiring.enqueue(utteranceID: utterance, pcm: samples)
        wiring.endUtterance(utteranceID: utterance)

        // Render until the pipeline reports the utterance drained. The feeder
        // is driven EXPLICITLY (wiring.feed(), serialized with the background
        // task by the feeder gate), so the test never depends on the 10 ms
        // background tick or wall-clock timing; the idle-batch cap only
        // guards against an infinite loop on a broken wiring.
        var rendered: [Float32] = []
        var drainedEvents: [AudioEvent] = []
        var playedAtDrain = 0
        var pulledEvents = 0
        var idleBatches = 0
        while drainedEvents.isEmpty, idleBatches < 600 {
            wiring.feed()
            let playedBefore = wiring.pipeline.player.playedSamples
            rendered += (try? wiring.pipeline.renderCycles(8)) ?? []
            idleBatches = wiring.pipeline.player.playedSamples > playedBefore ? 0 : idleBatches + 1
            let emitted = Int(wiring.pipeline.emittedEventCount)
            while pulledEvents < emitted {
                guard let event = await box.iterator.next() else { break }
                pulledEvents += 1
                if case .playbackDrained = event {
                    drainedEvents.append(event)
                    playedAtDrain = Int(wiring.pipeline.player.playedSamples)
                }
            }
        }

        // Every sample rendered, in order (underrun silence slots excluded —
        // the pattern never produces an exact 0.0).
        let audible = rendered.filter { $0 != 0 }
        #expect(audible == expectedRendered(samples),
                "all 240,000 samples must render in order")
        #expect(accepted == samples.count,
                "the FIFO accepted the whole 10 s body")
        #expect(drainedEvents == [.playbackDrained(utteranceID: utterance)],
                "playbackDrained fires exactly once, for this utterance")
        #expect(playedAtDrain == samples.count,
                "playbackDrained fired only after the last sample rendered (I4)")
        // The FIFO must not outlive the drained utterance.
        #expect(wiring.fifoSampleCount == 0,
                "the per-utterance FIFO is freed once the utterance drained")
    }

    /// Frames arriving BEFORE the Floor epoch opens (the provider streams
    /// slightly ahead of the reducer) are buffered and play in order once the
    /// epoch opens — never lost.
    @Test func framesBeforeTheEpochOpensAreBufferedNotLost() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let utterance = UtteranceID("utt-pre-epoch")
        let samples = patternPCM(24_000) // 1 s

        // The whole body arrives before any epoch exists for it.
        #expect(wiring.enqueue(utteranceID: utterance, pcm: samples) == samples.count)
        await wiring.setPlaybackEpoch(utteranceID: utterance)
        wiring.endUtterance(utteranceID: utterance)

        let rendered = try await renderUntilDrained(wiring, utterance: utterance)
        #expect(nonzero(rendered) == expectedRendered(samples))
    }

    /// Appends from a second thread racing the epoch open: no reordering, no
    /// stranded samples (the checklist's concurrency case).
    @Test func concurrentAppendsWhileTheEpochOpensNeitherReorderNorStrand() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let utterance = UtteranceID("utt-race")

        // Four provider threads appending distinct chunks, racing the epoch
        // open (the reducer's setPlaybackEpoch on its own task). The append
        // ORDER is whatever the threads choose; the test records it under the
        // same lock that serializes the enqueue calls, so the rendered output
        // must match the recorded call order exactly — no reordering, no
        // stranded samples, regardless of the interleaving.
        let chunks = 8
        let piecesPerChunk = 4
        let pieceLength = 750
        // The append-order log: records each piece under the same lock that
        // serializes the enqueue calls, so the rendered output can be checked
        // against the exact call order regardless of the interleaving.
        final class AppendOrderLog: @unchecked Sendable {
            private let lock = NSLock()
            private var pieces: [[Int16]] = []

            func append(_ part: [Int16], via enqueue: ([Int16]) -> Int) {
                lock.lock()
                defer { lock.unlock() }
                pieces.append(part)
                _ = enqueue(part)
            }

            var all: [Int16] {
                lock.lock()
                defer { lock.unlock() }
                return pieces.flatMap { $0 }
            }
        }
        let orderLog = AppendOrderLog()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await wiring.setPlaybackEpoch(utteranceID: utterance)
            }
            for chunk in 0..<chunks {
                group.addTask {
                    // Small yields spread the appends across the epoch open.
                    for piece in 0..<piecesPerChunk {
                        let start = chunk * piecesPerChunk * pieceLength + piece * pieceLength
                        let part = patternPCM(pieceLength, offset: start)
                        orderLog.append(part) { piece in
                            wiring.enqueue(utteranceID: utterance, pcm: piece)
                        }
                        try? await Task.sleep(nanoseconds: 1_000_000)
                    }
                }
            }
        }
        let expected = orderLog.all
        #expect(expected.count == chunks * piecesPerChunk * pieceLength,
                "every piece was appended")
        wiring.endUtterance(utteranceID: utterance)

        let rendered = try await renderUntilDrained(wiring, utterance: utterance)
        #expect(nonzero(rendered) == expectedRendered(expected),
                "every chunk rendered exactly once, in append (call) order")
    }

    /// The provider's end-of-stream lands BEFORE the coordinator's epoch-open
    /// effect (controller step interleaving at an await): the epoch open must
    /// not resurrect the ended FIFO — playbackDrained still fires exactly
    /// once, after the full body rendered (review nit 1, issue #34).
    @Test func endUtteranceBeforeTheEpochOpensStillDrainsOnce() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let utterance = UtteranceID("utt-end-first")
        let samples = patternPCM(24_000)
        let box = PipelineEventBox(wiring.pipeline.events.makeAsyncIterator())

        // The whole body — including its end-of-stream — arrives before any
        // epoch exists for it.
        #expect(wiring.enqueue(utteranceID: utterance, pcm: samples) == samples.count)
        wiring.endUtterance(utteranceID: utterance)
        await wiring.setPlaybackEpoch(utteranceID: utterance)

        var rendered: [Float32] = []
        var drained = false
        var pulled = 0
        var idleBatches = 0
        while !drained, idleBatches < 600 {
            wiring.feed()
            let playedBefore = wiring.pipeline.player.playedSamples
            rendered += (try? wiring.pipeline.renderCycles(8)) ?? []
            idleBatches = wiring.pipeline.player.playedSamples > playedBefore ? 0 : idleBatches + 1
            let emitted = Int(wiring.pipeline.emittedEventCount)
            while pulled < emitted {
                guard let event = await box.iterator.next() else { break }
                pulled += 1
                if case .playbackDrained(let id) = event, id == utterance {
                    drained = true
                }
            }
        }

        #expect(drained,
                "playbackDrained must fire even when endUtterance precedes the epoch open")
        #expect(nonzero(rendered) == expectedRendered(samples),
                "every sample still rendered in order")
        #expect(wiring.fifoSampleCount == 0)
    }

    /// Truncate mid-utterance (I3): no further samples of that id render, no
    /// playbackDrained for it, and the FIFO is freed at once.
    @Test func truncateMidUtteranceStopsPlaybackAndNeverReportsDrained() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let utterance = UtteranceID("utt-trunc")
        let samples = patternPCM(48_000) // 2 s

        await wiring.setPlaybackEpoch(utteranceID: utterance)
        _ = wiring.enqueue(utteranceID: utterance, pcm: samples)
        wiring.endUtterance(utteranceID: utterance)

        // Play some, then truncate. The feeder is driven explicitly, so the
        // wait for playback progress is deterministic (counter-bounded, no
        // wall clock, no dependence on the 10 ms background tick).
        var played: [Float32] = []
        var progressAttempts = 0
        while wiring.pipeline.player.playedSamples == 0, progressAttempts < 500 {
            wiring.feed()
            played += (try? wiring.pipeline.renderCycles(4)) ?? []
            progressAttempts += 1
        }
        let playedBefore = wiring.pipeline.player.playedSamples
        #expect(playedBefore > 0)

        await wiring.dropPlayback(utteranceID: utterance)

        // No further audio of that id, ever; no drain event either.
        var after: [Float32] = []
        for _ in 0..<200 { after += (try? wiring.pipeline.renderCycles(4)) ?? [] }
        #expect(wiring.pipeline.player.playedSamples == playedBefore,
                "no further samples of the truncated id rendered")
        #expect(wiring.pipeline.emittedEventCount == 0,
                "an interrupted utterance never reports playbackDrained (I4)")
        #expect(wiring.fifoSampleCount == 0, "the FIFO is freed on truncate")
        #expect(after.filter { $0 != 0 }.count < Int(playedBefore),
                "at most the already-played samples were non-silent after the truncate")
        _ = played

        // Late frames for the dropped id are ignored until it is re-armed.
        #expect(wiring.enqueue(utteranceID: utterance, pcm: patternPCM(240)) == 0)
        // A fresh grant of the same id re-arms it (a reminder re-offer).
        await wiring.setPlaybackEpoch(utteranceID: utterance)
        #expect(wiring.enqueue(utteranceID: utterance, pcm: patternPCM(240)) == 240)
    }

    /// The played position of a flushed utterance is remembered (issue #35
    /// part 2): the heard-prefix trim asks for it at truncate time, after the
    /// barge-in flush already cleared the live epoch.
    @Test func flushSnapshotsThePlayedPositionForTheTrim() async throws {
        let wiring = try VoiceAudioWiring.makeOffline()
        let utterance = UtteranceID("utt-heard")

        await wiring.setPlaybackEpoch(utteranceID: utterance)
        _ = wiring.enqueue(utteranceID: utterance, pcm: patternPCM(48_000)) // 2 s
        wiring.endUtterance(utteranceID: utterance)

        // Play exactly half (24,000 samples = 1,000 ms).
        var attempts = 0
        while wiring.pipeline.player.playedSamples < 24_000, attempts < 500 {
            wiring.feed()
            _ = (try? wiring.pipeline.renderCycles(4)) ?? []
            attempts += 1
        }
        #expect(wiring.playedMilliseconds(utteranceID: utterance) > 900.0)

        // The barge-in flush clears the epoch — the position must survive.
        await wiring.flushPlayback(utteranceID: utterance)
        let remembered = wiring.playedMilliseconds(utteranceID: utterance)
        #expect(remembered > 900.0, "the flushed utterance's played position is snapshotted")
        #expect(abs(remembered - 1_000.0) < 40.0, "the snapshot matches the played samples")
        // A never-played utterance reports 0, not a stale position.
        #expect(wiring.playedMilliseconds(utteranceID: UtteranceID("utt-never")) == 0)
    }

    /// The FIFO never outlives its utterance: freed on drain, on truncate,
    /// and on reject (a new epoch claiming the wiring drops stale frames).
    @Test func fifoIsFreedOnDrainTruncateAndReject() async throws {
        // Reject: frames buffered for A are dropped the moment B's epoch opens.
        let wiring = try VoiceAudioWiring.makeOffline()
        _ = wiring.enqueue(utteranceID: UtteranceID("utt-a"), pcm: patternPCM(4_800))
        #expect(wiring.fifoSampleCount == 4_800)
        await wiring.setPlaybackEpoch(utteranceID: UtteranceID("utt-b"))
        #expect(wiring.fifoSampleCount == 0, "stale frames of a rejected id are dropped")
        #expect(wiring.fifoUtteranceID == UtteranceID("utt-b"))

        // Truncate (covered above too, here for the reject variant).
        _ = wiring.enqueue(utteranceID: UtteranceID("utt-b"), pcm: patternPCM(4_800))
        await wiring.dropPlayback(utteranceID: UtteranceID("utt-b"))
        #expect(wiring.fifoSampleCount == 0)

        // Segment end clears everything.
        _ = wiring.enqueue(utteranceID: UtteranceID("utt-c"), pcm: patternPCM(4_800))
        await wiring.resetPlayback()
        #expect(wiring.fifoSampleCount == 0)
        #expect(wiring.fifoUtteranceID == nil)
    }

    // MARK: Helpers

    /// Renders until `utterance` reports drained (hard-bounded), returning the
    /// concatenated output.
    private func renderUntilDrained(_ wiring: VoiceAudioWiring, utterance: UtteranceID) async throws -> [Float32] {
        var rendered: [Float32] = []
        var pulled = 0
        var idleBatches = 0
        let box = PipelineEventBox(wiring.pipeline.events.makeAsyncIterator())
        while idleBatches < 600 {
            wiring.feed()
            let playedBefore = wiring.pipeline.player.playedSamples
            rendered += (try? wiring.pipeline.renderCycles(8)) ?? []
            idleBatches = wiring.pipeline.player.playedSamples > playedBefore ? 0 : idleBatches + 1
            let emitted = Int(wiring.pipeline.emittedEventCount)
            while pulled < emitted {
                guard let event = await box.iterator.next() else { break }
                pulled += 1
                if case .playbackDrained(let drainedID) = event, drainedID == utterance {
                    return rendered
                }
            }
        }
        return rendered
    }

    /// Drops underrun silence slots (the pattern never produces an exact 0.0).
    private func nonzero(_ samples: [Float32]) -> [Float32] {
        samples.filter { $0 != 0 }
    }
}
