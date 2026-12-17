import Testing

@testable import ExactExtract
@testable import ExactExtractCore

/// The stage timeline's wording, against the owner's real Morning
/// Blend recipe: 2 bar for 20 s then a 10 s wait, 8 bar 10 s, 7 bar 10 s,
/// 6 bar 20 s then a 2 s wait, stopping at 36 g. On 17 Nov it stopped at 51 s.
struct StageRibbonTests {

    private static let plan = CurvePlan.make(
        from: SlotRecipe(
            brewByWeight: true, weight: 36,
            stages: [
                BrewStage(time: 20, bar: 2, flow: 4, awaitTime: 10),
                BrewStage(time: 10, bar: 8, flow: 4),
                BrewStage(time: 10, bar: 7, flow: 4),
                BrewStage(time: 20, bar: 6, flow: 4, awaitTime: 2),
            ]))

    @Test("Blocks name the target and the wait, never a stage number")
    func titles() {
        let blocks = StageRibbonBlock.make(plan: Self.plan, runningAt: nil, expectedEnd: nil)
        #expect(blocks.prefix(5).map(\.title) == ["2 bar", "Wait", "8 bar", "7 bar", "6 bar"])
        #expect(blocks.prefix(5).map(\.detail) == ["20 s", "10 s", "10 s", "10 s", "20 s"])
    }

    @Test("A stage the weight target usually ends early says so; the others do not")
    func cutShort() {
        let blocks = StageRibbonBlock.make(plan: Self.plan, runningAt: nil, expectedEnd: 51)
        let sixBar = blocks[4]
        #expect(sixBar.likelyCutShort)
        #expect(sixBar.detail == "likely cut short")
        #expect(blocks.prefix(4).allSatisfy { !$0.likelyCutShort })
    }

    @Test("With no previous shot, nothing is marked as cut short")
    func noHistory() {
        let blocks = StageRibbonBlock.make(plan: Self.plan, runningAt: nil, expectedEnd: nil)
        #expect(blocks.allSatisfy { !$0.likelyCutShort })
    }

    @Test("45 s in: earlier blocks done, 7 bar now with its time left, 6 bar next")
    func running() {
        let blocks = StageRibbonBlock.make(plan: Self.plan, runningAt: 45, expectedEnd: 51)
        #expect(blocks.prefix(3).allSatisfy { $0.state == .done && $0.detail == "done" })
        guard case .now(let progress) = blocks[3].state else {
            Issue.record("7 bar should be running, got \(blocks[3].state)")
            return
        }
        #expect(abs(progress - 0.5) < 0.001)
        #expect(blocks[3].detail == "5 s left")
        #expect(blocks[4].state == .next)
        #expect(blocks[4].detail == "likely cut short")
    }
}
