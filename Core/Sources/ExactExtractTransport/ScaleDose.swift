import ExactExtractCore
import Foundation

/// Whether the scale is holding the dose we told it to.
///
/// ### Why this needs a type at all
///
/// `setDoseWeight` is the one command on the Bookoo that answers. Measured on a
/// Themis Ultra: a `03 0F` powder frame arrives ~190 ms after the write,
/// carrying the value the scale applied, and powder frames are never
/// spontaneous. Everywhere else on this device — `tare`, `stopTimer`,
/// `resetTimer` — a completed write means *delivered* and nothing more, and
/// confirmation has to be inferred from the weight stream. Here it is free, so
/// it would be a waste to drop the frame, which is exactly what
/// `DashboardModel` did until this existed.
///
/// ### The two things it is really for
///
/// - **Catching a scale that is too old.** `setDoseWeight` wants firmware
///   ≥ V3.2.4 beta / V4.0.0, and the owner's unit is not version-recorded
///  . An older scale is expected to ignore the command in silence,
///   so the *absence* of the echo is the only signal that would ever tell us.
///   That is ``State/unacknowledged(grams:)``, and it is why this type owns a
///   deadline rather than just matching frames as they arrive.
/// - **Not lying about a match.** The wire carries grams ×10, so the comparison
///   has to be against ``BookooCommand/quantisedDoseGrams(_:)`` and not against
///   the number the user typed. Asking for 18.04 g and reading 18.00 g back is
///   a scale that obeyed, not a scale that disagreed.
///
/// ### Whose dose wins
///
/// The app's. The scale's dial can set a dose by hand, and pushing ours
/// overwrites it without asking. That is a deliberate choice rather than an
/// oversight: the app is where the shot is recorded, `RecordedShot.brewRatio`
/// is the source of truth for the ratio, and a scale display
/// disagreeing with the archive is worse than a hand-set value being replaced.
/// The scale's own ratio is display-only — the 20-byte weight frame carries no
/// ratio field — so nothing downstream reads what this overwrites.
public struct ScaleDoseTracker: Equatable, Sendable {

    /// How long to wait for the echo before calling the command unacknowledged.
    ///
    /// The measured round trip is ~190 ms and the scale streams at ~10 Hz, so
    /// this is over an order of magnitude of headroom. It is generous on
    /// purpose: the failure this deadline detects — firmware too old to know
    /// the command — is permanent, so being slow to report it costs nothing,
    /// while calling it early on a momentarily busy radio would put a false
    /// "your scale is too old" in front of someone whose scale is fine.
    public static let echoDeadline: TimeInterval = 2.0

    /// Grams of slack allowed between what we sent and what came back.
    ///
    /// The comparison is already made against the quantised value, so a
    /// correct scale should echo *exactly*. This exists only to keep a
    /// floating-point representation of 18.0 from failing against another
    /// representation of 18.0, and is deliberately far below the 0.1 g the
    /// wire can express — anything a person could have meant differently shows
    /// up as a mismatch.
    public static let tolerance: Double = 0.01

    public enum State: Equatable, Sendable {
        /// Nothing has been sent this connection.
        case unset
        /// Sent, and the deadline has not passed.
        case pending(grams: Double)
        /// The scale echoed what we sent.
        case confirmed(grams: Double)
        /// The scale echoed something else. `sent` is already quantised.
        case mismatch(sent: Double, echoed: Double)
        /// No echo before the deadline. The likely cause is firmware below the
        /// command's floor, so it is reported as a fact about the scale rather
        /// than as a transport error.
        case unacknowledged(grams: Double)
    }

    public private(set) var state: State = .unset

    /// The quantised grams currently awaiting an echo, if any.
    private var awaiting: Double?
    private var deadline: Date?

    public init() {}

    /// Record that ``BookooCommand/setDoseWeight(grams:)`` has gone out.
    ///
    /// Takes the requested grams and stores the quantised value, so every
    /// later comparison is against what the wire actually carried.
    public mutating func sent(grams: Double, at now: Date = Date()) {
        let quantised = BookooCommand.quantisedDoseGrams(grams)
        awaiting = quantised
        deadline = now.addingTimeInterval(Self.echoDeadline)
        state = .pending(grams: quantised)
    }

    /// Feed in a `03 0F` powder frame's decoded grams.
    ///
    /// An echo arriving with nothing outstanding is ignored rather than treated
    /// as a mismatch. We have never seen a spontaneous powder frame, but a
    /// firmware that emitted one — or a second app on the same scale setting a
    /// dose — would otherwise raise a mismatch against a command we never sent.
    public mutating func observed(echo grams: Double) {
        guard let awaiting else { return }
        state =
            abs(grams - awaiting) <= Self.tolerance
            ? .confirmed(grams: awaiting)
            : .mismatch(sent: awaiting, echoed: grams)
        self.awaiting = nil
        deadline = nil
    }

    /// Let the deadline expire. Safe to call on any cadence; it does nothing
    /// until something is outstanding and its deadline has passed.
    public mutating func tick(now: Date = Date()) {
        guard let awaiting, let deadline, now >= deadline else { return }
        state = .unacknowledged(grams: awaiting)
        self.awaiting = nil
        self.deadline = nil
    }

    /// Forget everything. Called when the link drops: a dose is state held
    /// inside the scale, and a scale that went away and came back has not
    /// necessarily kept it — reporting the old value as still confirmed would
    /// be asserting something about a device we stopped talking to.
    public mutating func reset() {
        state = .unset
        awaiting = nil
        deadline = nil
    }
}

extension ScaleDoseTracker.State {

    /// A short phrase for the UI, or `nil` when there is nothing worth saying.
    ///
    /// `nil` for both `unset` and `confirmed`: before anything is sent there is
    /// no story, and a scale that did what it was told is the expected case —
    /// annotating success is how a panel fills up with text nobody reads. Only
    /// the two failures speak.
    public var caption: String? {
        switch self {
        case .unset, .confirmed:
            nil
        case .pending:
            "sending…"
        case .mismatch(let sent, let echoed):
            String(format: "scale is holding %.1f g, not %.1f g", echoed, sent)
        case .unacknowledged:
            "the scale did not acknowledge — its firmware may be too old"
        }
    }
}
