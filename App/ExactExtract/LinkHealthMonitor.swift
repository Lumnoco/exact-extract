import ExactExtractTransport
import Foundation
import Observation

/// Decides when a link has been unhealthy long enough to be worth offering a
/// Retry for, extracted from ``DashboardModel``.
///
/// This is pure timing/decision logic over the two links' states. It holds no
/// link and drives nothing: ``DashboardModel`` feeds it the current machine and
/// scale states on its ticker and reads back whether each needs attention.
/// Retrying a link — and the transport calls that entails — stays in the model,
/// which owns the session and the scale; this type only tracks *how long* each
/// has been unhappy and answers *whether that is long enough to surface*.
///
/// Kept `@Observable` so the model can expose the two flags straight through to
/// the views' trouble rows without shuttling them into stored mirror properties.
@MainActor
@Observable
final class LinkHealthMonitor {

    /// Whether each device has been unhappy long enough to be worth offering a
    /// Retry for. Recomputed on the model's ticker rather than derived in the
    /// view, so the *passage of time* is a published change and the row can
    /// appear without anything else on the screen moving.
    private(set) var machineNeedsAttention = false
    private(set) var scaleNeedsAttention = false

    /// When each link last stopped being `.ready`, or `nil` while it is.
    private var machineDegradedSince: Date?
    private var scaleDegradedSince: Date?

    /// How long a link may be unhealthy before a Retry is offered.
    ///
    /// Long enough that the ordinary `disconnected → scanning → connecting →
    /// ready` walk at launch does not flash a reconnect row at someone who has
    /// simply opened the app; short enough to be useful inside a 30-second shot.
    /// `.failed` skips the wait entirely — that state is terminal until something
    /// retries, so there is nothing to wait for.
    static let attentionGrace: TimeInterval = 5

    /// Fold the current state of both links into the attention flags.
    ///
    /// Polling the states on a tick rather than hooking their transitions is
    /// deliberate: what this needs is a *duration*, and a duration needs a clock
    /// tick regardless, so reading the current state on the same tick keeps one
    /// code path instead of an edge handler plus a timer that have to agree.
    ///
    /// A link that is up but silent counts as needing attention too — the
    /// "Connected, silent" state an armed stop-at-weight cannot survive. It is
    /// surfaced through the same flag, though Retry is the wrong fix for it; the
    /// row says what is happening and lets the operator decide.
    func refresh(
        machineLink: LinkState, machineLive: Bool,
        scaleLink: LinkState, scaleLive: Bool,
        now: Date = Date()
    ) {
        if machineLink == .ready {
            machineDegradedSince = nil
        } else if machineDegradedSince == nil {
            machineDegradedSince = now
        }
        machineNeedsAttention = Self.needsAttention(
            machineLink, live: machineLive, since: machineDegradedSince, now: now)

        if scaleLink == .ready {
            scaleDegradedSince = nil
        } else if scaleDegradedSince == nil {
            scaleDegradedSince = now
        }
        scaleNeedsAttention = Self.needsAttention(
            scaleLink, live: scaleLive, since: scaleDegradedSince, now: now)
    }

    /// Restart the machine link's grace clock after a retry, so a retry that
    /// lands in `.connecting` gets the same grace a fresh connection gets rather
    /// than re-offering itself on the next tick.
    func machineRetried(now: Date = Date()) {
        machineDegradedSince = now
        machineNeedsAttention = false
    }

    func scaleRetried(now: Date = Date()) {
        scaleDegradedSince = now
        scaleNeedsAttention = false
    }

    private static func needsAttention(
        _ link: LinkState, live: Bool, since: Date?, now: Date
    ) -> Bool {
        if case .failed = link { return true }
        if link == .ready { return !live }
        guard let since else { return false }
        return now.timeIntervalSince(since) >= attentionGrace
    }
}
