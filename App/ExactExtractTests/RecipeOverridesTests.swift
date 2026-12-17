import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractStore

/// the Select screen's grind, dose and yield tiles. An edit is an
/// override for the shots to come; the profile changes only on Save.
@Suite("Recipe overrides", .serialized)
@MainActor
struct RecipeOverridesTests {

    private static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private func armedLibrary(byWeight: Bool = true) async throws -> ProfileLibrary {
        let store = try ShotStore(.memory)
        let library = ProfileLibrary(defaults: isolatedDefaults("recipe-overrides"))
        await library.attach(store)
        var recipe = SlotRecipe(
            name: "Guji", brewByWeight: byWeight, weight: 36,
            stages: [BrewStage(time: 25, bar: 9, priority: .pressure)])
        recipe.water = 40
        let saved = try #require(
            await library.save(
                ProfileRecord(
                    recipe: recipe, dose: 18, grind: GrindSetting(value: 180), grindRPM: 800)))
        library.arm(saved)
        return library
    }

    @Test("An override changes the next shot, not the profile")
    func overrideIsNotTheProfile() async throws {
        let library = try await armedLibrary()
        library.overrides = RecipeOverrides(grind: 176, rpm: 900, dose: 18.5, yield: 38)

        let next = try #require(library.armedForNextShot)
        #expect(next.grind.value == 176)
        #expect(next.grindRPM == 900, "Set on Milo sends the next shot's speed")
        #expect(next.dose == 18.5)
        #expect(next.recipe.weight == 38, "yield is what Start uploads, so the machine stops there")

        let saved = try #require(library.armed)
        #expect(saved.grind.value == 180)
        #expect(saved.grindRPM == 800)
        #expect(saved.dose == 18)
        #expect(saved.recipe.weight == 36)
    }

    @Test("Yield is set in the profile's own unit")
    func yieldFollowsTheTarget() async throws {
        let volume = try await armedLibrary(byWeight: false)
        volume.overrides.yield = 45
        let next = try #require(volume.armedForNextShot)
        #expect(next.recipe.water == 45)
        #expect(next.recipe.weight == 36, "a volume profile's weight is not its target")
    }

    @Test("Yield never reaches zero, which would end the shot at once")
    func yieldIsNeverZero() async throws {
        let library = try await armedLibrary()
        library.overrides.yield = 0
        #expect(library.armedForNextShot?.recipe.weight == 1)
    }

    @Test("Arming another profile drops the overrides; the same one keeps them")
    func armingClearsOnlyOnChange() async throws {
        let library = try await armedLibrary()
        let first = try #require(library.armed)
        library.overrides.grind = 176

        library.arm(first)
        #expect(library.overrides.grind == 176, "the second drink keeps its correction")

        var other = first
        other.id = nil
        other.name = "Other"
        let saved = try #require(await library.save(other))
        library.arm(saved)
        #expect(library.overrides.isEmpty)
    }

    @Test("Save writes the overrides into the profile and clears them")
    func saveMakesThemTheProfile() async throws {
        let library = try await armedLibrary()
        let id = library.armedID
        library.overrides = RecipeOverrides(grind: 176, rpm: 900, dose: 18.5, yield: 38)

        _ = await library.saveOverrides()

        let saved = try #require(library.armed)
        #expect(library.armedID == id, "the same profile, updated")
        #expect(saved.grind.value == 176)
        #expect(saved.grindRPM == 900)
        #expect(saved.dose == 18.5)
        #expect(saved.recipe.weight == 38)
        #expect(library.overrides.isEmpty)
    }

    @Test("The shot is filed with the grind and dose that ran")
    func shotCarriesTheOverride() async throws {
        let library = try await armedLibrary()
        library.overrides = RecipeOverrides(grind: 176, dose: 18.5)
        let next = try #require(library.armedForNextShot)

        var shot = RecordedShot(startedAt: Self.t0, flags: .litaLA, samples: [])
        ShotAnnotation(profile: next, curveIsTheSaved: true, at: Self.t0).apply(to: &shot)
        #expect(shot.grind.value == 176)
        #expect(shot.dose == 18.5)
        #expect(shot.profileID == next.id, "still this profile: same curve, different stop")
    }

    @Test("The last-shot line names the day and leaves out what was not recorded")
    func lastShotText() {
        let now = Self.t0
        let yesterday = now.addingTimeInterval(-86_400)
        var shot = RecordedShot(
            startedAt: yesterday, flags: .litaLA,
            samples: [ShotSample(time: 27.4, pressure: 9, flow: 2, weight: 36.2, brewTemperature: 93)])
        shot.grind = GrindSetting(value: 180)
        let text = LastShotSummary(shot).text(now: now)
        #expect(text.hasPrefix("yesterday "))
        #expect(text.hasSuffix("27.4 s · 36.2 g · 180 µm"))

        let bare = LastShotSummary(RecordedShot(startedAt: yesterday, flags: .litaLA, samples: []))
        #expect(!bare.text(now: now).contains("µm"), "no grind recorded, none shown")
    }
}
