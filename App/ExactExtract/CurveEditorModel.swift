import ExactExtractCore
import ExactExtractTransport
import Foundation
import Observation

/// State behind the brew-curve editor.
///
/// Holds one ``SlotRecipe`` and derives everything else — the encoded register
/// writes, what the encoding will destroy, which open questions apply, and why
/// the result cannot be uploaded. All four are recomputed from the recipe rather
/// than cached, because a stale "this is what will be sent" panel is worse than
/// none: the entire value of showing it is that it is what the codec would
/// actually produce right now.
///
/// Free / hand-drawn curves (mode 3) are **not editable here**. See
/// ``CurveEditorModel/freeCurveOmissionReason``.
@Observable
@MainActor
final class CurveEditorModel {

    // MARK: The recipe

    var recipe: SlotRecipe

    /// Whether the advanced controls are shown.
    ///
    /// Basic mode is not a simplified *model* — it is the same recipe with the
    /// fields most people never touch folded away. Nothing is silently defaulted
    /// differently between the two, so switching to advanced never changes what
    /// gets encoded.
    var showsAdvanced = false

    /// The most recent import failure, if any.
    private(set) var importError: String?

    /// A written export, waiting for the share sheet.
    var exportedFile: ExportedFile?

    init(recipe: SlotRecipe = .starter) {
        self.recipe = recipe
    }

    // MARK: Derived

    /// Why this recipe has no preview, or `nil` when it has one.
    ///
    /// Variable pressure (mode 2) gets nothing: no registers, no chart, no list
    /// of losses. The vendor app's frame for it is dropped by the machine's
    /// Modbus handler, and our six-register frame has run only against the
    /// firmware emulation, never on a machine. Either would be shown as "what
    /// would be sent" on no evidence, and a guessed shape is worse than an
    /// absent one. Revisit when a capture shows a corrected mode-2 stage
    /// running.
    var noPreviewReason: String? {
        recipe.mode == .variablePressure ? Self.variablePressureNoPreview : nil
    }

    static let variablePressureNoPreview =
        "Nothing is drawn for variable pressure: the machine has not been seen running one, so "
        + "any shape or register list here would be a guess. Constant pressure is drawn, and "
        + "each of its stages can have its own bar."

    /// The register writes this recipe encodes to, the reason it does not, or
    /// `nil` when the editor deliberately encodes nothing (``noPreviewReason``).
    ///
    /// A `Result` rather than an optional plus an error string: an invalid
    /// recipe is a normal state while someone is dragging a slider around, and
    /// the editor shows the refusal in place of the preview rather than blanking
    /// it or showing the last valid one.
    ///
    /// The only place the editor encodes. A variable-pressure recipe never
    /// reaches the encoder from here, so the choice between the vendor's mode-2
    /// frame and the corrected one is never made by default; for a
    /// constant-pressure recipe the encoder ignores that choice.
    var encoded: Result<[CurveWriteOperation], CurveCodecError>? {
        guard noPreviewReason == nil else { return nil }
        do {
            return .success(try BrewCurveEncoder.encode(recipe))
        } catch let error as CurveCodecError {
            return .failure(error)
        } catch {
            return .failure(.notDecodable(String(describing: error)))
        }
    }

    /// The recipe put through the codec and read back again.
    ///
    /// The single round trip both ``lostFields`` and ``transmittedRecipe`` are
    /// derived from. One property rather than two encode-decode passes so the
    /// caveat list and the chart can never be describing different round trips
    /// of the same recipe.
    private var roundTrip: DecodedCurve? {
        guard case .success(let ops)? = encoded else { return nil }
        return try? BrewCurveDecoder.decode(ops)
    }

    /// What the wire format will destroy on the way out.
    ///
    /// Derived by encoding and decoding, not by reimplementing the rules — so
    /// this cannot claim a field survives that the codec actually drops.
    var lostFields: [LostCurveField] { roundTrip?.lostFields ?? [] }

