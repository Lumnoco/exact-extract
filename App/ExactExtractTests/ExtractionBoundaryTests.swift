import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// What ends an extraction, and what merely pauses it, plus the one
/// clock the screen reports it on.
///
/// ### How a terminus is produced here
///
/// By pressing the shot coil **directly on the simulated machine**, bypassing
/// `DashboardModel` entirely. That is not a shortcut around the app — it is the
/// case under test. A profiled shot ends itself (Run 04b: one pulse on
/// `0x0096`, the machine runs the profile to completion), and so does a shot
/// stopped at the machine's physical button. Both look identical from here: the
/// shot stops and *we never sent a stop press*. Waiting out the demo's own
/// 30-second self-termination would test the same thing thirty seconds slower.
@Suite("Extraction boundaries", .serialized)
@MainActor
struct ExtractionBoundaryTests {

    /// A model and the clock that drives its demo. Stepped by hand: no
    /// wait in this file reads the wall clock except the one for a shot's end,
    /// which `tickUntilShotEnded` explains.
    private typealias Stepped = (model: DashboardModel, clock: ManualClock)

    /// Pre-flight confirmed, control on, `make` confirmed — everything but the
    /// press. Split out because one test needs to press STOP on a machine that
    /// is not brewing yet.
    private func armedModel() async -> Stepped {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        return (model, clock)
    }

