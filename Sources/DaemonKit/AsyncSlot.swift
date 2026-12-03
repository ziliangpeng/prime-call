import Foundation
import Synchronization

/// A one-shot async mailbox: one `complete` and one `await` across arbitrary
/// execution contexts (issue #11).
///
/// Used by `DaemonClient` to bridge the transport's dispatch-queue callbacks into
/// actor-isolated waits: the slot is registered before anything is written to the
/// socket, so a response that races back can never be lost, and a late or duplicate
/// completion (after a timeout, after a reconnect) is harmlessly dropped.
final class AsyncSlot<T: Sendable>: Sendable {
    private struct State {
        var result: Result<T, any Error>?
        var waiter: CheckedContinuation<T, any Error>?
    }

    private let mutex = Mutex<State>(State())

    /// Completes the slot. Only the first completion wins; later ones are dropped.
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

    /// Waits for the completion, racing a timeout. A value that arrived early (before
    /// this wait started) returns immediately.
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
            self.complete(.failure(CancellationError()))
        }
    }

    private func awaitValue() async throws -> T {
        if let early = mutex.withLock({ $0.result }) {
            return try early.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            mutex.withLock { state in
                if let result = state.result {
                    continuation.resume(with: result)
                } else {
                    state.waiter = continuation
                }
            }
        }
    }
}
