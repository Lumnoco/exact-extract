import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// Build telemetry the way the machine would report it, varying only what a
/// test cares about.
private func telemetry(
    elapsed: Double? = nil,
    warning: Int = 0,
    brew: Double = 93.2,
    weight: Double = 36,
    pumpedVolumeMl: Double = 20,
    targetWeightGrams: Double = 0,
    targetVolumeMl: Double = 0
) -> LitaTelemetry {
    LitaTelemetry(
        elapsedTime: elapsed,
        warningNumber: warning,
        steamTemperature: 123.4,
        brewTemperature: brew,
        pressure: 9,
        targetPressure: 9,
        pumpedVolumeMl: pumpedVolumeMl, pumpActiveTime: 0,
        scaleWeightWholeGrams: Int(weight),
        weight: weight,
        targetVolumeMl: targetVolumeMl,
        targetWeightGrams: targetWeightGrams,
        flow: 2.1,
        scaleFlow: 1.8,
        waterLevel: 320,
        waterTemperature: 92.5,
        registers: [])
}

private let t0 = Date(timeIntervalSince1970: 1_000_000)

@Suite("Report-driven state machine")
struct MachineReducerTests {

    // MARK: The rule the whole design exists for

    @Test("A successful start-shot command does not start a shot")
    func commandsDoNotDriveState() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)

        // The machine acknowledged the frame — the strongest possible evidence
        // short of a report, and still not enough.
        let outcome = CommandOutcome(
            id: UUID(),
            operation: .writeCoil(address: LitaCoil.make, on: true),
            attempts: 1,
            result: .succeeded(.coilWritten(address: LitaCoil.make, on: true)))
        let derived = MachineReducer.reduce(&state, .commandCompleted(outcome), at: t0)

        #expect(derived.isEmpty)
        #expect(state.shot.phase == .idle)
        #expect(state.shot.elapsed == nil)
        // Decent's early code trusted exactly this and had to be rewritten:
        // "it is not what the DE1 was told to do, but what it reports that it
        // is doing that causes transitions."
    }

    @Test("A CHANGE in the reported elapsed time is what starts a shot")
    func reportStartsShot() {
        // . This test used to be called "a report of a positive elapsed
        // time is what starts a shot", and that was measured false on hardware:
        // register 1 holds the previous shot's duration indefinitely, so a
        // non-zero value means nothing on its own. It is the *movement* that is
        // the signal.
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)

        // One report establishes a baseline and must NOT start a shot — a single
        // sample cannot tell a running clock from a frozen one.
        let baseline = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: 1.2)), at: t0)
        // Not empty — the first report also derives `.reportingBecameLive`.
        // What matters is that it does not claim a shot.
        #expect(!baseline.contains(.shotStarted))
        #expect(state.shot.phase == .idle)

        let derived = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: 1.4)),
            at: t0.addingTimeInterval(0.2))

        #expect(derived.contains(.shotStarted))
        #expect(state.shot.phase == .running)
        #expect(state.shot.elapsed == 1.4)
        #expect(state.shot.observedStart == t0.addingTimeInterval(0.2))
    }

    @Test("An idle machine repeating its last shot's duration never starts a shot")
    func residualNeverStartsShot() {
        // The bug this rule exists to prevent, straight from hardware: a
        // freshly-woken idle Lita reported elapsed 1.2 and held it across reads
        // a minute apart. The old rule fired `.shotStarted` on the first one and
        // could never fire `.shotEnded`, because that branch waited for a nil
        // the machine never sends. `ShotRecorder` would record a phantom shot.
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)

        var starts = 0
        for index in 0..<40 {
            let derived = MachineReducer.reduce(
                &state, .telemetryReported(telemetry(elapsed: 1.2)),
                at: t0.addingTimeInterval(Double(index)))
            starts += derived.filter { $0 == .shotStarted }.count
        }

        #expect(starts == 0)
        #expect(state.shot.phase == .idle)
    }

    @Test("A shot ends when the elapsed time stops advancing, not when it goes nil")
    func stalledElapsedEndsShot() {
        // Measured three ways on hardware (Runs 02, 04 and 04b): the
        // register freezes at the final duration and holds it. It does not zero,
        // so an end condition waiting for nil never fires.
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        MachineReducer.reduce(&state, .telemetryReported(telemetry(elapsed: 0.2)), at: t0)
        MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: 5.1)),
            at: t0.addingTimeInterval(5))
        #expect(state.shot.phase == .running)

        // Frozen, but not yet for long enough.
        let early = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: 5.1)),
            at: t0.addingTimeInterval(6))
        #expect(early.isEmpty)
        #expect(state.shot.phase == .running)

        let ended = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: 5.1)),
            at: t0.addingTimeInterval(5 + MachineReducer.elapsedStallTimeout))
        #expect(ended == [.shotEnded(duration: 5.1)])
        #expect(state.shot.phase == .idle)

        // And the frozen value stays as the baseline, so the machine going on
        // reporting 5.1 forever cannot start a phantom shot one step later.
        var laterStarts = 0
        for index in 1...20 {
            let derived = MachineReducer.reduce(
                &state, .telemetryReported(telemetry(elapsed: 5.1)),
                at: t0.addingTimeInterval(10 + Double(index)))
            laterStarts += derived.filter { $0 == .shotStarted }.count
        }
        #expect(laterStarts == 0)
    }

    @Test("A shot ends when the machine stops reporting a time, not when we send stop")
    func reportEndsShot() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        MachineReducer.reduce(&state, .telemetryReported(telemetry(elapsed: 1)), at: t0)
        MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: 27.5)), at: t0.addingTimeInterval(26))

        // Our stop command lands, and changes nothing.
        let stop = CommandOutcome(
            id: UUID(),
            operation: .writeCoil(address: LitaCoil.make, on: false),
            attempts: 1,
            result: .succeeded(.coilWritten(address: LitaCoil.make, on: false)))
        MachineReducer.reduce(&state, .commandCompleted(stop), at: t0.addingTimeInterval(27))
        #expect(state.shot.phase == .running)

        // The next report carries no time. *That* ends the shot.
        let derived = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: nil)), at: t0.addingTimeInterval(28))

        #expect(derived.contains(.shotEnded(duration: 27.5)))
        #expect(state.shot.phase == .idle)
        #expect(state.shot.elapsed == nil)
    }

    @Test("shotStarted fires once per shot, not on every report")
    func shotStartedIsNotRepeated() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)

        var starts = 0
        for (index, elapsed) in [0.5, 1.0, 1.5, 2.0].enumerated() {
            let derived = MachineReducer.reduce(
                &state,
                .telemetryReported(telemetry(elapsed: elapsed)),
                at: t0.addingTimeInterval(Double(index)))
            starts += derived.filter { $0 == .shotStarted }.count
        }

        #expect(starts == 1)
        #expect(state.shot.elapsed == 2.0)
        // The start time is pinned to the first report that *moved*, which is
        // the second one — the first only established the baseline.
        // This is the anchor for aligning a scale's series against the shot, so
        // it being one report late is a real cost of the rule and is recorded
        // here rather than hidden.
        #expect(state.shot.observedStart == t0.addingTimeInterval(1))
    }

    @Test("Back-to-back shots each produce their own start and end")
    func consecutiveShots() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)

        var events: [MachineEvent] = []
        let script: [Double?] = [1.0, 25.0, nil, 1.0, 30.0, nil]
        for (index, elapsed) in script.enumerated() {
            events += MachineReducer.reduce(
                &state,
                .telemetryReported(telemetry(elapsed: elapsed)),
                at: t0.addingTimeInterval(Double(index)))
        }

        #expect(events.filter { $0 == .shotStarted }.count == 2)
        #expect(events.contains(.shotEnded(duration: 25.0)))
        #expect(events.contains(.shotEnded(duration: 30.0)))
        #expect(state.shot.phase == .idle)
    }

    @Test("A clock reset inside the stall window is a new run, not the same one")
    func clockResetMidRunIsANewRun() {
        // Hardware, 2026-09-26: an M run froze at 4.1 s and a preset run's clock
        // read 0.6 s about 2 s later, inside `elapsedStallTimeout`, so the two
        // were filed as one shot. Reports here are 0.5 s apart, as polled.
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        var events: [MachineEvent] = []
        let script: [Double] = [0.1, 3.6, 4.1, 4.1, 4.1, 0.6, 1.1]
        for (index, elapsed) in script.enumerated() {
            events += MachineReducer.reduce(
                &state,
                .telemetryReported(telemetry(elapsed: elapsed)),
                at: t0.addingTimeInterval(Double(index) * 0.5))
        }
        #expect(events.filter { $0 == .shotStarted }.count == 2, "\(events)")
        #expect(events.contains(.shotEnded(duration: 4.1)))
        #expect(state.shot.phase == .running)
        #expect(state.shot.observedStart == t0.addingTimeInterval(2.5))
    }

    // MARK: Warnings

    @Test("A warning is raised and cleared from the register, with the old value carried")
    func warnings() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)

        let raised = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(warning: 6)), at: t0)
        #expect(raised.contains(.warningRaised(6)))
        #expect(state.warningNumber == 6)

        // A second report with the same warning is not a new warning.
        let repeated = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(warning: 6)), at: t0)
        #expect(!repeated.contains(.warningRaised(6)))

        let cleared = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(warning: 0)), at: t0)
        #expect(cleared.contains(.warningCleared(previous: 6)))
        #expect(state.warningNumber == 0)
    }

    @Test("A change from one warning to another raises the new one")
    func warningChanges() {
        var state = MachineState()
        MachineReducer.reduce(&state, .telemetryReported(telemetry(warning: 6)), at: t0)
        let derived = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(warning: 3)), at: t0)

        #expect(derived.contains(.warningRaised(3)))
        #expect(!derived.contains(where: { if case .warningCleared = $0 { true } else { false } }))
        #expect(state.warningNumber == 3)
    }

    // MARK: Reporting liveness

    @Test("Connecting does not make reporting live; a report does")
    func reportingLiveness() {
        var state = MachineState()

        let connected = MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        #expect(connected.isEmpty)
        #expect(!state.isReportingLive)

        // Nor does a write to `0x057C` succeeding. That is the address the
        // telemetry block starts at, and the machine echoes a write whether or
        // not it ever reports — so the echo proves nothing.
        let enabled = CommandOutcome(
            id: UUID(),
            operation: .writeRegister(address: LitaRegister.telemetryBlock, value: 1),
            attempts: 1,
            result: .succeeded(
                .registerWritten(address: LitaRegister.telemetryBlock, value: 1)))
        MachineReducer.reduce(&state, .commandCompleted(enabled), at: t0)
        #expect(!state.isReportingLive)

        let reported = MachineReducer.reduce(&state, .telemetryReported(telemetry()), at: t0)
        #expect(reported.contains(.reportingBecameLive))
        #expect(state.isReportingLive)
        #expect(state.lastReportAt == t0)
    }

    @Test("Losing the link makes reporting stale and resets the shot")
    func disconnectResets() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        MachineReducer.reduce(&state, .telemetryReported(telemetry(elapsed: 12)), at: t0)

        let derived = MachineReducer.reduce(
            &state, .linkStateChanged(.failed(.disconnected("radio"))), at: t0)

        #expect(derived.contains(.reportingBecameStale))
        #expect(!state.isReportingLive)
        #expect(state.shot.phase == .idle)
        // No `.shotEnded`: we do not know what the machine did after it stopped
        // talking to us, and claiming the shot finished would be inventing it.
        #expect(!derived.contains(where: { if case .shotEnded = $0 { true } else { false } }))
        // Last-known telemetry survives so a UI can show it greyed out.
        #expect(state.telemetry != nil)
    }

    @Test("A gap in reports goes stale without ending a running shot")
    func staleReportingKeepsTheShot() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        // Two reports: the first is the baseline, the second moves and so starts
        // the shot.
        MachineReducer.reduce(&state, .telemetryReported(telemetry(elapsed: 11)), at: t0)
        MachineReducer.reduce(&state, .telemetryReported(telemetry(elapsed: 12)), at: t0)

        let tooSoon = MachineReducer.expireStaleReporting(
            &state, now: t0.addingTimeInterval(2), after: 5)
        #expect(tooSoon.isEmpty)
        #expect(state.isReportingLive)

        let expired = MachineReducer.expireStaleReporting(
            &state, now: t0.addingTimeInterval(9), after: 5)
        #expect(expired == [.reportingBecameStale])
        #expect(!state.isReportingLive)
        // A gap in our knowledge is not evidence the machine stopped.
        #expect(state.shot.phase == .running)
        #expect(state.shot.elapsed == 12)
    }

    @Test("Staleness does not fire twice for one gap")
    func staleFiresOnce() {
        var state = MachineState()
        MachineReducer.reduce(&state, .telemetryReported(telemetry()), at: t0)

        _ = MachineReducer.expireStaleReporting(&state, now: t0.addingTimeInterval(9), after: 5)
        let again = MachineReducer.expireStaleReporting(
            &state, now: t0.addingTimeInterval(20), after: 5)
        #expect(again.isEmpty)
    }

    // MARK: Everything else

    @Test("Status coils are stored raw and never interpreted")
    func statusCoilsAreNotNamed() {
        var state = MachineState()
        let bits = [true, false, true, false, false, true, false]

        let derived = MachineReducer.reduce(&state, .statusCoilsReported(bits), at: t0)

        #expect(state.statusCoils == bits)
        // The bit order is unknown — docs/04 lists eight candidate flag names
        // for seven coils and nothing pins one to an index. A transition
        // derived from a guessed bit would be worse than no transition.
        #expect(derived.isEmpty)
    }

    @Test("Undecodable frames are kept, most recent last, and bounded")
    func undecodableFrameHistory() {
        var state = MachineState()
        for byte in UInt8(0)..<UInt8(12) {
            MachineReducer.reduce(&state, .frameUndecodable([byte]), at: t0)
        }

        #expect(state.recentUndecodableFrames.count == MachineState.undecodableFrameHistoryLimit)
        #expect(state.recentUndecodableFrames.first == [4])
        #expect(state.recentUndecodableFrames.last == [11])
    }

    @Test("A derived event fed back into the reducer is inert")
    func derivationsAreNotInputs() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        let before = state

        // A consumer that republishes the whole event stream must not be able
        // to make the reducer act on its own conclusions.
        for event in [
            MachineEvent.shotStarted, .shotEnded(duration: 30), .warningRaised(6),
            .warningCleared(previous: 6), .reportingBecameLive, .reportingBecameStale,
        ] {
            #expect(!event.isObservation)
            let derived = MachineReducer.reduce(&state, event, at: t0)
            #expect(derived.isEmpty)
        }

        #expect(state == before)
    }

    @Test("A repeated link state produces no event")
    func idempotentLinkTransitions() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        MachineReducer.reduce(&state, .telemetryReported(telemetry()), at: t0)

        let repeated = MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)

        #expect(repeated.isEmpty)
        #expect(state.isReportingLive)
    }

    @Test("A batch of events reduces in order and accumulates its derivations")
    func batchReduce() {
        var state = MachineState()
        let derived = MachineReducer.reduce(
            &state,
            events: [
                .linkStateChanged(.ready),
                .telemetryReported(telemetry(elapsed: 1, warning: 6)),
                .telemetryReported(telemetry(elapsed: 1.2, warning: 6)),
            ],
            at: t0)

        // Two telemetry events, because one cannot start a shot: the first is
        // the baseline and the second is the movement.
        #expect(derived == [.reportingBecameLive, .warningRaised(6), .shotStarted])
    }
}


