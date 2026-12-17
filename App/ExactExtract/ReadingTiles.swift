import ExactExtractCore
import SwiftUI

struct MachineReadings: View {
    let model: DashboardModel

    /// The first size-class branch in the app. Used only for the
    /// reading grid; everything else adapts by being capped rather than by
    /// asking what kind of device it is on.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        // Two columns on a phone, and as many as fit on anything wider
        //. A single `.adaptive` minimum cannot do both: the phone has
        // ~361 points, so any minimum big enough to give an iPad three columns
        // collapses the phone to one (`.adaptive(minimum: 240)` did, and the
        // iPhone screenshot caught it). That is why this is the one place in
        // the app that asks about the size class.
        LazyVGrid(columns: readingColumns, spacing: Theme.Spacing.card) {
            ReadingTile(
                label: "Brew", value: model.state.telemetry?.brewTemperature,
                format: "%.1f", unit: "°C", spokenUnit: "degrees Celsius",
                current: model.readingsAreCurrent)
            ReadingTile(
                label: "Steam", value: model.state.telemetry?.steamTemperature,
                format: "%.1f", unit: "°C", spokenUnit: "degrees Celsius",
                current: model.readingsAreCurrent)
            ReadingTile(
                label: "Pressure", value: model.state.telemetry?.pressure,
                format: "%.1f", unit: "bar", spokenUnit: "bar",
                current: model.readingsAreCurrent)
            ReadingTile(
                // The chart's own pump-flow line: the pumped-volume
                // counter's rise over 2 s. Register 18 is that counter's
                // per-second rise in whole ml/s (hardware, 2026-09-26), a flat 1
                // through a real espresso, so it is shown only before
                // there is a shot to derive from. The saturation mark is about
                // that register.
                label: "Pump flow",
                value: ChartSeries.pumpFlow(model.samples.map(\.sample)).last?.rate
                    ?? model.state.telemetry?.flow,
                format: "%.1f", unit: "ml/s", spokenUnit: "millilitres per second",
                current: model.readingsAreCurrent,
                saturated: model.saturatedNow.contains(.flow))
            ReadingTile(
                label: "Weight", value: model.displayedWeight,
                format: "%.1f", unit: "g", spokenUnit: "grams",
                current: model.readingsAreCurrent)
            ReadingTile(
                // The machine's reading of its *own* scale, not the Bookoo's
                // (that is on the scale card). This one's unit is known.
                //
                // Named "Machine scale flow" because the scale panel has a
                // "Scale flow" tile that means the Bookoo's: two devices, two
                // measurements, which one label would conflate.
                label: "Machine scale flow", value: model.state.telemetry?.scaleFlow,
                format: "%.2f", unit: "g/s", spokenUnit: "grams per second",
                current: model.readingsAreCurrent,
                note: "machine's own scale",
                saturated: model.saturatedNow.contains(.scaleFlow))
            ReadingTile(
                // "Pump volume", never "yield" or "out". This is what the pump
                // has moved, measured before the puck: 1.5–2× the dose is
                // absorbed by the grounds before anything reaches the cup, so
                // it reads far ahead of the drink — order of 80–120 mL by the
                // time a cup holds 36 g. A tile labelled "volume"
                // next to a weight tile would be read as the same measurement
                // in different units, which it is not.
                //
                // Held after the shot ends. The machine reports zero once idle,
                // so a shot that moved 47 mL finished by claiming it moved
                // none — a different and wrong number, not a smaller one.
                label: "Pump volume", value: model.displayedPumpedVolumeMl,
                format: "%.0f", unit: "ml", spokenUnit: "millilitres",
                current: model.readingsAreCurrent)
            ReadingTile(
                // Pump-on seconds, excluding the waits between stages — so on
                // a curve with dwell this reads below the shot timer, and the
                // gap is the dwell.
                label: "Pump time", value: model.displayedPumpActiveTime,
                format: "%.0f", unit: "s", spokenUnit: "seconds",
                current: model.readingsAreCurrent)
        }
    }

    private var readingColumns: [GridItem] {
        guard horizontalSizeClass == .compact else {
            return [GridItem(.adaptive(minimum: 260), spacing: Theme.Spacing.card)]
        }
        return [
            GridItem(.flexible(), spacing: Theme.Spacing.card),
            GridItem(.flexible(), spacing: Theme.Spacing.card),
        ]
    }
}

