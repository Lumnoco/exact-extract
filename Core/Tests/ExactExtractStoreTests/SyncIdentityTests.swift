import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

private func shot(at offset: TimeInterval = 0, beanID: Int64? = nil) -> RecordedShot {
    let sample = ShotSample(
        time: 1, pressure: 9, flow: 2, weight: 1, brewTemperature: 93,
        registers: [UInt16](repeating: 0, count: 22))
    return RecordedShot(
        startedAt: t0.addingTimeInterval(offset), endedAt: t0.addingTimeInterval(offset + 30),
        flags: .litaLA, beanID: beanID, samples: [sample])
}

private func profile(beanID: Int64? = nil) -> ProfileRecord {
    ProfileRecord(
        recipe: SlotRecipe(
            name: "Morning", brewByWeight: true, weight: 36,
            stages: [BrewStage(time: 25, bar: 9, priority: .pressure)]),
        beanID: beanID, createdAt: t0)
}

/// . Permanent ids and a change log, so two devices can share one
/// library without their row numbers colliding.
@Suite("Sync identities and the change log")
struct SyncIdentityTests {

    @Test("A store from before v13 gives every row a uuid, and each shot keeps its coffee")
    func migrationBackfills() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (kenya, colombia, shots, profileID) = try await {
            let store = try ShotStore(.file(url))
            let kenya = try await store.save(BeanRecord(name: "Kenya", createdAt: t0))
            let colombia = try await store.save(BeanRecord(name: "Colombia", createdAt: t0))
            let shots = [
                try await store.save(shot(at: 0, beanID: kenya)),
                try await store.save(shot(at: 60, beanID: colombia)),
                try await store.save(shot(at: 120)),
            ]
            let profileID = try await store.save(profile(beanID: kenya))
            return (kenya, colombia, shots, profileID)
        }()
        try SchemaFixture.windBack(url, to: 12)

        let store = try ShotStore(.file(url))
        let kenyaUUID = try #require(try await store.uuid(of: .bean, id: kenya))
        let colombiaUUID = try #require(try await store.uuid(of: .bean, id: colombia))
        #expect(kenyaUUID != colombiaUUID)
        #expect(try await store.uuid(of: .profile, id: profileID) != nil)
        var shotUUIDs = Set<UUID>()
        for id in shots {
            shotUUIDs.insert(try #require(try await store.uuid(of: .shot, id: id)))
        }
        #expect(shotUUIDs.count == 3, "every shot gets its own uuid")

        // Each shot keeps its coffee, by row id and by uuid.
        #expect(try await store.shot(id: shots[0])?.beanID == kenya)
        #expect(try await store.shot(id: shots[1])?.beanID == colombia)
        #expect(try await store.shot(id: shots[2])?.beanID == nil)
        #expect(try await store.beanUUID(forShot: shots[0]) == kenyaUUID)
        #expect(try await store.beanUUID(forShot: shots[1]) == colombiaUUID)
        #expect(try await store.beanUUID(forShot: shots[2]) == nil)

        // Every existing row is an unsynced change, each at its own position.
        let all = try await store.changes(since: 0)
        #expect(all.changes.count == 6)
        #expect(Set(all.changes.map(\.sequence)).count == 6)
        let device = try await store.deviceID()
        #expect(all.changes.allSatisfy { $0.deviceID == device })
    }

    @Test("New rows get uuids, and a shot's bean uuid follows its bean")
    func newRowsAreStamped() async throws {
        let store = try ShotStore(.memory)
        let bean = try await store.save(BeanRecord(name: "Kenya"))
        let other = try await store.save(BeanRecord(name: "Ethiopia"))
        let id = try await store.save(shot(beanID: bean))
        let beanUUID = try await store.uuid(of: .bean, id: bean)
        #expect(try await store.uuid(of: .shot, id: id) != nil)
        #expect(try await store.beanUUID(forShot: id) == beanUUID)

        try await store.setPreparation(beanID: other, dose: 18, grind: GrindSetting(), for: id)
        #expect(try await store.beanUUID(forShot: id) == (try await store.uuid(of: .bean, id: other)))

        // A note edit leaves the coffee alone.
        try await store.setNote("sweet", for: id)
        #expect(try await store.beanUUID(forShot: id) == (try await store.uuid(of: .bean, id: other)))
    }

