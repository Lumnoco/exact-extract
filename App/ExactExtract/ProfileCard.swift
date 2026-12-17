import ExactExtractCore
import ExactExtractStore
import SwiftUI

/// What Start will run, in full, before anyone holds it.
///
/// The owner could not tell which profile Start would run: a caption under the
/// button named a stage count and a target, and a reinstall silently reset it
/// to the starter. This card names the profile, the coffee and how old the
/// roast is, dose to yield, and the grind, so the thing to check at the grinder
/// is on the screen at the moment it matters. Shown whether or not control is
/// unlocked: knowing what is armed is not an action.
struct ProfileCard: View {

    let library: ProfileLibrary
    let shotCurve: CurveEditorModel
    let showLibrary: () -> Void
    let edit: () -> Void
    /// The Milo as last heard, and how to push a grind to it.
    var milo: MiloHeartbeat? = nil
    var setMilo: (Int, Int) async -> Void = { _, _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.snug) {
            HStack(alignment: .firstTextBaseline) {
                Text("On Start").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Profiles", action: showLibrary)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if let armed = library.armed {
                armedBody(armed)
            } else {
                unsavedBody
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func armedBody(_ profile: ProfileRecord) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Button(action: edit) {
                HStack {
                    Text(profile.name).font(.title3.weight(.semibold))
                    Image(systemName: "slider.horizontal.3").font(.caption)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edit this profile")
            if let bean = library.bean(for: profile) {
                Text([bean.name, bean.roastAge()].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
            }
            Text(profile.doseAndYield + " · " + shotCurve.summary.components(separatedBy: " · ").dropFirst().joined(separator: " · "))
                .font(.subheadline).foregroundStyle(.secondary)
            if let grind = profile.grindSummary {
                Label("Milo linked · " + grind, systemImage: "dial.medium")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            miloRow(profile)
            if profile.recipe != shotCurve.recipe {
                Label("The curve on Start has been edited and differs from this profile.", systemImage: "pencil.circle")
                    .font(.caption).foregroundStyle(Theme.Role.uncertain)
            }
        }
    }

    /// Where the Milo is, and a button to set it to this profile's grind. A
    /// button and not automatic, at the owner's call: the push moves the burrs.
    @ViewBuilder
    private func miloRow(_ profile: ProfileRecord) -> some View {
        let action = MiloGrindAction.evaluate(profile: profile, milo: milo)
        if let milo {
            Text("Milo now: \(milo.gapMicrons) µm · \(milo.speed) rpm")
                .font(.caption).foregroundStyle(.secondary)
        }
        if case .send(let microns, let rpm) = action {
            Button {
                Task { await setMilo(microns, rpm) }
            } label: {
                Label(action.caption, systemImage: "dial.medium")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        } else if action != .profileHasNoGrind {
            Text(action.caption).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var unsavedBody: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Text("An unsaved curve").font(.title3.weight(.semibold))
            Text(shotCurve.summary).font(.subheadline).foregroundStyle(.secondary)
            Text("Save it as a profile to keep it with its coffee, dose and grind, and to have it survive a restart.")
                .provenanceNote()
            Button("Save as a profile…", action: edit)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }
}
