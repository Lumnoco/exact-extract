import Testing

@testable import ExactExtract
@testable import ExactExtractCore

/// What the curve editor draws and lists for a recipe.
///
/// Variable pressure (mode 2) gets no preview. The vendor app's frame for it is
/// dropped by the machine's own Modbus handler, and our six-register frame has
/// run only against the firmware emulation, never on a machine. Showing either as
/// "what would be sent" is a claim nothing on the bench supports.
@Suite("Curve editor preview")
@MainActor
struct CurveEditorPreviewTests {

    private func variablePressure() -> CurveEditorModel {
        var recipe = SlotRecipe.starter
        recipe.mode = .variablePressure
        return CurveEditorModel(recipe: recipe)
    }

    @Test("A variable-pressure recipe draws no wire shape and lists no losses")
    func variablePressureHasNothingToPreview() {
        let model = variablePressure()
        // Both come from a round trip through the codec. An empty loss list on
        // a recipe nobody previewed would read as "nothing is lost".
        #expect(model.transmittedRecipe == nil)
        #expect(model.lostFields.isEmpty)
    }

    @Test("A constant-pressure recipe still previews what the wire will carry")
    func constantPressureStillPreviews() {
        let model = CurveEditorModel()
        #expect(model.noPreviewReason == nil)
        #expect(model.transmittedRecipe != nil)
        guard case .success(let ops)? = model.encoded else {
            Issue.record("a constant-pressure recipe should encode")
            return
        }
        let consistent = ops.allSatisfy(\.isSelfConsistent)
        #expect(consistent)
    }

    @Test("The editor encodes no frame for variable pressure, and says why in plain words")
    func variablePressureEncodesNothing() {
        let model = variablePressure()
        // Pins which encoding the editor previews: none. Without this, the
        // default would quietly be the vendor's frame, which the machine drops.
        #expect(model.encoded == nil)
        let reason = model.noPreviewReason
        #expect(reason != nil)
        #expect(reason?.contains("KEV-") == false)
        // The one thing that is genuinely open about mode 2 stays listed.
        #expect(model.uncertainties.contains(CurveUncertainty.modeTwoPressureSource))
    }

    @Test("Start's note for a variable-pressure curve gives the real reason")
    func startNoteGivesTheRealReason() {
        let note = variablePressure().startShotNote
        // Not "discards or mis-reads": that is the vendor's frame, which we
        // never send. The reason is that no machine has been seen running one.
        #expect(!note.contains("discard"))
        #expect(!note.contains("mis-read"))
        #expect(note.contains("variable-pressure"))
        #expect(note.contains("constant pressure"))
        #expect(!note.contains("KEV-"))
    }
}
