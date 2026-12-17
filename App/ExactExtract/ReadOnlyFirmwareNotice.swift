import ExactExtractCore
import ExactExtractTransport
import SwiftUI

extension DashboardModel {
    /// Why the app shows readings only on this machine, or `nil` when it may
    /// drive it. The gate itself is `SafetyPolicy`; this says why.
    ///
    /// The release is read ahead of the first reading, so a live reading with
    /// no release means the read failed, not that it is still on its way.
    var readOnlyFirmwareNotice: String? {
        guard state.isConnected else { return nil }
        let tested = FirmwareBuild.testedForControl.map { String($0.version) }.sorted()
            .joined(separator: ", ")
        let consequence = "so it shows readings but will not send commands. Stop still works."
        if let build = state.firmwareBuild {
            guard !build.isTestedForControl else { return nil }
            return "This machine reports firmware \(build.version). Exact Extract has only "
                + "been tested on firmware \(tested), \(consequence)"
        }
        guard state.isReportingLive else { return nil }
        return "Exact Extract could not read this machine's firmware version, \(consequence) "
            + "Reconnecting tries again."
    }
}

/// The machine runs firmware the app was never tested on, so it shows
/// readings only. Above the fold for the reason the flow-scaling
/// banner is: every control below it will refuse, and a refusal with no
/// reason in sight reads as a broken button.
struct ReadOnlyFirmwareNotice: View {
    let model: DashboardModel

    var body: some View {
        if let notice = model.readOnlyFirmwareNotice {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                Label {
                    Text("Readings only")
                        .font(.subheadline.weight(.semibold))
                } icon: {
                    Image(systemName: "lock.fill")
                }
                Text(notice)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Theme.Role.uncertain.opacity(0.15),
                in: RoundedRectangle(cornerRadius: Theme.Radius.tile))
            .foregroundStyle(Theme.Role.uncertain)
            .accessibilityElement(children: .combine)
        }
    }
}
