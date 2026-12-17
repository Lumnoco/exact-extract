import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// What the dashboard tells the operator Start shot will run.
///
/// The upload sequence itself is pinned byte for byte in Core
/// (`StartShotTests`); this covers the line under the button, which is the
/// only place the operator sees which curve a hold is about to send.
@Suite("Shot curve on Start")
@MainActor
struct ShotCurveTests {

    @Test("A constant-pressure curve runs on Start, and the line says what it is")
    func constantPressureRuns() {
        let model = CurveEditorModel(recipe: SlotRecipe(
            slot: .key1, mode: .constantPressure, brewByWeight: true, variableSpeed: true,
            weight: 18, stages: [BrewStage(time: 30, bar: 9.0, priority: .pressure)]))
        #expect(model.runsOnStart)
        #expect(model.summary == "18 g by weight · 1 stage · up to 9.0 bar · app stops it at 60 s")
    }

    @Test("A mode-2 curve is refused on Start and says why")
    func modeTwoRefused() {
        var recipe = SlotRecipe.starter
        recipe.mode = .variablePressure
        let model = CurveEditorModel(recipe: recipe)
        #expect(!model.runsOnStart)
        // The reason in plain words; issue numbers stay off screen.
        #expect(model.startShotNote.contains("variable-pressure"))
        #expect(!model.startShotNote.contains("KEV-"))
    }

    @Test("A volume target is labelled as pumped volume, not cup volume")
    func volumeIsPumped() {
        let model = CurveEditorModel()
        #expect(model.summary.hasPrefix("36 ml pumped"))
    }
}