    /// The recipe **as it would come back off the wire**, or `nil` when it does
    /// not currently encode.
    ///
    /// This is what ``CurvePlanChart`` plots. Charting ``recipe`` instead would
    /// draw a shape the machine is not going to be asked for — a flow target a
    /// pressure-priority stage zeroes would appear at its authored height, which
    /// is exactly the kind of quiet reassurance this screen exists not to give.
    ///
    /// It is the same mechanism as ``lostFields`` and it is strictly stronger:
    /// `lostFields` reports the losses the *decoder* names, and this carries
    /// every value the round trip actually changed, named or not.
    var transmittedRecipe: SlotRecipe? {
        guard let decoded = roundTrip, case .slot(let recipe) = decoded.curve else { return nil }
        return recipe
    }

    /// The open questions this particular recipe runs into.
    var uncertainties: [CurveUncertainty] { CurveUncertainty.affecting(.slot(recipe)) }

    // MARK: What Start shot does with it

    /// Whether Start shot on the dashboard will run this curve.
    ///
    /// Start shot uploads this recipe to slot 1 and then presses, as the vendor
    /// app does before every profiled shot. This screen itself still sends
    /// nothing; it only says whether that upload would be refused.
    var runsOnStart: Bool {
        guard case .success(let ops)? = encoded else { return false }
        return recipe.mode == .constantPressure && ops.allSatisfy(\.isSelfConsistent)
    }

    /// One line for the dashboard, under Start shot. A volume target is
    /// **pumped** volume (2026-09-26 findings), so it is not called cup volume.
    var summary: String {
        let target = recipe.brewByWeight
            ? "\(recipe.weight) g by weight" : "\(recipe.water) ml pumped"
        let stages = recipe.stages.count == 1 ? "1 stage" : "\(recipe.stages.count) stages"
        let peak = recipe.stages.map(\.bar).max() ?? 0
        let line = "\(target) · \(stages) · up to \(String(format: "%.1f", peak)) bar"
        // . The machine won't stop a weight shot the scale can't see,
        // so the app will; say when, or its stop looks like a malfunction
        // (it did, on 2026-09-26).
        guard let backstop = ShotBackstop(recipe: recipe) else { return line }
        return line + String(format: " · app stops it at %.0f s", backstop.deadline)
    }

    var startShotNote: String {
        if case .failure(let error)? = encoded {
            return "Start will refuse this curve: \(error)."
        }
        guard recipe.mode == .constantPressure else {
            // The reason is the missing run, not the vendor's frame: we never
            // send that one. The safety policy refuses the same curve for the
            // same reason (`SafetyPolicy`, mode-2 header).
            return "Start will refuse this curve: the machine has not been seen running a "
                + "variable-pressure curve yet. Use constant pressure; each stage can still "
                + "have its own bar."
        }
        return "Start sends this curve to the machine and starts the shot, as the vendor app "
            + "does. The recipes stored on the machine are not touched."
    }

    /// Why mode 3 is missing rather than half-built.
    ///
    /// A free-curve editor is a drawing surface over 128 points, three of whose
    /// four columns we can only partly account for: `rflow` has no vendor
    /// comment and no scaling, point times reach no register at all, and the
    /// flow columns are written to an address nobody has explained. Shipping a
    /// canvas over that would make the app look more finished and be less
    /// truthful — a guessed value is worse than an absent one.
    static let freeCurveOmissionReason = "This editor opens stage-based curves only."

    // MARK: Stages

    var canAddStage: Bool { recipe.stages.count < BrewCurveLayout.maxStages }

    /// The stage the chart and the rows are both pointed at.
    ///
    /// Lives on the model rather than in either view because both of them read
    /// and write it: tapping a segment selects a row, and tapping a row
    /// highlights a segment. Held as an index for the same reason the row list
    /// is indexed — a `BrewStage` has no natural identity, and two identical
    /// stages really are interchangeable.
    ///
    /// - Note: an index is only meaningful against the current stage list, so
    ///   every mutation below re-derives it. Nothing here may leave it pointing
    ///   past the end.
    var selectedStage: Int? = 0

    func selectStage(_ index: Int) { selectedStage = index }

    func addStage() {
        guard canAddStage else { return }
        // Seeded from the last stage rather than from zero: a new stage in the
        // middle of a recipe is nearly always a variation on the one before it,
        // and a 0-second 0-bar stage is never what anyone wanted.
        recipe.stages.append(recipe.stages.last ?? BrewStage(time: 10, bar: 9, flow: 2))
        // Select it: in basic mode the rows are an inspector for the selection,
        // so a new stage that arrived unselected would appear as a summary line
        // with no way to tell it had been added ready to edit.
        selectedStage = recipe.stages.count - 1
    }

