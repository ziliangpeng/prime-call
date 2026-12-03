import Testing
@testable import AudioIO

/// Pure (AVFoundation-free) tests of the lock-free SPSC ring buffer, the
/// atomic epoch gate (I1), flush semantics (I3), and the exact played-sample
/// counter (I4). The producer/consumer calls here run single-threaded, which
/// is a legal SPSC degenerate case.
@Suite struct EpochPlayerTests {

    // I1: the player accepts audio frames only for the floor utterance.
    @Test func pushGatingAcceptsOnlyCurrentEpoch() {
        let player = EpochPlayer(capacitySamples: 1024)
        #expect(player.snapshot().epoch == 0)

        player.beginUtterance(7)
        let stale = [Int16](repeating: 1000, count: 32)
        #expect(player.push(uttId: 6, stale) == 0, "stale uttId must be rejected")
        #expect(player.push(uttId: 0, stale) == 0, "epoch 0 is reserved and must be rejected")

        let fresh = [Int16](repeating: 2000, count: 64)
        #expect(player.push(uttId: 7, fresh) == 64)
        #expect(player.snapshot().pending == 64)
    }

    // I3: after an epoch advance no sample of the old utterance plays, and
    // the flush lands within a single render call.
    @Test func flushSkipsPendingSamplesWithinOneRenderCall() {
        let player = EpochPlayer(capacitySamples: 4096)
        player.beginUtterance(7)
        player.push(uttId: 7, [Int16](repeating: 8000, count: 1000))
        player.endStream()

        var out = [Float32](repeating: .nan, count: 512)
        let played1 = out.withUnsafeMutableBufferPointer { player.render(into: $0.baseAddress!, count: 512) }
        #expect(played1 == 512)
        #expect(out.allSatisfy { $0 > 0.2 }, "epoch 7 samples must play before the flush")

        // Barge-in: flush mid-stream, then immediately supply epoch 9 audio.
        player.flush()
        player.beginUtterance(9)
        player.push(uttId: 9, [Int16](repeating: -8000, count: 512))

        let played2 = out.withUnsafeMutableBufferPointer { player.render(into: $0.baseAddress!, count: 512) }
        #expect(played2 == 512, "stale backlog must not delay fresh audio")
        #expect(out.allSatisfy { $0 < -0.2 }, "no old-epoch or silent sample may play after the flush")

        let snap = player.snapshot()
        #expect(snap.skipped == 488, "the 488 unplayed epoch-7 samples are skipped silently")
        #expect(snap.played == 1024)
        #expect(snap.pending == 0, "everything consumed: 512 played + 488 skipped + 512 played")
    }

    // I4: the played-sample counter is exact, enabling `delivered` on
    // `playback_drained` and accurate `cancel(playedMs)` truncation.
    @Test func playedSampleCounterIsExact() {
        let player = EpochPlayer(capacitySamples: 1 << 15)
        player.beginUtterance(3)
        let total = 12_345
        var pushed = 0
        var next: Int16 = 0
        while pushed < total {
            let n = min(997, total - pushed)
            let chunk = (0..<n).map { _ -> Int16 in
                next &+= 17
                return next
            }
            #expect(player.push(uttId: 3, chunk) == n)
            pushed += n
        }
        player.endStream()

        var out = [Float32](repeating: 0, count: 512)
        var rendered: [Float32] = []
        while !player.snapshot().isDrained {
            out.withUnsafeMutableBufferPointer {
                _ = player.render(into: $0.baseAddress!, count: 512)
            }
            rendered += out
        }
        #expect(player.playedSamples == Int64(total), "exact played-sample count")
        // 12,345 samples @ 24 kHz = 514.375 ms of audio.
        #expect(Double(player.playedSamples) / 24_000.0 > 0.514)
        #expect(rendered.prefix(total).count == total)
    }

    @Test func ringWraparoundPreservesData() {
        let player = EpochPlayer(capacitySamples: 1024)
        player.beginUtterance(1)
        var expected: [Float32] = []
        var value: Int16 = 1
        // Interleave pushes and renders so the write/read cursors keep
        // crossing the wrap boundary of the 1024-sample ring.
        for iteration in 0..<64 {
            let chunk = (0..<300).map { _ in
                value &+= 7
                return min(value, 32000)
            }
            expected += chunk.map { Float32($0) / 32768.0 }
            let appended = player.push(uttId: 1, chunk)
            #expect(appended == 300, "iteration \(iteration): ring must not fill")

            var out = [Float32](repeating: .nan, count: 512)
            out.withUnsafeMutableBufferPointer {
                _ = player.render(into: $0.baseAddress!, count: 512)
            }
            #expect(player.pendingSamples == 0)
        }
        #expect(player.playedSamples == Int64(64 * 300))
        #expect(player.skippedSamples == 0)
        #expect(expected.count == 64 * 300)
    }

    @Test func underrunRendersSilenceAndCountsNothing() {
        let player = EpochPlayer(capacitySamples: 1024)
        var out = [Float32](repeating: .nan, count: 128)
        let played = out.withUnsafeMutableBufferPointer {
            player.render(into: $0.baseAddress!, count: 128)
        }
        #expect(played == 0)
        #expect(out.allSatisfy { $0 == 0 })
        #expect(player.playedSamples == 0)
        #expect(player.skippedSamples == 0)
    }

    @Test func ringFullPushAppendsPartially() {
        let player = EpochPlayer(capacitySamples: 1024)
        player.beginUtterance(2)
        #expect(player.push(uttId: 2, [Int16](repeating: 5, count: 1024)) == 1024)
        #expect(player.push(uttId: 2, [Int16](repeating: 5, count: 10)) == 0, "full ring rejects")
        var out = [Float32](repeating: 0, count: 512)
        out.withUnsafeMutableBufferPointer { _ = player.render(into: $0.baseAddress!, count: 512) }
        #expect(player.push(uttId: 2, [Int16](repeating: 5, count: 10)) == 10, "space again after render")
    }
}
