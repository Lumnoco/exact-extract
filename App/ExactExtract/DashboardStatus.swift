import ExactExtractCore
import ExactExtractTransport
import SwiftUI

/// The machine link, when it needs a person.
struct MachineTroubleCard: View {
    let model: DashboardModel

    var body: some View {
        if let reason = model.machineTroubleReason {
            LinkTroubleRow(
                device: "Machine", reason: reason,
                isRetrying: model.machineRetryInFlight
            ) {
                Task { await model.retryMachineLink() }
            }
            .card()
        }
    }
}

struct MachineWarningBanner: View {
    let model: DashboardModel

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(model.state.warningText)
                .font(.subheadline.weight(.medium))
            Spacer()
        }
        .padding()
        .background(
            Theme.Role.danger.opacity(0.15),
            in: RoundedRectangle(cornerRadius: Theme.Radius.tile))
        .foregroundStyle(Theme.Role.danger)
    }
}

struct DashboardFooter: View {
    let model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.snug) {
            if let event = model.lastEventDescription {
                Label(event, systemImage: "dot.radiowaves.left.and.right")
            }
            if !model.state.recentUndecodableFrames.isEmpty {
                // Surfaced rather than swallowed: on real hardware an
                // unrecognised frame shape is the first sign the protocol map
                // is wrong.
                Label(
                    "\(model.state.recentUndecodableFrames.count) undecodable frames",
                    systemImage: "exclamationmark.octagon"
                )
                .foregroundStyle(Theme.Role.uncertain)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension MachineState {
    /// Whether there is a warning worth putting a banner up for.
    var hasWarningToShow: Bool { warningNumber != 0 }

    /// What the warning banner says.
    ///
    /// Only warning 1 gets words: it has tracked the water supply on hardware
    /// twice, mid-shot and at idle (`LITA-WARN-WATER-SHORTAGE-MIDSHOT`,
    /// `-TANK`; the water-chip work). The other codes are named from the firmware alone
    /// and have never been raised on the bench, so they keep their
    /// number: a guessed name would be worse than one someone can look up.
    var warningText: String {
        warningNumber == 1 ? "Fill the water tank" : "Machine warning \(warningNumber)"
    }
}
