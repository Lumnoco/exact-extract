import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// The manual escape hatch for a trace the machine abandoned without a clean
/// end. A shot that finishes normally clears itself; this covers the case where
/// the dashboard is left showing half a shot with nothing running.
@Suite("Clear shot view", .serialized)
@MainActor
struct ClearShotViewTests {

    /// Stepped on a ``ManualClock``, so nothing here depends on how
    /// busy the Mac is. These waits used to poll the wall clock against a
    /// 30-second bound, and Swift Testing runs *suites* in parallel — every
    /// suite stands up its own ``DashboardModel`` with a demo ticking at 10 Hz —
    /// so adding a suite slowed every other suite's loop. The tick count is the
    /// bound now.
    private func runningModel() async throws -> (DashboardModel, ManualClock) {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        try await tickUntil(
            clock, !model.samples.isEmpty, "the machine never produced a trace",
            describe: await shotAndPressDiagnostic(model))
        // And for the shot to be *running*, not merely for a sample to exist.
        // ⚠️ A narrowing, not a fix — see the note in
        // `ExtractionPersistenceTests`, and the test de-flake work.
        try await tickUntil(
            clock, model.state.shot.isRunning, "the shot never started",
            describe: await shotAndPressDiagnostic(model))
        return (model, clock)
    }

    /// Clearing mid-shot would throw away the trace of the thing currently
    /// happening, and the reducer would go on appending to a series the
    /// operator believed they had reset.
    @Test("Not offered while a shot is running")
    func refusedWhileRunning() async throws {
        let (model, _) = try await runningModel()
        #expect(model.state.shot.isRunning)
        #expect(!model.canClearShotView)

        // And calling it anyway is inert, so the button's absence is not the
        // only thing protecting the trace.
        let before = model.samples.count
        await model.clearShotView()
        #expect(model.samples.count >= before)
    }

    /// A stopped shot is the thing you most want to look at, so STOP must not
    /// wipe it. It briefly did: the trace was cleared on `.shotEnded`, which
    /// erased the shot you had just pulled *and* meant the manual Clear could
    /// never appear, because there was never anything left to clear.
    @Test("Stopping a shot leaves the trace up and offers Clear")
    func stoppingKeepsTheTrace() async throws {
        let (model, clock) = try await runningModel()

        await model.emergencyStop()
        // The demo machine holds register 1 at the finished shot's duration the
        // way hardware does, so a shot ends through
        // `MachineReducer.elapsedStallTimeout` — two seconds of real time after
        // the pump stops — rather than the instant the register was zeroed.
        try await tickUntilShotEnded(clock, model, "the machine never reported the stop")

        // `isExtractionPaused` is derived from the same report-driven flow and
        // settles a beat after the machine reports the stop; wait for it rather
        // than asserting on the same tick, which is a wall-clock race.
        //
        // It is a conjunction of three things, and when this timed out in the
        // wild the failure named only the conjunction — so which of the three
        // was wrong, the entire diagnosis, went unrecorded. `describe` spells
        // them out individually.
        try await tickUntil(
            clock, model.isExtractionPaused, "the stop never settled into a paused extraction",
            describe: await shotAndPressDiagnostic(model))

        #expect(!model.samples.isEmpty, "STOP must not wipe the shot you just pulled")
        #expect(model.canClearShotView, "with a trace up and nothing running, Reset is offered")
        #expect(model.isExtractionPaused, "a stop is a pause — the extraction is still open")

        // **Not archived yet**. Archiving on every stop would file one
        // paused extraction as two or three separate shots; the write happens
        // when the operator ends the extraction. Diagnostic rather than a bare
        // count: if the store never opened, the useful thing to learn is *that*.
        #expect(
            model.savedShotCount == 0,
            """
            a paused extraction was archived early. storeError=\(model.storeError ?? "nil"), \
            store=\(model.store == nil ? "nil" : "open"), samples=\(model.samples.count)
            """)

        await model.clearShotView()
        #expect(
            model.savedShotCount > 0,
            """
            ending the extraction did not archive it. storeError=\(model.storeError ?? "nil"), \
            store=\(model.store == nil ? "nil" : "open")
            """)
    }

    /// And the button must not be able to destroy it: persist first, clear
    /// second. Archiving already happened at `.shotEnded`, so this asserts the
    /// end state rather than a second write.
    @Test("Clearing by hand returns the dashboard to idle")
    func clearingReturnsToIdle() async throws {
        let (model, clock) = try await runningModel()
        await model.emergencyStop()
        try await tickUntilShotEnded(clock, model, "the machine never reported the stop")
        try #require(model.canClearShotView)

        let archived = model.savedShotCount
        await model.clearShotView()

        #expect(model.samples.isEmpty)
        #expect(!model.canClearShotView, "nothing left to clear")
        #expect(!model.isExtractionPaused, "the extraction is over")
        #expect(
            model.savedShotCount > archived,
            "ending the extraction is what archives it")

        // And it must not file it a second time on teardown. Compared against
        // the count just read rather than `archived + 1`: the store is a single
        // file shared by every suite in this target, and suites run in
        // parallel, so an absolute count is not this test's to predict.
        let afterClear = model.savedShotCount
        await model.stop()
        #expect(model.savedShotCount == afterClear, "the extraction was archived twice")
    }
}

/// Chasing a report that STOP still clears the trace. The short test stops and
/// asserts immediately; this one keeps the clock running afterwards, because a
/// clear that arrives a second later is indistinguishable to the eye and would
/// pass the short version.
@Suite("Trace survival after stop", .serialized)
@MainActor
struct TraceSurvivalTests {

    @Test("The trace is still there several seconds after stopping")
    func traceSurvivesTheQuietPeriod() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        try await tickUntil(clock, model.samples.count >= 5, "no trace to lose")
        let atStop = model.samples.count

