import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractStore

/// the library, arming, and filing a shot under its profile.
@Suite("Profile library", .serialized)
@MainActor
struct ProfileLibraryTests {

    private static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private static func recipe(_ name: String) -> SlotRecipe {
        SlotRecipe(
            name: name, brewByWeight: true, weight: 36,
            stages: [BrewStage(time: 25, bar: 9, priority: .pressure)])
    }

    private func library(defaults: UserDefaults? = nil) async throws -> (ProfileLibrary, ShotStore) {
        let store = try ShotStore(.memory)
        let library = ProfileLibrary(defaults: defaults ?? isolatedDefaults("profiles"))
        await library.attach(store)
        return (library, store)
    }

    @Test("Arming survives a new library on the same defaults: Start is not reset by a relaunch")
    func armingPersists() async throws {
        let defaults = isolatedDefaults("profiles")
        let store = try ShotStore(.memory)
        let first = ProfileLibrary(defaults: defaults)
        await first.attach(store)
        let saved = try #require(await first.save(ProfileRecord(recipe: Self.recipe("Morning"))))
        first.arm(saved)

        let relaunched = ProfileLibrary(defaults: defaults)
        await relaunched.attach(store)
        #expect(relaunched.armed?.name == "Morning")
    }

    /// Bench 2026-09-27: beans added in History → Beans write the store
    /// directly, and the profile editor said "No coffee in the library yet".
    @Test("A bean added to the store elsewhere appears after a reload")
    func beansAddedElsewhereAppearOnReload() async throws {
        let (library, store) = try await library()
        #expect(library.beans.isEmpty)
        _ = try await store.save(BeanRecord(name: "Added in History"))
        await library.reload()
        #expect(library.beans.map(\.name) == ["Added in History"])
    }

    @Test("Deleting the armed profile arms nothing")
    func deletingTheArmedDisarms() async throws {
        let (library, _) = try await library()
        let saved = try #require(await library.save(ProfileRecord(recipe: Self.recipe("Gone"))))
        library.arm(saved)
        await library.delete(saved)
        #expect(library.armed == nil)
        #expect(library.armedID == nil)
    }

    @Test("Sections: one per coffee, profiles with no coffee last")
    func sectionsByCoffee() async throws {
        let (library, store) = try await library()
        let bean = try await store.save(BeanRecord(name: "Guji", roastedOn: Self.t0))
        await library.save(ProfileRecord(recipe: Self.recipe("Loose")))
        await library.save(ProfileRecord(recipe: Self.recipe("Guji 1:2"), beanID: bean))
        await library.save(ProfileRecord(recipe: Self.recipe("Guji 1:2.5"), beanID: bean))

        let sections = library.sections
        #expect(sections.map { $0.bean?.name } == ["Guji", nil])
        #expect(sections.first?.profiles.count == 2)
        #expect(sections.last?.profiles.map(\.name) == ["Loose"])
    }

    @Test("The summary says dose to yield and the ratio")
    func doseAndYield() {
        var profile = ProfileRecord(recipe: Self.recipe("x"), dose: 18)
        #expect(profile.doseAndYield == "18 g → 36 g · 1:2.0")
        profile.recipe.brewByWeight = false
        profile.recipe.water = 40
        #expect(profile.doseAndYield == "18 g → 40 ml")
    }

    @Test("Save waits for a real change to a stored profile")
    func saveWaitsForAChange() {
        var stored = ProfileRecord(recipe: Self.recipe("Classic"))
        stored.id = 7
        let editor = ProfileEditorModel(profile: stored)
        #expect(!editor.canSave, "an untouched profile has nothing to save")
        editor.draft.notes = "finer next time"
        #expect(editor.canSave)
        editor.draft.notes = stored.notes
        #expect(!editor.canSave, "changed back is unchanged")
        editor.curve.recipe.name = "Classic 2"
        #expect(editor.canSave, "a curve-pane edit counts")

        let fresh = ProfileEditorModel(profile: ProfileRecord(recipe: Self.recipe("New")))
        #expect(fresh.canSave, "a new profile is always worth saving")
    }

