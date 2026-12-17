import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// The regression test the emergency-stop fix could not have.
///
/// `emergencyStop()` lives in `DashboardModel`, in the app target, and the app
/// target had **no test target at all**. So the one function whose
/// failure mode is "starts a backflush on a pressurized machine while claiming
/// to stop it" was the one function nothing in the project could reach — which
/// is very likely why the edge-triggered STOP fix conversion to edge-triggered presses left it
/// broken while the whole Core suite stayed green.
///
/// ## Why this asserts on `lastDenial` and not on the wire
///
/// The obvious test — "no frame addressed to coil `009A` was written" — passes
/// whether or not the bug is present, and I checked: reintroducing the extra
/// presses left it green. `SafetyPolicy.isStoppingPress` is address-scoped
/// since the emergency-stop fix, so Core refuses a `manualRun` press *before* it reaches the
/// link. The wire is clean either way, and a test that cannot fail is worse
/// than no test because it reads like coverage.
///
/// What distinguishes the two worlds is that a refused press is **reported**:
/// `emergencyStop` collects each step's denial into `lastDenial`. So in the
/// exact state where the old bug fired — control unlocked,
/// machine observably brewing — a correct stop leaves `lastDenial` nil, and any
/// extra actuating coil in the sequence leaves a denial behind naming it.
@Suite("Emergency stop", .serialized)
@MainActor
struct EmergencyStopTests {

    @Test("A stop during a live shot reports nothing refused")
    func stopAttemptsNothingThatWouldBeRefused() async throws {
        // Stepped by hand: nothing in the demo moves until the clock
        // does, so there is no wall-clock wait below.
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)

        // Unlock fully: this is the state the operator is in when they reach
        // for STOP mid-shot, and the only state in which the gate's stopping
        // press bypass is not the thing doing the work.
        await model.setControlEnabled(true)

        // Start a shot the way the control panel does — confirm, then press.
        // The demo machine is coil-driven and will not brew on its own, which
        // is the point: a driver that started shots by itself made the control
        // surface untestable and, when this test relied on that behaviour, made
        // *this* test depend on a timer rather than on a command.
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        // Then wait for the machine to actually *report* it. The stopping-press
        // bypass is granted on observed motion, never on the fact that we asked.
        try await tickUntil(
            clock, model.state.shot.isRunning, "the machine never reported the shot we started")

        await model.emergencyStop()

