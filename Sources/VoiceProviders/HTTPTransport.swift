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

/// The seam: one call, one exchange. `send` materializes the whole response;
/// `stream` (default implementation below) delivers the body as chunks. Both
/// throw only on transport-level failure (connection error, timeout); HTTP
/// error statuses arrive as responses — or, for `stream`, as
/// `HTTPStreamFailure` before the first chunk.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse

    /// Streams the response body of one request as it arrives (issue #35).
    /// Production uses `URLSession.bytes(for:)`; the default implementation
    /// wraps `send`.
    func stream(_ request: HTTPRequest) -> AsyncThrowingStream<Data, Error>
}

/// A streamed exchange answered a non-2xx status (issue #35): thrown out of
/// `HTTPTransport.stream(_:)` before any body chunk is delivered, so callers
/// classify HTTP failures exactly like they do for `send`.
public struct HTTPStreamFailure: Error, Sendable, Equatable, CustomStringConvertible {
    public let status: Int
    /// Prefix of the error body, for diagnostics.
    public let detail: String

    public init(status: Int, detail: String) {
        self.status = status
        self.detail = detail
    }

    public var description: String {
        let text = detail.isEmpty ? "(empty body)" : detail
        return "HTTP \(status): \(text.prefix(200))"
    }
}

/// The streaming seam (issue #35): one call, one response body delivered as
/// chunks while they arrive — the chat SSE stream and the TTS PCM body both
/// flow through here, so first audio no longer waits for the full body.
/// Throws only transport-level failures into the stream; HTTP error statuses
/// surface as `HTTPStreamFailure`. Cancelling the iterating task terminates
/// the stream (the underlying request is cancelled) and ends iteration.
public extension HTTPTransport {
    /// Streams one request's response body. The default implementation
    /// materializes the exchange through `send` and yields the whole body as
    /// one chunk — a scripted `send` fake streams for free, and endpoints
    /// that ignore `stream: true` behave identically either way.
    func stream(_ request: HTTPRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let sendTask = Task {
                do {
                    let response = try await self.send(request)
                    guard (200..<300).contains(response.statusCode) else {
                        throw HTTPStreamFailure(
                            status: response.statusCode,
                            detail: String(decoding: response.body.prefix(200), as: UTF8.self)
                        )
                    }
                    if !response.body.isEmpty {
                        continuation.yield(response.body)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                sendTask.cancel()
            }
        }
    }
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

    /// Streams one response body through `URLSession.bytes(for:)` (issue #35):
    /// chunks are yielded as the network delivers them, so TTS audio reaches
    /// the playback FIFO without waiting for the full body. Cancelling the
    /// iterating task cancels the underlying request.
    public func stream(_ request: HTTPRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let urlRequest = Self.urlRequest(request)
            let streamTask = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)
                    let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(statusCode) else {
                        var detail = Data()
                        for try await byte in bytes.prefix(200) {
                            detail.append(byte)
                        }
                        throw HTTPStreamFailure(
                            status: statusCode,
                            detail: String(decoding: detail, as: UTF8.self)
                        )
                    }
                    var chunk = Data()
                    for try await byte in bytes {
                        chunk.append(byte)
                        if chunk.count >= Self.streamChunkBytes {
                            continuation.yield(chunk)
                            chunk = Data()
                        }
                    }
                    if !chunk.isEmpty {
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                streamTask.cancel()
            }
        }
    }

    /// One streamed chunk: ~50 ms of 24 kHz PCM16, large enough to amortize
    /// the yield overhead, small enough to keep time-to-first-chunk low.
    private static let streamChunkBytes = 2_400

    private static func urlRequest(_ request: HTTPRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        if let timeoutInterval = request.timeoutInterval {
            urlRequest.timeoutInterval = timeoutInterval
        }
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        urlRequest.httpBody = request.body
        return urlRequest
    }
}
