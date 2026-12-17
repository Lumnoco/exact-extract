import Foundation

/// One request to the sync database. `path` is relative to the
/// database: `"/<doc id>"`, `"/_changes"`, `"/_bulk_docs"`.
public struct SyncHTTPRequest: Sendable, Equatable {
    public var method: String
    public var path: String
    public var query: [URLQueryItem]
    public var body: Data?

    public init(method: String, path: String, query: [URLQueryItem] = [], body: Data? = nil) {
        self.method = method
        self.path = path
        self.query = query
        self.body = body
    }
}

public struct SyncHTTPResponse: Sendable, Equatable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

/// The seam between the sync client and the network, so the client's logic
/// is tested against an in-memory server with no Docker.
///
/// Throws only when no answer came back (offline, timeout). An HTTP error
/// status is a response, not a throw.
public protocol SyncTransport: Sendable {
    func send(_ request: SyncHTTPRequest) async throws -> SyncHTTPResponse
}

/// CouchDB over `URLSession`, with one name and password per device.
public struct URLSessionSyncTransport: SyncTransport {
    public let databaseURL: URL
    private let authorization: String
    private let session: URLSession
    private let timeout: TimeInterval

    /// - Parameter timeout: short, because the Pi being down is the normal
    ///   case away from home, and a sync waiting on it should give up fast.
    public init(
        databaseURL: URL, username: String, password: String,
        session: URLSession = .shared, timeout: TimeInterval = 15
    ) {
        self.databaseURL = databaseURL
        self.authorization =
            "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        self.session = session
        self.timeout = timeout
    }

    public func send(_ request: SyncHTTPRequest) async throws -> SyncHTTPResponse {
        var components = URLComponents(
            url: databaseURL.appendingPathComponent(request.path), resolvingAgainstBaseURL: false)
        if !request.query.isEmpty { components?.queryItems = request.query }
        guard let url = components?.url else { throw URLError(.badURL) }
        // Never a cached answer: push relies on GET returning the current
        // `_rev`, and a stale one only costs a 409 round trip at best.
        var urlRequest = URLRequest(
            url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.setValue(authorization, forHTTPHeaderField: "Authorization")
        // Without it, `?attachments=true` answers in multipart.
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if request.body != nil {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: urlRequest)
        return SyncHTTPResponse(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
    }
}
