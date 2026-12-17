import ExactExtractCore
import ExactExtractStore
import Foundation
import Testing

@testable import ExactExtractSync

private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

/// One simulated device, in its own temp directory.
private struct Phone {
    let directory: URL
    let store: ShotStore
    let client: SyncClient

    init(_ transport: any SyncTransport) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-profile-sync-\(UUID().uuidString)")
        store = try ShotStore(.file(directory.appendingPathComponent("shots.sqlite")))
        client = SyncClient(store: store, transport: transport, serverID: "fake")
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    @discardableResult
    func sync() async -> SyncReport {
        let report = await client.sync()
        #expect(report.failure == nil, "sync failed: \(report.failure ?? "")")
        return report
    }

    func profileID(_ uuid: UUID) async throws -> Int64? {
        try await store.changes(since: 0, limit: 10_000).changes
            .first { $0.entity == .profile && $0.uuid == uuid }?.localID
    }

    /// Name and notes of every profile, sorted, to compare two devices by.
    func library() async throws -> [String] {
        try await store.profiles().map { "\($0.name) / \($0.notes) / \($0.dose ?? 0)" }.sorted()
    }

    func edit(_ id: Int64, _ change: (inout ProfileRecord) -> Void) async throws {
        var profile = try #require(try await store.profile(id: id))
        change(&profile)
        try await store.save(profile)
        // The update trigger stamps wall-clock time; keep two edits apart.
        try await Task.sleep(for: .milliseconds(20))
    }
}

private func recipe(_ name: String = "Morning") -> ProfileRecord {
    ProfileRecord(
        recipe: SlotRecipe(
            name: name, brewByWeight: true, weight: 36,
            stages: [BrewStage(time: 25, bar: 9, priority: .pressure)]),
        dose: 18, createdAt: t0)
}

private func shot(profileID: Int64?, beanID: Int64? = nil) -> RecordedShot {
    let sample = ShotSample(
        time: 1, pressure: 9, flow: 2, weight: 1, brewTemperature: 93,
        registers: [UInt16](repeating: 0, count: 22))
    var shot = RecordedShot(
        startedAt: t0, endedAt: t0.addingTimeInterval(30), flags: .litaLA, beanID: beanID,
        samples: [sample])
    shot.profileID = profileID
    return shot
}

/// Forwards to the server, and runs `beforeFirstPut` once, just before the
/// first PUT: another device's push landing between our pull and our push.
private actor RacingTransport: SyncTransport {
    let server: FakeCouchDB
    var beforeFirstPut: (@Sendable () async -> Void)?

    init(_ server: FakeCouchDB) { self.server = server }

    func race(_ body: @escaping @Sendable () async -> Void) { beforeFirstPut = body }

    func send(_ request: SyncHTTPRequest) async throws -> SyncHTTPResponse {
        if request.method == "PUT", let body = beforeFirstPut {
            beforeFirstPut = nil
            await body()
        }
        return try await server.send(request)
    }
}

/// profiles sync like coffees, and a clash keeps both edits.
@Suite("Profile sync")
struct ProfileSyncTests {

