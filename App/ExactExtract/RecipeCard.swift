import ExactExtractCore
import ExactExtractStore
import SwiftUI

// MARK: Recipe (Select)

/// Which tile of the recipe card is open.
enum RecipeTile: String, CaseIterable {
    case grind, speed, dose, yield

    var title: String {
        switch self {
        case .grind: "Grind"
        case .speed: "Speed"
        case .dose: "Dose"
        case .yield: "Yield"
        }
    }
}

extension RecipeTile: Identifiable {
    var id: Self { self }
}

/// The armed profile's grind, dose and yield as tap-to-edit tiles, then the
/// last shot on this profile and the Milo. Decent's idle screen puts
/// dose and grind on the always-visible screen; so does this.
///
/// An edit is an override (``ProfileLibrary/overrides``): Start runs it and
/// files it, and the profile changes only on Save. Yield is the stop target,
/// so changing it changes where the machine stops.
struct RecipeCard: View {
    @Bindable var model: DashboardModel
    let library: ProfileLibrary
    let lastShot: LastShotSummary?
    @State var open: RecipeTile?
    /// The tiles two-up with no editor, for the landscape phone's column
    ///. A tap opens the full card in a popover, on that tile.
    var compact = false

    var body: some View {
        if let saved = library.armed, let next = library.armedForNextShot {
            if compact {
                ViewThatFits(in: .vertical) {
                    compactCard(saved: saved, next: next, oneLine: false, showsMilo: true)
                    compactCard(saved: saved, next: next, oneLine: false, showsMilo: false)
                    compactCard(saved: saved, next: next, oneLine: true, showsMilo: false)
                }
                .popover(item: $open) { kind in
                    RecipeCard(model: model, library: library, lastShot: lastShot, open: kind)
                        .padding()
                        .frame(width: 560)
                        .presentationCompactAdaptation(.popover)
                }
            } else {
                full(saved: saved, next: next)
            }
        }
    }

