import Foundation
import VoiceProviders

/// Scriptable mock WebSocket transport for F1 provider contract tests
/// (issue #15; requirements A3, A7 — fake seams, synthetic data only).
///
/// The mock models server causality the way a real endpoint does: frames are
/// delivered either spontaneously (enqueued/pushed, like `session.created`) or
/// in reaction to what the provider sends (`whenSent` responders, like
/// `response.created` after `response.create`). Everything the provider sends
/// is recorded for wire-shape assertions.
final class MockRealtimeTransport: RealtimeTransport, @unchecked Sendable {
    private let lock = NSLock()

    private enum State {
        case idle
        case open
        case closed(reason: String)
    }

    private var state: State = .idle
    private var inbound: [String] = []
    private var pendingSlot: ReceiveSlot?
    private var responders: [String: (@Sendable ([String: Any], Int) -> [String])] = [:]
    private var perTypeSendCounts: [String: Int] = [:]

    // Test observations.
    private var recordedSent: [String] = []
    private var connectCalls = 0
    private var closeCalls = 0
    var connectError: (any Error)?

    var connectCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return connectCalls
    }

    var closeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return closeCalls
    }

    // MARK: RealtimeTransport

    func connect() async throws {
        if let error = beginConnect() {
            throw error
        }
    }

    func send(text: String) async throws {
        if let error = recordSend(text) {
            throw error
        }
    }

    func receive() async throws -> String {
        switch beginReceive() {
        case .failed(let error):
            throw error
        case .frame(let frame):
            return frame
        case .parked(let slot):
            return try await withCheckedThrowingContinuation { continuation in
                slot.install(continuation)
            }
        }
    }

    func close() async {
        beginClose()?.resume(failure: RealtimeTransportError.closed(reason: "closed locally"))
    }

    // MARK: State transitions (synchronous, lock-scoped)

    private func beginConnect() -> RealtimeTransportError? {
        lock.lock()
        defer { lock.unlock() }
        connectCalls += 1
        if let connectError {
            return RealtimeTransportError.failed(reason: "\(connectError)")
        }
        guard case .idle = state else {
            return .invalidState("mock: connect in wrong state")
        }
        state = .open
        return nil
    }

    /// Records the send, runs the scripted responder for its wire type, and
    /// delivers the responder's frames — the first one straight to a parked
    /// receive when there is one — all atomically, so the response can never
    /// overtake its request or wait behind a parked pump.
    private func recordSend(_ text: String) -> RealtimeTransportError? {
        var parkedSlot: ReceiveSlot?
        var firstFrame: String?
        lock.lock()
        guard case .open = state else {
            lock.unlock()
            return .closed(reason: "mock: send while not open")
        }
        recordedSent.append(text)
        if
            let data = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
            let type = data["type"] as? String
        {
            let nth = (perTypeSendCounts[type] ?? 0) + 1
            perTypeSendCounts[type] = nth
            if let responder = responders[type] {
                let frames = responder(data, nth)
                if !frames.isEmpty, let slot = pendingSlot {
                    pendingSlot = nil
                    parkedSlot = slot
                    firstFrame = frames.first
                    inbound.append(contentsOf: frames.dropFirst())
                } else {
                    inbound.append(contentsOf: frames)
                }
            }
        }
        lock.unlock()
        if let parkedSlot, let firstFrame {
            parkedSlot.resume(frame: firstFrame)
        }
        return nil
    }

    private enum ReceiveStart {
        case frame(String)
        case parked(ReceiveSlot)
        case failed(RealtimeTransportError)
    }

    private func beginReceive() -> ReceiveStart {
        lock.lock()
        defer { lock.unlock() }
        switch state {
        case .idle:
            return .failed(.invalidState("mock: receive before connect"))
        case .closed(let reason):
            return .failed(.closed(reason: reason))
        case .open:
            if !inbound.isEmpty {
                return .frame(inbound.removeFirst())
            }
            let slot = ReceiveSlot()
            pendingSlot = slot
            return .parked(slot)
        }
    }

    private func beginClose() -> ReceiveSlot? {
        lock.lock()
        defer { lock.unlock() }
        closeCalls += 1
        state = .closed(reason: "closed locally")
        let slot = pendingSlot
        pendingSlot = nil
        return slot
    }

    // MARK: Test surface

    /// Scripts the server's reaction to one wire type: the responder receives
    /// the parsed sent object and `nth` (how many frames of this type were sent
    /// so far, 1-based) and returns the frames the server sends back.
    func whenSent(
        _ type: String,
        respond: @escaping @Sendable (_ sent: [String: Any], _ nth: Int) -> [String]
    ) {
        lock.lock()
        defer { lock.unlock() }
        responders[type] = respond
    }

    /// Queues spontaneous server frames to deliver on subsequent receives (in
    /// order) — for example `session.created` right after connect.
    func enqueue(_ frames: [String]) {
        lock.lock()
        inbound.append(contentsOf: frames)
        lock.unlock()
    }

    func enqueue(_ frame: String) {
        enqueue([frame])
    }

    /// Queues a spontaneous server frame and wakes a parked receive, if any.
    func pushServer(_ frame: String) {
        lock.lock()
        let slot = pendingSlot
        pendingSlot = nil
        if let slot {
            lock.unlock()
            slot.resume(frame: frame)
            return
        }
        inbound.append(frame)
        lock.unlock()
    }

    var sentFrames: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedSent
    }

    /// Sent frames parsed as JSON objects, in send order.
    var sentObjects: [[String: Any]] {
        sentFrames.compactMap { frame in
            try? JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]
        }
    }

    /// Sent frames whose `"type"` equals `type`, parsed as JSON objects.
    func sentObjects(ofType type: String) -> [[String: Any]] {
        sentObjects.filter { ($0["type"] as? String) == type }
    }
}

