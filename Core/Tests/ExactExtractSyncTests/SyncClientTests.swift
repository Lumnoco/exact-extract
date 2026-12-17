import ExactExtractCore
import ExactExtractStore
import Foundation
import Testing

@testable import ExactExtractSync

private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

/// One simulated device: its own store file in its own temp directory.
private struct Device {
    let directory: URL
    let store: ShotStore
    let client: SyncClient

    init(_ server: FakeCouchDB, serverID: String = "fake", pageSize: Int = 100) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-sync-\(UUID().uuidString)")
        store = try ShotStore(.file(directory.appendingPathComponent("shots.sqlite")))
        client = SyncClient(
            store: store, transport: server, serverID: serverID, pageSize: pageSize)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func localID(_ entity: SyncEntity, _ uuid: UUID) async throws -> Int64? {
        try await store.changes(since: 0, limit: 10_000).changes
            .first { $0.entity == entity && $0.uuid == uuid }?.localID
    }

    @discardableResult
    func sync() async -> SyncReport {
        let report = await client.sync()
        #expect(report.failure == nil, "sync failed: \(report.failure ?? "")")
        return report
    }
}

private func fullShot(at offset: TimeInterval = 0, beanID: Int64? = nil, note: String = "")
    -> RecordedShot
{
    let start = t0.addingTimeInterval(offset)
    let samples: [ShotSample] = (0..<40).map { (i: Int) -> ShotSample in
        let x = Double(i)
        let registers: [UInt16] = (0..<22).map { (r: Int) -> UInt16 in UInt16(i * 22 + r) }
        return ShotSample(
            time: x * 0.25, pressure: 9.1 + x / 100, flow: 2.03,
            weight: x * 0.9, brewTemperature: 93.4, pumpActiveTime: x * 0.2,
            pumpedVolumeMl: x * 1.5, registers: registers)
    }
    return RecordedShot(
        startedAt: start, endedAt: start.addingTimeInterval(30), flags: .litaLA, note: note,
        beanID: beanID, dose: 18.2, grind: GrindSetting(value: 12.5, label: "12½"),
        curveAsRun: SlotRecipe(
            name: "Morning", brewByWeight: true, weight: 36,
            stages: [BrewStage(time: 25, bar: 9, priority: .pressure)]),
        machineConfiguration: MachineConfiguration(
            mainBlock: (0..<42).map { UInt16($0 + 1) }, mainBlockReadAt: start,
            settingsBlock: (0..<64).map { UInt16(1000 + $0) }, settingsBlockReadAt: start,
            firmwareVersion: 215, firmwareVersionReadAt: start),
        rating: ShotRating(overall: 4, acidity: 2, bitterness: 1, sweetness: 3, body: 2),
        samples: samples,
        scaleSamples: (0..<10).map {
            ScaleSample(time: Double($0), weight: Double($0) * 3.6, flowRate: 1.8, raw: [1, 2, 3])
        },
        segments: [
            ShotSegment(startedAt: start, endedAt: start.addingTimeInterval(12)),
            ShotSegment(
                startedAt: start.addingTimeInterval(15), endedAt: start.addingTimeInterval(30),
                axisOffset: 3),
        ],
        firstDropScaleTime: 6.5)
}

private func stripped(_ shot: RecordedShot?) -> RecordedShot? {
    guard var shot else { return nil }
    shot.id = nil
    shot.beanID = nil
    shot.profileID = nil
    return shot
}

/// the store-side sync client, against an in-memory CouchDB.
@Suite("Sync client")
struct SyncClientTests {

