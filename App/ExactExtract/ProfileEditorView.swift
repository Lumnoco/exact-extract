import ExactExtractCore
import ExactExtractStore
import SwiftUI

/// One profile being edited: its details, and its curve in the same
/// ``CurveEditorModel`` the curve editor has always used, so the stages, the
/// chart and the upload checks are the real ones and not a second copy.
@MainActor
@Observable
final class ProfileEditorModel {
    var draft: ProfileRecord
    let curve: CurveEditorModel
    /// The profile as it was opened, through the same curve model, so an
    /// untouched editor compares equal to it.
    private let original: ProfileRecord

    init(profile: ProfileRecord) {
        draft = profile
        curve = CurveEditorModel(recipe: profile.recipe)
        var opened = profile
        opened.recipe = curve.recipe
        original = opened
    }

    /// A new, unsaved profile starting from `recipe`, for `beanID` if given.
    convenience init(newFrom recipe: SlotRecipe, beanID: Int64? = nil) {
        var recipe = recipe
        if recipe.name.isEmpty || recipe.name == SlotRecipe.starter.name {
            recipe.name = "New profile"
        }
        self.init(profile: ProfileRecord(recipe: recipe, beanID: beanID))
    }

    /// The profile as it would be saved, curve pane included.
    var edited: ProfileRecord {
        var profile = draft
        profile.recipe = curve.recipe
        return profile
    }

    var isNew: Bool { draft.id == nil }

    /// Why the grind would not be accepted by the Milo, or nil.
    var grindProblem: String? {
        if let size = draft.grind.value, !ProfileRecord.miloGrindRange.contains(size) {
            return "The Milo's range is 0–600 µm."
        }
        if let rpm = draft.grindRPM, rpm < ProfileRecord.miloMinimumRPM {
            return "The Milo runs at 200 rpm or more; the vendor app raises anything lower."
        }
        return nil
    }
    /// A save stamps the profile as edited, and with sync on two devices
    /// saving the same untouched profile leave a stray copy. A new
    /// profile is always worth saving.
    var hasChanges: Bool { isNew || edited != original }

    var canSave: Bool {
        hasChanges && !curve.recipe.name.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

/// The profile editor.
///
/// iPad landscape is the primary device, so at regular width it is two panes:
/// what goes into the cup on the left, the curve on the right, both in view at
/// once. The old editor was a single tall form that on an iPad showed a small
/// chart above a long scroll. Compact width stacks them, with the
/// curve one tap away.
struct ProfileEditorView: View {

    @State var editor: ProfileEditorModel
    let library: ProfileLibrary
    /// Called with the profile as stored, after a successful save.
    var onSaved: (ProfileRecord) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var width
    @State private var pickingBean = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Group {
                if width == .regular {
                    HStack(spacing: 0) {
                        details
                            .frame(width: 420)
                        Divider()
                        CurveEditorPane(model: editor.curve)
                    }
                } else {
                    details
                }
            }
            .navigationTitle(editor.isNew ? "New profile" : "Edit profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(!editor.canSave || saving)
                }
            }
            .sheet(isPresented: $pickingBean) {
                BeanPickerView(
                    beans: library.beans, selection: $editor.draft.beanID,
                    addBean: { await library.addBean($0) }, store: library.shotStore)
            }
            // Beans are added in History → Beans, which writes the store without
            // telling the library; re-read on open so a bag added there can be
            // chosen here (bench, 2026-09-27: "No coffee in the library yet").
            .task { await library.reload() }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        if let saved = await library.save(editor.edited) {
            onSaved(saved)
            dismiss()
        }
    }

    // MARK: Details

    private var details: some View {
        let curve = Bindable(editor.curve)
        return Form {
            if let error = library.lastError {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            Section("Profile") {
                TextField("Name", text: curve.recipe.name)
                    .font(.title3.weight(.semibold))
            }
            coffeeSection
            Section {
                LabeledContent("Dose") {
                    TextField("g", value: $editor.draft.dose, format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 100)
                    Text("g").foregroundStyle(.secondary)
                }
                Picker("Stops at", selection: curve.recipe.brewByWeight) {
                    Text("Weight").tag(true)
                    Text("Volume").tag(false)
                }
                .pickerStyle(.segmented)
                if editor.curve.recipe.brewByWeight {
                    Stepper(value: curve.recipe.weight, in: 1...CurveLimits.weight.upperBound) {
                        LabeledContent("Yield", value: "\(editor.curve.recipe.weight) g")
                    }
                } else {
                    Stepper(value: curve.recipe.water, in: 1...CurveLimits.water.upperBound) {
                        LabeledContent("Water", value: "\(editor.curve.recipe.water) ml")
                    }
                }
                LabeledContent("Recipe", value: editor.edited.doseAndYield)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Dose and yield")
            } footer: {
                if editor.curve.recipe.brewByWeight {
                    Text("A weight shot needs the Bookoo linked to the machine: the machine stops it on the relayed weight, and Start refuses it otherwise.")
                }
            }
            grindSection
            Section("Notes") {
                TextField("What to taste for, what to change next", text: $editor.draft.notes, axis: .vertical)
                    .lineLimit(3...8)
            }
            if width != .regular {
                Section {
                    NavigationLink {
                        CurveEditorPane(model: editor.curve)
                            .navigationTitle("Curve")
                    } label: {
                        LabeledContent("Curve", value: editor.curve.summary)
                    }
                }
            }
        }
    }

    private var coffeeSection: some View {
        Section {
            Button {
                pickingBean = true
            } label: {
                HStack {
                    if let bean = selectedBean {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(bean.name).foregroundStyle(.primary)
                            Text([bean.roaster, bean.roastAge()].compactMap { $0?.isEmpty == false ? $0 : nil }
                                .joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(library.beans.isEmpty ? "Add a coffee" : "Choose a coffee")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
            }
        } header: {
            Text("Coffee")
        } footer: {
            if library.beans.isEmpty {
                Text("Add a bag in the coffee list, with its roast date.")
            }
        }
    }

    /// The Milo's **Linked** value for this profile: what it grinds at when the
    /// machine drives it (owner, 2026-09-27). Not a preset: the grinder has a
    /// few preset slots and profiles will outnumber them, so each profile
    /// carries its own size and speed.
    private var grindSection: some View {
        Section {
            LabeledContent("Grind size") {
                TextField("µm", value: $editor.draft.grind.value, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 100)
                Text("µm").foregroundStyle(.secondary)
            }
            LabeledContent("Speed") {
                TextField("rpm", value: $editor.draft.grindRPM, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 100)
                Text("rpm").foregroundStyle(.secondary)
            }
            if let problem = editor.grindProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Theme.Role.uncertain)
            }
        } header: {
            Text("Milo, linked value")
        } footer: {
            Text("What the Milo grinds at in Linked mode for this profile, and what each shot is filed under. Set on Milo sends it to the grinder.")
        }
    }

    private var selectedBean: BeanRecord? {
        guard let id = editor.draft.beanID else { return nil }
        return library.beans.first { $0.id == id }
    }
}
