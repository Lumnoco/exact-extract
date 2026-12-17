import SwiftUI

/// The bar that is always there while a shot is running.
///
/// The dashboard is one long `ScrollView`, and STOP lived in the control panel
/// most of the way down it — roughly 1.7 screens of swiping from the top, which
/// is where the scroll sits when a shot starts. That is the wrong place for the
/// one control with a deadline attached. Someone with a hand on a portafilter,
/// watching a 25–40 second window, cannot go looking for it.
///
/// So this sits outside the scroll view entirely, pinned to the bottom, and
/// carries the four things that are actually being watched — elapsed, weight,
/// pressure, and a way to stop — plus two that must not be able to scroll away:
///
/// * **The `SIMULATED` chip.** It was in the header, so during a running shot it
///   was off-screen: the badge marking every number as invented was absent
///   exactly when someone was watching the numbers move. A screenshot of that is
///   indistinguishable from hardware output.
/// * **A link that has dropped.** A machine or scale that goes away mid-shot is
///   news right now, not news in a panel that may be scrolled off.
///
/// It is deliberately not a summary of the whole dashboard. Everything else
/// stays where it was, one scroll away.
struct ShotBar: View {

    let model: DashboardModel

    var body: some View {
        VStack(spacing: Theme.Spacing.small) {
            trouble
            denial
            readings
            stopButton
        }
        .padding(.horizontal, Theme.Spacing.page)
        .padding(.top, Theme.Spacing.card)
        .padding(.bottom, Theme.Spacing.small)
        // Capped like the scrolling column, so STOP stays a button
        // rather than becoming a 1400-point bar. The bar itself still spans the
        // screen — it is the floor of the layout — but its contents do not.
        .frame(maxWidth: Theme.contentMaxWidth)
        .frame(maxWidth: .infinity)
        // Opaque. `.bar` was the obvious choice and the wrong one: it is
        // translucent, so the live chart showed through underneath the STOP
        // button — moving content directly behind the one target with a
        // deadline on it, which hurts both legibility and aim.
        //
        // The strip below the bar, down through the home indicator, is painted
        // by the parent; see ``DashboardView``.
        .background(Theme.cardBackground)
        // A hairline is the whole separator. A `.shadow` here looked better and
        // broke the background: it rasterises the bar into a layer clipped to
        // its own bounds, which defeats `ignoresSafeAreaEdges` and puts the
        // strip of scrolling chart back under the button.
        .overlay(alignment: .top) { Divider() }
        // The bar has to stay a bar. Everything in it scales with Dynamic Type,
        // but past accessibility-2 an uncapped bottom inset stops being a bar
        // and starts being the screen — and the thing it would cover first is
        // the live chart the operator is reading. The readings inside also
        // shrink to fit rather than wrap, so the cap costs legibility of the
        // numbers rather than access to the control.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    // MARK: Readings

    private var readings: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.card) {
            barReading(
                label: "Elapsed",
                // The extraction's axis, matching the card and the chart
                // — not the machine's per-segment register.
                value: model.displayedElapsed,
                format: "%.1f",
                unit: "s",
                spokenUnit: "seconds",
                current: model.readingsAreCurrent,
                emphasised: true)
            barReading(
                label: weightSource.label,
                value: weightSource.value,
                format: "%.1f",
                unit: "g",
                spokenUnit: "grams",
                current: weightSource.current)
            barReading(
                label: "Pressure",
                value: model.state.telemetry?.pressure,
                format: "%.1f",
                unit: "bar",
                spokenUnit: "bar",
                current: model.readingsAreCurrent)
            // The header carries this too, but the header scrolls away and a
            // running shot is exactly when it is off-screen. Same component, so
            // the two cannot drift apart.
            if model.isSimulated { SimulatedBadge() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Which weight the bar shows, and whose it is.
    ///
    /// The scale's when the scale is live, because that is the number a
    /// stop-at-weight is judged against and the one a person is watching for.
    /// The machine's `tweight` otherwise. These are two different measurements
    /// from two different devices, so the label says which one is on screen
    /// rather than presenting a single anonymous "Weight" that silently swaps
    /// source when the scale drops.
    private var weightSource: (label: String, value: Double?, current: Bool) {
        if model.scaleIsLive, let weight = model.currentWeight {
            // Under the relay the scale's reading *is* the machine's register,
            // so "Scale" would claim a second measurement that does not exist.
            // Same number, honest label.
            return (model.weightComesFromMachine ? "Scale (relay)" : "Scale", weight, true)
        }
        return ("Machine wt", model.state.telemetry?.weight, model.readingsAreCurrent)
    }

    private func barReading(
        label: String,
        value: Double?,
        format: String,
        unit: String,
        spokenUnit: String,
        current: Bool,
        emphasised: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value.map { String(format: format, $0) } ?? "—")
                    .font(emphasised ? .largeTitle.weight(.medium) : .title2.weight(.medium))
                    .monospacedDigit()
                    // Never break a number across lines. "123.4" wrapping to
                    // "123." / "4" is not a smaller number, it is a wrong one.
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                Text(unit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The dashboard's convention, kept: a stale reading is dimmed, not
        // hidden. The last known value is worth something; it just must not
        // look live.
        .opacity(current ? 1 : 0.45)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(
            value.map { "\(String(format: format, $0)) \(spokenUnit)\(current ? "" : ", stale")" }
                ?? "no reading")
    }

    // MARK: STOP

    /// Never disabled, and never silent.
    ///
    /// `DashboardModel.emergencyStop()` presses the shot coil and zeroes hot
    /// water, and reports anything it could not do through `lastDenial`
    ///. That channel is rendered directly above this button
    /// — a STOP whose refusal goes nowhere is the bug that rewrite fixed, and a
    /// second stop control that reintroduced it would undo the fix in a nicer
    /// font.
    private var stopButton: some View {
        Button {
            Task { await model.emergencyStop() }
        } label: {
            Text(model.isStopping ? "STOPPING…" : "STOP")
                .font(.title2.weight(.heavy))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.card)
        }
        .buttonStyle(.borderedProminent)
        .tint(Theme.Role.danger)
        .accessibilityLabel("Emergency stop")
        .accessibilityHint("Stops the shot and shuts off hot water")
    }

    /// The last refusal, in red and in full.
    ///
    /// Red rather than the orange this string gets in the control panel. In
    /// that panel it is one of several things a refusal could be about; here,
    /// under a STOP the user has just pressed on a running machine, the
    /// overwhelmingly likely reading is "the stop did not fully land", and that
    /// is not an orange fact. Never truncated, for the same reason.
    @ViewBuilder private var denial: some View {
        if let denial = model.lastDenial {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.snug) {
                Image(systemName: "exclamationmark.octagon.fill")
                Text(denial)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.Role.danger)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A device that has dropped, while a shot is running.
    ///
    /// Compact on purpose: the full explanation is in the panels upstairs. What
    /// this has to do is make it impossible to keep reading a frozen number
    /// without knowing it is frozen.
    @ViewBuilder private var trouble: some View {
        if let reason = model.machineTroubleReason {
            LinkTroubleRow(
                device: "Machine", reason: reason,
                isRetrying: model.machineRetryInFlight
            ) {
                Task { await model.retryMachineLink() }
            }
        }
        if let reason = model.scaleTroubleReason {
            LinkTroubleRow(
                device: "Scale", reason: reason,
                isRetrying: model.scaleRetryInFlight
            ) {
                Task { await model.retryScaleLink() }
            }
        }
    }
}
