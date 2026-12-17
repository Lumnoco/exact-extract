import ExactExtractStore
import SwiftUI

// The landscape dashboard's pieces, from the owner's review on
// 2026-09-27: pick a profile and see its target, steps, grinder and coffee;
// watch the shot over the target; then read it against the target and move
// the grinder if it needs it.

// MARK: Profile list

/// The sidebar: the app's name, every profile, one level, most
/// recently used first, and the app's two other places, History and Settings,
/// at the foot. The owner does not want profiles grouped by coffee
/// (2026-09-27). Tapping one arms it: it is what Start runs. Creating,
/// duplicating and deleting all live in Manage profiles, one door rather than
/// two.
struct ProfileRail: View {
    let library: ProfileLibrary
    let select: (ProfileRecord) -> Void
    /// The full library: new, duplicate, delete, and everything the list does
    /// not do.
    let manage: () -> Void
    let showHistory: () -> Void
    let showSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Text("Exact Extract")
                .font(.title2.weight(.bold))
                .padding(.horizontal, Theme.Spacing.small)
                .padding(.top, Theme.Spacing.small)
            Text("Profiles")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Spacing.small)
            if library.profiles.isEmpty {
                Text("No profiles yet. Start runs the unsaved curve; save it as a profile to keep it with its coffee and grind.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.small)
            }
            ScrollView {
                VStack(spacing: Theme.Spacing.hairline) {
                    ForEach(library.profiles) { profile in
                        row(profile)
                    }
                    Button(action: manage) {
                        Text("Manage profiles").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, Theme.Spacing.small)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider().padding(.horizontal, Theme.Spacing.small)
            place("History", systemImage: "clock.arrow.circlepath", action: showHistory)
            place("Settings", systemImage: "gearshape", action: showSettings)
        }
        .padding(Theme.Spacing.small)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
    }

    private func row(_ profile: ProfileRecord) -> some View {
        let armed = profile.id == library.armed?.id
        return Button {
            select(profile)
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
                Text(profile.name).foregroundStyle(armed ? Color.accentColor : .primary)
                if let detail = detail(profile) {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.snug)
            .background(
                armed ? Color.accentColor.opacity(0.12) : .clear,
                in: RoundedRectangle(cornerRadius: Theme.Radius.tile))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.tile))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(armed ? .isSelected : [])
    }

    /// A sidebar item: an icon and a word, the iPad sidebar's own form, which
    /// is why these two keep their icons when the header's buttons do not.
    private func place(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.small)
                .padding(.vertical, Theme.Spacing.snug)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
    }

    /// The coffee and the grind, under the name: not a grouping, a reminder.
    private func detail(_ profile: ProfileRecord) -> String? {
        let parts = [
            library.bean(for: profile)?.name,
            profile.grind.value.map { "\(Int($0.rounded())) µm" },
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: Title

/// The armed profile's name and its coffee: roaster, roast date and age,
/// process. The shot's clock and weight sit on the right once there is a shot.
/// A manual run from the machine's M button is named as one: no profile ran.
struct ProfileTitle: View {
    let library: ProfileLibrary
    let shotCurve: CurveEditorModel
    let edit: () -> Void
    /// Copy the armed profile for another coffee. Shown only
    /// before a shot, with a profile armed.
    var clone: (() -> Void)? = nil
    /// Overlay the profile's previous shot, when there is one. Here beside the
    /// title rather than under the chart, with the card's other actions
    ///.
    var showsComparison: Binding<Bool>? = nil
    let elapsed: Double?
    let weight: Double?
    let showsShot: Bool
    let origin: RunOrigin?
    /// One line for the name on a landscape phone, where the shot's
    /// clock and weight leave it about half the row.
    var compact = false

    @ScaledMetric(relativeTo: .largeTitle) private var readingSize: CGFloat = 44

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.card) {
            if origin == .manual {
                Text("Manual run").font(.title2.weight(.semibold))
                Text("Started from the M button on the machine")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if origin == .freeRun {
                Text("Free run").font(.title2.weight(.semibold))
                Text("Driven live from the slider")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Button(action: edit) {
                    Text(library.armed?.name ?? "An unsaved curve").font(.title2.weight(.semibold))
                        .lineLimit(compact ? 1 : nil)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Edit this profile")
                // The coffee gives way first: the name says what Start runs.
                .layoutPriority(compact ? 1 : 0)
                Text(coffee)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let showsComparison {
                Toggle("Previous shot", isOn: showsComparison)
                    .toggleStyle(.button)
                    .buttonStyle(.bordered)
                    .controlSize(compact ? .small : .regular)
                    .fixedSize()
            }
            if origin?.followsProfile ?? true, !showsShot {
                if let clone, library.armed != nil {
                    Button("Clone", action: clone)
                        .buttonStyle(.bordered)
                        .controlSize(compact ? .small : .regular)
                        .accessibilityHint("Copies this profile for another coffee")
                }
                Button("Edit", action: edit)
                    .buttonStyle(.bordered)
                    .controlSize(compact ? .small : .regular)
                    .accessibilityHint("Edit this profile")
            }
            if showsShot {
                reading(String(format: "%.1f", elapsed ?? 0), unit: "s")
                reading(weight.map { String(format: "%.1f", $0) } ?? "—", unit: yieldUnit)
                if let ratio {
                    Text(String(format: "1:%.1f", ratio))
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
        }
    }

    private var coffee: String {
        guard let armed = library.armed else { return shotCurve.summary }
        guard let bean = library.bean(for: armed) else { return "No coffee on this profile" }
        let roasted = bean.roastedOn.map {
            "roasted " + $0.formatted(.dateTime.day().month(.abbreviated))
                + (bean.roastAge().map { ", \($0)" } ?? "")
        }
        return [bean.name, bean.roaster, roasted, bean.process]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// Dose to yield. A manual run has no dose.
    private var ratio: Double? {
        guard origin?.followsProfile ?? true, let weight, let dose = library.armed?.dose, dose > 0 else { return nil }
        return weight / dose
    }

    private var yieldUnit: String {
        guard origin?.followsProfile ?? true, case .weight(let grams) = library.armed?.target else { return "g" }
        return "/ \(grams) g"
    }

    private func reading(_ value: String, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.tight) {
            Text(value)
                .font(.system(size: readingSize, weight: .semibold, design: .rounded).monospacedDigit())
                .contentTransition(.numericText())
            Text(unit).font(.title3).foregroundStyle(.secondary)
        }
        // Never wraps: on a phone it broke "5.3" across two lines. The name
        // and the coffee give way instead.
        .fixedSize()
    }
}
