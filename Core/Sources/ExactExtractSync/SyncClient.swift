import ExactExtractStore
import Foundation

/// What one sync did. A sync never throws: a missing server is the normal
/// case away from home, and it must not reach recording or the UI.
public struct SyncReport: Sendable, Equatable {
    public var pushed = 0
    public var pushedDeletions = 0
    public var pulled = 0
    public var pulledDeletions = 0
    /// Pulled changes where this device's copy was the later edit.
    public var keptLocal = 0
    /// Our edits the server already had a later version of.
    public var lostToServer = 0
    /// Profiles both devices had edited, where the older edit was kept as a
    /// copy. Each is a new profile in this device's library.
    public var copiesKept = 0
    /// Why it stopped early, or `nil` if it ran to the end. Whatever was
    /// done before the failure stays done; the cursors resume after it.
    public var failure: String?
    /// What kind of failure it was, for a screen to say in plain words.
    /// `nil` exactly when ``failure`` is.
    public var failureKind: SyncFailureKind?
    public var finishedAt: Date

    public var succeeded: Bool { failure == nil }
}

/// Why a sync stopped, coarse enough to tell the owner what to do about it
///. ``SyncReport/failure`` keeps the detail for logs.
public enum SyncFailureKind: String, Sendable, Equatable {
    /// No answer: the Pi is off, or this device is away from home.
    case unreachable
    /// HTTP 401 or 403: the device login or password is wrong.
    case loginRefused
    /// HTTP 404 from the database itself: the URL names no database.
    case databaseMissing
    /// Any other HTTP error from the server.
    case serverError
    /// The server answered something this client could not read, or the
    /// local store failed.
    case unexpected

    static func forStatus(_ status: Int) -> SyncFailureKind {
        switch status {
        case 401, 403: .loginRefused
        case 404: .databaseMissing
        default: .serverError
        }
    }
}