    private func full(saved: ProfileRecord, next: ProfileRecord) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
            HStack(spacing: Theme.Spacing.small) {
                ForEach(RecipeTile.allCases, id: \.self) { kind in
                    tile(kind, saved: saved, next: next)
                }
            }
            if let open {
                editor(open, saved: saved)
                footer(for: open, next: next)
            } else {
                context(next)
            }
        }
    }

    /// The tiles, then the iPad context row's Set on Milo, so a preset's grind
    /// goes to the Milo before the shot without opening a tile (owner,
    /// ). Where the column is short the Milo's line goes first, and the
    /// button says why it is missing; on an iPhone 17 Pro the tiles then drop
    /// to one line each.
    private func compactCard(
        saved: ProfileRecord, next: ProfileRecord, oneLine: Bool, showsMilo: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Grid(
                horizontalSpacing: Theme.Spacing.small,
                verticalSpacing: oneLine ? Theme.Spacing.tight : Theme.Spacing.small
            ) {
                GridRow {
                    tile(.grind, saved: saved, next: next, oneLine: oneLine)
                    tile(.speed, saved: saved, next: next, oneLine: oneLine)
                }
                GridRow {
                    tile(.dose, saved: saved, next: next, oneLine: oneLine)
                    tile(.yield, saved: saved, next: next, oneLine: oneLine)
                }
            }
            if showsMilo { MiloStatusLine(milo: model.state.milo) }
            if let grind = next.grind.value {
                SetOnMiloButton(
                    model: model, microns: Int(grind.rounded()), rpm: next.grindRPM,
                    explainsAbsence: !showsMilo
                )
                .controlSize(.small)
                .labelStyle(.titleOnly)
            }
        }
    }

    // MARK: Tiles

    private func tile(
        _ kind: RecipeTile, saved: ProfileRecord, next: ProfileRecord, oneLine: Bool = false
    ) -> some View {
        let edited = isEdited(kind, next: next)
        return Button {
            open = open == kind ? nil : kind
        } label: {
            Group {
                if oneLine {
                    // Sized so "800 rpm" fits a 17 Pro's half-column unshrunk.
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.hairline) {
                        Text(kind.title).font(.caption2).foregroundStyle(.secondary).fixedSize()
                        Spacer(minLength: 0)
                        valueText(kind, of: next, edited: edited, style: .footnote)
                    }
                } else {
                    VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
                        Text(kind.title).font(compact ? .caption2 : .caption).foregroundStyle(.secondary)
                        valueText(kind, of: next, edited: edited, style: compact ? .headline : .title)
                        if !compact {
                            Text(edited ? "profile: " + value(kind, of: saved) : detail(kind, of: next))
                                .font(.caption)
                                .foregroundStyle(edited ? Color.accentColor : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, oneLine ? Theme.Spacing.tight : compact ? Theme.Spacing.snug : Theme.Spacing.medium)
            .padding(.vertical, compact ? Theme.Spacing.tight : Theme.Spacing.medium)
            .background(Theme.tileBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.tile))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.tile)
                    .strokeBorder(open == kind ? Color.accentColor : .clear, lineWidth: 2))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.tile))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kind.title), \(value(kind, of: next))")
        .accessibilityHint(open == kind ? "Closes the editor" : "Opens it for editing")
    }

    private func valueText(
        _ kind: RecipeTile, of next: ProfileRecord, edited: Bool, style: Font.TextStyle
    ) -> some View {
        Text(value(kind, of: next))
            .font(.system(style, design: .rounded).weight(.semibold).monospacedDigit())
            // Compact has no line under the value to say it is edited.
            .foregroundStyle(compact && edited ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.foreground))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private func value(_ kind: RecipeTile, of profile: ProfileRecord) -> String {
        switch kind {
        case .grind: return profile.grind.value.map { "\(Int($0.rounded())) µm" } ?? "—"
        case .speed: return profile.grindRPM.map { "\($0) rpm" } ?? "—"
        case .dose: return profile.dose.map { String(format: "%.1f g", $0) } ?? "—"
        case .yield:
            switch profile.target {
            case .weight(let grams): return "\(grams) g"
            case .volume(let millilitres): return "\(millilitres) ml"
            }
        }
    }

    private func detail(_ kind: RecipeTile, of profile: ProfileRecord) -> String {
        switch kind {
        case .grind: return "burr gap"
        case .speed: return "grinder speed"
        case .dose: return "in the basket"
        case .yield:
            // A replayed free run on volume says whether that was a pick or the scale,
            // when it was saved on weight; saved on volume, it needs no reason.
            if profile.offersBothTargets, !profile.target.isWeight {
                if library.replayByWeight != nil { return "volume, picked" }
                if library.armed?.recipe.brewByWeight == true { return "volume · no scale on the machine" }
            }
            guard profile.target.isWeight else { return "stops at this volume" }
            return profile.ratio.map { String(format: "1:%.1f · stops here", $0) } ?? "stops here"
        }
    }

    private func isEdited(_ kind: RecipeTile, next: ProfileRecord) -> Bool {
        switch kind {
        case .grind: library.overrides.grind != nil
        case .speed: library.overrides.rpm != nil
        case .dose: library.overrides.dose != nil
        case .yield:
            library.overrides.yield != nil
                && library.overrides.yieldByWeight.map { $0 == next.recipe.brewByWeight } ?? true
        }
    }

    // MARK: Editors

    @ViewBuilder
    private func editor(_ kind: RecipeTile, saved: ProfileRecord) -> some View {
        switch kind {
        case .grind:
            GrindDial(
                microns: grindBinding(saved), reference: saved.grind.value.map { Int($0.rounded()) },
                showsReadout: false)
        case .speed:
            RulerDial(
                value: rpmBinding(saved), scale: .speed,
                range: Double(FF55.miloSpeedRange.lowerBound)...Double(FF55.miloSpeedRange.upperBound),
                label: "Speed", unit: "rpm")
        case .dose:
            RulerDial(
                value: doseBinding(saved), scale: .dose, range: 1...40, label: "Dose", unit: "grams")
        case .yield:
            let byWeight = library.armedForNextShot?.recipe.brewByWeight ?? saved.recipe.brewByWeight
            let range = RecipeOverrides.yieldRange(byWeight: byWeight)
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                if saved.offersBothTargets {
                    ReplayTargetPicker(library: library, byWeight: byWeight)
                }
                RulerDial(
                    value: yieldBinding(saved, byWeight: byWeight), scale: .yield,
                    range: Double(range.lowerBound)...Double(range.upperBound), label: "Yield",
                    unit: byWeight ? "grams" : "millilitres")
            }
        }
    }

    private func footer(for kind: RecipeTile, next: ProfileRecord) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            Text(library.overrides.isEmpty ? "The profile's values" : "Not saved to the profile")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            // Gap and speed go to the Milo together, so both tiles offer it.
            if kind == .grind || kind == .speed, let grind = next.grind.value {
                SetOnMiloButton(model: model, microns: Int(grind.rounded()), rpm: next.grindRPM)
            }
            if !library.overrides.isEmpty {
                Button("Revert") { library.overrides = RecipeOverrides() }
                    .buttonStyle(.bordered)
                Button("Save to profile") {
                    Task { await library.saveOverrides() }
                }
                .buttonStyle(.bordered)
            }
            Button("Done") { open = nil }
                .buttonStyle(.bordered)
        }
    }

    // MARK: Context

    private func context(_ next: ProfileRecord) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            Label(
                lastShot.map { "Last on this profile: " + $0.text() } ?? "No shots on this profile yet",
                systemImage: "clock.arrow.circlepath"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            HStack(spacing: Theme.Spacing.small) {
                MiloStatusLine(milo: model.state.milo)
                Spacer(minLength: 0)
                if let grind = next.grind.value {
                    SetOnMiloButton(model: model, microns: Int(grind.rounded()), rpm: next.grindRPM)
                }
            }
        }
    }

    // MARK: Bindings: a value equal to the profile's is no override

    private func grindBinding(_ saved: ProfileRecord) -> Binding<Int> {
        let savedGrind = saved.grind.value.map { Int($0.rounded()) }
        return Binding(
            get: { library.overrides.grind ?? savedGrind ?? 200 },
            set: { library.overrides.grind = $0 == savedGrind ? nil : $0 })
    }

    private func rpmBinding(_ saved: ProfileRecord) -> Binding<Double> {
        Binding(
            get: { Double(library.overrides.rpm ?? saved.grindRPM ?? 500) },
            set: { new in
                let rpm = Int(new.rounded())
                library.overrides.rpm = rpm == saved.grindRPM ? nil : rpm
            })
    }

    private func doseBinding(_ saved: ProfileRecord) -> Binding<Double> {
        Binding(
            get: { library.overrides.dose ?? saved.dose ?? 18 },
            set: { new in
                let rounded = (new * 10).rounded() / 10
                library.overrides.dose = rounded == saved.dose ? nil : rounded
            })
    }

    /// The saved target on the axis the next shot stops on, which for a
    /// replayed free run need not be the one it was saved on.
    private func savedYield(_ saved: ProfileRecord, byWeight: Bool) -> Int {
        byWeight ? saved.recipe.weight : saved.recipe.water
    }

    private func yieldBinding(_ saved: ProfileRecord, byWeight: Bool) -> Binding<Double> {
        let edit = library.overrides.yieldByWeight.map { $0 == byWeight } ?? true
        return Binding(
            get: { Double((edit ? library.overrides.yield : nil) ?? savedYield(saved, byWeight: byWeight)) },
            set: { new in
                let value = Int(new.rounded())
                library.overrides.yield = value == savedYield(saved, byWeight: byWeight) ? nil : value
                library.overrides.yieldByWeight = byWeight
            })
    }
}