@Suite("Machine reducer — why a shot stopped")
struct ShotOutcomeTests {

    /// Run a shot to its end and report the outcome the reducer settled on.
    private func outcomeAfterAShot(
        weight: Double, pumpedVolumeMl: Double,
        targetWeightGrams: Double, targetVolumeMl: Double
    ) -> ShotOutcome? {
        var state = MachineState()
        let start = Date(timeIntervalSince1970: 1_000)
        func report(_ elapsed: Double?, at offset: TimeInterval) {
            _ = MachineReducer.reduce(
                &state,
                .telemetryReported(telemetry(
                    elapsed: elapsed, weight: weight, pumpedVolumeMl: pumpedVolumeMl,
                    targetWeightGrams: targetWeightGrams, targetVolumeMl: targetVolumeMl)),
                at: start.addingTimeInterval(offset))
        }
        report(10, at: 0)     // baseline only
        report(20, at: 1)     // a change starts the shot
        report(20, at: 5)     // stalled past the timeout -> ended
        return state.shot.outcome
    }

    @Test("A weight shot that reached its target says so")
    func weightTargetReached() {
        #expect(outcomeAfterAShot(
            weight: 36.3, pumpedVolumeMl: 0,
            targetWeightGrams: 36, targetVolumeMl: 0) == .reachedTarget)
    }

    @Test("A weight shot stopped short of its target says so")
    func weightTargetMissed() {
        #expect(outcomeAfterAShot(
            weight: 12, pumpedVolumeMl: 0,
            targetWeightGrams: 36, targetVolumeMl: 0) == .endedBeforeTarget)
    }

    @Test("The volume axis is judged against the volume target")
    func volumeAxis() {
        #expect(outcomeAfterAShot(
            weight: 0, pumpedVolumeMl: 210,
            targetWeightGrams: 0, targetVolumeMl: 200) == .reachedTarget)
        #expect(outcomeAfterAShot(
            weight: 0, pumpedVolumeMl: 40,
            targetWeightGrams: 0, targetVolumeMl: 200) == .endedBeforeTarget)
    }

    @Test("With no target reported the reducer says unknown rather than guessing")
    func noTarget() {
        // Normal, not exceptional: the targets read zero until a shot has run,
        // and a free/manual run has no target at all. Reporting `reachedTarget`
        // here — 36 g against a target of 0 is trivially "reached" — would be
        // the tidy answer and the wrong one.
        #expect(outcomeAfterAShot(
            weight: 36, pumpedVolumeMl: 20,
            targetWeightGrams: 0, targetVolumeMl: 0) == .unknown)
    }

    @Test("The weight axis wins when both targets are somehow set")
    func weightAxisTakesPrecedence() {
        // The firmware picks one axis with a selector we do not poll, so both
        // being non-zero should not happen. Pinning the tie-break anyway, so
        // the behaviour is a decision rather than an accident of ordering.
        #expect(outcomeAfterAShot(
            weight: 10, pumpedVolumeMl: 500,
            targetWeightGrams: 36, targetVolumeMl: 200) == .endedBeforeTarget)
    }

    @Test("No shot, no outcome")
    func nothingHappened() {
        var state = MachineState()
        _ = MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: 10)),
            at: Date(timeIntervalSince1970: 1_000))
        #expect(state.shot.outcome == nil)
    }
}

