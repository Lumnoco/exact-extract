import ExactExtractCore
import ExactExtractStore

/// What the "On Start" card's Milo button may do for the armed profile.
///
/// The owner chose a button, not an automatic send (2026-09-27): the push moves
/// the burrs at once. So the card says where the Milo is and offers to set it,
/// and this decides whether it can.
enum MiloGrindAction: Equatable {
    case send(microns: Int, rpm: Int)
    case alreadySet
    case adjusting
    case notReporting
    case notLinked(mode: Int)
    case profileHasNoGrind
    case outOfRange

    static func evaluate(profile: ProfileRecord, milo: MiloHeartbeat?) -> MiloGrindAction {
        guard let gap = profile.grind.value else { return .profileHasNoGrind }
        return evaluate(microns: Int(gap.rounded()), rpm: profile.grindRPM, milo: milo)
    }

    /// The same decision for a grind that is not saved yet: the review step's
    /// dial, between shot 1 and shot 2.
    static func evaluate(microns: Int, rpm: Int?, milo: MiloHeartbeat?) -> MiloGrindAction {
        guard let rpm else { return .profileHasNoGrind }
        guard FF55.miloGapRange.contains(microns), FF55.miloSpeedRange.contains(rpm) else {
            return .outOfRange
        }
        guard let milo else { return .notReporting }
        guard milo.isLinked else { return .notLinked(mode: milo.modeIndex) }
        if milo.isAdjusting { return .adjusting }
        if milo.gapMicrons == microns, milo.speed == rpm { return .alreadySet }
        return .send(microns: microns, rpm: rpm)
    }

    var caption: String {
        switch self {
        case .send(let microns, let rpm): "Set Milo to \(microns) µm · \(rpm) rpm"
        case .alreadySet: "The Milo is at this profile's grind."
        case .adjusting: "The Milo is moving its burrs…"
        case .notReporting: "The Milo is not reporting through the machine."
        case .notLinked(let mode): "The Milo is in mode \(mode). Set it to Linked to let a profile set the grind."
        case .profileHasNoGrind: "Give this profile a grind size and speed to set the Milo from it."
        case .outOfRange: "The Milo takes 0–600 µm and 200–1200 rpm."
        }
    }
}
