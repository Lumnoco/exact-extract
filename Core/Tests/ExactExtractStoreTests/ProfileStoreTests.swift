import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

/// saved profiles, tied to a bean, and the profile a shot ran.
@Suite("Profiles")
struct ProfileStoreTests {

    private static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private static func recipe(name: String = "Morning", grams: Int = 36) -> SlotRecipe {
        SlotRecipe(
            name: name, brewByWeight: true, weight: grams,
            stages: [
                BrewStage(time: 8, bar: 3, priority: .pressure),
                BrewStage(time: 25, bar: 9, priority: .pressure),
            ])
    }

    private static func profile(
        name: String = "Morning", beanID: Int64? = nil, lastUsedAt: Date? = nil
    ) -> ProfileRecord {
        ProfileRecord(
            recipe: recipe(name: name), beanID: beanID, dose: 18,
            grind: GrindSetting(value: 180, label: "Milo preset A"), grindRPM: 800,
            notes: "sweet at 9 bar", createdAt: t0, lastUsedAt: lastUsedAt)
    }

    private static func shot(profileID: Int64?) -> RecordedShot {
        RecordedShot(
            startedAt: t0, endedAt: t0.addingTimeInterval(30),
            flags: .litaLA, profileID: profileID, samples: [])
    }

    @Test("A profile round-trips: curve, target, dose, grind, bean, notes")
    func roundTrip() async throws {
        let store = try ShotStore(.memory)
        let bean = try await store.save(BeanRecord(name: "Ethiopia Guji", roastedOn: Self.t0))
        let id = try await store.save(Self.profile(beanID: bean))

        let loaded = try #require(try await store.profile(id: id))
        #expect(loaded.id == id)
        #expect(loaded.name == "Morning")
        #expect(loaded.recipe.stages == Self.recipe().stages)
        #expect(loaded.target == .weight(grams: 36))
        #expect(loaded.dose == 18)
        #expect(loaded.ratio == 2)
        #expect(loaded.grind == GrindSetting(value: 180, label: "Milo preset A"))
        #expect(loaded.grindRPM == 800)
        #expect(loaded.beanID == bean)
        #expect(loaded.notes == "sweet at 9 bar")
    }

    @Test("Saving again updates in place and restamps updated_at")
    func updateInPlace() async throws {
        let store = try ShotStore(.memory)
        var profile = Self.profile()
        profile.id = try await store.save(profile, now: Self.t0)
        profile.dose = 19
        profile.recipe.weight = 40
        let later = Self.t0.addingTimeInterval(60)
        #expect(try await store.save(profile, now: later) == profile.id)

        let all = try await store.profiles()
        #expect(all.count == 1)
        #expect(all.first?.dose == 19)
        #expect(all.first?.target == .weight(grams: 40))
        #expect(all.first?.updatedAt == later)
    }

    @Test("The most recently used comes first, then the most recently edited")
    func libraryOrder() async throws {
        let store = try ShotStore(.memory)
        let never = try await store.save(Self.profile(name: "never"), now: Self.t0.addingTimeInterval(500))
        let old = try await store.save(Self.profile(name: "old"), now: Self.t0)
        let recent = try await store.save(Self.profile(name: "recent"), now: Self.t0)
        try await store.markProfileUsed(id: old, at: Self.t0.addingTimeInterval(10))
        try await store.markProfileUsed(id: recent, at: Self.t0.addingTimeInterval(20))

        #expect(try await store.profiles().compactMap(\.id) == [recent, old, never])
    }

    @Test("Deleting the bean keeps the profile, untied")
    func deletingTheBeanKeepsTheProfile() async throws {
        let store = try ShotStore(.memory)
        let bean = try await store.save(BeanRecord(name: "Finished bag"))
        let id = try await store.save(Self.profile(beanID: bean))
        try await store.deleteBean(id: bean)
        #expect(try await store.profile(id: id)?.beanID == nil)
    }