/// . A hot-water cycle restarts and runs the shot clock, and status coil
/// `0x00BC` is on while it does (LITA-HOT-WATER-RUNS-SHOT-CLOCK,
/// LITA-HOT-WATER-065F). Sequences from the vendor capture
/// `samples/hot water. manual stop then auto stop.pklg`, in our poll order:
/// telemetry, then coils.
@Suite("Hot water is not a shot")
struct HotWaterIsNotAShot {
    private var state = MachineState()
    private var events: [MachineEvent] = []

    private static func coils(hotWater: Bool) -> [Bool] {
        [false, false, false, false, false, false, hotWater]
    }

    private mutating func clock(_ elapsed: Double, at seconds: Double) {
        events += MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: elapsed)),
            at: t0.addingTimeInterval(seconds))
    }

    private mutating func hotWaterCoil(_ on: Bool, at seconds: Double) {
        events += MachineReducer.reduce(
            &state, .statusCoilsReported(Self.coils(hotWater: on)),
            at: t0.addingTimeInterval(seconds))
    }

    private mutating func idleMachine() {
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        clock(7.0, at: 0)
        hotWaterCoil(false, at: 0.05)
        events = []
    }

    @Test("Left alone to end itself, a hot-water run is never a shot")
    mutating func runLeftAlone() {
        idleMachine()
        // The clock restarts in the report before the coil says why.
        clock(0.5, at: 1.0)
        hotWaterCoil(true, at: 1.05)
        #expect(!state.shot.isRunning)
        for tenth in stride(from: 8, through: 151, by: 3) {
            clock(Double(tenth) / 10, at: 1.0 + Double(tenth) / 10)
            hotWaterCoil(true, at: 1.05 + Double(tenth) / 10)
            #expect(!state.shot.isRunning)
        }
        hotWaterCoil(false, at: 16.3)
        for later in [16.5, 17.5, 18.5, 19.5] { clock(15.1, at: later) }
        #expect(!state.shot.isRunning)
        #expect(!events.contains { if case .shotEnded = $0 { true } else { false } })
        // The report that restarted the clock came first, so a start was
        // announced, and taken back when the coil said why.
        #expect(events.filter { $0 == .shotStarted }.count == 1)
        #expect(events.filter { $0 == .shotRetracted }.count == 1)
    }

    @Test("The clock's last tick after the coil goes off does not start a shot")
    mutating func trailingTick() {
        idleMachine()
        clock(0.7, at: 1.0)
        hotWaterCoil(true, at: 1.05)
        for tenth in stride(from: 10, through: 66, by: 4) {
            clock(Double(tenth) / 10, at: 1.0 + Double(tenth) / 10)
            hotWaterCoil(true, at: 1.05 + Double(tenth) / 10)
        }
        // Run A: stopped, the coil went off, and 0.2 s later the clock ticked.
        hotWaterCoil(false, at: 7.7)
        events = []
        clock(7.0, at: 7.9)
        for later in [8.5, 9.5, 10.5, 11.5] { clock(7.0, at: later) }
        #expect(!events.contains(.shotStarted))
        #expect(!events.contains { if case .shotEnded = $0 { true } else { false } })
    }

    @Test("A coil report ahead of the clock means nothing is announced at all")
    mutating func coilFirst() {
        idleMachine()
        hotWaterCoil(true, at: 0.9)
        clock(0.5, at: 1.0)
        clock(0.8, at: 1.3)
        #expect(!events.contains(.shotStarted))
        #expect(!events.contains(.shotRetracted))
    }

    @Test("A shot started straight after hot water is still a shot")
    mutating func shotRightAfter() {
        idleMachine()
        clock(0.5, at: 1.0)
        hotWaterCoil(true, at: 1.05)
        clock(4.0, at: 4.5)
        hotWaterCoil(false, at: 4.6)
        events = []
        // Inside the stall window, so the latch still holds: the clock going
        // back with the coil off is what says this is a new run.
        clock(0.3, at: 5.0)
        #expect(events.contains(.shotStarted))
        #expect(state.shot.isRunning)
    }

    @Test("A run-status coil ends the hot-water reading of the clock")
    mutating func runStatusWins() {
        idleMachine()
        clock(0.5, at: 1.0)
        hotWaterCoil(true, at: 1.05)
        events += MachineReducer.reduce(
            &state, .statusCoilsReported([true, false, false, false, false, false, false]),
            at: t0.addingTimeInterval(2))
        #expect(state.shot.clockCycle == nil)
    }
}

