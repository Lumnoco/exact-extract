import ExactExtractTransport
import SwiftUI

/// How one device's link reads at a glance.
///
/// This replaces an 8pt filled circle. The circle was colour and nothing else,
/// which failed three ways at once: it was too small to resolve at arm's length
/// from a machine, it put the entire state on the one channel a red/green
/// colour-vision deficiency removes, and the pair it leaned on hardest —
/// green "Live" against yellow "Connected, silent" — is the distinction an
/// armed stop-at-weight cannot survive getting wrong.
///
/// So every state carries **three** channels: a word, an SF Symbol whose
/// silhouette differs from its neighbours', and a colour. Drop the colour and
/// the state is still readable; that is the test this type has to pass, and the
/// symbols were chosen for greyscale separation rather than for looking like a
/// set.
struct LinkStatus: Equatable {

    /// One or two words. Shown, and read aloud.
    let word: String
    /// Chosen for silhouette, not for family resemblance.
    let symbol: String
    let tint: Color
    /// Why, in English, when the state is one that needs explaining.
    let reason: String?
    /// Whether this state is one a person should do something about.
    let isTrouble: Bool

    /// The shared mapping. Both devices use it — the machine and the scale are
    /// separate links with separate state, but "what does `.connecting` look
    /// like" is not a per-device question, and answering it twice is how the
    /// two drift apart.
    ///
    /// `silentWord` is the one genuine difference. A machine that is connected
    /// and not reporting is "Silent"; so is a scale. The wording stays a
    /// parameter because the two panels have different amounts of room and the
    /// call sites should be able to say so without reaching into this switch.
    static func describing(
        _ link: LinkState,
        reportingLive: Bool,
        silentWord: String = "Silent"
    ) -> LinkStatus {
        switch link {
        case .ready where reportingLive:
            LinkStatus(
                word: "Live", symbol: "waveform.path.ecg", tint: Theme.Role.live,
                reason: nil, isTrouble: false)

        case .ready:
            // Connected, and saying nothing. Deliberately *not* folded in with
            // "Live" under a single green: the link is up, so a reconnect is
            // not the answer, but no number on the screen is arriving any more.
            LinkStatus(
                word: silentWord, symbol: "waveform.slash", tint: Theme.Role.transitional,
                reason: "connected, but no reports are arriving", isTrouble: true)

        case .scanning:
            LinkStatus(
                word: "Scanning", symbol: "dot.radiowaves.left.and.right",
                tint: Theme.Role.transitional, reason: "scanning for the device",
                isTrouble: false)

        case .connecting:
            LinkStatus(
                word: "Connecting", symbol: "arrow.triangle.2.circlepath",
                tint: Theme.Role.transitional, reason: "connecting", isTrouble: false)

        case .disconnected:
            LinkStatus(
                word: "Disconnected", symbol: "antenna.radiowaves.left.and.right.slash",
                tint: .secondary, reason: "not connected", isTrouble: true)

        case .failed(let error):
            LinkStatus(
                word: "Failed", symbol: "exclamationmark.triangle.fill",
                tint: Theme.Role.danger, reason: LinkStatus.describe(error), isTrouble: true)
        }
    }

    /// A ``LinkError`` in words.
    ///
    /// The dashboard used to interpolate the enum case straight into a
    /// subheadline — "Failed — peripheralNotFound". That is a symbol name, not
    /// a reason, and it is the only thing the screen offered someone whose
    /// machine had dropped. Each of these says what happened and, where the
    /// answer is not "press Retry", what to do instead.
    static func describe(_ error: LinkError) -> String {
        switch error {
        case .bluetoothUnavailable(let detail):
            "Bluetooth is unavailable — \(detail)"
        case .peripheralNotFound:
            "not found while scanning — is it powered on and in range?"
        case .serviceNotFound:
            "connected, but the expected BLE service was not there"
        case .characteristicNotFound:
            "connected, but a required characteristic was missing"
        case .characteristicNotWritable:
            "the write characteristic will not accept writes"
        case .disconnected(let detail):
            detail.map { "disconnected — \($0)" } ?? "disconnected"
        case .timedOut:
            "timed out"
        case .notConnected:
            "not connected"
        case .payloadTooLarge(let bytes, let maximum):
            "a \(bytes)-byte frame exceeds the \(maximum)-byte MTU"
        case .underlying(let detail):
            detail
        }
    }
}

/// A link's state as a status light: a coloured dot, the device's name, and —
/// only when the link is not live — the state's word in its colour.
///
/// No pill: a filled capsule beside the header's buttons read as one more
/// button. The healthy state is the one left to colour alone, because it is
/// the one nobody needs to act on; every state that wants attention still
/// says so in words, so colour is never the only channel for a problem.
struct StatusChip: View {

    let status: LinkStatus
    /// The device this describes. "Machine", "Scale".
    let device: String
    var compact = false

    var body: some View {
        HStack(spacing: Theme.Spacing.snug) {
            Circle()
                .fill(status.tint)
                .frame(width: 8, height: 8)
            Text(device)
                .foregroundStyle(.secondary)
            if status.word != "Live" {
                Text(status.word)
                    .fontWeight(.semibold)
                    .foregroundStyle(status.tint)
            }
        }
        .font(compact ? .caption : .subheadline)
        // Never wraps: "Disconnected" broken across two lines reads as two
        // states.
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(device): \(status.word)")
        .accessibilityValue(status.reason ?? "")
    }
}

/// The badge marking every number on the screen as invented.
///
/// One definition, two call sites — the header and the shot bar. It appears
/// twice because the header scrolls away and the bar does not, and the two must
/// say exactly the same thing in exactly the same voice: a badge that is loud
/// in one place and quiet in the other teaches people to stop reading it.
struct SimulatedBadge: View {

    var body: some View {
        Text("SIMULATED")
            .font(.caption2.weight(.bold))
            // Never wraps. It used to be free to break into "SIMU-" / "LATED"
            // at accessibility sizes, which is not a word and not a warning.
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Theme.Spacing.small)
            .padding(.vertical, Theme.Spacing.tight)
            .background(
                Theme.Role.uncertain.opacity(0.2),
                in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
            .foregroundStyle(Theme.Role.uncertain)
            .accessibilityLabel("Simulated data. Every number on this screen is invented.")
    }
}

/// A link in trouble, with the one thing that might fix it.
///
/// Before this, `.failed` rendered as grey subheadline text and the screen
/// offered nothing to press. The underlying `ReconnectingLink` does back off
/// and retry on its own, so this is not the only path back — but a person
/// standing at a machine that has just dropped mid-shot should not have to know
/// that, or wait out a backoff window, to ask for a retry.
struct LinkTroubleRow: View {

    let device: String
    let reason: String
    let isRetrying: Bool
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.small) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(Theme.Role.uncertain)
            VStack(alignment: .leading, spacing: 1) {
                Text(device)
                    .font(.caption.weight(.semibold))
                Text(reason)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.small)
            Button(action: retry) {
                if isRetrying {
                    ProgressView().controlSize(.small)
                } else {
                    Text("Retry")
                }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .disabled(isRetrying)
            .accessibilityLabel("Retry connecting to \(device)")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}
