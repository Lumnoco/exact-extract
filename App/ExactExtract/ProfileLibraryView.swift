import ExactExtractCore
import ExactExtractStore
import SwiftUI

/// The saved profiles, grouped by coffee, and which one Start runs.
///
/// Tapping a profile **arms** it: that is the choice made at 7am, so it is the
/// one-tap action. Editing is the secondary one, from the row's button or its
/// swipe actions.
struct ProfileLibraryView: View {

    let library: ProfileLibrary
    /// The recipe on Start now, offered as the starting point for a new profile.
    let currentRecipe: SlotRecipe
    /// Called when a profile is armed, so the dashboard loads its curve.
    var onArm: (ProfileRecord) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var editing: ProfileEditorModel?
    @State private var pendingDelete: ProfileRecord?
    /// Clone replaces Duplicate here (owner): the copy is for another
    /// coffee, chosen before anything is saved.
    @State private var cloning: ProfileRecord?

    var body: some View {
        NavigationStack {
            List {
                if let error = library.lastError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if library.profiles.isEmpty {
                    emptyState
                }
                ForEach(library.sections) { section in
                    Section {
                        ForEach(section.profiles) { profile in
                            row(profile)
                        }
                    } header: {
                        sectionHeader(section.bean)
                    }
                }
            }
            .navigationTitle("Profiles")
            .navigationBarTitleDisplayMode(.inline)
            // Coffees added or renamed in History → Beans since the last load.
            .task { await library.reload() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editing = ProfileEditorModel(newFrom: currentRecipe)
                    } label: {
                        Label("New profile", systemImage: "plus")
                    }
                }
            }
            .sheet(item: $editing) { editor in
                ProfileEditorView(editor: editor, library: library) { saved in
                    // A profile just made or edited is the one you mean to pull.
                    library.arm(saved)
                    onArm(saved)
                }
            }
            .sheet(item: $cloning) { profile in
                // `clone` arms the copy itself.
                CloneProfileSheet(profile: profile, library: library) { copy in onArm(copy) }
            }
            .confirmationDialog(
                "Delete \(pendingDelete?.name ?? "profile")?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let profile = pendingDelete { Task { await library.delete(profile) } }
                }
            } message: {
                Text("Shots pulled with it keep their coffee, dose and grind.")
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text("No profiles yet").font(.headline)
            Text("A profile keeps the curve with the coffee it was dialled in for, the dose, the target and the grind. Start runs whichever profile is armed.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button("Save the current curve as a profile") {
                editing = ProfileEditorModel(newFrom: currentRecipe)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.vertical, Theme.Spacing.small)
    }

    private func sectionHeader(_ bean: BeanRecord?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(bean?.name ?? "No coffee")
            if let bean {
                Text([bean.roaster.isEmpty ? nil : bean.roaster, bean.roastAge()].compactMap { $0 }
                    .joined(separator: " · "))
                    .textCase(nil)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ profile: ProfileRecord) -> some View {
        let isArmed = profile.id == library.armedID && library.armedID != nil
        return HStack(spacing: Theme.Spacing.medium) {
            Image(systemName: isArmed ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isArmed ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).font(.body.weight(isArmed ? .semibold : .regular))
                Text(profile.doseAndYield + " · " + stagesSummary(profile))
                    .font(.caption).foregroundStyle(.secondary)
                if let grind = profile.grindSummary {
                    Text(grind).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                editing = ProfileEditorModel(profile: profile)
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Edit \(profile.name)")
        }
        .contentShape(Rectangle())
        .onTapGesture {
            library.arm(profile)
            onArm(profile)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isArmed ? [.isSelected, .isButton] : .isButton)
        .accessibilityHint("Arms this profile for Start")
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { pendingDelete = profile } label: {
                Label("Delete", systemImage: "trash")
            }
            Button {
                cloning = profile
            } label: {
                Label("Clone", systemImage: "plus.square.on.square")
            }
            .tint(.blue)
        }
    }

    private func stagesSummary(_ profile: ProfileRecord) -> String {
        let count = profile.recipe.stages.count
        let peak = profile.recipe.stages.map(\.bar).max() ?? 0
        return (count == 1 ? "1 stage" : "\(count) stages") + String(format: " · up to %.1f bar", peak)
    }
}

extension ProfileEditorModel: Identifiable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}
