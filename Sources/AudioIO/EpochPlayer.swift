import Foundation
import Synchronization

/// Lock-free single-producer / single-consumer PCM ring buffer with atomic
/// epoch (utterance id) gating and an exact played-sample counter — the
/// playback foundation for requirements A6 (invariants I1, I3, I4).
///
/// Thread roles (SPSC discipline, exactly one thread each):
/// - **Producer** (`push`, `endStream`): the voice-provider thread.
/// - **Consumer** (`render`): the real-time audio render callback. This path
///   is lock-free and allocation-free: bounded loops, atomics, raw storage.
/// - **Control** (`advanceEpoch`, `beginUtterance`, `flush`): the coordinator
///   flipping the floor epoch for barge-in / clean interrupt.
///
/// Epoch tags are stored per sample, so a flush is exact: on the render call
/// after `advanceEpoch`, every pending sample tagged with a different epoch is
/// consumed silently (skipped) instead of played — the flush therefore lands
/// within one render cycle (I3). Epoch 0 is reserved for "no utterance".
public final class EpochPlayer: @unchecked Sendable {

    /// Consistent-ish read-only view of all counters, for tests and the probe.
    public struct Snapshot: Sendable, Equatable {
        public var epoch: Int32
        public var written: Int64
        public var read: Int64
        public var played: Int64
        public var skipped: Int64
        public var streamOpen: Bool

        /// Samples written but not yet consumed by the render callback.
        public var pending: Int64 { written - read }
        /// True when the producer ended the stream and every sample was consumed.
        public var isDrained: Bool { !streamOpen && written == read }
    }

    private let capacity: Int
    private let mask: Int
    private let samples: UnsafeMutablePointer<Int16>
    private let epochs: UnsafeMutablePointer<Int32>

    // Producer-only writer for writtenCount, consumer-only writer for
    // readCount/playedCount/skippedCount; epochValue is written by control.
    private let writtenCount = Atomic<Int64>(0)
    private let readCount = Atomic<Int64>(0)
    private let epochValue = Atomic<Int32>(0)
    private let playedCount = Atomic<Int64>(0)
    private let skippedCount = Atomic<Int64>(0)
    private let streamIsOpen = Atomic<Bool>(false)

    /// Creates a ring buffer for at least `capacitySamples` Int16 samples
    /// (rounded up to a power of two). Storage is allocated once, here.
    public init(capacitySamples: Int) {
        precondition(capacitySamples > 0, "capacity must be positive")
        var cap = 1
        while cap < capacitySamples { cap <<= 1 }
        capacity = cap
        mask = cap - 1
        samples = UnsafeMutablePointer<Int16>.allocate(capacity: cap)
        epochs = UnsafeMutablePointer<Int32>.allocate(capacity: cap)
        samples.initialize(repeating: 0, count: cap)
        epochs.initialize(repeating: 0, count: cap)
    }

    deinit {
        samples.deallocate()
        epochs.deallocate()
    }

    // MARK: Producer

    /// Appends up to `frame.count` samples tagged `uttId`.
    ///
    /// Returns the number appended: 0 when `uttId` is not the current epoch
    /// (I1: the player accepts frames only for the floor utterance) or when
    /// the ring is full; less than `frame.count` when the ring is partially
    /// full (caller-owned backpressure). `uttId` 0 is rejected (reserved).
    @discardableResult
    public func push(uttId: Int32, _ frame: UnsafeBufferPointer<Int16>) -> Int {
        guard uttId != 0, epochValue.load(ordering: .relaxed) == uttId else { return 0 }
        let n = frame.count
        guard n > 0 else { return 0 }
        let start = writtenCount.load(ordering: .relaxed)
        let space = Int64(capacity) - (start - readCount.load(ordering: .acquiring))
        let append = Int(min(Int64(n), space))
        guard append > 0 else { return 0 }
        var i = 0
        while i < append {
            let pos = Int((start + Int64(i)) & Int64(mask))
            samples[pos] = frame[i]
            epochs[pos] = uttId
            i += 1
        }
        // Mark the stream open before publishing so `isDrained` can never
        // report true while unconsumed samples exist.
        streamIsOpen.store(true, ordering: .relaxed)
        writtenCount.wrappingAdd(Int64(append), ordering: .releasing)
        return append
    }

    /// Array convenience for `push(uttId:_:)`.
    @discardableResult
    public func push(uttId: Int32, _ frame: [Int16]) -> Int {
        frame.withUnsafeBufferPointer { push(uttId: uttId, $0) }
    }

