import SwiftUI

/// The scale gets its own panel with its own status chip.
///
/// Not merged into ``MachineReadings``, which is the *machine's* telemetry —
/// the weight tile there is the Lita's `tweight` register, a different
/// measurement arriving over a different link. Showing them in one grid
/// would imply one source and make a disconnected scale look like a broken
/// machine.
struct ScalePanel: View {
    let model: DashboardModel
    @State private var editingDose = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.medium) {
            HStack(spacing: Theme.Spacing.snug) {
                // The status light names the device itself.
                StatusChip(status: .scale(model), device: "Scale")
                Spacer()
                Button("Tare") {
                    Task { await model.tareScale() }
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .disabled(!model.canTareScale || model.scaleLinkState != .ready)
            }

            // Where the grams are coming from. Stated on the panel,
            // not buried in Settings: the two routes have different failure
            // modes and different affordances — under the relay there is no
            // tare and no scale battery — and a user looking at a weight tile
            // that has stopped moving needs to know which device to go and
            // look at.
            if model.weightComesFromMachine {
                Text("via the machine")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(
                        "Weight is relayed through the machine, not read from the scale "
                            + "directly.")
            }

            // The one failure this configuration has that looks like data:
            // `hasScale` off reports every weight as a hard 0.0 g.
            if let blocker = model.weightSourceBlocker {
                Text(blocker)
                    .font(.caption)
                    .foregroundStyle(Theme.Role.uncertain)
            }

            // The scale's own reconnect affordance, separate from the
            // machine's. Two devices, two links, two independent failures —
            // that separation is the point of this panel and it extends to how
            // each one is recovered.
            if let reason = model.scaleTroubleReason {
                LinkTroubleRow(
                    device: "Scale", reason: reason,
                    isRetrying: model.scaleRetryInFlight
                ) {
                    Task { await model.retryScaleLink() }
                }
            }

            HStack(spacing: Theme.Spacing.card) {
                ReadingTile(
                    label: "Scale weight", value: model.currentWeight,
                    format: "%.1f", unit: "g", spokenUnit: "grams",
                    current: model.scaleIsLive, nested: true)
                ReadingTile(
                    // Damped below the measured noise floor — see
                    // `DashboardModel.displayedScaleFlow`. The raw value still
                    // reaches the chart, the recorder and the stop-at-weight
                    // controller; only this tile is settled, because a figure
                    // that changes ten times a second is not readable and, at
                    // that magnitude, is not a measurement either.
                    label: "Scale flow", value: model.displayedScaleFlow,
                    format: "%.2f", unit: "g/s", spokenUnit: "grams per second",
                    current: model.scaleIsLive, nested: true)
                ReadingTile(
                    label: model.weightComesFromMachine ? "Shot clock" : "Timer",
                    value: model.currentScaleElapsed,
                    format: "%.1f", unit: "s", spokenUnit: "seconds",
                    current: model.scaleIsLive, nested: true)
            }

            doseRow

            if let battery = model.scaleReport?.batteryPercent, battery <= 20 {
                Text("Scale battery \(battery)%")
                    .font(.caption)
                    .foregroundStyle(Theme.Role.uncertain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    /// Dose in, so the scale can show a brew ratio.
    ///
    /// On the scale panel rather than beside the machine's controls because
    /// this is the *scale's* copy of the number. It is an intent for the next
    /// shot, not a record of one — what actually gets archived is entered
    /// afterwards on the shot's own screen, which stays the source of truth for
    /// the ratio.
    private var doseRow: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            HStack {
                Button {
                    editingDose = true
                } label: {
                    HStack(spacing: Theme.Spacing.snug) {
                        Text("Dose in")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(model.shotDose.map { String(format: "%.1f g", $0) } ?? "—")
                            .font(.subheadline.weight(.medium))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                }
                .buttonStyle(.plain)
                .disabled(!model.canSetDose || model.scaleLinkState != .ready)
                Spacer()
                if case .confirmed = model.doseState {
                    // The one place on this device where a command can be
                    // confirmed outright, so it is worth a tick.
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.Role.live)
                        .accessibilityLabel("the scale confirmed this dose")
                }
            }

            // Only the failures speak. Annotating success is how a panel fills
            // up with text nobody reads.
            if let caption = model.doseState.caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(isDoseFailure ? Theme.Role.uncertain : .secondary)
            }
        }
        .sheet(isPresented: $editingDose) {
            NumericKeypad(
                field: .dose, title: "Dose in", unit: "g", range: 5...30, decimals: 1,
                initial: model.shotDose
            ) { value in
                model.shotDose = value
            }
        }
    }

    private var isDoseFailure: Bool {
        switch model.doseState {
        case .mismatch, .unacknowledged: true
        case .unset, .pending, .confirmed: false
        }
    }
}