    @Test("A shot and its bean arrive whole on the other device, with their own stamps")
    func roundTrip() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }

        var bean = BeanRecord(
            name: "Kenya", roaster: "Herkimer", origin: "Nyeri", process: "Washed",
            roastLevel: .light, roastedOn: t0, notes: "blackcurrant", createdAt: t0)
        let beanID = try await a.store.save(bean)
        try await a.store.setBeanPhoto(
            photo: Array(repeating: 7, count: 5000), thumbnail: [9, 9, 9], for: beanID)
        let shotID = try await a.store.save(fullShot(beanID: beanID, note: "sweet"))
        let shotUUID = try #require(try await a.store.uuid(of: .shot, id: shotID))
        let beanUUID = try #require(try await a.store.uuid(of: .bean, id: beanID))

        #expect(await a.sync().pushed == 2)
        #expect(await b.sync().pulled == 2)

        let bShotID = try #require(try await b.localID(.shot, shotUUID))
        let bBeanID = try #require(try await b.localID(.bean, beanUUID))
        let original = try await a.store.shot(id: shotID)
        let copy = try await b.store.shot(id: bShotID)
        #expect(copy?.samples.count == 40)
        #expect(stripped(copy) == stripped(original))
        #expect(copy?.beanID == bBeanID, "the shot names B's own row for the coffee")

        bean.id = bBeanID
        let bBean = try #require(try await b.store.bean(id: bBeanID))
        #expect(bBean.name == "Kenya" && bBean.roastedOn == t0 && bBean.notes == "blackcurrant")
        #expect(bBean.thumbnail == [9, 9, 9])
        #expect(try await b.store.beanPhoto(id: bBeanID) == Array(repeating: 7, count: 5000))

        // Not restamped as B's edit.
        let aStamp = try #require(try await a.store.syncStamp(.shot, uuid: shotUUID))
        let bStamp = try #require(try await b.store.syncStamp(.shot, uuid: shotUUID))
        #expect(bStamp.modifiedAt == aStamp.modifiedAt)
        #expect(bStamp.deviceID == aStamp.deviceID)
        #expect(bStamp.deviceID != (try await b.store.deviceID()))
    }

    @Test("Pulled rows are not pushed back, and our own writes are not pulled back")
    func noEcho() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        try await a.store.save(fullShot())
        await a.sync()
        await b.sync()
        await server.clearRequests()

        let again = await b.sync()
        #expect(again.pushed == 0 && again.pulled == 0)
        #expect(await server.count("PUT", "/") == 0)
        #expect(await server.count("POST", "/_bulk_docs") == 0)

        let own = await a.sync()
        #expect(own.pulled == 0 && own.keptLocal == 0, "A skips the doc it wrote")
    }

    @Test("A note edit keeps the samples on the server")
    func noteEditKeepsAttachment() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        let id = try await a.store.save(fullShot())
        let uuid = try #require(try await a.store.uuid(of: .shot, id: id))
        await a.sync()
        await b.sync()

        try await a.store.setNote("edited on A", for: id)
        await server.clearRequests()
        #expect(await a.sync().pushed == 1)
        let put = try #require(await server.requests.first { $0.method == "PUT" })
        let body = try #require(
            try JSONSerialization.jsonObject(with: put.body ?? Data()) as? [String: Any])
        let attachment = (body["_attachments"] as? [String: Any])?["samples.json.gz"]
        #expect((attachment as? [String: Any])?["stub"] as? Bool == true, "sent as a stub")
        #expect(await server.attachmentNames(uuid.uuidString) == ["samples.json.gz"])

        #expect(await b.sync().pulled == 1)
        let bID = try #require(try await b.localID(.shot, uuid))
        #expect(try await b.store.shot(id: bID)?.note == "edited on A")

        // A device that never saw the shot still gets its samples.
        let c = try Device(server)
        defer { c.remove() }
        await c.sync()
        let cID = try #require(try await c.localID(.shot, uuid))
        #expect(try await c.store.shot(id: cID)?.samples.count == 40)
    }

    @Test("Two devices edit the same shot: the later edit wins on both")
    func lastWriterWins() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        let aID = try await a.store.save(fullShot())
        let uuid = try #require(try await a.store.uuid(of: .shot, id: aID))
        await a.sync()
        await b.sync()
        let bID = try #require(try await b.localID(.shot, uuid))

        try await a.store.setNote("A, earlier", for: aID)
        try await Task.sleep(for: .milliseconds(20))
        try await b.store.setNote("B, later", for: bID)

        #expect(await a.sync().pushed == 1)
        let bReport = await b.sync()
        #expect(bReport.keptLocal == 1, "B's copy is newer than the server's")
        #expect(bReport.pushed == 1)
        let aReport = await a.sync()
        #expect(aReport.pulled == 1)
        #expect(try await a.store.shot(id: aID)?.note == "B, later")
        #expect(try await b.store.shot(id: bID)?.note == "B, later")

        // An older edit arriving at the server loses there.
        try await Task.sleep(for: .milliseconds(20))
        try await a.store.setNote("A, newest", for: aID)
        try await Task.sleep(for: .milliseconds(20))
        try await b.store.setNote("B, newer still", for: bID)
        await b.sync()
        let late = await a.sync()
        #expect(late.pulled == 1, "A pulls B's newer edit over its own")
        #expect(try await a.store.shot(id: aID)?.note == "B, newer still")
        #expect(late.pushed == 0)
    }

    @Test("A 409 between our GET and PUT is retried on the new revision")
    func conflictRetry() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        defer { a.remove() }
        let id = try await a.store.save(fullShot())
        let uuid = try #require(try await a.store.uuid(of: .shot, id: id))
        await a.sync()

        try await a.store.setNote("ours", for: id)
        // Another device's older write lands first.
        let other: [String: Any] = [
            "type": "shot", "format": 1, "device_id": UUID().uuidString,
            "modified_at": 1.0, "fields": ["note": "theirs"],
        ]
        await server.interfere(
            beforeNextPutOf: uuid.uuidString,
            with: try JSONSerialization.data(withJSONObject: other))
        await server.clearRequests()
        let report = await a.sync()
        #expect(report.pushed == 1)
        #expect(await server.count("PUT", "/") == 2, "one 409, then one success")
        let stored = try #require(await server.storedBody(uuid.uuidString))
        let fields = try #require(
            (try JSONSerialization.jsonObject(with: stored) as? [String: Any])?["fields"]
                as? [String: Any])
        #expect(fields["note"] as? String == "ours")
    }

    @Test("Our edit loses to a later one that lands first, and the winner is pulled")
    func conflictLoses() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        defer { a.remove() }
        let id = try await a.store.save(fullShot())
        let uuid = try #require(try await a.store.uuid(of: .shot, id: id))
        await a.sync()

        try await a.store.setNote("ours", for: id)
        let current = try #require(await server.storedBody(uuid.uuidString))
        var later = try #require(try JSONSerialization.jsonObject(with: current) as? [String: Any])
        for key in ["_deleted", "_attachments"] { later[key] = nil }
        later["device_id"] = UUID().uuidString
        later["modified_at"] = Date().timeIntervalSince1970 + 3600
        var fields = later["fields"] as? [String: Any] ?? [:]
        fields["note"] = "theirs, later"
        later["fields"] = fields
        await server.interfere(
            beforeNextPutOf: uuid.uuidString,
            with: try JSONSerialization.data(withJSONObject: later))
        await server.clearRequests()

        let report = await a.sync()
        #expect(report.failure == nil)
        #expect(report.pushed == 0 && report.lostToServer == 1)
        #expect(await server.count("PUT", "/") == 1, "the one 409, and no retry over the winner")
        let stored = try #require(await server.storedBody(uuid.uuidString))
        let storedFields = try #require(
            (try JSONSerialization.jsonObject(with: stored) as? [String: Any])?["fields"]
                as? [String: Any])
        #expect(storedFields["note"] as? String == "theirs, later")

        #expect(await a.sync().pulled == 1)
        #expect(try await a.store.shot(id: id)?.note == "theirs, later")
    }

    @Test("A delete travels as a tombstone with our stamps and is not pulled back")
    func deletion() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        let id = try await a.store.save(fullShot())
        let uuid = try #require(try await a.store.uuid(of: .shot, id: id))
        await a.sync()
        await b.sync()

        try await a.store.delete(id: id)
        #expect(await a.sync().pushedDeletions == 1)
        #expect(await server.isDeleted(uuid.uuidString))
        let stored = try #require(await server.storedBody(uuid.uuidString))
        let body = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        #expect(body["device_id"] as? String == (try await a.store.deviceID()).uuidString)

        #expect(await b.sync().pulledDeletions == 1)
        #expect(try await b.store.shotCount() == 0)
        let tombstone = try #require(
            try await b.store.changes(since: 0).changes.first { $0.uuid == uuid })
        #expect(tombstone.isDeletion)
        #expect(tombstone.deviceID == (try await a.store.deviceID()), "kept in A's name")

        await server.clearRequests()
        #expect(await b.sync().pushedDeletions == 0)
        #expect(await server.count("POST", "/_bulk_docs") == 0)
        #expect(await a.sync().pulledDeletions == 0, "A skips its own tombstone")
    }

    @Test("Delete all clears the other device in one _bulk_docs")
    func deleteAll() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        for i in 0..<3 { try await a.store.save(fullShot(at: Double(i) * 60)) }
        await a.sync()
        await b.sync()
        #expect(try await b.store.shotCount() == 3)

        try await a.store.deleteAll()
        await server.clearRequests()
        #expect(await a.sync().pushedDeletions == 3)
        #expect(await server.count("POST", "/_bulk_docs") == 1)
        #expect(await b.sync().pulledDeletions == 3)
        #expect(try await b.store.shotCount() == 0)
    }

    @Test("A delete here beats an edit there")
    func deleteBeatsEdit() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        let aID = try await a.store.save(fullShot())
        let uuid = try #require(try await a.store.uuid(of: .shot, id: aID))
        await a.sync()
        await b.sync()
        try await a.store.delete(id: aID)
        try await Task.sleep(for: .milliseconds(20))
        let bID = try #require(try await b.localID(.shot, uuid))
        try await b.store.setNote("edited after the delete", for: bID)
        await b.sync()

        let report = await a.sync()
        #expect(report.keptLocal == 1, "A's tombstone stops the edit resurrecting it")
        #expect(try await a.store.shotCount() == 0)
        #expect(report.pushedDeletions == 1)
        await b.sync()
        #expect(try await b.store.shotCount() == 0)
    }

    @Test("A missing server fails the sync, not the caller, and nothing is lost")
    func offline() async throws {
        let server = FakeCouchDB()
        await server.setOffline(true)
        let a = try Device(server)
        defer { a.remove() }
        try await a.store.save(fullShot())

        let report = await a.client.sync()
        #expect(report.failure?.contains("unreachable") == true)
        #expect(report.failureKind == .unreachable)
        #expect(try await a.store.syncCursor(server: "fake") == SyncCursor())
        #expect(await a.client.lastReport == report)

        await server.setOffline(false)
        #expect(await a.sync().pushed == 1)
        #expect(try await a.store.syncCursor(server: "fake").lastSuccessAt != nil)
    }

    @Test(
        "An HTTP error is classified so the app can say it plainly",
        arguments: [
            (401, SyncFailureKind.loginRefused), (403, .loginRefused),
            (404, .databaseMissing), (500, .serverError),
        ])
    func failureKinds(status: Int, kind: SyncFailureKind) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ShotStore(.file(directory.appendingPathComponent("shots.sqlite")))
        let client = SyncClient(
            store: store, transport: StatusOnlyTransport(status: status), serverID: "fake")

        let report = await client.sync()
        #expect(report.failureKind == kind)
        #expect(report.failure?.contains("HTTP \(status)") == true)
        #expect(try await store.syncCursor(server: "fake").lastSuccessAt == nil)
    }

    @Test("A run to the end has no failure kind")
    func successHasNoKind() async throws {
        let a = try Device(FakeCouchDB())
        defer { a.remove() }
        let report = await a.client.sync()
        #expect(report.succeeded)
        #expect(report.failureKind == nil)
    }

    @Test("A shot that arrives before its coffee is linked when the coffee lands")
    func shotBeforeBean() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        let beanID = try await a.store.save(BeanRecord(name: "Kenya", createdAt: t0))
        let shotID = try await a.store.save(fullShot(beanID: beanID))
        // Editing the bean moves it after the shot in A's change log, so the
        // shot reaches the server, and B, first.
        var bean = try #require(try await a.store.bean(id: beanID))
        bean.notes = "edited"
        try await a.store.save(bean)
        await a.sync()

        await b.sync()
        let shotUUID = try #require(try await a.store.uuid(of: .shot, id: shotID))
        let beanUUID = try #require(try await a.store.uuid(of: .bean, id: beanID))
        let bShot = try #require(try await b.localID(.shot, shotUUID))
        let bBean = try #require(try await b.localID(.bean, beanUUID))
        #expect(try await b.store.shot(id: bShot)?.beanID == bBean)
        #expect(try await b.store.syncStamp(.shot, uuid: shotUUID)?.deviceID
            == (try await a.store.deviceID()), "the link is not B's edit")
        #expect(await b.sync().pushed == 0)
    }

    @Test("More changes than one page, in both directions")
    func paging() async throws {
        let server = FakeCouchDB()
        let a = try Device(server, pageSize: 2)
        let b = try Device(server, pageSize: 2)
        defer { a.remove(); b.remove() }
        for i in 0..<5 { try await a.store.save(fullShot(at: Double(i) * 60)) }
        #expect(await a.sync().pushed == 5)
        await server.clearRequests()
        #expect(await b.sync().pulled == 5)
        #expect(await server.count("GET", "/_changes") >= 3)
        #expect(try await b.store.shotCount() == 5)
    }

    @Test("A failed attachment fetch stops the pull before that doc, and resumes there")
    func attachmentFailure() async throws {
        let server = FakeCouchDB()
        let a = try Device(server)
        let b = try Device(server)
        defer { a.remove(); b.remove() }
        for i in 0..<2 { try await a.store.save(fullShot(at: Double(i) * 60)) }
        await a.sync()

        await server.setFailAttachmentFetches(true)
        let failed = await b.client.sync()
        #expect(failed.failure != nil)
        #expect(try await b.store.shotCount() == 0)
        #expect(try await b.store.syncCursor(server: "fake").pullSince == "0")

        await server.setFailAttachmentFetches(false)
        await b.sync()
        #expect(try await b.store.shotCount() == 2)
    }

    @Test("Pairing with another server starts both cursors over")
    func cursorPerServer() async throws {
        let first = FakeCouchDB()
        let a = try Device(first, serverID: "first")
        defer { a.remove() }
        try await a.store.save(fullShot())
        #expect(await a.sync().pushed == 1)

        let second = FakeCouchDB()
        let client = SyncClient(store: a.store, transport: second, serverID: "second")
        #expect(await client.sync().pushed == 1)
        #expect(await second.liveDocCount(type: "shot") == 1)
    }

    #if os(macOS)
        @Test("The samples attachment is real gzip: the system gunzip reads it")
        func gzipInterop() throws {
            let input = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 * 7 % 251) })
            let compressed = try Gzip.compress(input)
            #expect(try Gzip.decompress(compressed) == input)

            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("exact-extract-gzip-\(UUID().uuidString).gz")
            defer { try? FileManager.default.removeItem(at: file) }
            try compressed.write(to: file)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            process.arguments = ["-dc", file.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            #expect(output == input)
        }
    #endif
}

/// Answers every request with one status and an empty object, as CouchDB
/// does for a refused login.
private struct StatusOnlyTransport: SyncTransport {
    let status: Int
    func send(_ request: SyncHTTPRequest) async throws -> SyncHTTPResponse {
        SyncHTTPResponse(status: status, body: Data(#"{"error":"x"}"#.utf8))
    }
}
