import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractStore

/// a free run saved as a profile, and which target ends its replay.
/// Owner, 2026-10-03: both targets are kept, and a replay stops on weight
/// whenever the machine can see the scale, else on volume, saying why.
@Suite("Free run replay", .serialized)
@MainActor
struct FreeRunReplayTests {

    private static let run = FreeRunTrace(
        priority: .pressure,
        points: [.init(clock: 0, value: 0), .init(clock: 1, value: 9), .init(clock: 24, value: 0)],
        endClock: 27)

    private static func draft(pumped: Double? = 52.4, weight: Double? = 36.2) -> FreeRunDraft? {
        FreeRunDraft(trace: run, pumpedMl: pumped, weight: weight, name: "Free run")
    }

    /// A library with the draft saved and armed, and the scale state it reads.
    private func armedReplay(
        refusal: StartShotGate.Refusal?, savedByWeight: Bool = true
    ) async throws -> ProfileLibrary {
        let library = ProfileLibrary(defaults: isolatedDefaults("free-run-replay"))
        await library.attach(try ShotStore(.memory))
        library.weightShotRefusal = { refusal }
        var draft = try #require(Self.draft())
        draft.byWeight = savedByWeight
        let saved = try #require(await library.save(draft.profile))
        library.arm(saved)
        return library
    }

    // MARK: Saving

    @Test("A finished run saves its stages, both targets and the run itself")
    func draftKeepsBoth() throws {
        let draft = try #require(Self.draft())
        #expect(draft.water == 52 && draft.weight == 36 && draft.byWeight)
        let profile = draft.profile
        #expect(profile.freeRun == Self.run)
        #expect(profile.offersBothTargets)
        // The second the slider sat at 0 before the first move is kept, so a
        // replay's 9 bar lands 1 s in, as the run's did.
        #expect(profile.recipe.stages == [
            BrewStage(time: 1, bar: 0, priority: .pressure),
            BrewStage(time: 23, bar: 9, priority: .pressure),
        ])
        #expect(profile.target == .weight(grams: 36))
    }

    @Test("The save sheet says the stages open at 0, not that they start part-way in")
    func summarySaysTheLeadIn() throws {
        let summary = try #require(Self.draft()).summary
        #expect(summary.hasPrefix("2 stages, 24 s, opening with 1 s at 0 bar."))
        #expect(!summary.contains("s in"))
    }

    @Test("No scale: the volume alone, and the profile stops on it")
    func draftWithoutScale() throws {
        for weight in [nil, 0.4, -3.0, .nan] as [Double?] {
            let draft = try #require(Self.draft(weight: weight))
            #expect(draft.weight == nil && !draft.byWeight)
            #expect(draft.profile.target == .volume(millilitres: 52))
            #expect(!draft.profile.offersBothTargets)
        }
    }

    @Test("Nothing to save: a run still on, one with no pumped volume, or one that never left 0")
    func nothingToSave() {
        var running = Self.run
        running.endClock = nil
        #expect(FreeRunDraft(trace: running, pumpedMl: 52, weight: 36, name: "x") == nil)
        #expect(Self.draft(pumped: nil) == nil)
        #expect(Self.draft(pumped: 0.3) == nil)
        let flat = FreeRunTrace(priority: .flow, points: [.init(clock: 0, value: 0)], endClock: 30)
        #expect(FreeRunDraft(trace: flat, pumpedMl: 52, weight: 36, name: "x") == nil)
        #expect(FreeRunDraft(trace: nil, pumpedMl: 52, weight: 36, name: "x") == nil)
    }

    // MARK: Replay target

    @Test("Weight by default when the machine can see the scale")
    func weightWhenTheMachineWeighs() async throws {
        let library = try await armedReplay(refusal: nil)
        #expect(library.armedForNextShot?.target == .weight(grams: 36))
    }

    @Test("Volume when it cannot, and the reason names which")
    func volumeOtherwise() async throws {
        for refusal in [StartShotGate.Refusal.scaleNotVisibleToMachine, .bookooNotLinked, .bookooLinkUnknown] {
            let library = try await armedReplay(refusal: refusal)
            #expect(library.armedForNextShot?.target == .volume(millilitres: 52))
            #expect(ReplayTarget.whyVolume(refusal)?.hasPrefix("Volume, because") == true)
        }
        #expect(ReplayTarget.whyVolume(nil) == nil)
    }

    @Test("A replay saved on volume stays on volume while the machine can weigh")
    func savedVolumeHolds() async throws {
        let library = try await armedReplay(refusal: nil, savedByWeight: false)
        #expect(library.armedForNextShot?.target == .volume(millilitres: 52))
        library.replayByWeight = true
        #expect(library.armedForNextShot?.target == .weight(grams: 36), "a pick still wins")
    }

    @Test("A pick beats the default either way, and goes with arming another profile")
    func pickHoldsWhileArmed() async throws {
        let library = try await armedReplay(refusal: nil)
        library.replayByWeight = false
        #expect(library.armedForNextShot?.target == .volume(millilitres: 52))

        let other = try #require(
            await library.save(
                ProfileRecord(recipe: SlotRecipe(name: "Other", brewByWeight: false, water: 40))))
        library.arm(other)
        #expect(library.replayByWeight == nil)
    }

    @Test("An editor profile is left on its own target, whatever the scale")
    func editorProfileUntouched() {
        var profile = ProfileRecord(recipe: SlotRecipe(brewByWeight: true, water: 36, weight: 36))
        ReplayTarget.resolve(&profile, pick: false, refusal: .scaleNotVisibleToMachine)
        #expect(profile.target == .weight(grams: 36))
    }

    @Test("A yield edited in grams does not become millilitres when the target flips")
    func yieldStaysOnItsAxis() async throws {
        let library = try await armedReplay(refusal: nil)
        library.overrides.yield = 40
        library.overrides.yieldByWeight = true
        #expect(library.armedForNextShot?.target == .weight(grams: 40))
        library.replayByWeight = false
        #expect(library.armedForNextShot?.target == .volume(millilitres: 52))
    }

    @Test("Unwired, the library assumes the machine cannot weigh, so a replay stops on volume")
    func unwiredDefaultsToVolume() {
        #expect(ProfileLibrary(defaults: isolatedDefaults("free-run-replay")).weightShotRefusal() != nil)
    }
}
