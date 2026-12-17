import Testing

@testable import ExactExtractCore

@Suite("Shot backstop")
struct ShotBackstopTests {

    /// The runaway's curve: 60 g by weight, one 5 s stage (journal `215147Z`).
    static let runaway = SlotRecipe(
        brewByWeight: true, weight: 60,
        stages: [BrewStage(time: 5, bar: 8.8, priority: .pressure)])

    @Test("The runaway's curve is stopped 30 s after its 5 s stage")
    func runawayDeadline() throws {
        let backstop = try #require(ShotBackstop(recipe: Self.runaway))
        #expect(backstop.deadline == 35)
        #expect(!backstop.isDue(shotClock: 34.9))
        #expect(backstop.isDue(shotClock: 35))
        #expect(backstop.endsOnWeight)
    }

    @Test("The 36 g shot that finished at 62.3 s on a 45 s stage is not cut short")
    func realOverrunSurvives() throws {
        let shot = SlotRecipe(
            brewByWeight: true, weight: 36,
            stages: [BrewStage(time: 45, bar: 9.0, priority: .pressure)])
        let backstop = try #require(ShotBackstop(recipe: shot))
        #expect(!backstop.isDue(shotClock: 62.3))
    }

    @Test("Waits count toward the curve's length")
    func waitsAreAdditive() throws {
        let shot = SlotRecipe(
            brewByWeight: true, weight: 36,
            stages: [
                BrewStage(time: 8, bar: 3, awaitTime: 2, priority: .pressure),
                BrewStage(time: 22, bar: 9, priority: .pressure),
            ])
        #expect(try #require(ShotBackstop(recipe: shot, margin: 0)).deadline == 32)
    }

    @Test("A wait on the last stage doesn't count: the encoder drops it, so the machine never runs it")
    func lastStageWaitIsNotSent() throws {
        // The rerun on 2026-09-26 (journal 231900Z): a 5 s stage still carrying
        // the starter's 2 s wait. The upload said wait 0, and the backstop fired
        // at 37.3 s instead of 35.
        let shot = SlotRecipe(
            brewByWeight: true, weight: 60,
            stages: [BrewStage(time: 5, bar: 1.8, awaitTime: 2, priority: .pressure)])
        #expect(try #require(ShotBackstop(recipe: shot)).deadline == 35)
    }

    @Test("A volume shot gets no backstop: it stops on pumped volume by itself")
    func volumeHasNone() {
        #expect(ShotBackstop(recipe: SlotRecipe(brewByWeight: false, water: 60)) == nil)
    }

    @Test("A replayed free run gets one on volume too, and losing the scale spares it")
    func replayOnVolume() throws {
        let replay = SlotRecipe(
            brewByWeight: false, water: 60, stages: [BrewStage(time: 20, bar: 9)])
        let backstop = try #require(ShotBackstop(recipe: replay, guardsVolume: true))
        #expect(backstop.deadline == 50)
        #expect(!backstop.endsOnWeight)
        #expect(backstop.reason == "the volume target was not reached")
        var byWeight = replay
        byWeight.brewByWeight = true
        byWeight.weight = 36
        #expect(try #require(ShotBackstop(recipe: byWeight, guardsVolume: true)).endsOnWeight)
    }

    @Test("A free run is stopped 5 s past the machine's own 60 s end")
    func freeRunDeadline() {
        let backstop = ShotBackstop.freeRun
        #expect(backstop.deadline == 65)
        #expect(!backstop.isDue(shotClock: 60.0))
        #expect(!backstop.isDue(shotClock: 64.9))
        #expect(backstop.isDue(shotClock: 65.0))
        #expect(backstop.reason.contains("60 s"))
        // Losing the scale must not stop a free run ('s handler).
        #expect(!backstop.endsOnWeight)
    }
}
