import ExactExtractSync
import Foundation

@testable import ExactExtract

/// No server: every request fails as an unreachable Pi does.
/// The default for ``isolatedModel()``, so no test can reach the network.
struct OfflineSyncTransport: SyncTransport {
    func send(_ request: SyncHTTPRequest) async throws -> SyncHTTPResponse {
        throw URLError(.cannotConnectToHost)
    }
}

/// A CouchDB with nothing on it, which records what it was asked. Enough for
/// the app's side of sync: the client's own logic is tested against a full
/// fake in `Core/Tests/ExactExtractSyncTests`.
actor RecordingSyncServer: SyncTransport {
    private(set) var requests: [SyncHTTPRequest] = []
    var status = 200
    /// While set, every request waits until ``release()``, so a test can hold
    /// a sync in flight.
    private var holding = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func setStatus(_ value: Int) { status = value }
    func hold() { holding = true }
    func release() {
        holding = false
        let resumed = waiting
        waiting = []
        resumed.forEach { $0.resume() }
    }

    /// How many sync runs started: each one opens with a `_changes` pull.
    var pulls: Int { requests.filter { $0.path == "/_changes" }.count }
    var puts: [SyncHTTPRequest] { requests.filter { $0.method == "PUT" } }

    func send(_ request: SyncHTTPRequest) async throws -> SyncHTTPResponse {
        requests.append(request)
        if holding {
            await withCheckedContinuation { waiting.append($0) }
        }
        guard status == 200 else {
            return SyncHTTPResponse(status: status, body: Data(#"{"error":"x"}"#.utf8))
        }
        switch (request.method, request.path) {
        case ("GET", "/_changes"):
            return json(["results": [], "last_seq": "0", "pending": 0])
        case ("GET", _):
            return SyncHTTPResponse(
                status: 404, body: Data(#"{"error":"not_found","reason":"missing"}"#.utf8))
        case ("PUT", _):
            return SyncHTTPResponse(status: 201, body: Data(#"{"ok":true}"#.utf8))
        case ("POST", "/_all_docs"):
            return json(["rows": []])
        default:
            return json([:])
        }
    }

    private func json(_ object: [String: Any]) -> SyncHTTPResponse {
        SyncHTTPResponse(status: 200, body: try! JSONSerialization.data(withJSONObject: object))
    }
}

extension SyncCredentials {
    static let test = SyncCredentials(
        serverURL: URL(string: "http://sync.test:5984/exactextract")!,
        login: "device-ipad", password: "not-a-real-password")
}