    @Test("Edits move a row to the end of the log, and the cursor pages through it")
    func cursor() async throws {
        let store = try ShotStore(.memory)
        let a = try await store.save(shot(at: 0))
        let b = try await store.save(shot(at: 60))
        let bean = try await store.save(BeanRecord(name: "Kenya"))

        let first = try await store.changes(since: 0, limit: 2)
        #expect(first.changes.map(\.localID) == [a, b])
        let second = try await store.changes(since: first.cursor)
        #expect(second.changes.map(\.localID) == [bean])
        let quiet = try await store.changes(since: second.cursor)
        #expect(quiet.changes.isEmpty)
        #expect(quiet.cursor == second.cursor, "nothing changed, so the cursor stays put")

        try await store.setRating(ShotRating(overall: 4), for: a)
        try await store.save(BeanRecord(id: bean, name: "Kenya AA"))
        let edits = try await store.changes(since: second.cursor)
        #expect(edits.changes.map(\.entity) == [.shot, .bean])
        #expect(edits.changes.map(\.localID) == [a, bean])

        // A row edited twice appears once, at its latest position.
        let everything = try await store.changes(since: 0)
        #expect(everything.changes.map(\.localID) == [b, a, bean])
    }

    @Test("A delete leaves a tombstone, and the rest of the store reads as before")
    func tombstones() async throws {
        let store = try ShotStore(.memory)
        let bean = try await store.save(BeanRecord(name: "Kenya"))
        let id = try await store.save(shot(beanID: bean))
        let profileID = try await store.save(profile(beanID: bean))
        let shotUUID = try #require(try await store.uuid(of: .shot, id: id))
        let beanUUID = try #require(try await store.uuid(of: .bean, id: bean))
        let profileUUID = try #require(try await store.uuid(of: .profile, id: profileID))
        let before = try await store.changes(since: 0).cursor

        try await store.deleteBean(id: bean)
        // The shot is kept, without its coffee, as before the sync-identity work; losing the
        // bean is a change to the shot, so it is listed too.
        #expect(try await store.shot(id: id)?.beanID == nil)
        #expect(try await store.beanUUID(forShot: id) == nil)
        try await store.delete(id: id)
        try await store.deleteProfile(id: profileID)
        #expect(try await store.shotCount() == 0)

        let after = try await store.changes(since: before).changes
        let deletions = after.filter(\.isDeletion)
        #expect(deletions.map(\.entity) == [.bean, .shot, .profile])
        #expect(deletions.map(\.uuid) == [beanUUID, shotUUID, profileUUID])
        #expect(after.filter { !$0.isDeletion }.isEmpty, "deleted rows are not listed as edits")

        // Clearing the whole history leaves a tombstone per shot.
        _ = try await store.save(shot(at: 0))
        _ = try await store.save(shot(at: 60))
        let mark = try await store.changes(since: 0).cursor
        try await store.deleteAll()
        let cleared = try await store.changes(since: mark).changes
        #expect(cleared.count == 2)
        #expect(cleared.allSatisfy { $0.isDeletion && $0.entity == .shot })
    }

    @Test("An unreadable row is stepped past, so the cursor still moves")
    func cursorPassesSkippedRows() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let good: Int64
        let broken: Int64
        do {
            let store = try ShotStore(.file(url))
            good = try await store.save(shot(at: 0))
            broken = try await store.save(shot(at: 60))
        }
        // Break the later shot's uuid behind the store's back. The update
        // trigger re-stamps it, which keeps it last in the log.
        let raw = try SQLiteDatabase(.file(url))
        try raw.execute("UPDATE shot SET uuid = 'not-a-uuid' WHERE id = \(broken)")
        raw.close()

        let store = try ShotStore(.file(url))
        let first = try await store.changes(since: 0, limit: 1)
        #expect(first.changes.map(\.localID) == [good])
        // A page holding only the broken row: nothing returned, cursor moves.
        let second = try await store.changes(since: first.cursor, limit: 1)
        #expect(second.changes.isEmpty, "the broken row is skipped")
        #expect(second.cursor > first.cursor, "but the cursor moves past it")
        let third = try await store.changes(since: second.cursor)
        #expect(third.changes.isEmpty)
        #expect(third.cursor == second.cursor)
    }

    @Test("The device id is stable across opens of the same file")
    func deviceIDIsStable() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = try await ShotStore(.file(url)).deviceID()
        let second = try await ShotStore(.file(url)).deviceID()
        #expect(first == second)
        #expect(try await ShotStore(.memory).deviceID() != first)
    }
}
