import ExactExtractCore
import SwiftUI
import UniformTypeIdentifiers

/// The brew-curve editor.
///
/// Follows `ControlPanel`'s rule: **what we cannot do is shown, not hidden, with
/// its reason.** Upload sits at the top of this screen as a locked row quoting
/// the safety gate's own refusal, rather than as a greyed-out button that reads
/// like a feature nobody finished. Free / hand-drawn curves get the same
/// treatment at the bottom.
///
/// Two modes. **Basic** is the fields a person tuning a shot actually reaches
/// for. **Advanced** adds the vendor's own flags, the raw priority values,
/// exactly what will be written to which register, and what the encoding will
/// throw away. Advanced is not a power-user toy here: this is a
/// protocol-exploration app, and the register preview is often the point.
struct CurveEditorView: View {

    @State private var model: CurveEditorModel

    /// The model is injectable so the screenshot harness can photograph the
    /// Advanced tab, which synthetic taps cannot reach (see the note on
    /// ``CurveEditorForm``). The app always takes the default.
    init(model: CurveEditorModel = CurveEditorModel()) {
        _model = State(initialValue: model)
    }

    var body: some View { CurveEditorForm(model: model) }
}

/// The curve editor without its own navigation chrome, for a screen that
/// already has one: the profile editor's right-hand pane.
struct CurveEditorPane: View {
    let model: CurveEditorModel
    var body: some View { CurveEditorForm(model: model, embedded: true) }
}

/// The editor proper.
///
/// Split from the owner above so it can take the model as `@Bindable`, the way
/// `ControlPanel` does — the documented shape for handing an `@Observable` to a
/// view that writes back to it, rather than deriving bindings from `@State`.
///
/// - Note: this screen's segmented control did not respond to synthetic taps in
///   the simulator before the split, and the simulator tooling died before it
///   could be re-driven afterwards, so **whether the split fixed that or the
///   taps were simply landing off-target is unverified**. It is the right shape
///   either way. Someone should drive this screen by hand once.
private struct CurveEditorForm: View {

    @Bindable var model: CurveEditorModel
    /// Inside another screen: no NavigationStack, no Done, no import/export.
    var embedded = false
    @State private var importing = false