/// A clean runs the shot clock too (LITA-CLEAN-RUNS-SHOT-CLOCK).
@Suite("A clean is not a shot")
struct CleanIsNotAShot {
    private var state = MachineState()
    private var events: [MachineEvent] = []

    /// `0x00BB` is bit 5 of the `0x00B6` block.
    private static func coils(clean: Bool) -> [Bool] {
        [false, false, false, false, false, clean, false]
    }

    private mutating func clock(_ elapsed: Double, at seconds: Double) {
        events += MachineReducer.reduce(
            &state, .telemetryReported(telemetry(elapsed: elapsed)),
            at: t0.addingTimeInterval(seconds))
    }

    private mutating func cleanCoil(_ on: Bool, at seconds: Double) {
        events += MachineReducer.reduce(
            &state, .statusCoilsReported(Self.coils(clean: on)),
            at: t0.addingTimeInterval(seconds))
    }

    private mutating func idleMachine() {
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        clock(2.8, at: 0)
        cleanCoil(false, at: 0.05)
        events = []
    }

    @Test("A clean left to end itself is never filed, the standing gap included")
    mutating func cleanLeftAlone() {
        idleMachine()
        // The 2026-09-30 run's shape: the clock restarts, the coil follows,
        // and the clock keeps moving through the pause between pulses.
        clock(0.4, at: 1.0)
        cleanCoil(true, at: 1.1)
        #expect(state.shot.clockCycle == LitaCoil.cleanRunStatus)
        #expect(state.isCleanRunning)
        for tenth in stride(from: 9, through: 161, by: 4) {
            clock(Double(tenth) / 10, at: 1.0 + Double(tenth) / 10)
            cleanCoil(true, at: 1.1 + Double(tenth) / 10)
            #expect(!state.shot.isRunning)
        }
        cleanCoil(false, at: 17.3)
        for later in [17.5, 18.5, 19.5, 20.5] { clock(16.1, at: later) }
        #expect(!state.shot.isRunning)
        #expect(state.shot.clockCycle == nil)
        #expect(!events.contains { if case .shotEnded = $0 { true } else { false } })
        #expect(events.filter { $0 == .shotStarted }.count == 1)
        #expect(events.filter { $0 == .shotRetracted }.count == 1)
    }