    func removeStages(at offsets: IndexSet) {
        recipe.stages.remove(atOffsets: offsets)
        clampSelection()
    }

    func moveStages(from source: IndexSet, to destination: Int) {
        // Follow the moved stage rather than the position. Dragging the stage
        // you are editing and finding you are now editing a different one is the
        // kind of small betrayal that makes a list feel untrustworthy.
        //
        // Tracked by applying the *same* permutation to an array of the old
        // indices and asking where the selected one landed, rather than by
        // reimplementing `move(fromOffsets:toOffset:)`'s index arithmetic. The
        // arithmetic is easy to get subtly wrong for a multi-element move and
        // there is no app-side test target to catch it; this cannot disagree
        // with the move it is tracking, because it *is* the move.
        var order = Array(recipe.stages.indices)
        order.move(fromOffsets: source, toOffset: destination)
        recipe.stages.move(fromOffsets: source, toOffset: destination)
        selectedStage = selectedStage.flatMap { order.firstIndex(of: $0) }
        clampSelection()
    }

    /// Keep ``selectedStage`` inside the list, or drop it if the list is empty.
    private func clampSelection() {
        guard !recipe.stages.isEmpty else {
            selectedStage = nil
            return
        }
        if let current = selectedStage {
            selectedStage = min(max(current, 0), recipe.stages.count - 1)
        }
    }

    // MARK: Import / export

    func export() {
        importError = nil
        let safeName = recipe.name.isEmpty ? "curve" : recipe.name
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(safeName.replacingOccurrences(of: "/", with: "-")).json")
        do {
            try BrewCurveIO.json(.slot(recipe)).write(to: file)
            exportedFile = ExportedFile(url: file)
        } catch {
            importError = "Export failed: \(error)"
        }
    }

    /// Import a curve from a file the user picked.
    ///
    /// A free curve imports successfully and is then *rejected by this screen*,
    /// with its own message: the file was fine, we just have nothing to show it
    /// in. Reporting that as a parse error would send someone looking for a
    /// problem in their file that is not there.
    func importCurve(from url: URL) {
        importError = nil
        let needsScope = url.startAccessingSecurityScopedResource()
        defer { if needsScope { url.stopAccessingSecurityScopedResource() } }
        do {
            switch try BrewCurveIO.decodeJSON(try Data(contentsOf: url)) {
            case .slot(let imported):
                recipe = imported
            case .free:
                importError = "That is a free / hand-drawn curve. " + Self.freeCurveOmissionReason
            }
        } catch let error as CurveDocumentError {
            importError = Self.describe(error)
        } catch {
            importError = "Could not read that file: \(error.localizedDescription)"
        }
    }

    private static func describe(_ error: CurveDocumentError) -> String {
        switch error {
        case .unsupportedVersion(let found, let supported):
            "That file is schema version \(found); this build understands up to \(supported). "
                + "It is not read partially, because a version bump means a key changed meaning."
        case .unknownMode(let mode):
            "Unknown curve mode \(mode) — expected 1, 2 or 3."
        case .fieldOutOfRange(let field, let value):
            "\(field) is \(value), which is outside the range this format allows."
        case .missingSection(let section):
            "The file's mode says it should have a \"\(section)\" section, and it does not."
        }
    }
}

extension SlotRecipe {

    /// A plausible starting point, not a recommendation.
    ///
    /// A pre-infusion stage and a main stage — the shape of nearly every
    /// pressure profile — with numbers that are ordinary rather than tuned. The
    /// app has never seen a Lita run, so it is in no position to suggest a
    /// recipe; this exists so the editor opens on something editable instead of
    /// a blank form.
    static let starter = SlotRecipe(
        name: "New curve",
        slot: .key1,
        mode: .constantPressure,
        displayMode: .flowVariablePressure,
        brewByWeight: false,
        variableSpeed: true,
        directExtraction: false,
        water: 36,
        weight: 0,
        flow: 4.0,
        autoLinkOpen: 0,
        stages: [
            BrewStage(time: 8, bar: 3.0, flow: 4.0, awaitTime: 2, priority: .pressure),
            BrewStage(time: 22, bar: 9.0, flow: 2.0, awaitTime: 0, priority: .pressure),
        ])
}
