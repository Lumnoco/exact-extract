import ExactExtractCore
import Foundation

/// What the landscape dashboard is for right now.
///
/// Three states, from the owner's review on 2026-09-27: choose a profile and
/// see what it will do; watch the shot against its target; then read the shot
/// against the target and decide whether to move the grinder.
enum ShotPhase: Equatable {
    /// Idle, nothing on screen: pick a profile. Its target, steps, grinder and
    /// coffee are what the screen shows.
    case select
    case running
    /// A shot is on screen, finished or stopped. It stays until the next run
    /// files it, or Reset does.
    case done

    static func current(isRunning: Bool, shotOnScreen: Bool) -> ShotPhase {
        if isRunning { return .running }
        return shotOnScreen ? .done : .select
    }
}

/// How the run on the machine was started, read from its run-status coils
///. The screen follows the machine, not the app's own buttons: an M
/// press on the machine is a manual run, and the profile's target does not
/// apply to it.
///
/// The three bits are OBSERVED on hardware, not confirmed.
enum RunOrigin: Equatable {
    /// `0x00B6`: a curve uploaded, then a press. What Start does, and the
    /// vendor app.
    case app
    /// `0x00B7`: a profiled run from a bare press on the machine, with no
    /// upload. It runs whatever curve the machine holds, which is probably the
    /// last one this app sent (unverified).
    case machineButton
    /// `0x00BA`: the M button's manual run. No profile, no target.
    case manual
    /// `0x00C1` bit 0: a free run, driven live from the slider. No
    /// profile, no target.
    case freeRun

    /// Whether the armed profile's target, steps and grinder apply to the run.
    /// Unknown (`nil`) is treated as the app's run, target shown.
    var followsProfile: Bool { self == .app || self == .machineButton }

    /// - Parameter statusCoils: both status blocks merged, indexed from
    ///   `0x00B6` (``MachineState/latestStatusCoils``).
    static func from(statusCoils: [Bool]?) -> RunOrigin? {
        guard let statusCoils else { return nil }
        func isOn(_ status: UInt16) -> Bool {
            let index = Int(status - LitaCoil.statusBlockA)
            return statusCoils.indices.contains(index) && statusCoils[index]
        }
        if isOn(LitaCoil.freeRunStatus) { return .freeRun }
        if isOn(LitaCoil.manualRunStatus) { return .manual }
        if isOn(LitaCoil.curveRunStatus) { return .app }
        if isOn(LitaCoil.profiledRunStatus) { return .machineButton }
        return nil
    }
}
