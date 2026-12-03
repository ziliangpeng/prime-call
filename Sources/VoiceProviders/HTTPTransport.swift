import Foundation

/// Injectable HTTP request/response seam for the text-LLM foreground voice layer
/// (requirements A3, A7; issue #13).
///
/// One `send` is one complete request/response exchange: unlike the F1 WebSocket
/// transport there is no connection lifetime to manage — reconnects, re-entry, and
/// rollover are simply fresh requests, which is exactly the unified `start` path
/// (A2). Tests inject a scripted mock here for fully deterministic offline tests;
/// production wraps `URLSession`.
///
/// Configuration is entirely caller-supplied: endpoint URLs, models, and API keys
/// come from user configuration at runtime (keys live in the macOS Keychain in the
/// app; nothing is hardcoded in this package).

/// One outbound HTTP request, fully materialized (no streaming).
public struct HTTPRequest: Sendable, Equatable {
    public let url: URL
    public let method: String
    public let headers: [String: String]
    public let body: Data
    /// Per-request timeout; `nil` leaves the transport's own default in place.
    public let timeoutInterval: TimeInterval?

    public init(
        url: URL,
        method: String = "POST",
        headers: [String: String] = [:],
        body: Data = Data(),
        timeoutInterval: TimeInterval? = nil
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeoutInterval = timeoutInterval
    }

    /// The body parsed as a JSON object, when it is one (test convenience).
    public var bodyJSONObject: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

/// One fully received HTTP response. Non-2xx statuses are ordinary responses, not
/// transport failures — callers classify them.
public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data = Data()) {
        self.statusCode = statusCode
        self.body = body
    }

    /// A JSON-text response body (test convenience).
    public static func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(statusCode: status, body: Data(text.utf8))
    }
}

/// The seam: one call, one exchange. Throws only on transport-level failure
/// (connection error, timeout); HTTP error statuses arrive as responses.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// Production transport over `URLSession` (issue #13).
public struct URLSessionHTTPTransport: HTTPTransport {
    public init() {}

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        if let timeoutInterval = request.timeoutInterval {
            urlRequest.timeoutInterval = timeoutInterval
        }
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        urlRequest.httpBody = request.body
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        return HTTPResponse(statusCode: statusCode, body: data)
    }
}