/// Weight or volume for a replayed free run, and why when the
/// default is volume. The pick holds while the profile stays armed.
struct ReplayTargetPicker: View {
    let library: ProfileLibrary
    let byWeight: Bool

    var body: some View {
        let refusal = library.weightShotRefusal()
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Picker(
                "Stops at",
                selection: Binding(get: { byWeight }, set: { library.replayByWeight = $0 })
            ) {
                Text("Weight").tag(true)
                Text("Volume").tag(false)
            }
            .pickerStyle(.segmented)
            if byWeight, refusal != nil {
                Text("Start will refuse a weight replay until the machine can see the scale.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if !byWeight, library.replayByWeight == nil, library.armed?.recipe.brewByWeight == true,
                let why = ReplayTarget.whyVolume(refusal)
            {
                Text(why).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The last shot filed under the armed profile: when, how long, how
/// much, and at what grind, for compensating on the second drink.
struct LastShotSummary: Equatable {
    let startedAt: Date
    let seconds: Double?
    let grams: Double?
    let grindMicrons: Int?

    init(_ shot: RecordedShot) {
        startedAt = shot.startedAt
        seconds = shot.wallClockDuration
        grams = shot.finalWeight
        grindMicrons = shot.grind.value.map { Int($0.rounded()) }
    }

    /// "yesterday 07:42 · 27.4 s · 36.2 g · 180 µm"; parts that were not
    /// recorded are left out rather than shown as zero.
    func text(now: Date = Date()) -> String {
        let when = startedAt.formatted(Date.RelativeFormatStyle(presentation: .named).locale(.current))
        let parts = [
            Calendar.current.isDate(startedAt, inSameDayAs: now)
                || Calendar.current.isDate(startedAt, inSameDayAs: now.addingTimeInterval(-86_400))
                ? relativeDay(now: now) + " " + startedAt.formatted(date: .omitted, time: .shortened)
                : when,
            seconds.map { String(format: "%.1f s", $0) },
            grams.map { String(format: "%.1f g", $0) },
            grindMicrons.map { "\($0) µm" },
        ].compactMap { $0 }
        return parts.joined(separator: " · ")
    }

    private func relativeDay(now: Date) -> String {
        Calendar.current.isDate(startedAt, inSameDayAs: now) ? "today" : "yesterday"
    }
}