    @Test("A shot remembers its profile; deleting the profile keeps the shot")
    func shotRemembersItsProfile() async throws {
        let store = try ShotStore(.memory)
        let profile = try await store.save(Self.profile())
        let shot = try await store.save(Self.shot(profileID: profile))
        #expect(try await store.shot(id: shot)?.profileID == profile)

        try await store.deleteProfile(id: profile)
        #expect(try await store.profile(id: profile) == nil)
        let kept = try #require(try await store.shot(id: shot))
        #expect(kept.profileID == nil)
    }

    @Test("The latest shot of a profile is its newest, and only its own")
    func latestShotOfAProfile() async throws {
        let store = try ShotStore(.memory)
        let morning = try await store.save(Self.profile())
        let other = try await store.save(Self.profile(name: "Other"))
        #expect(try await store.latestShotID(forProfile: morning) == nil)

        func shot(_ profile: Int64, at offset: TimeInterval) -> RecordedShot {
            RecordedShot(
                startedAt: Self.t0.addingTimeInterval(offset),
                endedAt: Self.t0.addingTimeInterval(offset + 30),
                flags: .litaLA, profileID: profile, samples: [])
        }
        // Saved out of order: the newest by start time wins, not the last saved.
        let newest = try await store.save(shot(morning, at: 3_600))
        _ = try await store.save(shot(morning, at: 0))
        _ = try await store.save(shot(other, at: 7_200))

        #expect(try await store.latestShotID(forProfile: morning) == newest)
    }

    @Test("A volume target has no ratio")
    func volumeHasNoRatio() {
        var profile = Self.profile()
        profile.recipe.brewByWeight = false
        profile.recipe.water = 40
        #expect(profile.target == .volume(millilitres: 40))
        #expect(profile.ratio == nil)
    }

    @Test("Duplicate is unsaved, renamed and never used")
    func duplicate() {
        var original = Self.profile(lastUsedAt: Self.t0)
        original.id = 7
        let copy = original.duplicate(now: Self.t0.addingTimeInterval(1))
        #expect(copy.id == nil)
        #expect(copy.name == "Morning copy")
        #expect(copy.lastUsedAt == nil)
        #expect(copy.recipe.stages == original.recipe.stages)
    }

    @Test("A profile saved from a free run keeps the run, and offers both targets")
    func freeRunRoundTrip() async throws {
        let store = try ShotStore(.memory)
        let run = FreeRunTrace(
            priority: .flow, points: [.init(clock: 0, value: 0), .init(clock: 1.4, value: 3.5)],
            endClock: 31.2)
        var profile = Self.profile()
        profile.recipe.water = 52
        profile.freeRun = run
        let id = try await store.save(profile)

        let loaded = try #require(try await store.profile(id: id))
        #expect(loaded.freeRun == run)
        #expect(loaded.offersBothTargets)
        // Saving it again keeps the run.
        let again = try await store.save(loaded)
        #expect(try await store.profile(id: again)?.freeRun == run)
    }

    @Test("An editor profile offers one target, whatever the other field holds")
    func editorProfileOffersOne() async throws {
        var profile = Self.profile()
        profile.recipe.water = 36  // the editor's default, never measured
        #expect(!profile.offersBothTargets)
        profile.freeRun = FreeRunTrace(priority: .pressure, points: [], endClock: 30)
        #expect(profile.offersBothTargets)
        profile.recipe.weight = 0  // no scale recorded the run
        #expect(!profile.offersBothTargets)
    }

    @Test("A v8 database migrates to v9 and keeps its profiles")
    func migratesFromV8() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try ShotStore(.file(url))
            _ = try await store.save(Self.profile(name: "Old"))
        }
        try SchemaFixture.windBack(url, to: 8)

        let store = try ShotStore(.file(url))
        let profiles = try await store.profiles()
        #expect(profiles.map(\.name) == ["Old"])
        #expect(profiles.first?.freeRun == nil)
    }

    @Test("A v7 database migrates to v8 and keeps its shots")
    func migratesFromV7() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try ShotStore(.file(url))
            _ = try await store.save(Self.shot(profileID: nil))
        }
        try SchemaFixture.windBack(url, to: 7)

        let store = try ShotStore(.file(url))
        #expect(try await store.shotCount() == 1)
        #expect(try await store.profiles().isEmpty)
        let id = try await store.save(Self.profile())
        #expect(try await store.profile(id: id) != nil)
    }
}