    private func startedModel() async throws -> Stepped {
        let (model, clock) = await armedModel()
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning, "the shot never started",
            describe: await shotAndPressDiagnostic(model))
        try await tickUntil(
            clock, (model.state.telemetry?.pumpActiveTime ?? 0) >= 2, "the shot never got going",
            describe: await shotAndPressDiagnostic(model))
        return (model, clock)
    }

    /// Stop the machine *without* the app asking — a profile ending itself, or
    /// someone hitting the button on the machine.
    private func machineStopsItself(_ stepped: Stepped) async throws {
        let machine = try #require(stepped.model.simulatedMachine)
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        try await tickUntilShotEnded(stepped.clock, stepped.model, "the machine never stopped")
    }

    @Test("A shot that ends on its own reads as ended, not paused")
    func selfTerminationIsATerminus() async throws {
        let (model, clock) = try await startedModel()
        try await machineStopsItself((model, clock))

        #expect(model.extractionReachedTerminus)
        #expect(model.isExtractionComplete, "a finished shot is complete, not paused")
        #expect(!model.isExtractionPaused)
        // And it stays on screen to be read — clearing here is the bug 088c05a
        // fixed, where STOP wiped the shot you had just pulled.
        #expect(!model.samples.isEmpty)
        #expect(model.canClearShotView)
    }

    @Test("An operator STOP leaves the extraction open to resume")
    func operatorStopIsAPause() async throws {
        let (model, clock) = try await startedModel()
        await model.emergencyStop()
        // `isExtractionPaused` settles a beat after the machine reports the stop
        // (both are report-driven), so this waits for the model to have handled
        // the end rather than asserting on the same tick.
        try await tickUntilShotEnded(clock, model, "STOP did not stop the shot")

        #expect(!model.extractionReachedTerminus, "the operator interrupted this, it did not finish")
        #expect(model.isExtractionPaused)
        #expect(!model.isExtractionComplete)
    }

    /// **The same STOP, with the start event still in flight behind it.**
    ///
    /// `LitaSession.ingest` publishes `.telemetryReported` and then the
    /// `.shotStarted` it derived from that same frame, and `DashboardModel`
    /// refreshes `state` from the session on both. So there is a one-event
    /// window in which the shot reads as **running** — on the dashboard, and to
    /// the wait above — while `.shotStarted` has not been handled yet. Pressing
    /// STOP is exactly what an operator does in that window; it is the first
    /// moment they can see there is anything to stop.
    ///
    /// `.shotStarted` clears `operatorPressedStop`, so until this test the late
    /// event wiped the operator's interruption and the following `.shotEnded`
    /// computed `extractionReachedTerminus = !operatorPressedStop = true`. Their
    /// STOP was filed as a **finished** extraction: archived on the next start
    /// rather than left open to resume, with no way back to it.
    ///
    /// That is the failure the test de-flake work flake had been reporting all along —
    /// `terminus=true paused=false complete=true lastEvent=shot ended at 0.1s`
    /// for a shot the test had explicitly stopped. It is a product bug, not
    /// harness timing, and the suite was right about it twice.
    ///
    /// The event is delivered by hand because the window is one event wide and
    /// no test can time it. Everything else here is the real path.
    @Test("A `.shotStarted` still in flight does not cancel the operator's STOP")
    func lateStartDoesNotCancelAnOperatorStop() async throws {
        let (model, clock) = try await startedModel()
        let runningShotStart = try #require(model.state.shot.observedStart)

        await model.emergencyStop()
        // The event the pump was still holding when the STOP went out.
        await model.deliverEventForTesting(.shotStarted)

        // It really is the same shot — a *new* shot starting is a different
        // case, and it must still clear the flag (see the test below).
        #expect(
            model.state.shot.observedStart == runningShotStart,
            "the shot restarted, so this is no longer the case under test")

        try await tickUntilShotEnded(clock, model, "STOP did not stop the shot")
        try #require(
            model.isExtractionPaused,
            Comment(
                rawValue: "the operator's STOP was not recorded as a pause: "
                    + shotDiagnostic(model)))

        #expect(
            !model.extractionReachedTerminus,
            "a late start event turned the operator's STOP into a finished shot")
        #expect(!model.isExtractionComplete)
    }

    /// **The other half of the same rule, and the reason it cannot simply stop
    /// clearing the flag.**
    ///
    /// A STOP pressed when nothing is running belongs to no shot. Against
    /// edge-triggered coils it does not even mean "stop" — `0x0096` toggles, so
    /// on an idle machine the panic press *starts* a shot. Whatever it
    /// did, the shot that follows is not the one the operator meant to
    /// interrupt, and it must reach its own terminus normally: leaving the flag
    /// set would file a finished shot as paused and weld the next double onto
    /// it.
    ///
    /// So `.shotStarted` still clears the stop — just not for the shot that was
    /// already running when it was pressed.
    @Test("A STOP pressed before any shot existed does not follow the next one")
    func stopWithNoShotRunningDoesNotFollowTheNextShot() async throws {
        let (model, clock) = await armedModel()
        try #require(!model.state.shot.isRunning, "this test needs an idle machine")

        // once the status coils say nothing is running, STOP presses
        // nothing, so it can no longer start a shot on an idle machine. Wait
        // for that report so this is deterministic rather than a race with
        // the first poll, then start the next shot the ordinary way. The rule
        // under test is unchanged: this STOP must not follow that shot.
        try await tickUntil(
            clock, model.state.currentStatusCoils != nil, "no status-coil report arrived",
            describe: await shotAndPressDiagnostic(model))
        await model.emergencyStop()
        #expect(!model.state.shot.isRunning, "a STOP on an idle machine started a shot")
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning, "the next shot did not start",
            describe: await shotAndPressDiagnostic(model))
        try await machineStopsItself((model, clock))

        #expect(
            model.extractionReachedTerminus,
            "a STOP pressed before this shot existed followed it into it")
        #expect(model.isExtractionComplete)
        #expect(!model.isExtractionPaused)
    }

    /// **The case the rule exists for.** Two doubles back to back must be two
    /// shots, not one 62-second row in which the first never existed.
    @Test("Starting after a completed shot begins a new run")
    func pressAfterTerminusStartsAFreshRun() async throws {
        let (model, clock) = try await startedModel()
        try await machineStopsItself((model, clock))
        let volumeOfFirstShot = try #require(model.displayedPumpedVolumeMl)
        try #require(volumeOfFirstShot > 0)
        let archivedBefore = model.savedShotCount

        // Fresh grounds, and press again.
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(clock, model.state.shot.isRunning, "the second shot never started")
        // As the new shot begins, the completed extraction is archived and the
        // terminus flag cleared — both settle a beat after `isRunning`, so wait
        // for the asserted conditions rather than racing them.
        try await tickUntil(
            clock, model.savedShotCount > archivedBefore,
            "the completed extraction was not archived before the new one began")
        // `isRunning` is true one event before the model handles `.shotStarted`,
        // which is what opens the new extraction's first segment, so
        // the segment count is waited for too: stepping stops at the first tick
        // where the asserted conditions hold, and that is exactly that gap.
        try await tickUntil(
            clock, !model.extractionReachedTerminus && model.extractionSegments >= 1,
            "terminus was not cleared for the new run", describe: shotDiagnostic(model))

        #expect(
            model.extractionSegments == 1,
            "the second shot was welded onto the first as another segment")
        #expect(!model.extractionReachedTerminus)
        #expect(
            model.savedShotCount > archivedBefore,
            "the completed extraction was not archived before the new one began")

        // The totals started over rather than continuing from the first shot.
        await tick(clock, 3)
        #expect(
            (model.displayedPumpedVolumeMl ?? 0) < volumeOfFirstShot,
            "the new run inherited the previous shot's totals")
    }

    /// The other half: an interrupted shot *does* continue, so the rule has not
    /// simply disabled resuming.
    @Test("Resuming an interrupted shot still continues the same extraction")
    func resumeAfterOperatorStopStillWorks() async throws {
        let (model, clock) = try await startedModel()
        await model.emergencyStop()
        try await tickUntilShotEnded(clock, model, "STOP did not stop the shot")
        let archivedBefore = model.savedShotCount

        model.armResume()  // the merged-segment fix: resuming is now asked for, never assumed
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning && model.extractionSegments >= 2,
            "the shot did not resume", describe: shotDiagnostic(model))

        #expect(model.extractionSegments == 2, "a resume must continue the extraction")
        #expect(
            model.savedShotCount == archivedBefore,
            "a resume must not archive the extraction it is continuing")
    }

    /// . Found on hardware: an M run stopped from the app, then a
    /// preset run, filed as one shot with two segments. Without Resume, the
    /// next run is a new shot and the paused one goes to history.
    @Test("A new run after an operator STOP is a new shot unless Resume was tapped")
    func runAfterStopIsNewShotWithoutResume() async throws {
        let (model, clock) = try await startedModel()
        await model.emergencyStop()
        try await tickUntilShotEnded(clock, model, "STOP did not stop the shot")
        try #require(model.isExtractionPaused)
        let archivedBefore = model.savedShotCount

        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(clock, model.state.shot.isRunning, "the next run did not start")
        // The paused shot is filed a beat after `isRunning`: the model refreshes
        // its state before it awaits the archive, so wait for the filing rather
        // than racing it (as the test above does). Checked first, the
        // segment count below then describes the new run, not the paused shot.
        try await tickUntil(
            clock, model.savedShotCount > archivedBefore && model.extractionSegments >= 1,
            "the paused shot was not filed when a new one began",
            describe: shotDiagnostic(model))

        #expect(model.extractionSegments == 1, "the new run was welded onto the paused shot")
        #expect(!model.resumeArmed)
    }

    /// . The clock, the chart and the archive are one axis.
    @Test("The shot clock reports the extraction, not the segment")
    func clockReportsTheExtraction() async throws {
        let (model, clock) = try await startedModel()
        await model.emergencyStop()
        try await tickUntilShotEnded(clock, model, "STOP did not stop the shot")
        let atPause = try #require(model.displayedElapsed)
        try #require(atPause > 0)

        model.armResume()  // the merged-segment fix: continuing is asked for, never assumed
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(clock, model.state.shot.isRunning, "the shot did not resume")
        // Let the second segment run past where the machine's own register
        // would have restarted from zero.
        await tick(clock, 6)

        // The clock and the chart are both fed by the same report, and the clock
        // can be read a report ahead of the chart; one converges on the other,
        // and a real offset between the axes never would.
        try await tickUntil(
            clock, model.displayedElapsed == model.samples.last?.time,
            "the clock and the chart are reading different axes",
            describe: shotDiagnostic(model))
        let resumed = try #require(model.displayedElapsed)
        #expect(
            resumed >= atPause,
            "the clock restarted at the segment instead of continuing the extraction")
    }

    /// Register 1 holds the last shot's duration indefinitely on hardware
    ///, so reading it directly meant the timer went on showing an
    /// extraction the operator had already cleared.
    @Test("Reset clears the clock rather than leaving the machine's residue")
    func resetClearsTheClock() async throws {
        let (model, clock) = try await startedModel()
        try await machineStopsItself((model, clock))
        try #require(model.displayedElapsed != nil)

        await model.clearShotView()

        #expect(model.displayedElapsed == nil, "the timer kept the cleared shot's duration")
        #expect(!model.isExtractionComplete)
        #expect(!model.isExtractionPaused)
    }
}
