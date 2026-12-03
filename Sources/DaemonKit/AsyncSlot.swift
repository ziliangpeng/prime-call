import Foundation
import Synchronization

/// A one-shot async mailbox: one `complete` and one `await` across arbitrary
/// execution contexts (issue #11).
///
/// Used by `DaemonClient` to bridge the transport's dispatch-queue callbacks into
/// actor-isolated waits: the slot is registered before anything is written to the
/// socket, so a response that races back can never be lost, and a late or duplicate
/// completion (after a timeout, after a reconnect) is harmlessly dropped.
///
/// Waits are timeout- and cancellation-safe: the parked continuation observes
/// cancellation and resumes with `CancellationError` (PR #21 review: a plain
/// `withCheckedThrowingContinuation` never resumes on cancel, so a timeout that won
/// the race used to hang the group's implicit await forever).
final class AsyncSlot<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, any Error>?
        var waiter: CheckedContinuation<T, any Error>?
    }

    private let mutex = Mutex<State>(State())

    /// Completes the slot. Only the first completion wins; later ones are dropped.
    /// If a waiter is parked, it resumes immediately.
    func complete(_ result: Result<T, any Error>) {
        mutex.withLock { state in
            guard state.result == nil else { return }
            state.result = result
            if let waiter = state.waiter {
                state.waiter = nil
                waiter.resume(with: result)
            }
        }
    }

    /// Cancels a parked waiter (if any) with `CancellationError`. Distinct from
    /// `complete`: it does not consume the one-shot result, so a response that
    /// arrives later still completes the slot.
    private func cancelWaiter() {
        mutex.withLock { state in
            if let waiter = state.waiter {
                state.waiter = nil
                waiter.resume(throwing: CancellationError())
            }
        }
    }

    /// Waits for the completion, racing a timeout.
    ///
    /// - A value that arrived early (before this wait started) returns immediately.
    /// - If the timeout fires first, the value child is cancelled; its parked
    ///   continuation resumes with `CancellationError` so the task group can finish
    ///   promptly, and the timeout error is thrown.
    /// - If the waiting task itself is cancelled, the same mechanism unblocks it.
    func wait(
        timeout: TimeInterval,
        timeoutError: @escaping @Sendable () -> any Error
    ) async throws -> T {
        if let early = mutex.withLock({ $0.result }) {
            return try early.get()
        }

        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: T.self) { group in
                group.addTask { try await self.awaitValue() }
                group.addTask {
                    try await Task.sleep(for: .seconds(timeout))
                    throw timeoutError()
                }
                guard let first = try await group.next() else { throw timeoutError() }
                group.cancelAll()
                // Drain the losing child so its cancellation error is consumed
                // instead of surfacing from the group.
                while let _ = try? await group.next() {}
                return first
            }
        } onCancel: {
            self.cancelWaiter()
        }
    }

    /// Waits for the value with no bound. Cancellation-safe for the same reason as
    /// `wait`: the parked continuation is resumed with `CancellationError` when the
    /// awaiting task is cancelled.
    private func awaitValue() async throws -> T {
        if let early = mutex.withLock({ $0.result }) {
            return try early.get()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                mutex.withLock { state in
                    if let result = state.result {
                        continuation.resume(with: result)
                    } else if state.waiter == nil {
                        state.waiter = continuation
                    } else {
                        // Only one waiter is ever parked; a second one (a caller
                        // bug, not a library case) fails fast instead of leaking.
                        continuation.resume(throwing: DaemonError.eventTimeout("duplicate AsyncSlot waiter"))
                    }
                }
            }
        } onCancel: {
            self.cancelWaiter()
        }
    }
}
