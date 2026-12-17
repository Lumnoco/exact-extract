import ExactExtractCore
import ExactExtractStore
import ExactExtractTransport

/// Whether a weight shot may start, judged before anything is sent.
///
/// A weight shot only ends by itself when the machine can weigh it: the last
/// stage running out does not stop the pump, and in weight mode the machine
/// ignores a volume target too (2026-09-26 findings §3; firmware emulation,
/// `TheHoldAfterTheLastStage`). The machine weighs with the Bookoo linked to
/// it, and nothing else.
enum StartShotGate {

    enum Refusal: Equatable {
        /// . The Bookoo is on the iPad's own link, so the machine has no
        /// scale. A bound accessory does not advertise, so it is one or the other.
        case scaleNotVisibleToMachine
        /// . The machine's module says the Bookoo is not linked.
        case bookooNotLinked
        /// . The module has not said. The vendor app refuses here too
        /// (`startMakeCheck`): unknown is not linked.
        case bookooLinkUnknown

        var message: String {
            switch self {
            case .scaleNotVisibleToMachine:
                "Start refused: the machine can't see a scale linked to this iPad, so a weight shot "
                    + "would not stop by itself. Use a volume target, or link the Bookoo to the machine."
            case .bookooNotLinked:
                "Start refused: the machine reports the Bookoo is not connected, so a weight shot "
                    + "would not stop by itself. Wake the Bookoo and try again, or use a volume target."
            case .bookooLinkUnknown:
                "Start refused: the machine hasn't said whether the Bookoo is connected. Asked it "
                    + "again; try Start in a moment, or use a volume target."
            }
        }
    }

    /// Why this shot must not start, or `nil`. A volume shot always may: the
    /// machine ends it on its own pumped volume.
    static func refusal(
        brewByWeight: Bool, weightComesFromMachine: Bool, scale: AccessoryLink.Status
    ) -> Refusal? {
        guard brewByWeight else { return nil }
        guard weightComesFromMachine else { return .scaleNotVisibleToMachine }
        switch scale {
        case .linked: return nil
        case .unlinked: return .bookooNotLinked
        case .unknown: return .bookooLinkUnknown
        }
    }

    /// Why a Start that passed the gate did not press.
    static func message(for error: LitaSession.StartShotError) -> String {
        switch error {
        case .notUploadable(let reason):
            "Start refused: \(reason)."
        case .stepFailed(let step, let failure):
            "Start stopped before the press: \(step) failed (\(failure))."
        case .shotStartedDuringUpload:
            "A shot started while the curve was uploading, so START did not press."
        }
    }

    /// What the operator is told when the model stops a weight shot because the
    /// machine reported the Bookoo gone mid-shot.
    static let scaleLostMidShot =
        "Stopped: the machine reported the Bookoo disconnected during a weight shot, and nothing "
        + "else would have ended it."
}

/// Which target ends a replayed free run.
///
/// A profile saved from a free run keeps its pumped volume and, when a scale
/// recorded the run, the weight in the cup. It replays on the target it was
/// saved with (the save sheet offers weight first, because a weight target
/// absorbs the beans ageing and a volume one does not), but on weight only
/// while the machine can weigh the shot; otherwise volume, and the screen says
/// why. A pick on the Yield tile beats both, and Start's gate still refuses a
/// weight replay the machine could not end.
enum ReplayTarget {

    /// Set `profile`'s target to the operator's `pick`, or else to what it was
    /// saved with, falling back to volume when the machine cannot weigh. A
    /// saved Volume used to be overridden whenever the scale was visible
    ///. A profile that does not offer both is left as saved.
    static func resolve(_ profile: inout ProfileRecord, pick: Bool?, refusal: StartShotGate.Refusal?) {
        guard profile.offersBothTargets else { return }
        profile.recipe.brewByWeight = pick ?? (profile.recipe.brewByWeight && refusal == nil)
    }

    /// Why the default is volume, or `nil` when the machine can stop on weight.
    static func whyVolume(_ refusal: StartShotGate.Refusal?) -> String? {
        switch refusal {
        case nil: nil
        case .scaleNotVisibleToMachine:
            "Volume, because the scale is linked to this iPad and not the machine, so the machine can't stop on weight."
        case .bookooNotLinked:
            "Volume, because the machine reports the Bookoo is not connected."
        case .bookooLinkUnknown:
            "Volume, because the machine hasn't said whether the Bookoo is connected."
        }
    }
}
