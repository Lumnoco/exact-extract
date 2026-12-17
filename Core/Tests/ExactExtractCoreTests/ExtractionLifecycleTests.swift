import Foundation
import Testing

@testable import ExactExtractCore

/// The three bugs `ExtractionLifecycle` exists to keep fixed, replayed
/// as the event orders that caused them, with no model, session or clock.
@Suite("Extraction lifecycle")
struct ExtractionLifecycleTests {

    let first = Date(timeIntervalSince1970: 1_000)
    let second = Date(timeIntervalSince1970: 1_100)

    /// A shot pulled and ended by the machine, left on screen.
    private func finishedShot() -> ExtractionLifecycle {
        var life = ExtractionLifecycle()
        let closed = life.runBegan(hasSamples: false, replacingRunningShot: false)
        let opened = life.segmentStarted(observedStart: first)
        let finished = life.segmentEnded()
        #expect(!closed)
        #expect(opened)
        #expect(finished, "no STOP was pressed, so it finished")
        return life
    }

    /// A shot the operator stopped, left open.
    private func pausedShot() -> ExtractionLifecycle {
        var life = ExtractionLifecycle()
        _ = life.runBegan(hasSamples: false, replacingRunningShot: false)
        _ = life.segmentStarted(observedStart: first)
        life.operatorPressedStop(runningShotStart: first)
        let finished = life.segmentEnded()
        #expect(!finished, "the operator interrupted it")
        return life
    }

    /// . The tag decides whether a shot is hidden from History, so the
    /// wrong answer is a real shot nobody can find.
    @Test("An extraction is an M run if its first run was, and a later segment cannot change that")
    func manualRunIsDecidedOnce() {
        var life = ExtractionLifecycle()
        #expect(life.isManualRun == nil, "nothing has said how it began yet")
        life.originObserved(manual: true)
        life.originObserved(manual: false)
        #expect(life.isManualRun == true)

        var shot = ExtractionLifecycle()
        shot.originObserved(manual: false)
        shot.originObserved(manual: true)
        #expect(shot.isManualRun == false, "an M pulse joining a real shot must not hide it")
    }

    @Test("The M-run tag goes when the extraction ends or the link drops")
    func manualRunTagIsDropped() {
        var ended = ExtractionLifecycle()
        ended.originObserved(manual: true)
        ended.end()
        #expect(ended.isManualRun == nil)

        var dropped = ExtractionLifecycle()
        dropped.originObserved(manual: true)
        dropped.linkLost()
        #expect(dropped.isManualRun == nil)
    }

    @Test("A shot that ended itself is complete, and the next run closes it")
    func terminusClosesOnNextRun() {
        var life = finishedShot()
        #expect(life.isComplete(shotRunning: false, hasSamples: true))
        #expect(!life.isPaused(shotRunning: false, hasSamples: true))
        let closed = life.runBegan(hasSamples: true, replacingRunningShot: false)
        #expect(closed, "back-to-back doubles must not weld into one row")
    }

    @Test("A stopped shot is paused, and a run without Resume starts a new shot")
    func pausedWithoutResumeCloses() {
        var life = pausedShot()
        #expect(life.isPaused(shotRunning: false, hasSamples: true))
        let closed = life.runBegan(hasSamples: true, replacingRunningShot: false)
        #expect(closed)
    }

    @Test("An armed Resume continues the extraction and keeps its first start")
    func armedResumeContinues() {
        var life = pausedShot()
        life.armResume(shotRunning: false, hasSamples: true)
        #expect(life.resumeArmed)

        let closed = life.runBegan(hasSamples: true, replacingRunningShot: false)
        #expect(!closed)
        #expect(!life.resumeArmed, "spent by the run start")
        let opened = life.segmentStarted(observedStart: second)
        #expect(!opened, "a resume, not a new extraction")
        #expect(life.startedAt == first, "a resume must not restamp the start")
    }

    @Test("Resume arms only while paused")
    func resumeArmsOnlyWhilePaused() {
        var running = pausedShot()
        running.armResume(shotRunning: true, hasSamples: true)
        #expect(!running.resumeArmed)

        var empty = ExtractionLifecycle()
        empty.armResume(shotRunning: false, hasSamples: false)
        #expect(!empty.resumeArmed)

        var finished = finishedShot()
        finished.armResume(shotRunning: false, hasSamples: true)
        #expect(!finished.resumeArmed, "a finished shot is not resumable")
    }

    @Test("A late .shotStarted for the stopped shot does not wipe the STOP")
    func lateStartKeepsTheStop() {
        var life = ExtractionLifecycle()
        _ = life.runBegan(hasSamples: false, replacingRunningShot: false)
        // State already reads running with this start; its `.shotStarted` is
        // still queued when the operator presses STOP.
        life.operatorPressedStop(runningShotStart: first)
        _ = life.segmentStarted(observedStart: first)
        let finished = life.segmentEnded()
        #expect(!finished, "filed as finished, it could never be resumed")
    }

    @Test("A STOP aimed at no shot, or another one, does not leak into the next")
    func strayStopIsCleared() {
        var ignored = ExtractionLifecycle()
        ignored.operatorPressedStop(runningShotStart: nil)
        _ = ignored.segmentStarted(observedStart: first)
        let ignoredFinished = ignored.segmentEnded()
        #expect(ignoredFinished)

        var stale = ExtractionLifecycle()
        stale.operatorPressedStop(runningShotStart: first)
        _ = stale.segmentStarted(observedStart: second)
        let staleFinished = stale.segmentEnded()
        #expect(staleFinished)
    }

    @Test("A run that replaces one still running closes it")
    func replacingRunCloses() {
        var life = ExtractionLifecycle()
        _ = life.runBegan(hasSamples: false, replacingRunningShot: false)
        _ = life.segmentStarted(observedStart: first)
        let closed = life.runBegan(hasSamples: true, replacingRunningShot: true)
        #expect(closed)
    }

    @Test("The start is handed to the archive once")
    func startIsTakenOnce() {
        var life = finishedShot()
        let taken = life.takeStartForArchive()
        let again = life.takeStartForArchive()
        #expect(taken == first)
        #expect(again == nil, "a second archive must find nothing to file")
    }

    @Test("Ending the extraction disarms a pending Resume")
    func endDisarmsResume() {
        var life = pausedShot()
        life.armResume(shotRunning: false, hasSamples: true)
        life.end()
        #expect(!life.resumeArmed, "the button must not say the next run resumes nothing")
        #expect(life.startedAt == nil)
        #expect(!life.reachedTerminus)
    }
}
