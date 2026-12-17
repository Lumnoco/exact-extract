import ExactExtractSync
import Foundation

/// An in-memory CouchDB, for the sync client's tests.
///
/// Models what the client depends on, as observed against `couchdb:3`
/// 3.5.3 on 2026-11-16, including the traps: a stale `_rev` is a 409, a PUT
/// without attachment stubs drops the attachments, `_bulk_docs` answers 201
/// with per-row conflicts, and GET of a deleted doc is 404 `deleted`.
actor FakeCouchDB: SyncTransport {

    struct Doc {
        var generation: Int
        var body: [String: Any]
        var attachments: [String: (type: String, data: Data)]
        var deleted: Bool
        var seq: Int
        var rev: String { "\(generation)-fake" }
    }

    private(set) var docs: [String: Doc] = [:]
    private var seq = 0
    private(set) var requests: [SyncHTTPRequest] = []

    var offline = false
    var failAttachmentFetches = false
    /// Run once before the next PUT of that id, as another device's write
    /// landing between our GET and PUT.
    private var interference: [String: Data] = [:]

    func setOffline(_ value: Bool) { offline = value }
    func setFailAttachmentFetches(_ value: Bool) { failAttachmentFetches = value }
    func interfere(beforeNextPutOf id: String, with body: Data) { interference[id] = body }
    func clearRequests() { requests = [] }

    func count(_ method: String, _ pathPrefix: String) -> Int {
        requests.filter { $0.method == method && $0.path.hasPrefix(pathPrefix) }.count
    }

    /// The stored JSON body of a doc, deleted or not, for assertions.
    func storedBody(_ id: String) -> Data? {
        guard let doc = docs[id] else { return nil }
        var body = doc.body
        body["_deleted"] = doc.deleted
        body["_attachments"] = Array(doc.attachments.keys)
        return try? JSONSerialization.data(withJSONObject: body)
    }

    func isDeleted(_ id: String) -> Bool { docs[id]?.deleted ?? false }
    func attachmentNames(_ id: String) -> Set<String> { Set(docs[id]?.attachments.keys ?? [:].keys) }
    func liveDocCount(type: String) -> Int {
        docs.values.filter { !$0.deleted && $0.body["type"] as? String == type }.count
    }

    // MARK: Transport

    func send(_ request: SyncHTTPRequest) async throws -> SyncHTTPResponse {
        requests.append(request)
        if offline { throw URLError(.cannotConnectToHost) }
        let query = Dictionary(
            request.query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        switch (request.method, request.path) {
        case ("GET", "/_changes"): return changes(query)
        case ("POST", "/_all_docs"): return allDocs(try body(request))
        case ("POST", "/_bulk_docs"): return bulkDocs(try body(request))
        case ("GET", _):
            let id = String(request.path.dropFirst())
            if query["attachments"] == "true" && failAttachmentFetches {
                return Self.respond(500, ["error": "injected"])
            }
            return get(id, inline: query["attachments"] == "true")
        case ("PUT", _):
            let id = String(request.path.dropFirst())
            if let other = interference.removeValue(forKey: id) {
                var external = try JSONSerialization.jsonObject(with: other) as! [String: Any]
                external["_rev"] = docs[id]?.rev
                _ = write(id, external)
            }
            let (status, result) = write(id, try body(request))
            return Self.respond(status, result)
        default:
            return Self.respond(405, ["error": "method_not_allowed"])
        }
    }

    private func body(_ request: SyncHTTPRequest) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: request.body ?? Data("{}".utf8)) as! [String: Any]
    }

    private static func respond(_ status: Int, _ object: Any) -> SyncHTTPResponse {
        SyncHTTPResponse(status: status, body: try! JSONSerialization.data(withJSONObject: object))
    }

    private func render(_ id: String, _ doc: Doc, inline: Bool) -> [String: Any] {
        var body = doc.body
        body["_id"] = id
        body["_rev"] = doc.rev
        if doc.deleted { body["_deleted"] = true }
        if !doc.attachments.isEmpty {
            body["_attachments"] = doc.attachments.mapValues { attachment -> [String: Any] in
                inline
                    ? ["content_type": attachment.type, "data": attachment.data.base64EncodedString()]
                    : ["content_type": attachment.type, "length": attachment.data.count, "stub": true]
            }
        }
        return body
    }

    private func get(_ id: String, inline: Bool) -> SyncHTTPResponse {
        guard let doc = docs[id] else {
            return Self.respond(404, ["error": "not_found", "reason": "missing"])
        }
        if doc.deleted { return Self.respond(404, ["error": "not_found", "reason": "deleted"]) }
        return Self.respond(200, render(id, doc, inline: inline))
    }

    /// PUT semantics, shared with `_bulk_docs`.
    private func write(_ id: String, _ input: [String: Any]) -> (Int, [String: Any]) {
        let given = input["_rev"] as? String
        if let existing = docs[id] {
            // A deleted doc may be recreated without a rev; a live one may not.
            if given != existing.rev && !(existing.deleted && given == nil) {
                return (409, ["id": id, "error": "conflict", "reason": "Document update conflict."])
            }
        } else if given != nil {
            return (409, ["id": id, "error": "conflict", "reason": "Document update conflict."])
        }
        var attachments: [String: (type: String, data: Data)] = [:]
        for (name, raw) in input["_attachments"] as? [String: Any] ?? [:] {
            let spec = raw as? [String: Any] ?? [:]
            if spec["stub"] as? Bool == true {
                guard let kept = docs[id]?.attachments[name] else {
                    return (412, ["error": "missing_stub"])
                }
                attachments[name] = kept
            } else if let data = (spec["data"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                attachments[name] = (spec["content_type"] as? String ?? "", data)
            }
        }
        var body = input
        for key in ["_id", "_rev", "_attachments", "_deleted"] { body[key] = nil }
        seq += 1
        let doc = Doc(
            generation: (docs[id]?.generation ?? 0) + 1, body: body,
            attachments: input["_deleted"] as? Bool == true ? [:] : attachments,
            deleted: input["_deleted"] as? Bool == true, seq: seq)
        docs[id] = doc
        return (201, ["ok": true, "id": id, "rev": doc.rev])
    }

    private func changes(_ query: [String: String]) -> SyncHTTPResponse {
        let since = Int(query["since"]?.split(separator: "-").first ?? "0") ?? 0
        let limit = Int(query["limit"] ?? "") ?? Int.max
        let after = docs.filter { $0.value.seq > since }.sorted { $0.value.seq < $1.value.seq }
        let page = after.prefix(limit)
        let results: [[String: Any]] = page.map { id, doc in
            var row: [String: Any] = [
                "seq": "\(doc.seq)-fake", "id": id, "changes": [["rev": doc.rev]],
            ]
            if doc.deleted { row["deleted"] = true }
            if query["include_docs"] == "true" { row["doc"] = render(id, doc, inline: false) }
            return row
        }
        return Self.respond(
            200,
            [
                "results": results,
                "last_seq": page.last.map { "\($0.value.seq)-fake" } ?? "\(since)-fake",
                "pending": after.count - page.count,
            ])
    }

    private func allDocs(_ input: [String: Any]) -> SyncHTTPResponse {
        let rows: [[String: Any]] = (input["keys"] as? [String] ?? []).map { key in
            guard let doc = docs[key] else { return ["key": key, "error": "not_found"] }
            var value: [String: Any] = ["rev": doc.rev]
            if doc.deleted { value["deleted"] = true }
            return ["id": key, "key": key, "value": value]
        }
        return Self.respond(200, ["rows": rows])
    }

    private func bulkDocs(_ input: [String: Any]) -> SyncHTTPResponse {
        let rows: [[String: Any]] = (input["docs"] as? [[String: Any]] ?? []).map { doc in
            let id = doc["_id"] as? String ?? UUID().uuidString
            return write(id, doc).1
        }
        return Self.respond(201, rows)
    }
}
