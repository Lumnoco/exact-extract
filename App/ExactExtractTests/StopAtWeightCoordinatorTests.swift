import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtract

/// The app-side stop-at-weight wrapper extracted from `DashboardModel`.
/// These cover the coordinator's own responsibilities — arming gate, the
/// running/armed guards, and the decision it hands back — not the Core
/// controller's projection algorithm, which is tested in `StopAtWeightTests`.
@Suite("Stop-at-weight coordinator", .serialized)
@MainActor
struct StopAtWeightCoordinatorTests {

    @Test("Arming is refused while blocked")
    func armingRefusedWhenBlocked() {
        let c = StopAtWeightCoordinator(target: 36)
        c.setArmed(true, blocked: true)
        #expect(!c.armed)
    }

    @Test("Arming succeeds when not blocked")
    func armingSucceeds() {
        let c = StopAtWeightCoordinator(target: 36)
        c.setArmed(true, blocked: false)
        #expect(c.armed)
    }

    @Test("Disarming always succeeds and clears the projection")
    func disarming() {
        let c = StopAtWeightCoordinator(target: 36)
        c.setArmed(true, blocked: false)
        c.setArmed(false, blocked: false)
        #expect(!c.armed)
        #expect(c.projection == nil)
    }

    @Test("A report does nothing until armed")
    func ignoredUntilArmed() {
        let c = StopAtWeightCoordinator(target: 36)
        // A stop-worthy sample, but not armed → keepPouring, nothing fires.
        let d = c.observe(weight: 50, flow: 1, elapsed: 10, shotRunning: true)
        #expect(d == .keepPouring)
        #expect(!c.armed)
    }

    @Test("A report does nothing while no shot is running")
    func ignoredWhenNotRunning() {
        let c = StopAtWeightCoordinator(target: 36)
        c.setArmed(true, blocked: false)
        let d = c.observe(weight: 50, flow: 1, elapsed: 10, shotRunning: false)
        #expect(d == .keepPouring)
        #expect(c.armed, "still armed — it just was not asked to act")
    }

    @Test("Reaching the target stops, disarms, and records the outcome")
    func reachingTargetStops() {
        let c = StopAtWeightCoordinator(target: 36)
        c.setArmed(true, blocked: false)
        // Well past the 36 g target, after the ignore-before window (5 s): the
        // controller's measured-target safety net fires regardless of flow.
        let d = c.observe(weight: 50, flow: 1, elapsed: 10, shotRunning: true)
        #expect(d == .stop)
        #expect(!c.armed, "a fired stop disarms")
        #expect(c.projection == nil)
        #expect(c.outcome?.contains("measured") == true)
    }

    @Test("disarm(reason:) disarms and records why")
    func disarmReason() {
        let c = StopAtWeightCoordinator(target: 36)
        c.setArmed(true, blocked: false)
        c.disarm(reason: "disarmed — the scale disconnected")
        #expect(!c.armed)
        #expect(c.outcome == "disarmed — the scale disconnected")
    }
}

/// the app's deadline for a weight shot the machine won't stop.
@Suite("Shot backstop in the coordinator", .serialized)
@MainActor
struct ShotBackstopCoordinatorTests {

    /// The runaway's curve: 60 g, one 5 s stage, so the deadline is 35 s.
    private func armed() -> StopAtWeightCoordinator {
        let c = StopAtWeightCoordinator()
        c.armBackstop(ShotBackstop(recipe: SlotRecipe(
            brewByWeight: true, weight: 60,
            stages: [BrewStage(time: 5, bar: 9, priority: .pressure)])))
        return c
    }

    @Test("It survives the polls before the shot is seen running")
    func survivesTheStartRace() {
        let c = armed()
        // Start shot returns on the press echo; the next reports can still
        // read "not running", even carrying the previous shot's frozen clock.
        #expect(c.observeShotClock(62.3, shotRunning: false) == .keepPouring)
        #expect(c.observeShotClock(0.2, shotRunning: false) == .keepPouring)
        #expect(c.backstop != nil)
        #expect(c.observeShotClock(35, shotRunning: true) == .stop)
    }

    @Test("It fires once, at the deadline, with a reason")
    func firesOnceAtTheDeadline() {
        let c = armed()
        #expect(c.observeShotClock(34.9, shotRunning: true) == .keepPouring)
        #expect(c.observeShotClock(35.0, shotRunning: true) == .stop)
        // The reason in plain words; issue numbers stay off screen.
        #expect(c.outcome?.contains("weight target was not reached") == true)
        #expect(c.outcome?.contains("KEV-") == false)
        #expect(c.observeShotClock(36.0, shotRunning: true) == .keepPouring)
    }

    @Test("A shot that ends by itself clears it, so a later shot is not stopped")
    func clearedWhenTheShotEnds() {
        let c = armed()
        #expect(c.observeShotClock(10, shotRunning: true) == .keepPouring)
        #expect(c.observeShotClock(12, shotRunning: false) == .keepPouring)
        #expect(c.backstop == nil)
        #expect(c.observeShotClock(40, shotRunning: true) == .keepPouring)
    }

    @Test("A volume shot arms nothing")
    func volumeArmsNothing() {
        let c = StopAtWeightCoordinator()
        c.armBackstop(ShotBackstop(recipe: SlotRecipe(brewByWeight: false, water: 60)))
        #expect(c.observeShotClock(500, shotRunning: true) == .keepPouring)
    }
}
