import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

/// a shot keeps the curve Start sent, not a pointer to a profile row
/// that is edited in place and nulled on delete.
@Suite("Curve as run")
struct CurveAsRunTests {

    private static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private static func recipe(
        name: String = "Morning", grams: Int = 36, peakBar: Double = 9
    ) -> SlotRecipe {
        SlotRecipe(
            name: name, brewByWeight: true, weight: grams,
            stages: [
                BrewStage(time: 8, bar: 3, priority: .pressure),
                BrewStage(time: 25, bar: peakBar, priority: .pressure),
            ])
    }

    private static func profile(_ recipe: SlotRecipe) -> ProfileRecord {
        ProfileRecord(recipe: recipe, dose: 18, createdAt: t0)
    }

    private static func shot(profileID: Int64?, curveAsRun: SlotRecipe?) -> RecordedShot {
        RecordedShot(
            startedAt: t0, endedAt: t0.addingTimeInterval(30),
            flags: .litaLA, profileID: profileID, curveAsRun: curveAsRun, samples: [])
    }

    @Test("Editing or deleting the profile leaves the shot's curve as it ran")
    func profileChangesDoNotRewriteTheShot() async throws {
        let store = try ShotStore(.memory)
        let ran = Self.recipe()
        var profile = Self.profile(ran)
        profile.id = try await store.save(profile)
        let shotID = try await store.save(Self.shot(profileID: profile.id, curveAsRun: ran))

        // The profile is edited in place: a different peak and a different stop.
        profile.recipe = Self.recipe(grams: 40, peakBar: 6)
        try await store.save(profile)
        let afterEdit = try #require(try await store.shot(id: shotID))
        #expect(afterEdit.curveAsRun == ran)
        #expect(afterEdit.profileID == profile.id, "still points at the row, which now differs")

        // And then deleted: the pointer goes, the curve stays.
        try await store.deleteProfile(id: try #require(profile.id))
        let afterDelete = try #require(try await store.shot(id: shotID))
        #expect(afterDelete.profileID == nil)
        #expect(afterDelete.curveAsRun == ran)
    }

    @Test("A shot with no curve of ours reads back with none")
    func nilStaysNil() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(Self.shot(profileID: nil, curveAsRun: nil))
        #expect(try await store.shot(id: id)?.curveAsRun == nil)
    }

    @Test("Rating, noting and re-preparing a shot leave its curve alone")
    func updatesLeaveTheCurveAlone() async throws {
        let store = try ShotStore(.memory)
        let ran = Self.recipe()
        let id = try await store.save(Self.shot(profileID: nil, curveAsRun: ran))

        try await store.setNote("sweet", for: id)
        try await store.setRating(ShotRating(overall: 4), for: id)
        let bean = try await store.save(BeanRecord(name: "Guji"))
        try await store.setPreparation(
            beanID: bean, dose: 18, grind: GrindSetting(value: 180, label: "A"), for: id)

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.note == "sweet")
        #expect(loaded.rating.overall == 4)
        #expect(loaded.dose == 18)
        #expect(loaded.curveAsRun == ran)
    }

    @Test("A v9 database migrates without inventing a curve for shots whose profile is unedited")
    func migrationDoesNotBackfill() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ran = Self.recipe()
        let (profileID, shotID) = try await {
            let store = try ShotStore(.file(url))
            let profileID = try await store.save(Self.profile(ran))
            let shotID = try await store.save(Self.shot(profileID: profileID, curveAsRun: ran))
            return (profileID, shotID)
        }()
        try SchemaFixture.windBack(url, to: 9)

        let store = try ShotStore(.file(url))
        let old = try #require(try await store.shot(id: shotID))
        #expect(old.profileID == profileID, "the pointer survives the migration")
        #expect(old.curveAsRun == nil, "the profile row is not evidence of what ran")

        // The new column works on the migrated file.
        let fresh = try await store.save(Self.shot(profileID: profileID, curveAsRun: ran))
        #expect(try await store.shot(id: fresh)?.curveAsRun == ran)
    }

    @Test("A stored curve that no longer decodes reads as not recorded, and the shot loads")
    func unreadableCurveReadsAsNil() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let id = try await {
            let store = try ShotStore(.file(url))
            return try await store.save(Self.shot(profileID: nil, curveAsRun: Self.recipe()))
        }()
        do {
            let raw = try SQLiteDatabase(.file(url))
            defer { raw.close() }
            try raw.execute("UPDATE shot SET curve_json = 'not json'")
        }

        let store = try ShotStore(.file(url))
        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.curveAsRun == nil)
        #expect(loaded.endedAt == Self.t0.addingTimeInterval(30))
    }

    @Test("The JSON export carries the curve as run, and reads it back")
    func exportCarriesTheCurve() throws {
        let ran = Self.recipe()
        let data = try ShotExport.json(Self.shot(profileID: 7, curveAsRun: ran))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("\"curve_as_run\""))
        #expect(try ShotExport.decodeJSON(data).curveAsRun == ran)

        let bare = try ShotExport.json(Self.shot(profileID: nil, curveAsRun: nil))
        #expect(!String(decoding: bare, as: UTF8.self).contains("curve_as_run"))
        #expect(try ShotExport.decodeJSON(bare).curveAsRun == nil)
    }
}