struct ReadingTile: View {
    let label: String
    let value: Double?
    let format: String
    let unit: String

    /// The unit as it should be *said*, which is not how it is written.
    /// VoiceOver reads "°C" as "degree C" and "/s" as "slash s"; a tile is only
    /// as good as what it says out loud.
    let spokenUnit: String
    let current: Bool

    /// A caveat about the number itself, shown under it and read aloud with it,
    /// such as which device measured it.
    var note: String? = nil

    /// Whether this reading hit the decoder's clamp.
    ///
    /// A clamped value is a floor, not a measurement: the register said *at
    /// least* 12 and the decoder had nowhere to put the rest. Rendered
    /// identically to a real reading it is worse than useless, because it is a
    /// plausible number — 12.00 g/s looks like a fast shot rather than like a
    /// signal off the end of its scale. So the tile changes what it says: the
    /// value takes a `≥`, the colour becomes ``Theme/Role/uncertain``, and the
    /// caption says the clamp out loud.
    var saturated = false

    /// Whether this tile sits *inside* a card rather than on the page ground.
    ///
    /// It needs its own surface because the obvious answer does not work: a
    /// `.card()` tile inside a `.card()` panel is the same colour as its
    /// container, so the three readings in the scale panel had no boundary at
    /// all while the eight machine tiles above them were clearly boxed. That
    /// made the scale's numbers look like loose text in a panel rather than
    /// readings of the same kind, which undersells the one device here whose
    /// protocol has actually been verified against a radio.
    ///
    /// `tertiarySystemGroupedBackground` is the correct third step of the
    /// system's grouped hierarchy — page, card, nested card — not an invented
    /// shade. It is written inline only because ``Theme`` models two levels and
    /// is owned elsewhere; it belongs there next to `cardBackground`.
    var nested = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value.map { displayed($0) } ?? "—")
                    .font(.title2.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(saturated ? Theme.Role.uncertain : .primary)
                    // At accessibility-XL this wrapped mid-number: "123.4"
                    // became "123." over "4", which reads as 123. A number that
                    // breaks across lines is not a smaller number, it is a
                    // different one.
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(unit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let note {
                Text(note)
                    .provenanceNote()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.card)
        .background(
            nested ? Color(.tertiarySystemGroupedBackground) : Theme.cardBackground,
            in: RoundedRectangle(cornerRadius: Theme.Radius.tile))
        // Stale readings are dimmed rather than hidden: the last known value is
        // useful, but it must not look live.
        .opacity(current ? 1 : 0.45)
        // Three separate `Text`s read as three unrelated fragments — "Brew",
        // "92.2", "degrees Celsius" — with nothing tying them together and no
        // hint of the tile's boundary. One element, one label, one value.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(spokenValue)
    }

    /// Staleness has to be *said*.
    ///
    /// Dimming to 45% opacity is the entire signal that a number is no longer
    /// live, and it is a signal VoiceOver cannot deliver — so the value the
    /// operator hears has been indistinguishable from a current one. The note,
    /// where there is one, is read too: a flow figure whose unit is unconfirmed
    /// must not be announced as though it were.
    private var spokenValue: String {
        guard let value else { return "no reading" }
        // "≥" is not spoken usefully, and the clamp is the most important fact
        // about the number — so it is said in words, first.
        var spoken =
            saturated
            ? "at least \(String(format: format, value)) \(spokenUnit), at the clamp, not a measurement"
            : "\(String(format: format, value)) \(spokenUnit)"
        if let note { spoken += ", \(note)" }
        if !current { spoken += ", stale" }
        return spoken
    }

    /// The clamp ceiling, written the way this tile writes its own numbers, so
    /// "at the 12 clamp" cannot drift from the value beside it.
    private var clampText: String {
        String(format: "%g", LitaTelemetry.clampCeiling)
    }

    private func displayed(_ value: Double) -> String {
        let text = String(format: format, value)
        // The reading is a floor, so it is written as one. This is the same
        // convention as the trailing "?" elsewhere in the app: a mark on the
        // number itself, where it cannot be read without being seen.
        return saturated ? "≥\(text)" : text
    }
}
