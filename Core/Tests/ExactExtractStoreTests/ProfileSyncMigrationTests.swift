import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

private let t0 = Date(timeIntervalSince1970: 1_790_000_000)

/// , trap 1: a database that synced under v14 had its push cursor
/// moved past every profile, which v14 skipped, and its shots went up with no
/// profile link. v15 must send both.
@Suite("Profile sync migration")
struct ProfileSyncMigrationTests {

    @Test("An already-synced v14 store pushes its profiles and re-sends shots that have one")
    func alreadySynced() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-v15-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("shots.sqlite")
        let sample = ShotSample(
            time: 1, pressure: 9, flow: 2, weight: 1, brewTemperature: 93,
            registers: [UInt16](repeating: 0, count: 22))

        let (profileID, withProfile, without, cursor, beforeStamp, profileStamp) = try await {
            let store = try ShotStore(.file(url))
            let bean = try await store.save(BeanRecord(name: "Kenya", createdAt: t0))
            let profileID = try await store.save(
                ProfileRecord(
                    recipe: SlotRecipe(
                        name: "Morning", brewByWeight: true, weight: 36,
                        stages: [BrewStage(time: 25, bar: 9, priority: .pressure)]),
                    beanID: bean, createdAt: t0))
            var shot = RecordedShot(
                startedAt: t0, endedAt: t0.addingTimeInterval(30), flags: .litaLA, samples: [sample])
            shot.profileID = profileID
            let withProfile = try await store.save(shot)
            shot.profileID = nil
            let without = try await store.save(shot)
            // As v14 left it: pushed to the end of the change log.
            let cursor = try await store.changes(since: 0, limit: 10_000).cursor
            try await store.setSyncCursor(SyncCursor(pushSequence: cursor), server: "pi")
            let shotUUID = try #require(try await store.uuid(of: .shot, id: withProfile))
            let profileUUID = try #require(try await store.uuid(of: .profile, id: profileID))
            return (
                profileID, withProfile, without, cursor,
                try await store.syncStamp(.shot, uuid: shotUUID),
                try await store.syncStamp(.profile, uuid: profileUUID)?.modifiedAt
            )
        }()
        try SchemaFixture.windBack(url, to: 14)

        let store = try ShotStore(.file(url))
        let pending = try await store.changes(since: cursor, limit: 10_000).changes
        let profileUUID = try #require(try await store.uuid(of: .profile, id: profileID))
        let shotUUID = try #require(try await store.uuid(of: .shot, id: withProfile))
        let plainUUID = try #require(try await store.uuid(of: .shot, id: without))
        #expect(pending.map(\.uuid) == [profileUUID, shotUUID], "the profile, then the shot that uses it")

        let shotRecord = try #require(try await store.syncRecord(.shot, uuid: shotUUID))
        #expect(shotRecord.fields["profile_uuid"] == .text(profileUUID.uuidString))
        let after = try #require(try await store.syncStamp(.shot, uuid: shotUUID))
        #expect(after.modifiedAt > beforeStamp!.modifiedAt, "newer than the server's copy")
        #expect(try await store.syncStamp(.profile, uuid: profileUUID)?.modifiedAt == profileStamp)
        #expect(try await store.syncRecord(.profile, uuid: profileUUID)?.fields["bean_uuid"] != nil)
        #expect(!pending.contains { $0.uuid == plainUUID })

        // And the new triggers are in place: using a profile is not an edit,
        // saving one is.
        try await store.markProfileUsed(id: profileID)
        #expect(try await store.changes(since: pending.last!.sequence, limit: 10).changes.isEmpty)
        let profile = try #require(try await store.profile(id: profileID))
        try await store.save(profile)
        #expect(try await store.changes(since: pending.last!.sequence, limit: 10).changes.map(\.uuid) == [profileUUID])
    }
}
