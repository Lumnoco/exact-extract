import ExactExtractCore
import ExactExtractTransport
import Foundation

extension SafetyDenial {
    /// The refusal as the operator reads it, surfaced through
    /// ``DashboardModel``'s `lastDenial`.
    var operatorMessage: String {
        switch self {
        case .controlDisabled:
            "Control is switched off."
        case .addressUndocumented(let address):
            String(format: "Address 0x%04X is not in the confirmed map.", address)
        case .safeRangeUnknown(let address):
            String(format: "No confirmed safe range for 0x%04X.", address)
        case .valueOutOfRange(let address, let value, let allowed):
            String(
                format: "%d is outside %d…%d for 0x%04X.",
                value, allowed.lowerBound, allowed.upperBound, address)
        // The issue number stays in the code, not on screen (owner).
        case .blockedPending(_, let detail):
            "Blocked: \(detail)"
        case .permanentlyBlocked(let reason):
            "Permanently blocked: \(reason)"
        case .confirmationRequired(let action):
            "Confirm first: \(action)"
        case .pressRequired(let address, let action):
            String(format: "0x%04X takes a press, not a held ON (%@).", address, action)
        case .firmwareUnread:
            "Readings only: the machine's firmware version has not been read yet."
        case .firmwareUntested(let build):
            "Readings only: this app has not been tested on firmware \(build.version)."
        }
    }
}