    /// Producer: no more frames will arrive for the current epoch. Combined
    /// with `isDrained` this is the `playback_drained` condition for I4.
    public func endStream() {
        streamIsOpen.store(false, ordering: .relaxed)
    }

    /// The currently active epoch (0 = no utterance). Read from the render
    /// callback and the control plane; written only by control.
    public var currentEpoch: Int32 {
        epochValue.load(ordering: .relaxed)
    }

    // MARK: Consumer (real-time render callback)

    /// Fills `out[0..<count]` (Float32, mono, nominal range [-1, 1]) and
    /// returns how many samples were actually played (non-stale).
    ///
    /// Pending samples tagged with another epoch are consumed silently and
    /// fast-forwarded *within the same call*, so a flush takes effect within
    /// this single render cycle (I3) and fresh-epoch audio is never delayed
    /// behind a stale backlog. Underrun slots are filled with silence (counted
    /// as neither played nor skipped).
    ///
    /// Real-time safe: no locks, no allocation, no logging. Work is bounded by
    /// `count` output slots plus at most one ring-capacity scan of stale
    /// samples (only right after a flush).
    @discardableResult
    public func render(into out: UnsafeMutablePointer<Float32>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let currentEpoch = epochValue.load(ordering: .acquiring)
        let start = readCount.load(ordering: .relaxed)
        var cursor = start
        var highWater = writtenCount.load(ordering: .acquiring)
        var outIndex = 0
        var fresh = 0
        var skipped = 0
        while outIndex < count {
            if cursor >= highWater {
                // Underrun: one re-check for a concurrent producer push, then silence.
                highWater = writtenCount.load(ordering: .acquiring)
                if cursor >= highWater {
                    out[outIndex] = 0
                    outIndex += 1
                    continue
                }
            }
            let pos = Int(cursor & Int64(mask))
            if epochs[pos] == currentEpoch {
                out[outIndex] = Float32(samples[pos]) * (1.0 / 32768.0)
                outIndex += 1
                fresh += 1
            } else {
                skipped += 1
            }
            cursor &+= 1
        }
        if cursor != start {
            readCount.store(cursor, ordering: .releasing)
        }
        if skipped > 0 {
            skippedCount.wrappingAdd(Int64(skipped), ordering: .relaxed)
        }
        if fresh > 0 {
            playedCount.wrappingAdd(Int64(fresh), ordering: .relaxed)
        }
        return fresh
    }

    // MARK: Control

    /// Flips the floor epoch. All pending samples with a different tag are
    /// skipped by the next render call (barge-in flush, clean interrupt);
    /// the in-flight stream is closed.
    public func advanceEpoch(to newEpoch: Int32) {
        streamIsOpen.store(false, ordering: .relaxed)
        epochValue.store(newEpoch, ordering: .releasing)
    }

    /// Flush to "no utterance": every pending sample is skipped on the next
    /// render call. This is the user-barge-in interrupt path (I3).
    public func flush() {
        advanceEpoch(to: 0)
    }

    /// Opens the floor for `uttId`: pushes for it are accepted, leftovers of
    /// older epochs are skipped. Also closes any previous stream.
    public func beginUtterance(_ uttId: Int32) {
        advanceEpoch(to: uttId)
    }

    // MARK: Reads (any thread)

    /// Exact count of samples actually emitted by render callbacks so far,
    /// across all epochs. Diffs give per-utterance counts for I4
    /// (`delivered` on `playback_drained`) and `cancel(playedMs)` truncation.
    public var playedSamples: Int64 {
        playedCount.load(ordering: .relaxed)
    }

    /// Samples consumed silently because their epoch tag went stale.
    public var skippedSamples: Int64 {
        skippedCount.load(ordering: .relaxed)
    }

    public var pendingSamples: Int64 {
        writtenCount.load(ordering: .relaxed) - readCount.load(ordering: .relaxed)
    }

    public func snapshot() -> Snapshot {
        Snapshot(
            epoch: epochValue.load(ordering: .acquiring),
            written: writtenCount.load(ordering: .relaxed),
            read: readCount.load(ordering: .relaxed),
            played: playedCount.load(ordering: .relaxed),
            skipped: skippedCount.load(ordering: .relaxed),
            streamOpen: streamIsOpen.load(ordering: .relaxed)
        )
    }
}