    /// Set only when the *chart* changes the selection, so the form scrolls the
    /// matching row into view. A selection made by tapping a row must not make
    /// the list move under the finger that made it, which is why this is a
    /// separate signal and not an observer on the selection itself.
    @State private var scrollTarget: Int?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if embedded {
            form.safeAreaInset(edge: .bottom) { modePicker }
        } else {
            NavigationStack { standalone }
        }
    }

    private var standalone: some View {
        form
            .navigationTitle("Brew curve")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Export JSON…") { model.export() }
                        Button("Import JSON…") { importing = true }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { modePicker }
            .sheet(item: $model.exportedFile) { ShareSheet(url: $0.url) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                if case .success(let url) = result { model.importCurve(from: url) }
            }
    }

    private var form: some View {
            ScrollViewReader { scroll in
                Form {
                    uploadUnavailable
                    if let importError = model.importError { errorRow(importError) }
                    // Variable pressure draws nothing: no preview rather than
                    // a guessed one, and no note about it either.
                    if model.noPreviewReason == nil { planSection }
                    identity
                    // The profile editor sets the target beside the dose; one
                    // control for it, not two (owner).
                    if !embedded { targetSection }
                    stagesSection
                    if model.showsAdvanced {
                        advancedSection
                        if model.noPreviewReason == nil { wirePreview }
                        // Empty here would read "nothing is lost" about a
                        // recipe that was never put through the codec.
                        if model.noPreviewReason == nil { lostSection }
                    }
                    caveats
                }
                .onChange(of: scrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation { scroll.scrollTo(Self.rowAnchor(target), anchor: .center) }
                    // Cleared so selecting the same segment twice scrolls twice;
                    // the guard above absorbs the re-entrant nil.
                    scrollTarget = nil
                }
            }
    }

    private static func rowAnchor(_ index: Int) -> String { "stage-\(index)" }

    // MARK: The curve

    /// The shape of the recipe, above the numbers that make it.
    ///
    /// Second on the screen and not first: the upload refusal keeps the top,
    /// because what this screen will not do is still the first thing it should
    /// say. Everything below this section — name, target, stages — is detail
    /// about the thing drawn here.
    private var planSection: some View {
        Section {
            if let reason = model.noPreviewReason {
                Text(reason).provenanceNote()
            } else {
                CurvePlanChart(
                    authored: model.recipe,
                    transmitted: model.transmittedRecipe,
                    lost: model.lostFields,
                    selection: $model.selectedStage,
                    onSelectFromChart: { scrollTarget = $0 })
            }
        } header: {
            Text("Curve")
        }
    }

    // MARK: Basic / advanced

    private var modePicker: some View {
        Picker("Detail", selection: $model.showsAdvanced) {
            Text("Basic").tag(false)
            Text("Advanced").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: Upload

    /// What Start shot will do with this curve, said first and said plainly
    ///. The screen itself sends nothing.
    private var uploadUnavailable: some View {
        Section {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: model.runsOnStart ? "play.circle.fill" : "lock.fill")
                    .foregroundStyle(model.runsOnStart ? .green : .orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.runsOnStart ? "Runs on Start" : "Start will refuse this")
                        .font(.subheadline.weight(.semibold))
                    Text(model.startShotNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func errorRow(_ text: String) -> some View {
        Section {
            Label(text, systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    // MARK: Identity

    private var identity: some View {
        Section("Recipe") {
            TextField("Name", text: $model.recipe.name)
            // The slot ("shortcut key") picker was here. Start always uploads to
            // slot 1 whatever it says, so offering keys 1-4 misled
            //. Advanced keeps it, for a JSON file's `key_num`.
            if model.showsAdvanced {
                Picker("Shortcut key (file only)", selection: $model.recipe.slot) {
                    ForEach(BrewSlot.allCases, id: \.self) { slot in
                        Text("Key \(slot.rawValue)").tag(slot)
                    }
                }
            }
            // The vendor's hanzi are kept in advanced mode and dropped in basic.
            // In advanced they are load-bearing: this is a
            // protocol-exploration app, and 恒压/变压 are what you grep
            // the official app for. In basic they are vendor implementation detail
            // sitting in the path of someone tuning a shot, who has no use for
            // the vendor's terms and cannot be assumed to read them.
            Picker("Pressure", selection: $model.recipe.mode) {
                Text(model.showsAdvanced ? "Constant (恒压)" : "Constant")
                    .tag(CurveMode.constantPressure)
                Text(model.showsAdvanced ? "Variable (变压)" : "Variable")
                    .tag(CurveMode.variablePressure)
                // Mode 3 is deliberately absent — see `freeCurveNote`. Offering
                // it here and then failing would be worse than not offering it.
            }
            if model.showsAdvanced {
                Text(
                    "Constant-pressure stages carry a bar target. Variable-pressure stages omit "
                        + "it entirely, and drop their priority setting with it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Exit condition

    /// The recipe-wide exit condition.
    ///
    /// Its own section, with its own explanation, because this is where the Lita
    /// differs most from the DE1 model the rest of the editor borrows: a DE1
    /// frame exits on time *or* volume *or* weight, per frame. A Lita stage
    /// exits on time only, and volume/weight is one recipe-wide setting — and
    /// the encoding permits exactly one of the two, never both.
    private var targetSection: some View {
        Section("Stops at") {
            Toggle("Brew by weight (needs a scale)", isOn: $model.recipe.brewByWeight)
            if model.recipe.brewByWeight {
                Stepper(
                    "Weight: \(model.recipe.weight) g",
                    value: $model.recipe.weight, in: CurveLimits.weight, step: 1)
            } else {
                Stepper(
                    "Volume: \(model.recipe.water) ml",
                    value: $model.recipe.water, in: CurveLimits.water, step: 1)
            }
            Text("The machine takes one of the two.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Stages

    private var stagesSection: some View {
        Section {
            if model.recipe.directExtraction {
                // Authoring stages that will not be encoded is a trap, so they
                // are replaced rather than left visible-but-ignored.
                Label(
                    "Direct extraction replaces every stage with a single flow-only record. "
                        + "Turn it off in Advanced to edit stages.",
                    systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                // Indexed rather than identified by value. A `BrewStage` has no
                // natural id, and two stages with the same numbers really are
                // interchangeable — but identifying by hash would change a row's
                // identity on every slider tick, tearing down the row mid-drag.
                // `Array(indices)` and not `indices`: the bare `Range<Int>`
                // overload of `ForEach` is the *constant*-range one, which does
                // not support `onDelete`/`onMove` and complains at runtime when
                // the count changes — which is the whole point of this list.
                ForEach(Array(model.recipe.stages.indices), id: \.self) { index in
                    StageRow(
                        stage: $model.recipe.stages[index],
                        mode: model.recipe.mode,
                        variableSpeed: model.recipe.variableSpeed,
                        index: index,
                        isLast: index == model.recipe.stages.count - 1,
                        isSelected: model.selectedStage == index,
                        // Advanced keeps every stage open. The register preview
                        // below is only readable next to the fields that produced
                        // it, and someone cross-reading the wire wants the whole
                        // recipe visible at once, not one stage at a time.
                        isExpanded: model.showsAdvanced || model.selectedStage == index,
                        onSelect: { model.selectStage(index) })
                        .id(Self.rowAnchor(index))
                }
                .onDelete { model.removeStages(at: $0) }
                .onMove { model.moveStages(from: $0, to: $1) }

                Button("Add stage", systemImage: "plus") { model.addStage() }
                    .disabled(!model.canAddStage)
            }
        } header: {
            HStack {
                Text("Stages")
                Spacer()
                Text("\(model.recipe.stages.count) / \(BrewCurveLayout.maxStages)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text(
                "Each stage runs for its time, then the machine waits before the next one. "
                    + "The whole recipe ends on the target above — \(model.recipe.exitConditionSummary). "
                    + "A wait set on the final stage is discarded by the machine's own encoder.")
        }
    }

    // MARK: Advanced

    private var advancedSection: some View {
        Section {
            Toggle("Variable speed (变速)", isOn: $model.recipe.variableSpeed)
            if !model.recipe.variableSpeed {
                Text("Off: every stage is sent the recipe flow below, not its own.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Toggle("Direct extraction (直萃)", isOn: $model.recipe.directExtraction)
            LabeledContent("Recipe flow") {
                Text(String(format: "%.1f", model.recipe.flow) + " ml/s")
                    .monospacedDigit()
            }
            Slider(value: $model.recipe.flow, in: CurveLimits.flow, step: 0.1)
            Stepper(
                "Linked accessory: \(model.recipe.autoLinkOpen)",
                value: $model.recipe.autoLinkOpen, in: 0...255)
        } header: {
            Text("Vendor flags")
        } footer: {
            // Named in the vendor's own terms so anyone cross-reading
            // `tools/curve_codec.py` can follow.
            Text(
                "These are the vendor app's own switches, under their own names. "
                    + "“Linked accessory” (是否联动) is "
                    + "carried verbatim; its meaning is unmapped.")
        }
    }

    /// Exactly what would go on the wire, for the recipes that get a preview
    /// (``CurveEditorModel/noPreviewReason``).
    ///
    /// The most useful thing on this screen for the actual job this app exists
    /// to do. A frame whose declared quantity disagrees with its payload is
    /// marked, because the machine drops it without a word and that should be
    /// visible rather than buried in a doc.
    private var wirePreview: some View {
        Section {
            switch model.encoded {
            case .success(let ops)?:
                ForEach(Array(ops.enumerated()), id: \.offset) { _, op in
                    OperationRow(operation: op)
                }
            case .failure(let error)?:
                Label(String(describing: error), systemImage: "xmark.octagon")
                    .font(.caption)
                    .foregroundStyle(.red)
            case nil:
                Text(model.noPreviewReason ?? "").provenanceNote()
            }
        } header: {
            Text("Registers")
        } footer: {
            if model.noPreviewReason == nil {
                Text(
                    "Register-level, before Modbus framing. This is what "
                        + "tools/curve_codec.py produces for the same recipe; the two are pinned to "
                        + "the same vectors so they cannot drift.")
            }
        }
    }

    /// What the encoding throws away.
    private var lostSection: some View {
        Section {
            if model.lostFields.isEmpty {
                Text("Nothing — every field you set survives the encoding.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.lostFields, id: \.self) { field in
                    Label(Self.describe(field), systemImage: "arrow.down.left.arrow.up.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Lost on the wire")
        } footer: {
            Text(
                "Computed by encoding this recipe and decoding the result, not by describing "
                    + "the rules — so it cannot claim a field survives that the codec drops.")
        }
    }

    private static func describe(_ field: LostCurveField) -> String {
        switch field {
        case .stagePriority(let index):
            "Stage \(index + 1): priority is not stored at all in variable-pressure mode, so it "
                + "cannot be read back."
        case .pressureTarget(let index):
            "Stage \(index + 1): flow priority zeroes its pressure target on the wire."
        case .flowTarget(let index):
            "Stage \(index + 1): pressure priority zeroes its flow target on the wire."
        case .perStageFlow:
            "Every stage's own flow — variable speed is off, so the recipe flow is sent instead."
        case .finalStageWait:
            "The final stage's wait, which the encoder forces to zero."
        case .pointTimes:
            "Free-curve point times, which reach no register."
        case .displayModeOutsideBlock:
            "The machine-UI mode, which lives in a register outside the curve slot and so is "
                + "not part of a block read back from the machine."
        }
    }

    // MARK: Caveats

    /// The open questions this recipe runs into.
    ///
    /// The list is filtered to the recipe, and that filtering was doing its job
    /// — it just was not enough. A *default* recipe legitimately runs into six
    /// of these, which rendered as a full screen of caveats between the user and
    /// the rest of the editor. A list nobody scrolls past is not more honest
    /// than a count they can open; it is less, because the six were being
    /// skipped wholesale.
    ///
    /// So basic mode collapses them to a row that states the number — the fact
    /// that matters at a glance, and the fact a reader can act on — and opens on
    /// a tap. Nothing is removed and nothing is put behind a mode switch: the
    /// count is louder than the wall was, because a number is read and a wall is
    /// scrolled past. Advanced still renders them flat, since someone in
    /// advanced mode is reading the caveats on purpose.
    ///
    /// The explanatory footer goes inside the disclosure in basic mode too. Left
    /// as a section footer it would be three permanently visible lines under a
    /// one-line summary, which is most of the problem back again.
    private var caveats: some View {
        Section {
            if model.showsAdvanced {
                caveatList
            } else {
                DisclosureGroup {
                    caveatList
                    Text(caveatFootnote).provenanceNote()
                } label: {
                    Label(
                        "\(model.uncertainties.count) open question"
                            + (model.uncertainties.count == 1 ? "" : "s"),
                        systemImage: "questionmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(Theme.Role.uncertain)
                }
            }
        } header: {
            Text("What we are not sure about")
        } footer: {
            if model.showsAdvanced { Text(caveatFootnote) }
        }
    }

    /// The list is filtered to the recipe on screen. A caveat list that says the
    /// same thing whatever you do is a list people stop reading.
    private var caveatFootnote: String {
        "Only the questions this recipe actually runs into. Each is still open."
    }

    private var caveatList: some View {
        ForEach(model.uncertainties) { item in
            VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
                Text(item.summary).font(.caption)
            }
        }
    }
}

// MARK: - Stage row

/// One stage. The controls shown depend on the mode, because a control that
/// edits a value the encoder will discard is worse than no control.
///
/// Since the curve-editor redesign a row is also an **inspector for the selected segment** rather
/// than a primary surface. Eighteen stages of steppers and sliders is not a list
/// anyone can hold in their head, and now that the chart above carries the shape,
/// the rows only have to carry the numbers for the one stage being worked on.
/// Collapsed rows keep their values on a single summary line, so the list still
/// reads as a recipe rather than as a set of drawers.
private struct StageRow: View {

    @Binding var stage: BrewStage
    let mode: CurveMode
    let variableSpeed: Bool
    let index: Int
    let isLast: Bool
    let isSelected: Bool
    let isExpanded: Bool
    let onSelect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            // A plain-styled Button rather than a tap gesture: it gets the
            // accessibility traits and the keyboard focus behaviour of a real
            // control, which a gesture on a `VStack` does not.
            Button(action: onSelect) {
                HStack {
                    Text("Stage \(index + 1)")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(isExpanded ? exitSummary : collapsedSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isExpanded ? "" : "Opens this stage for editing")

            if isExpanded { controls }
        }
        .padding(.vertical, Theme.Spacing.tight)
        .listRowBackground(isSelected ? Color.accentColor.opacity(0.10) : nil)
    }

    /// Everything a collapsed row has to stand in for, on one line.
    ///
    /// Values the encoder will drop are left out rather than shown small: a
    /// summary is read at a glance and cannot carry the "sent as 0" caveat the
    /// expanded slider carries, so a number that will not arrive has no business
    /// in it. The suppression rules here are the *encoder's* — including the one
    /// that applies in variable-pressure mode, where the priority register is
    /// zeroed but the flow target is suppressed on the way out all the same.
    private var collapsedSummary: String {
        var parts = ["\(stage.time) s"]
        if mode == .constantPressure, !stage.priority.suppressesPressureTarget {
            parts.append(String(format: "%.1f bar", stage.bar))
        }
        if variableSpeed, !stage.priority.suppressesFlowTarget {
            parts.append(String(format: "%.1f ml/s", stage.flow))
        }
        if !isLast, stage.awaitTime > 0 { parts.append("wait \(stage.awaitTime) s") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var controls: some View {
        Stepper("Time: \(stage.time) s", value: $stage.time, in: CurveLimits.time)

        // Only in constant-pressure mode: variable-pressure stages carry no
        // bar register at all, so a pressure slider there would edit a
        // number that never leaves the phone.
        if mode == .constantPressure {
            targetSlider(
                title: "Pressure",
                value: $stage.bar,
                range: CurveLimits.bar,
                unit: "bar",
                suppressed: stage.priority.suppressesPressureTarget)
        }

        targetSlider(
            title: "Flow",
            value: $stage.flow,
            range: CurveLimits.flow,
            unit: "ml/s",
            suppressed: stage.priority.suppressesFlowTarget || !variableSpeed)

        if !isLast {
            Stepper(
                "Wait after: \(stage.awaitTime) s",
                value: $stage.awaitTime, in: CurveLimits.awaitTime)
        }

        if mode == .constantPressure {
            Picker("Targets", selection: $stage.priority) {
                Text("Pressure").tag(StageTargetPriority.pressure)
                Text("Flow").tag(StageTargetPriority.flow)
                if !stage.priority.isDocumented {
                    // 2 and 3 pass the vendor's own validation and suppress
                    // neither target, but nobody knows what they do. The
                    // segment appears only when the value is already set —
                    // so an imported file keeps its value and round-trips,
                    // and nobody picks one by accident. It has to appear
                    // even in basic mode: a `Picker` whose selection matches
                    // no tag renders blank and silently resets.
                    Text("\(stage.priority.rawValue) (undocumented)").tag(stage.priority)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    private var exitSummary: String {
        isLast ? "last — no wait" : stage.awaitTime == 0 ? "no wait" : "then wait \(stage.awaitTime) s"
    }

    /// A target slider that says when its value will be discarded.
    ///
    /// Dimmed and annotated rather than hidden: the value is still in the
    /// recipe, still exported, and still there if the user flips the priority
    /// back — hiding it would make it look deleted.
    private func targetSlider(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        unit: String,
        suppressed: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: "%.1f", value.wrappedValue) + " " + unit)
                    .font(.caption.monospacedDigit())
            }
            Slider(value: value, in: range, step: 0.1)
            if suppressed {
                Text("Sent as 0 — this stage does not target \(title.lowercased()).")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .opacity(suppressed ? 0.55 : 1)
    }
}

// MARK: - Operation row

/// One encoded write, in the terms the protocol doc uses.
private struct OperationRow: View {

    let operation: CurveWriteOperation

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(function)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                Text(String(format: "0x%04X", operation.address))
                    .font(.caption.monospaced())
                Spacer()
                Text(quantity)
                    .font(.caption2.monospaced())
                    .foregroundStyle(operation.isSelfConsistent ? Color.secondary : Color.orange)
            }
            Text(payload)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if !operation.isSelfConsistent {
                Text("declared quantity does not match the payload, so the machine discards it")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var function: String {
        switch operation {
        case .writeRegisters: "FC10"
        case .writeRegister: "FC06"
        case .writeCoil: "FC05"
        }
    }

    private var quantity: String {
        switch operation {
        case .writeRegisters(_, let declared, let registers):
            declared == registers.count
                ? "qty \(declared)" : "qty \(declared), \(registers.count) sent"
        case .writeRegister, .writeCoil: ""
        }
    }

    private var payload: String {
        switch operation {
        case .writeRegisters(_, _, let registers):
            registers.count > 12
                ? registers.prefix(12).map(String.init).joined(separator: " ")
                    + " … (\(registers.count))"
                : registers.map(String.init).joined(separator: " ")
        case .writeRegister(_, let value): String(value)
        case .writeCoil(_, let on): on ? "FF00 (pulse on)" : "0000 (pulse off)"
        }
    }
}

#Preview {
    CurveEditorView()
}
