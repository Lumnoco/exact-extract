import ExactExtractStore
import SwiftUI

/// The grinder card around a shot. Before one, with a profile
/// armed, it is the recipe card. After one it is the adjustment: the dial, Set
/// on Milo, and Save (owner). A manual run has no grinder to adjust. While a
/// shot runs, ``LiveReadouts`` takes its place.
struct GrinderCard: View {
    @Bindable var model: DashboardModel
    let library: ProfileLibrary
    let phase: ShotPhase
    let origin: RunOrigin?
    /// The last shot filed under the armed profile, for the recipe card.
    var lastShot: LastShotSummary? = nil
    let edit: () -> Void
    /// Stacked for the ~220-point column above the landscape phone's action
    /// card, where the iPad's wide row does not fit.
    var compact = false

    @State private var dial = 0

    var body: some View {
        if phase == .select, library.armed != nil {
            RecipeCard(model: model, library: library, lastShot: lastShot, compact: compact)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .card(padding: compact ? Theme.Spacing.small : Theme.Spacing.page, radius: Theme.Radius.panel)
        } else {
            adjustment
        }
    }

    private var adjustment: some View {
        Group {
            if compact { compactAdjustment } else { wideAdjustment }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .card(padding: compact ? Theme.Spacing.small : Theme.Spacing.page, radius: Theme.Radius.panel)
        .onAppear(perform: resetDial)
        .onChange(of: library.armed?.grind.value) { resetDial() }
        .onChange(of: phase) { resetDial() }
        // After a shot the dial is the next shot's grind: the Select tile shows
        // it, and Start files it, until it is saved or reverted.
        .onChange(of: dial) {
            guard phase == .done, let saved = library.armed?.grind.value else { return }
            library.overrides.grind = dial == Int(saved.rounded()) ? nil : dial
        }
    }

    private var wideAdjustment: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.page) {
            if let origin, !origin.followsProfile, phase != .select {
                Text(noProfileReason(origin)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else if phase == .done, let profile = library.armed, let grind = profile.grind.value {
                let preset = Int(grind.rounded())
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("Adjust grinder").font(.subheadline.weight(.semibold))
                    GrindDial(microns: $dial, reference: preset)
                    MiloStatusLine(milo: model.state.milo)
                }
                VStack(spacing: Theme.Spacing.small) {
                    SetOnMiloButton(model: model, microns: dial, rpm: nextRPM(profile))
                    saveButton(profile, preset: preset)
                }
                .fixedSize()
            } else {
                Text(noGrindReason).foregroundStyle(.secondary)
                Button(noGrindAction, action: edit)
                    .buttonStyle(.bordered)
                Spacer(minLength: 0)
            }
        }
    }

    /// The number over the ruler, then the two buttons. The Milo's line is
    /// dropped when the column is too short for it (an iPhone 17 Pro), and Set
    /// on Milo then says why it is missing.
    @ViewBuilder
    private var compactAdjustment: some View {
        if let origin, !origin.followsProfile, phase != .select {
            Text(noProfileReason(origin)).font(.subheadline).foregroundStyle(.secondary)
        } else if phase == .done, let profile = library.armed, let grind = profile.grind.value {
            let preset = Int(grind.rounded())
            ViewThatFits(in: .vertical) {
                compactDial(profile, preset: preset, showsMilo: true)
                compactDial(profile, preset: preset, showsMilo: false)
            }
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Text(noGrindReason).font(.subheadline).foregroundStyle(.secondary)
                Button(noGrindAction, action: edit)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func compactDial(_ profile: ProfileRecord, preset: Int, showsMilo: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            GrindDial(microns: $dial, reference: preset, compact: true)
            if showsMilo { MiloStatusLine(milo: model.state.milo) }
            HStack(spacing: Theme.Spacing.small) {
                SetOnMiloButton(model: model, microns: dial, rpm: nextRPM(profile), explainsAbsence: !showsMilo)
                Spacer(minLength: 0)
                saveButton(profile, preset: preset)
            }
            .controlSize(.small)
            .labelStyle(.titleOnly)
        }
    }

    /// Explicit, and it overwrites (owner). Every shot files its own
    /// grind, so the drift is still in History.
    private func saveButton(_ profile: ProfileRecord, preset: Int) -> some View {
        Button("Save") {
            var updated = profile
            updated.grind.value = Double(dial)
            Task {
                if let saved = await library.save(updated) {
                    library.overrides.grind = nil
                    library.arm(saved)
                }
            }
        }
        .buttonStyle(.bordered)
        .disabled(dial == preset)
    }

    private func nextRPM(_ profile: ProfileRecord) -> Int? {
        library.armedForNextShot?.grindRPM ?? profile.grindRPM
    }

    private func noProfileReason(_ origin: RunOrigin) -> String {
        origin == .freeRun
            ? "A free run has no profile to adjust the grinder against."
            : "A manual run has no grinder to adjust."
    }

    private var noGrindReason: String {
        library.armed == nil ? "Save the curve as a profile to give it a grind." : "This profile has no grind."
    }

    private var noGrindAction: String {
        library.armed == nil ? "Save as a profile" : "Add a grind"
    }

    private func resetDial() {
        dial = Int((library.armedForNextShot?.grind.value ?? 0).rounded())
    }
}
