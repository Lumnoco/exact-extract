import ExactExtractCore
import Foundation
import Observation

/// The app-side wrapper around ``StopAtWeightController``,
/// extracted from ``DashboardModel``.
///
/// The *algorithm* — projecting yield from weight and flow, and deciding when to
/// stop — lives in the Core ``StopAtWeightController`` and is tested there. This
/// owns the UI-facing state around it: the target, whether it is armed, the
/// live projection, and the outcome string the panel shows. It deliberately does
/// **not** send the stop: that drives the machine and needs the session and the
/// safety gate, so ``DashboardModel`` does it when ``observe(weight:flow:elapsed:shotRunning:)``
/// returns ``Decision/stop``. Arming's *availability* (the blocker) also stays in
/// the model, which is the only place that knows the live link and control state;
/// this type is told the answer via `blocked:` rather than recomputing it.
@MainActor
@Observable
final class StopAtWeightCoordinator {

    /// Target mass in the cup, grams. Two-way bound by the control panel's
    /// slider; assigning it retargets the controller.
    var target: Double {
        didSet { controller.setTarget(target) }
    }

    private(set) var armed = false
    private(set) var projection: Double?
    /// What happened last time it fired, or why it disarmed. Displayed.
    private(set) var outcome: String?

    private var controller: StopAtWeightController

    /// The flow floor below which a reading is noise, sourced from the
    /// controller's own configuration so the display damping and the controller
    /// cannot disagree about what counts as flowing.
    var minimumFlowForPrediction: Double { controller.configuration.minimumFlowForPrediction }

    init(target: Double = 36) {
        self.target = target
        self.controller = StopAtWeightController(
            configuration: StopAtWeightController.Configuration(target: target))
    }

    /// Arm or disarm. `blocked` is the model's live blocker (arming is refused
    /// while it is `true`); disarming always succeeds.
    func setArmed(_ armed: Bool, blocked: Bool) {
        guard armed else {
            self.armed = false
            projection = nil
            return
        }
        guard !blocked else { return }
        controller.reset()
        controller.setTarget(target)
        self.armed = true
        outcome = nil
        projection = nil
    }

    /// Disarm and record why — e.g. the scale it was armed against dropped.
    ///
    /// A stop-at-weight armed against a scale we can no longer hear is a promise
    /// we cannot keep, so this disarms loudly rather than waiting for a reading
    /// that is not coming.
    func disarm(reason: String) {
        armed = false
        projection = nil
        outcome = reason
    }

    /// Reset the underlying controller **without** changing the armed state.
    ///
    /// For the scale being tared to line its timer up with the shot:
    /// the target has not changed and the arming still stands, but the weight
    /// series it projects from restarts at zero.
    func resetController() {
        controller.reset()
    }

    enum Decision: Equatable {
        case keepPouring
        case stop
    }

    /// Feed one scale report. Updates the live projection, or — on a stop —
    /// disarms and records the outcome, and returns whether the caller should
    /// send the machine stop. A no-op (``Decision/keepPouring``) unless armed and
    /// a shot is actually running.
    func observe(weight: Double, flow: Double, elapsed: Double, shotRunning: Bool) -> Decision {
        guard armed, shotRunning else { return .keepPouring }
        switch controller.observe(weight: weight, flow: flow, elapsed: elapsed) {
        case .keepPouring:
            projection = controller.lastProjection
            return .keepPouring
        case .stop(let reason):
            armed = false
            projection = nil
            outcome = Self.describe(reason)
            return .stop
        }
    }

    // MARK: Backstop

    /// The deadline for the weight shot our Start shot began, if any.
    ///
    /// Held here rather than on ``DashboardModel`` because it is the same kind
    /// of thing as stop-at-weight (a condition under which the app stops a shot
    /// it is watching), and it ends the same way, through the model's stop.
    private(set) var backstop: ShotBackstop?

    /// Whether the armed backstop's shot has been seen running yet.
    ///
    /// Start shot returns when the press echoes, before any poll has seen the
    /// clock move, so "not running" on the first reports means "not started
    /// yet", not "over". Only running → not running ends the shot.
    private var backstopSawRunning = false

    /// Arm the backstop for a shot our Start shot just began. `nil` (a volume
    /// shot) clears it.
    func armBackstop(_ backstop: ShotBackstop?) {
        self.backstop = backstop
        backstopSawRunning = false
    }

    /// Feed one machine shot-clock reading. Returns ``Decision/stop`` once, when
    /// the deadline passes during a running shot, and records why. A shot that
    /// ends on its own clears the backstop, so it cannot fire on a later shot.
    func observeShotClock(_ seconds: Double?, shotRunning: Bool) -> Decision {
        guard let backstop else { return .keepPouring }
        guard shotRunning else {
            if backstopSawRunning { self.backstop = nil }
            return .keepPouring
        }
        backstopSawRunning = true
        guard let seconds, backstop.isDue(shotClock: seconds) else { return .keepPouring }
        self.backstop = nil
        outcome = String(format: "backstop: stopped at %.0f s, ", seconds) + backstop.reason
        return .stop
    }

    private static func describe(_ reason: StopAtWeightController.StopReason) -> String {
        switch reason {
        case .predicted(let projected):
            String(format: "stopped on a projection of %.1f g", projected)
        case .reached(let weight):
            String(format: "stopped at a measured %.1f g", weight)
        }
    }
}