/// Syncs one ``ShotStore`` with one CouchDB database, used as a plain
/// document store (a research note that is not in the public release).
///
/// Pull first, then push. Pulling first means a delete from another device
/// lands before this device pushes an edit of the same row, and the edit
/// then has nothing to push.
///
/// Shots, beans and profiles. A profile clash keeps both edits rather than
/// dropping the older (the profile-sync work, ``ShotStore/applyRemoteProfile(_:rev:server:)``).
/// Never called from `save`: recording writes to the store and is done, and
/// sync runs later.
public actor SyncClient {
    public let store: ShotStore
    public let transport: any SyncTransport
    /// Names the server the cursors belong to. Pairing with a different
    /// database must change it, so both cursors start over.
    public let serverID: String
    let pageSize: Int
    let maxConflictRetries: Int

    public private(set) var lastReport: SyncReport?

    public init(
        store: ShotStore, transport: any SyncTransport, serverID: String,
        pageSize: Int = 100, maxConflictRetries: Int = 5
    ) {
        self.store = store
        self.transport = transport
        self.serverID = serverID
        self.pageSize = pageSize
        self.maxConflictRetries = maxConflictRetries
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        var kind: SyncFailureKind = .unexpected

        /// An HTTP error status, classified.
        init(status: Int, _ description: String) {
            self.description = description
            self.kind = .forStatus(status)
        }

        init(description: String) {
            self.description = description
        }
    }

    private var inFlight: Task<SyncReport, Never>?

    /// One sync at a time: a call made while one is running waits for it and
    /// gets its report, rather than interleaving with it on the actor.
    @discardableResult
    public func sync() async -> SyncReport {
        if let inFlight { return await inFlight.value }
        let task = Task { await self.run() }
        inFlight = task
        let report = await task.value
        inFlight = nil
        return report
    }

    private func run() async -> SyncReport {
        var report = SyncReport(finishedAt: Date())
        do {
            let me = try await store.deviceID()
            try await pull(me: me, report: &report)
            try await push(me: me, report: &report)
            var cursor = try await store.syncCursor(server: serverID)
            cursor.lastSuccessAt = Date()
            try await store.setSyncCursor(cursor, server: serverID)
        } catch let error as URLError {
            report.failure = "server unreachable: \(error.code.rawValue) \(error.localizedDescription)"
            report.failureKind = .unreachable
        } catch let error as Failure {
            report.failure = error.description
            report.failureKind = error.kind
        } catch {
            report.failure = String(describing: error)
            report.failureKind = .unexpected
        }
        report.finishedAt = Date()
        lastReport = report
        return report
    }

    // MARK: Pull

    private func pull(me: UUID, report: inout SyncReport) async throws {
        while true {
            var cursor = try await store.syncCursor(server: serverID)
            let page = try await json(
                SyncHTTPRequest(
                    method: "GET", path: "/_changes",
                    query: [
                        URLQueryItem(name: "since", value: cursor.pullSince),
                        URLQueryItem(name: "limit", value: String(pageSize)),
                        URLQueryItem(name: "include_docs", value: "true"),
                    ]), expect: [200])
            guard let results = page["results"] as? [[String: Any]],
                let lastSeq = Self.seqString(page["last_seq"])
            else { throw Failure(description: "malformed _changes response") }

            for row in results {
                try await apply(row, me: me, report: &report)
                // Per row, so a failure resumes after the last one applied
                // and never past one that was not.
                if let seq = Self.seqString(row["seq"]) {
                    cursor.pullSince = seq
                    try await store.setSyncCursor(cursor, server: serverID)
                }
            }
            cursor.pullSince = lastSeq
            try await store.setSyncCursor(cursor, server: serverID)
            let pending = (page["pending"] as? NSNumber)?.intValue ?? 0
            if results.isEmpty || pending == 0 { return }
        }
    }

    private func apply(_ row: [String: Any], me: UUID, report: inout SyncReport) async throws {
        guard let id = row["id"] as? String, let uuid = UUID(uuidString: id) else { return }
        let doc = row["doc"] as? [String: Any] ?? [:]
        let stamp = SyncDocument.stamp(doc)
        if stamp?.deviceID == me { return }  // our own write, coming back
        let entity = (doc["type"] as? String).flatMap(SyncEntity.init(rawValue:))

        if row["deleted"] as? Bool == true {
            // A delete made without our fields (a plain DELETE from some
            // other tool) names no type and no device: try both kinds, and
            // stamp it now in the name of nobody.
            let kinds = entity.map { [$0] } ?? SyncEntity.allCases
            let device = stamp?.deviceID ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            let rev = (row["changes"] as? [[String: Any]])?.first?["rev"] as? String
            for kind in kinds {
                if try await store.applyRemoteDeletion(
                    kind, uuid: uuid, deletedAt: stamp?.modifiedAt ?? Date().timeIntervalSince1970,
                    deviceID: device, server: serverID, rev: rev)
                {
                    report.pulledDeletions += 1
                }
            }
            return
        }

        guard let entity, let stamp else { return }  // not ours to read
        if entity == .profile {
            guard let rev = doc["_rev"] as? String else { return }
            try await applyProfile(try SyncDocument.decode(doc), rev: rev, report: &report)
            return
        }
        if let local = try await store.syncStamp(entity, uuid: uuid),
            !SyncRecord.isNewer(stamp, than: local)
        {
            report.keptLocal += 1
            return
        }
        // `include_docs` gives attachment stubs only; fetch them inline.
        var full = doc
        if doc["_attachments"] != nil {
            full = try await json(
                SyncHTTPRequest(
                    method: "GET", path: "/\(id)",
                    query: [URLQueryItem(name: "attachments", value: "true")]), expect: [200])
        }
        switch try await store.applyRemote(try SyncDocument.decode(full)) {
        case .inserted, .updated: report.pulled += 1
        case .keptLocal: report.keptLocal += 1
        case .missingChildren:
            throw Failure(description: "shot \(id) arrived without its samples")
        }
    }

    private func applyProfile(_ record: SyncRecord, rev: String, report: inout SyncReport)
        async throws
    {
        let result = try await store.applyRemoteProfile(record, rev: rev, server: serverID)
        switch result.outcome {
        case .inserted, .updated: report.pulled += 1
        case .keptLocal: report.keptLocal += 1
        case .unchanged: break
        }
        if result.copy != nil { report.copiesKept += 1 }
    }

    // MARK: Push

    private func push(me: UUID, report: inout SyncReport) async throws {
        while true {
            var cursor = try await store.syncCursor(server: serverID)
            let page = try await store.changes(since: cursor.pushSequence, limit: pageSize)
            // Only this device's own edits. A pulled row is in the change log
            // too, under the device it came from, and is not ours to send.
            let mine = page.changes.filter { $0.deviceID == me }
            for change in mine where !change.isDeletion {
                if change.entity == .profile {
                    try await pushProfile(change, me: me, report: &report)
                } else {
                    try await pushUpsert(change, report: &report)
                }
            }
            let deletions = mine.filter(\.isDeletion)
            if !deletions.isEmpty { try await pushDeletions(deletions, report: &report) }
            // The whole page, or none of it: a retry re-sends what already
            // went, and the server's stamps make that a no-op.
            guard page.cursor != cursor.pushSequence else { return }
            cursor.pushSequence = page.cursor
            try await store.setSyncCursor(cursor, server: serverID)
        }
    }

    private func pushUpsert(_ change: StoreChange, report: inout SyncReport) async throws {
        guard let record = try await store.syncRecord(change.entity, uuid: change.uuid) else {
            return  // gone since it was listed; its tombstone follows
        }
        let id = record.uuid.uuidString
        for _ in 0..<maxConflictRetries {
            let current = try await transport.send(SyncHTTPRequest(method: "GET", path: "/\(id)"))
            var rev: String?
            var serverAttachments = Set<String>()
            switch current.status {
            case 200:
                let doc = try Self.object(current.body)
                if let stamp = SyncDocument.stamp(doc),
                    !SyncRecord.isNewer((record.modifiedAt, record.deviceID), than: stamp)
                {
                    // Already there, or beaten by a later edit we will pull.
                    if stamp != (record.modifiedAt, record.deviceID) { report.lostToServer += 1 }
                    return
                }
                rev = doc["_rev"] as? String
                serverAttachments = Set((doc["_attachments"] as? [String: Any] ?? [:]).keys)
            case 404:
                // Deleted on the server: a delete beats an edit, and pull
                // will remove our copy.
                if (try? Self.object(current.body))?["reason"] as? String == "deleted" { return }
            default:
                throw Failure(status: current.status, "GET \(id) answered HTTP \(current.status)")
            }
            let body = try JSONSerialization.data(
                withJSONObject: try SyncDocument.encode(
                    record, rev: rev, serverAttachments: serverAttachments))
            let put = try await transport.send(
                SyncHTTPRequest(method: "PUT", path: "/\(id)", body: body))
            switch put.status {
            case 201, 202:
                report.pushed += 1
                return
            case 409:
                continue  // someone wrote between our GET and PUT: look again
            default:
                throw Failure(status: put.status, "PUT \(id) answered HTTP \(put.status)")
            }
        }
        throw Failure(description: "PUT \(id) still conflicted after \(maxConflictRetries) tries")
    }

    /// A profile goes up on the revision it was last in step with, so a 409
    /// means another device's edit got there first: that revision goes
    /// through the same clash rule as a pull, and the PUT is tried again on
    /// it if this device's edit is still the one to send.
    private func pushProfile(_ change: StoreChange, me: UUID, report: inout SyncReport)
        async throws
    {
        let id = change.uuid.uuidString
        for _ in 0..<maxConflictRetries {
            guard let record = try await store.syncRecord(.profile, uuid: change.uuid),
                record.deviceID == me
            else { return }  // gone, or replaced by a pulled revision
            let base = try await store.profileSyncBase(uuid: change.uuid, server: serverID)
            if let base, base.modifiedAt == record.modifiedAt, base.deviceID == record.deviceID {
                return  // the server has this one
            }
            let body = try JSONSerialization.data(
                withJSONObject: try SyncDocument.encode(record, rev: base?.rev, serverAttachments: []))
            let put = try await transport.send(
                SyncHTTPRequest(method: "PUT", path: "/\(id)", body: body))
            switch put.status {
            case 201, 202:
                guard let rev = try Self.object(put.body)["rev"] as? String else {
                    throw Failure(description: "PUT \(id) answered without a rev")
                }
                try await store.setProfileSyncBase(
                    ProfileSyncBase(rev: rev, modifiedAt: record.modifiedAt, deviceID: me),
                    uuid: change.uuid, server: serverID)
                report.pushed += 1
                return
            case 409:
                let current = try await transport.send(SyncHTTPRequest(method: "GET", path: "/\(id)"))
                switch current.status {
                case 200:
                    let doc = try Self.object(current.body)
                    guard let rev = doc["_rev"] as? String, let stamp = SyncDocument.stamp(doc) else {
                        throw Failure(description: "GET \(id) has no rev or stamps")
                    }
                    if stamp.deviceID == me {
                        // Our own earlier PUT, whose answer never arrived.
                        try await store.setProfileSyncBase(
                            ProfileSyncBase(rev: rev, modifiedAt: stamp.modifiedAt, deviceID: me),
                            uuid: change.uuid, server: serverID)
                    } else {
                        try await applyProfile(try SyncDocument.decode(doc), rev: rev, report: &report)
                    }
                case 404:
                    // Deleted there since our base: an edit beats a delete for
                    // a profile, and a deleted doc is recreated without a rev.
                    try await store.clearProfileSyncBase(uuid: change.uuid, server: serverID)
                default:
                    throw Failure(status: current.status, "GET \(id) answered HTTP \(current.status)")
                }
            default:
                throw Failure(status: put.status, "PUT \(id) answered HTTP \(put.status)")
            }
        }
        throw Failure(description: "PUT \(id) still conflicted after \(maxConflictRetries) tries")
    }

    /// Deletions go together through `_bulk_docs`, so "delete all" is two
    /// requests rather than two per shot. Each is a PUT of `_deleted: true`
    /// carrying our stamps, never a plain DELETE, which would keep no
    /// `device_id` and come back to us as someone else's (trap 2).
    private func pushDeletions(_ changes: [StoreChange], report: inout SyncReport) async throws {
        var pending = Dictionary(changes.map { ($0.uuid.uuidString, $0) }, uniquingKeysWith: { $1 })
        for _ in 0..<maxConflictRetries {
            let lookup = try await json(
                SyncHTTPRequest(
                    method: "POST", path: "/_all_docs",
                    body: try JSONSerialization.data(withJSONObject: ["keys": Array(pending.keys)])),
                expect: [200])
            var docs: [[String: Any]] = []
            for row in lookup["rows"] as? [[String: Any]] ?? [] {
                guard let key = row["key"] as? String, let change = pending[key] else { continue }
                let value = row["value"] as? [String: Any]
                // Never pushed, or already deleted: nothing to do.
                guard let rev = value?["rev"] as? String, value?["deleted"] as? Bool != true else {
                    pending[key] = nil
                    continue
                }
                if change.entity == .profile {
                    // Only the revision this device last saw. Another device's
                    // edit since was made without seeing the delete, and it
                    // stays; the next pull brings it back here.
                    let base = try await store.profileSyncBase(uuid: change.uuid, server: serverID)
                    guard base?.rev == rev else {
                        pending[key] = nil
                        continue
                    }
                }
                docs.append([
                    "_id": key, "_rev": rev, "_deleted": true,
                    "type": change.entity.rawValue,
                    "device_id": change.deviceID.uuidString,
                    "modified_at": change.modifiedAt.timeIntervalSince1970,
                ])
            }
            if docs.isEmpty { return }
            let response = try await transport.send(
                SyncHTTPRequest(
                    method: "POST", path: "/_bulk_docs",
                    body: try JSONSerialization.data(withJSONObject: ["docs": docs])))
            guard response.status == 201 || response.status == 202,
                let rows = try JSONSerialization.jsonObject(with: response.body) as? [[String: Any]]
            else {
                throw Failure(status: response.status, "_bulk_docs answered HTTP \(response.status)")
            }
            // 201 overall even when rows failed: each row says for itself.
            for row in rows {
                guard let id = row["id"] as? String else { continue }
                if row["ok"] as? Bool == true {
                    report.pushedDeletions += 1
                    if pending[id]?.entity == .profile, let uuid = UUID(uuidString: id) {
                        try await store.clearProfileSyncBase(uuid: uuid, server: serverID)
                    }
                    pending[id] = nil
                } else if row["error"] as? String == "conflict", pending[id]?.entity == .profile {
                    pending[id] = nil  // edited there since: the edit stays
                } else if row["error"] as? String != "conflict" {
                    throw Failure(description: "delete \(id): \(row["error"] ?? "unknown error")")
                }
            }
            if pending.isEmpty { return }
        }
        throw Failure(description: "deletes still conflicted after \(maxConflictRetries) tries")
    }

    // MARK: Helpers

    private func json(_ request: SyncHTTPRequest, expect: Set<Int>) async throws -> [String: Any] {
        let response = try await transport.send(request)
        guard expect.contains(response.status) else {
            throw Failure(
                status: response.status,
                "\(request.method) \(request.path) answered HTTP \(response.status)")
        }
        return try Self.object(response.body)
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "response is not a JSON object")
        }
        return object
    }

    /// CouchDB 3's sequences are strings; 1.x used integers.
    private static func seqString(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}
