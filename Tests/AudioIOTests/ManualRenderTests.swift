import Testing
import AVFoundation
@testable import AudioIO

/// Hardware-free `AVAudioEngine` manual-rendering tests (requirements A6/A7):
/// an offline engine renders fixed 512-frame cycles through a source node
/// that pulls from the `EpochPlayer`. No `inputNode`/`outputNode` access, so
/// these pass on headless CI (macos-15 runner without audio hardware).
@Suite struct ManualRenderTests {

    private func makeHarness(player: EpochPlayer) throws -> ManualRenderHarness {
        try ManualRenderHarness(player: player, cycleFrames: 512)
    }

    // I1 through the full engine graph: only current-epoch frames reach the
    // output; stale pushes are rejected before they ever enter the ring.
    @Test func epochGatingThroughEngine() throws {
        let player = EpochPlayer(capacitySamples: 1 << 16)
        let harness = try makeHarness(player: player)

        player.beginUtterance(5)
        #expect(player.push(uttId: 4, [Int16](repeating: 12000, count: 512)) == 0)
        #expect(player.push(uttId: 5, [Int16](repeating: 12000, count: 1024)) == 1024)

        let cycle1 = try harness.renderCycle()
        #expect(cycle1.count == 512)
        #expect(cycle1.allSatisfy { abs($0 - 12000.0 / 32768.0) < 0.001 })

        // Advance the floor: the 512 remaining epoch-5 samples must be skipped.
        player.advanceEpoch(to: 6)
        #expect(player.push(uttId: 6, [Int16](repeating: -6000, count: 512)) == 512)
        let cycle2 = try harness.renderCycle()
        #expect(cycle2.allSatisfy { abs($0 + 6000.0 / 32768.0) < 0.001 },
                "stale epoch-5 samples must never reach the output")

        let snap = player.snapshot()
        #expect(snap.skipped == 512)
        #expect(snap.played == 1024)
    }

    // I3 through the full engine graph: a flush lands within one render cycle.
    @Test func flushLandsWithinOneRenderCycle() throws {
        let player = EpochPlayer(capacitySamples: 1 << 16)
        let harness = try makeHarness(player: player)
        let cycleMs = 512.0 / 24_000.0 * 1000.0

        player.beginUtterance(8)
        player.push(uttId: 8, [Int16](repeating: 16000, count: 4096))
        player.endStream()

        // Play 3 of 8 cycles, then flush mid-stream.
        _ = try harness.renderCycles(3)
        let playedBefore = player.playedSamples
        #expect(playedBefore == 1536)

        player.flush()

        // The very first render cycle after the flush must contain zero
        // epoch-8 samples, even though 2560 stale samples are still pending.
        let flushCycle = try harness.renderCycle()
        let oldEpochSamples = flushCycle.filter { abs($0 - 16000.0 / 32768.0) < 0.001 }.count
        #expect(oldEpochSamples == 0, "flush must land within one render cycle")
        #expect(player.skippedSamples == 2560, "entire stale backlog consumed in that cycle")

        // Fresh audio is not delayed behind the backlog.
        player.beginUtterance(9)
        player.push(uttId: 9, [Int16](repeating: -16000, count: 512))
        let nextCycle = try harness.renderCycle()
        #expect(nextCycle.allSatisfy { abs($0 + 16000.0 / 32768.0) < 0.001 })

        // One 512-frame cycle at 24 kHz is ~21.3 ms: comfortably under the
        // 100 ms flush budget from invariant I3.
        #expect(cycleMs < 100.0)
        #expect(player.playedSamples == 1536 + 512)
    }

    // I4 through the full engine graph: `delivered` may only be set once the
    // exact number of pushed samples has actually been played.
    @Test func exactPlayedSampleCountThroughEngine() throws {
        let player = EpochPlayer(capacitySamples: 1 << 16)
        let harness = try makeHarness(player: player)

        player.beginUtterance(11)
        let total = 5000
        for start in stride(from: 0, to: total, by: 750) {
            let n = min(750, total - start)
            #expect(player.push(uttId: 11, [Int16](repeating: 100, count: n)) == n)
        }
        player.endStream()

        #expect(!player.snapshot().isDrained)
        var cycles = 0
        while !player.snapshot().isDrained {
            _ = try harness.renderCycle()
            cycles += 1
            #expect(cycles < 100, "drain must terminate")
        }
        #expect(player.playedSamples == Int64(total), "played == pushed, exactly")
        #expect(player.pendingSamples == 0)
    }

    // The offline engine itself: output sample rate, format, and cycle size.
    @Test func offlineEngineFormatIsTargetRate() throws {
        let player = EpochPlayer(capacitySamples: 1024)
        let harness = try makeHarness(player: player)
        #expect(harness.sampleRate == 24_000)
        #expect(harness.cycleFrames == 512)
        let silence = try harness.renderCycle()
        #expect(silence.allSatisfy { $0 == 0 })
        #expect(silence.count == 512)
    }
}