        await model.emergencyStop()
        try await tickUntilShotEnded(clock, model, "the machine never reported the stop")

        // Let the machine sit idle and keep reporting for a while.
        for _ in 0..<30 {
            await tick(clock)
            if model.samples.isEmpty {
                Issue.record("the trace was cleared \(0.1 * 30) s or less after stopping")
                return
            }
        }

        #expect(model.samples.count >= atStop - 1, "the trace shrank while idle")
        #expect(model.canClearShotView)
    }
}

/// A STOP is a *press*, and the coil is edge-triggered. So the dangerous
/// question is not "does STOP stop" but "can a STOP ever land on an idle
/// machine and start one". The gate's bypass is granted on recent movement
/// within `stopWindow`, and a shot that ends leaves that window open behind it.
@Suite("Stop cannot restart a shot", .serialized)
@MainActor
struct StopRestartTests {

    @Test("Pressing STOP twice in quick succession does not start a second shot")
    func doubleStopDoesNotRestart() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        // The trace is the thing a restart would wipe, so it has to exist before
        // the stops; `isRunning` alone can be seen before the model has recorded
        // anything.
        try await tickUntil(
            clock, model.state.shot.isRunning && !model.samples.isEmpty,
            "the shot never started", describe: shotDiagnostic(model))

        // First STOP, exactly as the button does it.
        await model.emergencyStop()
        try await tickUntilShotEnded(clock, model, "the first STOP did not stop the shot")

        // Second STOP, immediately — the impatient double-press, and well
        // inside the five-second window the bypass is granted on.
        await model.emergencyStop()
        await tick(clock, 8)

        #expect(
            !model.state.shot.isRunning,
            "a second STOP restarted the shot — on edge-triggered coils that is a START")
        #expect(!model.samples.isEmpty, "a restart would also wipe the trace")
    }
}

// MARK: - Press parity

/// The demo driver toggles on every `FF00` to `0x0096` and reads them a tick at
/// a time, so the **parity** of the presses that reach the machine decides
/// whether it ends up brewing or idle.
///
/// That makes press parity a candidate for both flaky-test signatures — a shot that
/// never starts (`samples=0`), and a shot that restarts after a stop
/// (`terminus=true` with `elapsed` back near zero). Both were observed; neither
/// reproduces on demand. These tests attack the hypothesis directly rather than
/// waiting for a flake, and they are deterministic.
@Suite("Shot coil press parity", .serialized)
@MainActor
struct PressParityTests {

    private func armed() async -> (DashboardModel, ManualClock) {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        return (model, clock)
    }


    /// Poll until the machine has seen `count` shot-coil presses.
    ///
    /// A local loop rather than `waitUntil`, whose `condition` autoclosure is
    /// synchronous — reading the press count has to cross an actor boundary.
    private func awaitPresses(
        _ count: Int, on model: DashboardModel, _ clock: ManualClock, _ message: String
    ) async throws {
        var ticks = 0
        while await shotCoilPresses(model) != count, ticks < 100 {
            await tick(clock)
            ticks += 1
        }
        let seen = await shotCoilPresses(model)
        try #require(
            seen == count,
            Comment(rawValue: "\(message) — wanted \(count) presses, saw \(seen) after "
                + "\(Double(ticks) / 10) s. \(shotDiagnostic(model))"))
    }

    @Test("One press sends exactly one FF00 — the queue does not duplicate it")
    func oneSendIsOnePress() async throws {
        // If a vital command's retry ever put a second `FF00` on the wire, the
        // driver would toggle twice and the shot would never start. That is one
        // of the two flaky-test signatures, so it is worth pinning rather than
        // assuming.
        let (model, clock) = await armed()
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        // ⚠️ Waited for, not read immediately. `send` returning does not mean
        // the frame has reached the simulated peripheral's write log, and under
        // parallel load it often has not — the first version of this test read
        // the count on the next line, passed when run alone, and failed in the
        // full suite. That is a **racy test**, not a product defect, and it is
        // exactly the mistake the test de-flake work is about.
        //
        // Waiting turns it into the assertion it was meant to be: the press
        // arrives, and *no second one ever follows*.
        try await awaitPresses(1, on: model, clock, "the press never reached the machine")
        await tickQuietWindow(clock)
        #expect(await shotCoilPresses(model) == 1, "a second press appeared from nowhere")
    }

    @Test("An emergency stop sends exactly one more")
    func emergencyStopIsOnePress() async throws {
        // `emergencyStop()` sends its press as a **vital** command, which the
        // queue retries on transient failure. Two presses from one stop would
        // restart the shot it just stopped — the other flaky-test signature.
        let (model, clock) = await armed()
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning, "the shot never started",
            describe: await shotAndPressDiagnostic(model))

        await model.emergencyStop()
        // Same correction as above: wait for the stop's press to land, then hold
        // still and check none follows. A retry that fired a second press here
        // would restart the shot it just stopped.
        try await awaitPresses(2, on: model, clock, "the stop's press never reached the machine")
        await tickQuietWindow(clock)
        #expect(
            await shotCoilPresses(model) == 2,
            "a vital command's retry put a second stop press on the wire")
    }

    // ⚠️ A third test lived here and was deleted rather than fixed.
    //
    // It tried to assert that two presses inside one 100 ms driver tick
    // cancel. Two `send(.pressCoil)` calls never put two presses on the wire
    // here — the second is refused even with a fresh per-action
    // confirmation — so the test could not set up the state it was named
    // for. Bending it until it passed would have left an assertion that looks
    // like evidence about press parity and is not.
    //
    // The parity question stays open. Settling it needs a seam that
    // can put two frames on the wire inside one tick, and the control path is
    // deliberately built to prevent exactly that.
}