    @Test("A profile arrives with its coffee, and a shot keeps its profile")
    func roundTrip() async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let b = try Phone(server)
        defer { a.remove(); b.remove() }
        let bean = try await a.store.save(BeanRecord(name: "Kenya", createdAt: t0))
        var morning = recipe()
        morning.beanID = bean
        let profileID = try await a.store.save(morning)
        try await a.store.markProfileUsed(id: profileID)
        try await a.store.save(shot(profileID: profileID, beanID: bean))
        let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))

        #expect(await a.sync().pushed == 3)
        #expect(await b.sync().pulled == 3)

        let bProfileID = try #require(try await b.profileID(uuid))
        let pulled = try #require(try await b.store.profile(id: bProfileID))
        #expect(pulled.name == "Morning" && pulled.dose == 18)
        #expect(pulled.beanID == (try await b.store.beans().first?.id), "names B's own coffee row")
        #expect(pulled.lastUsedAt == nil, "when A brewed it is A's to know")
        let bShot = try #require(try await b.store.latestShotID(forProfile: bProfileID))
        #expect(try await b.store.shot(id: bShot)?.profileID == bProfileID)

        #expect(await b.sync().pushed == 0, "nothing echoes back")
        let quiet = await a.sync()
        #expect(quiet.pushed + quiet.pulled == 0)
    }

    @Test("A shot and a profile that arrive before what they name are linked when it lands")
    func linksLater() async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let b = try Phone(server)
        defer { a.remove(); b.remove() }
        let bean = try await a.store.save(BeanRecord(name: "Kenya", createdAt: t0))
        var morning = recipe()
        morning.beanID = bean
        let profileID = try await a.store.save(morning)
        try await a.store.save(shot(profileID: profileID))
        // Editing moves the profile after the shot, and the bean after both.
        try await a.edit(profileID) { $0.notes = "later" }
        var kenya = try #require(try await a.store.bean(id: bean))
        kenya.notes = "edited"
        try await a.store.save(kenya)
        await a.sync()
        await b.sync()

        let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))
        let bProfileID = try #require(try await b.profileID(uuid))
        #expect(try await b.store.profile(id: bProfileID)?.beanID == (try await b.store.beans().first?.id))
        #expect(try await b.store.latestShotID(forProfile: bProfileID) != nil)
        #expect(await b.sync().pushed == 0, "the links are not B's edits")
    }

    @Test("Brewing with a profile is not an edit, and never makes a copy")
    func brewingIsNotAnEdit() async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let b = try Phone(server)
        defer { a.remove(); b.remove() }
        let profileID = try await a.store.save(recipe())
        await a.sync()
        await b.sync()
        let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))
        let bProfileID = try #require(try await b.profileID(uuid))

        let before = try await b.store.syncStamp(.profile, uuid: uuid)?.modifiedAt
        try await b.store.markProfileUsed(id: bProfileID)
        #expect(try await b.store.syncStamp(.profile, uuid: uuid)?.modifiedAt == before)
        try await a.edit(profileID) { $0.dose = 19 }
        await a.sync()
        #expect(await b.sync().copiesKept == 0)
        #expect(await b.sync().pushed == 0)
        #expect(try await b.store.profile(id: bProfileID)?.dose == 19, "A's edit landed")
        #expect(try await b.store.profile(id: bProfileID)?.lastUsedAt != nil, "B's use is kept")
    }

    @Test(
        "Both edit one profile: the newer edit wins and the older is kept as one copy",
        arguments: [true, false])
    func clashKeepsBoth(newerSyncsFirst: Bool) async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let b = try Phone(server)
        defer { a.remove(); b.remove() }
        let profileID = try await a.store.save(recipe())
        await a.sync()
        await b.sync()
        let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))
        let bProfileID = try #require(try await b.profileID(uuid))

        try await a.edit(profileID) { $0.notes = "older, from A" }
        try await b.edit(bProfileID) { $0.notes = "newer, from B" }
        let (first, second) = newerSyncsFirst ? (b, a) : (a, b)
        let copies = await first.sync().copiesKept + second.sync().copiesKept + first.sync().copiesKept
        #expect(copies == 1)

        let expected = ["Morning (older edit) / older, from A / 18.0", "Morning / newer, from B / 18.0"]
        #expect(try await a.library() == expected.sorted())
        #expect(try await b.library() == expected.sorted())
        #expect(try await a.store.profile(id: profileID)?.notes == "newer, from B")
        #expect(await server.liveDocCount(type: "profile") == 2)
        for phone in [a, b] {
            let quiet = await phone.sync()
            #expect(quiet.pushed + quiet.pulled + quiet.copiesKept == 0, "settled")
        }
    }

    @Test("A clash found by a 409 on push keeps both too")
    func clashOnPush() async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let racing = RacingTransport(server)
        let b = try Phone(racing)
        defer { a.remove(); b.remove() }
        let profileID = try await a.store.save(recipe())
        await a.sync()
        await b.sync()
        let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))
        let bProfileID = try #require(try await b.profileID(uuid))

        try await b.edit(bProfileID) { $0.notes = "older, from B" }
        try await a.edit(profileID) { $0.notes = "newer, from A" }
        // B pulls (nothing new), then A's edit lands before B's PUT.
        await racing.race { _ = await a.client.sync() }
        #expect(await b.sync().copiesKept == 1)
        await a.sync()

        let expected = ["Morning (older edit) / older, from B / 18.0", "Morning / newer, from A / 18.0"]
        #expect(try await a.library() == expected.sorted())
        #expect(try await b.library() == expected.sorted())
    }

    @Test("The same edit on both devices makes no copy")
    func sameEditNoCopy() async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let b = try Phone(server)
        defer { a.remove(); b.remove() }
        let profileID = try await a.store.save(recipe())
        await a.sync()
        await b.sync()
        let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))
        let bProfileID = try #require(try await b.profileID(uuid))

        try await a.edit(profileID) { $0.dose = 18.5 }
        try await b.edit(bProfileID) { $0.dose = 18.5 }
        let copies = await a.sync().copiesKept + b.sync().copiesKept + a.sync().copiesKept
        #expect(copies == 0)
        #expect(try await a.library() == ["Morning /  / 18.5"])
        #expect(try await b.library() == ["Morning /  / 18.5"])
    }

    @Test("A whole-number edit is not a clash with itself after JSON")
    func wholeNumbersCompareAsNumbers() async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let b = try Phone(server)
        defer { a.remove(); b.remove() }
        let profileID = try await a.store.save(recipe())
        await a.sync()
        await b.sync()
        let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))
        let bProfileID = try #require(try await b.profileID(uuid))
        try await a.edit(profileID) { $0.dose = 20 }
        try await b.edit(bProfileID) { $0.dose = 20 }
        let copies = await a.sync().copiesKept + b.sync().copiesKept
        #expect(copies == 0)
    }

    @Test("A profile deleted on one device and edited on the other stays, with the edit")
    func editBeatsDelete() async throws {
        for deleterSyncsFirst in [true, false] {
            let server = FakeCouchDB()
            let a = try Phone(server)
            let b = try Phone(server)
            defer { a.remove(); b.remove() }
            let profileID = try await a.store.save(recipe())
            await a.sync()
            await b.sync()
            let uuid = try #require(try await a.store.uuid(of: .profile, id: profileID))
            let bProfileID = try #require(try await b.profileID(uuid))

            try await a.store.deleteProfile(id: profileID)
            try await b.edit(bProfileID) { $0.notes = "kept" }
            let (first, second) = deleterSyncsFirst ? (a, b) : (b, a)
            await first.sync()
            await second.sync()
            await first.sync()
            #expect(try await a.library() == ["Morning / kept / 18.0"], "deleter first: \(deleterSyncsFirst)")
            #expect(try await b.library() == ["Morning / kept / 18.0"], "deleter first: \(deleterSyncsFirst)")
        }
    }

    @Test("A profile deleted on one device goes from the other, and its shots keep their stamps")
    func deleteTravels() async throws {
        let server = FakeCouchDB()
        let a = try Phone(server)
        let b = try Phone(server)
        defer { a.remove(); b.remove() }
        let profileID = try await a.store.save(recipe())
        let shotID = try await a.store.save(shot(profileID: profileID))
        await a.sync()
        await b.sync()
        let shotUUID = try #require(try await a.store.uuid(of: .shot, id: shotID))

        try await a.store.deleteProfile(id: profileID)
        let aReport = await a.sync()
        #expect(aReport.pushedDeletions == 1)
        let bReport = await b.sync()
        #expect(bReport.pulledDeletions == 1)
        #expect(try await b.store.profiles().isEmpty)
        // A's own shot was re-stamped by the foreign key and pushed; B takes
        // it as A's edit, not its own.
        #expect(try await b.store.syncStamp(.shot, uuid: shotUUID)?.deviceID == (try await a.store.deviceID()))
        #expect(await b.sync().pushed == 0)
    }
}