    @Test("The grind is the Milo's linked value, checked against its range")
    func grindIsTheLinkedValue() {
        let editor = ProfileEditorModel(profile: ProfileRecord(recipe: Self.recipe("x")))
        #expect(editor.grindProblem == nil, "nothing entered is not a problem")
        editor.draft.grind = GrindSetting(value: 180)
        editor.draft.grindRPM = 800
        #expect(editor.grindProblem == nil)
        editor.draft.grind = GrindSetting(value: 700)
        #expect(editor.grindProblem?.contains("0–600") == true)
        editor.draft.grind = GrindSetting(value: 180)
        editor.draft.grindRPM = 150
        #expect(editor.grindProblem?.contains("200 rpm") == true)
    }

    @Test("The Milo button offers a push only when it would do something, in Linked mode")
    func miloButton() throws {
        var profile = ProfileRecord(recipe: Self.recipe("x"))
        func milo(_ hex: String) throws -> MiloHeartbeat {
            var bytes: [UInt8] = []
            var i = hex.startIndex
            while i < hex.endIndex {
                let j = hex.index(i, offsetBy: 2); bytes.append(UInt8(hex[i..<j], radix: 16)!); i = j
            }
            return try #require(MiloHeartbeat(FF55.Frame(standing: .accessory, command: .accessoryData, payload: bytes)))
        }
        let linkedAt123 = try milo("007b000300000258000a0309")  // 123 µm, Linked, 777 rpm
        #expect(MiloGrindAction.evaluate(profile: profile, milo: linkedAt123) == .profileHasNoGrind)
        profile.grind = GrindSetting(value: 234)
        profile.grindRPM = 888
        #expect(MiloGrindAction.evaluate(profile: profile, milo: nil) == .notReporting)
        #expect(MiloGrindAction.evaluate(profile: profile, milo: linkedAt123) == .send(microns: 234, rpm: 888))
        #expect(MiloGrindAction.evaluate(profile: profile, milo: try milo("00ea000300000258000a0378")) == .alreadySet)
        #expect(MiloGrindAction.evaluate(profile: profile, milo: try milo("00c2000300000258020a0378")) == .adjusting)
        #expect(MiloGrindAction.evaluate(profile: profile, milo: try milo("007b00030000025800090000"))
            == .notLinked(mode: 9))
        profile.grindRPM = 150
        #expect(MiloGrindAction.evaluate(profile: profile, milo: linkedAt123) == .outOfRange)
    }

    @Test("A shot Start began is filed under its profile's coffee, dose and grind")
    func annotationFillsTheShot() async throws {
        let coordinator = ShotStoreCoordinator(location: .memory)
        await coordinator.open()
        let store = try #require(coordinator.store)
        let bean = try await store.save(BeanRecord(name: "Guji"))
        let profileID = try await store.save(
            ProfileRecord(
                recipe: Self.recipe("Morning"), beanID: bean, dose: 18,
                grind: GrindSetting(value: 180, label: "A")))
        let profile = try #require(try await store.profile(id: profileID))

        coordinator.expectShot(ShotAnnotation(
            profile: profile, curveIsTheSaved: true, at: Self.t0))
        await coordinator.save(
            RecordedShot(startedAt: Self.t0.addingTimeInterval(2), flags: .litaLA, samples: []))
        #expect(coordinator.pendingAnnotations.isEmpty, "used once")

        let summary = try #require(try await store.summaries().first)
        let shot = try #require(try await store.shot(id: summary.id))
        #expect(shot.profileID == profileID)
        #expect(shot.beanID == bean)
        #expect(shot.dose == 18)
        #expect(shot.grind == GrindSetting(value: 180, label: "A"))
    }

    @Test("A shot long after Start, or with an edited curve, is not filed under the profile")
    func annotationIsBounded() {
        let profile = ProfileRecord(id: 3, recipe: Self.recipe("x"), beanID: 9, dose: 18)
        var late = RecordedShot(
            startedAt: Self.t0.addingTimeInterval(ShotAnnotation.window + 1), flags: .litaLA,
            samples: [])
        ShotAnnotation(profile: profile, curveIsTheSaved: true, at: Self.t0).apply(to: &late)
        #expect(late.profileID == nil)
        #expect(late.beanID == nil)

        var edited = RecordedShot(startedAt: Self.t0, flags: .litaLA, samples: [])
        ShotAnnotation(profile: profile, curveIsTheSaved: false, at: Self.t0).apply(to: &edited)
        #expect(edited.profileID == nil, "the curve that ran was not the saved one")
        #expect(edited.beanID == 9, "but the coffee and dose still describe the shot")
    }
}
