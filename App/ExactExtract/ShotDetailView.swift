import ExactExtractStore
import SwiftUI

/// One shot: what went into it, and how it turned out.
///
/// Everything here is entered **after** the fact, which is why the store has
/// `setPreparation` and `setRating` as separate updates rather than a whole-row
/// save. The machine can start a shot before anyone has told the app which bag
/// they just ground, and you cannot rate a coffee you have not drunk yet.
///
/// The measurements at the top are read-only. Nothing on this screen edits what
/// the machine or the scale recorded — those are observations, and a UI that
/// let you type over them would turn the archive into a diary.
struct ShotDetailView: View {

    let summary: ShotSummary
    let store: ShotStore?

    /// Called after a save so the history list can pick up the new bean name,
    /// dose or score without re-opening.
    var onChange: () -> Void = {}

    @Environment(\.dismiss) private var dismiss

    @State private var beans: [BeanRecord] = []
    @State private var beanID: Int64?
    @State private var dose: Double?
    @State private var grind = GrindSetting()
    @State private var rating = ShotRating()

    /// The full shot, samples included — loaded once for ``ShotChart``. Kept
    /// separate from the fields above: those are edited independently by
    /// `savePreparation`/`saveRating`, and re-fetching the whole shot on every
    /// keystroke just to redraw a chart that has not changed would be wasted
    /// work.
    @State private var recordedShot: RecordedShot?

    @State private var lastPreparation: Preparation?
    @State private var editingField: RecallField?
    @State private var choosingBean = false
    @State private var saveError: String?
    @State private var loaded = false

    /// What "same as last time" would apply.
    private struct Preparation: Equatable {
        var beanID: Int64?
        var dose: Double?
        var grind: GrindSetting
        var beanName: String?
    }

    var body: some View {
        NavigationStack {
            Form {
                chartSection
                measurements
                preparation
                ratingSection
                if let saveError {
                    Section { Text(saveError).font(.caption).foregroundStyle(.red) }
                }
            }
            .navigationTitle(summary.startedAt.formatted(date: .abbreviated, time: .shortened))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .task { await load() }
            .sheet(item: $editingField) { field in
                keypad(for: field)
            }
            .sheet(isPresented: $choosingBean) {
                BeanPickerView(beans: beans, selection: $beanID)
            }
        }
    }

    // MARK: The chart

