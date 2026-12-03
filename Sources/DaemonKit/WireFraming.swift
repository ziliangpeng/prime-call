import Foundation

/// JSONL framing for the `prime-agent.daemon` v7 wire protocol (requirements A1, spike S1).
///
/// One socket carries commands, responses, and events as newline-terminated JSON
/// objects. Multiple frames routinely arrive in a single socket read and a single
/// frame can span reads, so decoding must keep a persistent buffer across feeds
/// (verified live in spike S1).
public struct JSONLineBuffer: Sendable {
    public private(set) var pending = [UInt8]()

    public init() {}

    /// Feed raw bytes; returns every complete line (line terminators stripped).
    public mutating func feed(_ data: Data) -> [Data] {
        pending.append(contentsOf: data)
        var lines: [Data] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var line = Array(pending[0..<newline])
            pending.removeSubrange(0...newline)
            if line.last == 0x0D { line.removeLast() }
            if !line.isEmpty { lines.append(Data(line)) }
        }
        return lines
    }

    /// Bytes received but not yet newline-terminated (non-nil only when the stream
    /// ended mid-frame).
    public mutating func takeIncomplete() -> Data? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return Data(pending)
    }
}

/// Compact, deterministic JSON text for a JSON-compatible value (sorted keys).
public enum JSONText {
    public static func compact(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "\(value)"
        }
        return text
    }

    /// Parses one JSONL frame into a dictionary; nil for non-objects or bad JSON.
    public static func parseObject(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }
}

/// Builds command envelopes for the v7 protocol:
///
///     {"type": "command", "id": "daemon_1",
///      "protocol": {"name": "prime-agent.daemon", "version": 7},
///      "clientId": "my-client:unique-per-connection",
///      "command": {"type": "prompt", "activeSessionId": "...", "message": "..."}}
public enum CommandEnvelope {
    public static let protocolName = "prime-agent.daemon"

    public static func line(
        id: String,
        clientId: String,
        protocolVersion: Int = DaemonKit.protocolVersion,
        command: [String: Any]
    ) throws -> String {
        let envelope: [String: Any] = [
            "type": "command",
            "id": id,
            "protocol": ["name": protocolName, "version": protocolVersion],
            "clientId": clientId,
            "command": command,
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw DaemonError.encodingFailed
        }
        return text + "\n"
    }
}