/// One-shot parking slot for a mock receive: the frame may arrive before or
/// after the receive parks; resolution is exactly-once either way.
final class ReceiveSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, any Error>?
    private var outcome: Outcome?
    private var resolved = false

    private enum Outcome {
        case frame(String)
        case failure(RealtimeTransportError)
    }

    func install(_ continuation: CheckedContinuation<String, any Error>) {
        lock.lock()
        defer { lock.unlock() }
        if let outcome {
            switch outcome {
            case .frame(let frame): continuation.resume(returning: frame)
            case .failure(let error): continuation.resume(throwing: error)
            }
            return
        }
        guard !resolved else { return }
        self.continuation = continuation
    }

    func resume(frame: String) {
        deliver(.frame(frame))
    }

    func resume(failure: RealtimeTransportError) {
        deliver(.failure(failure))
    }

    private func deliver(_ outcome: Outcome) {
        lock.lock()
        defer { lock.unlock() }
        guard !resolved else { return }
        resolved = true
        if let continuation {
            self.continuation = nil
            switch outcome {
            case .frame(let frame): continuation.resume(returning: frame)
            case .failure(let error): continuation.resume(throwing: error)
            }
        } else {
            self.outcome = outcome
        }
    }
}

/// Thread-safe mutable box for capturing values inside `whenSent` responders.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    var get: T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ value: T) {
        lock.lock()
        defer { lock.unlock() }
        self.value = value
    }
}

// MARK: - Frame builders

/// Builds one server frame as compact JSON text from a dictionary.
func frame(_ type: String, _ fields: [String: Any] = [:]) -> String {
    var object = fields
    object["type"] = type
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(data: data, encoding: .utf8)!
}

func boardItemAck(itemID: String) -> String {
    frame("conversation.item.added", [
        "item": ["id": itemID, "type": "message", "role": "system"],
    ])
}

func userItemAck(itemID: String) -> String {
    frame("conversation.item.added", [
        "item": ["id": itemID, "type": "message", "role": "user"],
    ])
}

/// A complete response lifecycle for `responseID`.
func responseLifecycle(
    responseID: String,
    itemID: String,
    transcript: [String],
    status: String = "completed"
) -> [String] {
    var frames: [String] = [
        frame("response.created", ["response": ["id": responseID, "status": "in_progress"]]),
    ]
    for delta in transcript {
        frames.append(frame("response.output_audio_transcript.delta", [
            "response_id": responseID,
            "item_id": itemID,
            "content_index": 0,
            "delta": delta,
        ]))
    }
    frames.append(frame("response.done", [
        "response": ["id": responseID, "status": status, "output": [["type": "message"]]],
    ]))
    return frames
}