    /// The chart over this shot's samples, at the top of the screen per
    /// this is the review-afterwards view the archive never had.
    private var chartSection: some View {
        Section {
            Group {
                if let recordedShot {
                    ShotChart(shot: recordedShot)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                }
            }
            .card()
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    // MARK: What was measured

    private var measurements: some View {
        Section("Measured") {
            // Wall-clock is named as such rather than shown as "time".
            if let duration = summary.wallClockDuration {
                LabeledContent("Wall-clock time", value: String(format: "%.1f s", duration))
            }
            yieldRow
            if let peak = summary.peakPressure {
                LabeledContent("Peak pressure", value: String(format: "%.1f bar", peak))
            }
            if let dose, let yield = summary.finalScaleWeight ?? summary.finalWeight, dose > 0 {
                LabeledContent("Ratio", value: String(format: "1:%.1f", yield / dose))
            }
        }
    }

    /// The two yields, reconciled rather than listed side by side with no
    /// comment.
    ///
    /// The scale is the one peripheral in this project that has actually been
    /// verified against a real radio (`docs/11` §3), so it is the
    /// number that gets to be primary and large. The machine's own `tweight`
    /// — decoded with scaling flags that are still unverified — is a
    /// cross-check underneath it, and when the two disagree that disagreement
    /// is shown rather than smoothed away: it is a fact about the shot, per
    /// , not an error in one of the readings.
    @ViewBuilder
    private var yieldRow: some View {
        if let scaleWeight = summary.finalScaleWeight {
            VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
                Text("Yield (scale)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(String(format: "%.1f g", scaleWeight))
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                if let machineWeight = summary.finalWeight {
                    let delta = machineWeight - scaleWeight
                    Text(
                        String(
                            format: "Machine reads %.1f g (%@%.1f g) — cross-check, unreconciled",
                            machineWeight, delta >= 0 ? "+" : "", delta)
                    )
                    .font(.caption2)
                    .foregroundStyle(Theme.Role.uncertain)
                }
            }
            .padding(.vertical, Theme.Spacing.hairline)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(yieldAccessibilityLabel(scaleWeight: scaleWeight))
        } else if let machineWeight = summary.finalWeight {
            // No scale was connected for this shot — the machine's figure is
            // all there is, shown plainly rather than pretending to a
            // cross-check that never happened.
            VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
                LabeledContent("Yield (machine)", value: String(format: "%.1f g", machineWeight))
                Text("No scale recorded this shot, so this is the machine's own reading, not cross-checked.")
                    .provenanceNote()
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func yieldAccessibilityLabel(scaleWeight: Double) -> String {
        var text = String(format: "Yield, %.1f grams, from the scale.", scaleWeight)
        if let machineWeight = summary.finalWeight {
            let delta = machineWeight - scaleWeight
            text += String(
                format:
                    " Machine reads %.1f grams, a %.1f gram %@, cross-check only, not reconciled.",
                machineWeight, abs(delta), delta >= 0 ? "difference higher" : "difference lower")
        }
        return text
    }

    // MARK: What went in

    private var preparation: some View {
        Section {
            // One tap for the overwhelmingly common case. If this took three
            // taps the data would not get entered, and an archive with no
            // inputs is exactly the state the bean, dose and rating schema left us in.
            if let last = lastPreparation, !matches(last) {
                Button {
                    beanID = last.beanID
                    dose = last.dose
                    grind = last.grind
                    Task { await savePreparation() }
                } label: {
                    Label(sameAsLastTimeTitle(last), systemImage: "arrow.uturn.backward")
                }
            }

            // A sheet with photos rather than a Picker's list of names: you
            // recognise a bag by its label, not by recalling what it is called.
            Button {
                choosingBean = true
            } label: {
                HStack(spacing: 12) {
                    BeanThumbnail(thumbnail: selectedBean?.thumbnail, size: 36)
                    LabeledContent("Coffee", value: selectedBean?.name ?? "None")
                }
            }
            .foregroundStyle(.primary)
            .onChange(of: beanID) { _, _ in
                guard loaded else { return }
                Task { await savePreparation() }
            }

            Button {
                editingField = .dose
            } label: {
                LabeledContent("Dose", value: dose.map { String(format: "%.1f g", $0) } ?? "—")
            }
            .foregroundStyle(.primary)

            Button {
                editingField = .grind
            } label: {
                LabeledContent(
                    "Grind", value: grind.value.map { String(format: "%.1f", $0) } ?? "—")
            }
            .foregroundStyle(.primary)

            TextField("Grind note (optional)", text: grindLabelBinding)
                .onSubmit { Task { await savePreparation() } }
        } header: {
            Text("Preparation")
        } footer: {
            Text("A grind note is whatever you call the setting — \"2.5 turns\", \"just past the mark\".")
        }
    }

    private var selectedBean: BeanRecord? {
        beans.first { $0.id == beanID }
    }

    private var grindLabelBinding: Binding<String> {
        Binding(
            get: { grind.label ?? "" },
            set: { grind.label = $0.isEmpty ? nil : $0 })
    }

    private func sameAsLastTimeTitle(_ last: Preparation) -> String {
        var parts: [String] = []
        if let name = last.beanName { parts.append(name) }
        if let dose = last.dose { parts.append(String(format: "%.1f g", dose)) }
        if let value = last.grind.value { parts.append(String(format: "grind %.1f", value)) }
        return parts.isEmpty ? "Same as last time" : "Same as last time — \(parts.joined(separator: ", "))"
    }

    private func matches(_ preparation: Preparation) -> Bool {
        beanID == preparation.beanID && dose == preparation.dose
            && grind.value == preparation.grind.value
    }

    // MARK: How it turned out

    private var ratingSection: some View {
        Section {
            OverallScoreControl(value: $rating.overall)
            DeviationAxisControl(
                title: "Acidity", negativeLabel: "Flat", positiveLabel: "Sour",
                value: $rating.acidity)
            DeviationAxisControl(
                title: "Bitterness", negativeLabel: "Hollow", positiveLabel: "Harsh",
                value: $rating.bitterness)
            DeviationAxisControl(
                title: "Sweetness", negativeLabel: "Lacking", positiveLabel: "Cloying",
                value: $rating.sweetness)
            DeviationAxisControl(
                title: "Body", negativeLabel: "Watery", positiveLabel: "Muddy",
                value: $rating.body)
        } header: {
            Text("Taste")
        } footer: {
            // Stated once here as well as being built into the control,
            // because this is the sentence that makes the whole archive worth
            // fitting against.
            Text(
                "Each axis is how far off the shot was, not how much of it there was. "
                    + "The middle means it was right.")
        }
        .onChange(of: rating) { _, _ in
            guard loaded else { return }
            Task { await saveRating() }
        }
    }

    // MARK: Keypad

    @ViewBuilder
    private func keypad(for field: RecallField) -> some View {
        switch field {
        case .dose:
            NumericKeypad(
                field: .dose, title: "Dose", unit: "g", range: 5...30, decimals: 1,
                initial: dose
            ) { value in
                dose = value
                Task { await savePreparation() }
            }
        case .grind:
            NumericKeypad(
                field: .grind, title: "Grind", unit: "", range: 0...100, decimals: 1,
                initial: grind.value
            ) { value in
                grind.value = value
                Task { await savePreparation() }
            }
        case .targetWeight:
            // Not presented here. This screen edits what a shot *was* — its
            // dose and grind — and target weight is a live brewing setting that
            // belongs to the control panel, not to a record of a finished shot.
            // Spelled out rather than folded into a `default`, so that adding
            // another recall field forces this decision again instead of
            // silently rendering nothing.
            EmptyView()
        }
    }

    // MARK: Store

    private func load() async {
        guard let store, !loaded else { return }
        do {
            beans = try await store.beans()
            if let shot = try await store.shot(id: summary.id) {
                beanID = shot.beanID
                dose = shot.dose
                grind = shot.grind
                rating = shot.rating
                recordedShot = shot
            }
            lastPreparation = try await mostRecentPreparation(store: store)
        } catch {
            saveError = String(describing: error)
        }
        // Set last so the `onChange` handlers above do not fire a save for the
        // values we just loaded.
        loaded = true
    }

    /// The most recent *other* shot that has any preparation recorded.
    ///
    /// Walks back through recent summaries rather than taking the immediately
    /// previous shot: the previous one is often itself unlabelled, and a
    /// "same as last time" that offers nothing is worse than one that reaches
    /// back to the last time you actually said.
    private func mostRecentPreparation(store: ShotStore) async throws -> Preparation? {
        let recent = try await store.summaries(limit: 25)
        for candidate in recent where candidate.id != summary.id {
            guard candidate.beanID != nil || candidate.dose != nil else { continue }
            guard let shot = try await store.shot(id: candidate.id) else { continue }
            guard shot.beanID != nil || shot.dose != nil || !shot.grind.isEmpty else { continue }
            return Preparation(
                beanID: shot.beanID, dose: shot.dose, grind: shot.grind,
                beanName: candidate.beanName)
        }
        return nil
    }

    private func savePreparation() async {
        guard let store else { return }
        do {
            try await store.setPreparation(
                beanID: beanID, dose: dose, grind: grind, for: summary.id)
            saveError = nil
            onChange()
        } catch {
            saveError = String(describing: error)
        }
    }

    private func saveRating() async {
        guard let store else { return }
        do {
            try await store.setRating(rating, for: summary.id)
            saveError = nil
            onChange()
        } catch {
            saveError = String(describing: error)
        }
    }
}

extension RecallField: Identifiable {
    var id: String { rawValue }
}
