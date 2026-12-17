import Charts
import ExactExtractCore
import ExactExtractStore
import SwiftUI

/// A finished free run as the profile it would be saved as: the
/// stages fitted to what the operator held, and both targets the run measured.
///
/// Owner, 2026-10-03: save the pumped volume always, and the weight in the cup
/// whenever a scale recorded it. A weight that came over the iPad's own scale
/// link is kept too; only a replay needs the machine to see the scale.
struct FreeRunDraft: Identifiable {
    let id = UUID()
    let trace: FreeRunTrace
    let fit: FreeRunFit

    var name: String
    var beanID: Int64?
    var dose: Double?
    /// The machine's pumped count at the end of the run, ml (register 7).
    var water: Int
    /// In the cup, g, or `nil` when no scale recorded the run.
    var weight: Int?
    /// What the profile is saved to stop on. A replay picks again
    /// (``ReplayTarget``).
    var byWeight: Bool

    /// `nil` while the run is on, when it never left 0, or when the machine
    /// reported no pumped volume: a replay needs that to stop on.
    init?(trace: FreeRunTrace?, pumpedMl: Double?, weight: Double?, name: String) {
        guard let trace, trace.endClock != nil, let fit = FreeRunFit(trace: trace),
            let water = Self.whole(pumpedMl)
        else { return nil }
        self.trace = trace
        self.fit = fit
        self.name = name
        self.water = water
        self.weight = Self.whole(weight)
        byWeight = self.weight != nil
    }

    var profile: ProfileRecord {
        ProfileRecord(
            recipe: fit.recipe(name: name, water: water, weight: weight, byWeight: byWeight),
            beanID: beanID, dose: dose, freeRun: trace)
    }

    /// How the stages compare with the run, in a sentence.
    var summary: String {
        let unit = trace.priority.unit
        let count = fit.stages.count == 1 ? "1 stage" : "\(fit.stages.count) stages"
        // The wait at 0 before the first move is the first stage, so the
        // sentence says so rather than where the moves start.
        let start = fit.leadIn > 0 ? String(format: ", opening with %d s at 0 %@", fit.leadIn, unit) : ""
        let closeness =
            fit.worstError <= FreeRunFit.defaultTolerance
            ? String(format: "Within %.1f %@ of what you held.", FreeRunFit.defaultTolerance, unit)
            : String(
                format: "A profile holds %d stages, so this is up to %.1f %@ off what you held.",
                BrewCurveLayout.maxStages, fit.worstError, unit)
        // A profiled run holds its last stage until the target, so a replay
        // that pumps less than the original keeps going at this.
        let hold = fit.steps.last.map {
            String(format: " The last stage holds %.1f %@ until the target.", $0.value, unit)
        } ?? ""
        return "\(count), \(fit.duration) s\(start). \(closeness)\(hold)"
    }

    /// A positive whole number, or `nil`: a zero target ends a shot at once
    ///.
    private static func whole(_ value: Double?) -> Int? {
        guard let value, value.isFinite, value.rounded() >= 1 else { return nil }
        return Int(value.rounded())
    }
}

/// Save a free run as a profile, with its coffee and dose, and arm it.
struct SaveFreeRunSheet: View {
    let library: ProfileLibrary
    @State var draft: FreeRunDraft
    var saved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var pickingBean = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    FreeRunFitChart(trace: draft.trace, fit: draft.fit)
                        .frame(height: 220)
                } footer: {
                    Text(draft.summary)
                }
                Section("Profile") {
                    TextField("Name", text: $draft.name)
                    Button {
                        pickingBean = true
                    } label: {
                        LabeledContent(
                            "Coffee",
                            value: library.beans.first { $0.id == draft.beanID }?.name ?? "None")
                    }
                    LabeledContent("Dose") {
                        TextField("g", value: $draft.dose, format: .number)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 100)
                        Text("g").foregroundStyle(.secondary)
                    }
                }
                targets
                if let error = library.lastError {
                    Text(error).foregroundStyle(.red)
                }
            }
            .navigationTitle("Save as profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            if let profile = await library.save(draft.profile) {
                                library.arm(profile)
                                saved()
                                dismiss()
                            }
                            saving = false
                        }
                    }
                    .disabled(saving || draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .sheet(isPresented: $pickingBean) {
                BeanPickerView(
                    beans: library.beans, selection: $draft.beanID,
                    addBean: { await library.addBean($0) }, store: library.shotStore)
            }
        }
    }

    private var targets: some View {
        Section {
            Stepper(value: $draft.water, in: RecipeOverrides.yieldRange(byWeight: false)) {
                LabeledContent("Pumped", value: "\(draft.water) ml")
            }
            if let weight = draft.weight {
                Stepper(
                    value: Binding(get: { weight }, set: { draft.weight = $0 }),
                    in: RecipeOverrides.yieldRange(byWeight: true)
                ) {
                    LabeledContent("In the cup", value: "\(weight) g")
                }
                Picker("Stops at", selection: $draft.byWeight) {
                    Text("Weight").tag(true)
                    Text("Volume").tag(false)
                }
                .pickerStyle(.segmented)
            }
        } header: {
            Text("Where a replay stops")
        } footer: {
            Text(
                draft.weight == nil
                    ? "No scale recorded this run, so a replay stops on the volume pumped."
                    : "Both are kept, and a replay stops where you pick here. Weight needs the machine to see the scale; without it, the replay stops on volume. You can switch it on the Yield tile before Start.")
        }
    }
}

/// What the operator held, dashed, and the stages that replay it, solid, on
/// the run's clock.
struct FreeRunFitChart: View {
    let trace: FreeRunTrace
    let fit: FreeRunFit

    private var color: Color { trace.priority == .flow ? .blue : .green }

    var body: some View {
        let held = trace.points + (trace.endClock.map { end in
            trace.points.last.map { [.init(clock: end, value: $0.value)] } ?? []
        } ?? [])
        Chart {
            ForEach(Array(held.enumerated()), id: \.offset) { item in
                LineMark(
                    x: .value("Time", item.element.clock),
                    y: .value(trace.priority.title, item.element.value),
                    series: .value("Series", "held"))
                .interpolationMethod(.stepEnd)
                .foregroundStyle(color.opacity(0.5))
                .lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 4]))
            }
            ForEach(Array(fit.steps.enumerated()), id: \.offset) { item in
                LineMark(
                    x: .value("Time", item.element.clock),
                    y: .value(trace.priority.title, item.element.value),
                    series: .value("Series", "stages"))
                .interpolationMethod(.stepEnd)
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 3))
            }
        }
        .chartYScale(domain: 0...FreeRunPriority.fullScale)
        .chartXAxisLabel("seconds")
        .chartYAxisLabel(trace.priority.unit)
        .accessibilityLabel("The run's setpoint and the \(fit.stages.count) stages fitted to it")
    }
}