        #expect(
            model.lastDenial == nil,
            """
            emergency stop had a step refused: \(model.lastDenial ?? "")
            A correct stop presses only the shot coil and zeroes hot water. Any \
            other actuating coil in that sequence is a START on edge-triggered \
            hardware, and the gate refusing it is what this surfaces. See the emergency-stop fix.
            """)
    }

    /// the runaway, replayed. STOP pressed after a **fresh** status
    /// report of a run our own Start began.
    ///
    /// The test above presses STOP as soon as the shot shows as running, which
    /// is before any status report from this shot has arrived, so STOP takes
    /// its "nothing known yet → `make`" branch. That branch was always right,
    /// and a mutation check showed the test stays green with the profiled-run STOP fix bug
    /// put back. On the real machine the owner pressed STOP 20 s in, with the
    /// status block reporting `0x00B6` on every poll, and STOP pressed nothing.
    @Test("STOP presses the shot coil once the status block reports our run")
    func stopAfterAFreshStatusReport() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        // Wait for the shot, and then for a status report taken during it: one
        // that names our run, which a report from before the press cannot.
        try await tickUntil(
            clock,
            model.state.shot.isRunning
                && model.state.currentStatusCoils.map({
                    SafetyPolicy.runningActionCoils(statusCoils: $0)
                }) == [LitaCoil.make],
            "no status report arrived during the shot",
            describe: await statusDiagnostic(model))
        let coils = try #require(
            model.state.currentStatusCoils, "no status report arrived during the shot")
        #expect(SafetyPolicy.runningActionCoils(statusCoils: coils) == [LitaCoil.make])

        await model.emergencyStop()

        #expect(model.lastDenial == nil, "STOP did not press: \(model.lastDenial ?? "")")
    }

    /// . The double-tap, and specifically the *concurrent* one.
    ///
    /// `StopRestartTests.doubleStopDoesNotRestart` already covers the sequential
    /// press — first stop awaited to completion, then a second — and that one is
    /// caught by the gate, which refuses a press with nothing running behind it.
    /// This is the case that gets past the gate: the second tap enters while the
    /// first is still in flight, so the machine is *still brewing* when the gate
    /// is asked, and both presses are authorised. The first stops the shot and
    /// the second lands on an idle machine, where a toggle coil press is a START.
    ///
    /// Two sequential gated BLE writes are not instant, and a STOP that looks
    /// inert for half a second is a STOP that gets pressed again — which is why
    /// the button is deliberately never disabled and why the
    /// guard has to live in the model instead.
    ///
    /// Counts the presses that reached the machine rather than asserting on
    /// timing: the number is the mechanism, and its parity is what decides
    /// whether the machine ends up brewing or idle.
    @Test("Two concurrent STOPs send one press, not two")
    func concurrentStopsPressOnce() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)

        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning, "the machine never reported the shot we started",
            describe: await shotAndPressDiagnostic(model))
        let pressesToStart = await shotCoilPresses(model)

        // The impatient double-tap. Both calls are `@MainActor`, so the second
        // enters when the first suspends on its first write — exactly the window
        // the operator's second tap lands in, and the one `isStopping` was set
        // to describe but never used to guard.
        async let first: Void = model.emergencyStop()
        async let second: Void = model.emergencyStop()
        _ = await (first, second)

        // Wait for the stop press itself to reach the machine, so the count is
        // never read before the thing being counted has happened.
        let landed = await pressCount(model, clock, atLeast: pressesToStart + 1)
        let landedDiagnostic = await shotAndPressDiagnostic(model)
        try #require(
            landed >= pressesToStart + 1,
            Comment(rawValue: "the STOP never reached the machine — \(landedDiagnostic)"))
        // Then let a second press land if one was sent. Without this window the
        // count is read before the bug has had a chance to show, which is a test
        // that cannot fail — the trap this suite's header describes.
        await tick(clock, 8)

        // Read before asserting: `#expect`'s autoclosure is not an async context.
        let pressesAfterStop = await shotCoilPresses(model)
        let diagnostic = await shotAndPressDiagnostic(model)

        #expect(
            pressesAfterStop == pressesToStart + 1,
            """
            a concurrent second STOP sent a second press — on edge-triggered \
            coils that is a START. \(diagnostic)
            """)
        // The machine's *report* of having stopped lags the press by several
        // ticks: the reducer concludes a shot ended only when the machine stops
        // sending a time, so reading `phase` at a fixed moment after the press
        // reads it mid-transition. Frozen `elapsed` with a stale `.running`
        // phase is a stop in progress, not a restart — the restart signature is
        // `elapsed` *climbing* and `lastEvent=shot started`, which is what the
        // unguarded model showed 30 s later.
        //
        // Ordered after the press-count assertion on purpose: a second press is
        // the defect, and it must be reported before this wait is spent rather
        // than after it aborts the test.
        try await tickUntil(
            clock, !model.state.shot.isRunning,
            "the shot did not stop, or restarted after the stop",
            describe: await shotAndPressDiagnostic(model), realTimePerTick: .milliseconds(25))
    }

    /// Poll the press count until it reaches `target`.
    ///
    /// `waitUntil` cannot do this: its condition is a synchronous autoclosure
    /// and the write log lives on an actor. Returns whatever it last saw, so the
    /// caller decides whether falling short is a failure or the point.
    private func pressCount(
        _ model: DashboardModel, _ clock: ManualClock, atLeast target: Int, limit: Int = 100
    ) async -> Int {
        var ticks = 0
        var presses = await shotCoilPresses(model)
        while presses < target, ticks < limit {
            await tick(clock)
            ticks += 1
            presses = await shotCoilPresses(model)
        }
        return presses
    }
}