    @Test("A shot started straight after a clean is still a shot")
    mutating func shotRightAfter() {
        idleMachine()
        clock(0.4, at: 1.0)
        cleanCoil(true, at: 1.1)
        clock(3.0, at: 3.5)
        cleanCoil(false, at: 3.6)
        events = []
        clock(0.3, at: 4.0)
        #expect(events.contains(.shotStarted))
        #expect(state.shot.isRunning)
    }
}

@Suite("Machine settings in the reducer")
struct MachineSettingsReducerTests {
    @Test("A settings read is kept, a short one is ignored, and a drop forgets it")
    func settingsLifecycle() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        MachineReducer.reduce(
            &state, .machineSettingsReported(SimulatedLitaPeripheral.benchMainBlock), at: t0)
        #expect(state.settings?.brewSetpoint == 95)
        #expect(state.settingsAt == t0)

        // Too short to reach register 9: not the machine's settings.
        MachineReducer.reduce(
            &state, .machineSettingsReported([1, 2, 3]), at: t0.addingTimeInterval(5))
        #expect(state.settings?.brewSetpoint == 95)
        #expect(state.settingsAt == t0)

        // The vendor app can change them while we cannot hear.
        MachineReducer.reduce(&state, .linkStateChanged(.disconnected), at: t0)
        #expect(state.settings == nil)
        #expect(state.settingsAt == nil)
    }

    @Test("The 0x0183 block and the firmware release are kept with their read time, and a drop forgets them")
    func settingsBlockAndFirmwareLifecycle() {
        var state = MachineState()
        MachineReducer.reduce(&state, .linkStateChanged(.ready), at: t0)
        MachineReducer.reduce(
            &state, .settingsBlockReported(SimulatedLitaPeripheral.benchSettingsBlock), at: t0)
        MachineReducer.reduce(&state, .firmwareVersionReported(FirmwareBuild(version: 215)), at: t0)
        #expect(state.settingsBlock?[12] == 1, "Flow Meter Type, as Run 09 found it")
        #expect(state.settingsBlockAt == t0)
        #expect(state.firmwareBuild == FirmwareBuild(version: 215))
        #expect(state.firmwareBuildAt == t0)

        // Raw, so length is the only check: a short read is not the block.
        let later = t0.addingTimeInterval(5)
        MachineReducer.reduce(&state, .settingsBlockReported([1, 2, 3]), at: later)
        #expect(state.settingsBlock == SimulatedLitaPeripheral.benchSettingsBlock)
        #expect(state.settingsBlockAt == t0)

        MachineReducer.reduce(&state, .linkStateChanged(.disconnected), at: later)
        #expect(state.settingsBlock == nil)
        #expect(state.settingsBlockAt == nil)
        #expect(state.firmwareBuild == nil)
        #expect(state.firmwareBuildAt == nil)
    }
}
