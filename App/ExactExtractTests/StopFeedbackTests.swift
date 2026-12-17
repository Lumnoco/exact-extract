import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// Does a refused STOP actually *say* it was refused?
///
/// was "STOP fails and nothing tells you". The fix made
/// `emergencyStop()` collect each step's denial into `lastDenial` instead of
/// swallowing it with `try?`. These pin that the model really does populate it,
/// so that if the message is not visible on screen the fault is placement and
/// not the model — which is a different repair.
@Suite("Stop feedback", .serialized)
@MainActor
struct StopFeedbackTests {

    @Test("A STOP on an idle machine reports a refusal: there is nothing to stop")
    func lockedIdleStopReportsRefusal() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        // The first status-coil report is what tells a STOP the machine is idle
        //, so wait for that rather than for a guessed 200 ms.
        try await tickUntil(
            clock, model.state.currentStatusCoils != nil, "no status-coil report arrived",
            describe: shotDiagnostic(model))

        #expect(!model.state.shot.isRunning, "precondition: the machine should be idle")

        await model.emergencyStop()

        let denial = try #require(
            model.lastDenial,
            "a STOP that cannot reach the machine must say so — this is the inert-STOP fix")
        #expect(denial.contains("STOP incomplete"))
        #expect(denial.contains("power switch"), "the shot press did not go out: \(denial)")
    }

    /// The owner removed the unlock step (2026-09-27): a started model allows
    /// control, and a start still needs its own hold.
    @Test("Control is on from start, with no unlock step")
    func controlIsOnWithoutUnlocking() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        #expect(!model.controlEnabled, "nothing is allowed before the session starts")
        await startReadingRelease(model, clock: clock)
        #expect(model.controlEnabled)
        // Still no start without the hold's confirmation.
        await model.send(.pressCoil(address: LitaCoil.make))
        let denial = try #require(model.lastDenial)
        #expect(!denial.contains("switched off"), "\(denial)")
    }

    /// . A press is never held for a reconnect, so a STOP with the link
    /// down sends nothing. It must say that, not "control is switched off".
    @Test("A STOP with the machine disconnected says so, and points at the power switch")
    func disconnectedStopSaysNotConnected() async throws {
        let model = isolatedModel()
        #expect(!model.state.isConnected, "precondition: never started, so not connected")

        await model.emergencyStop()

        let denial = try #require(model.lastDenial)
        #expect(denial.contains("not connected"), "\(denial)")
        #expect(denial.contains("power switch"), "\(denial)")
    }

    /// The complement: a stop that works must not leave a stale complaint
    /// behind, or the banner becomes noise and stops being read.
    @Test("A STOP that succeeds clears any previous refusal")
    func successfulStopClearsDenial() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)

        await model.setControlEnabled(true)

        // Provoke a refusal first.
        await model.emergencyStop()
        #expect(model.lastDenial != nil)

        // Now start a real shot and stop it properly.
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning, "the shot never started",
            describe: shotDiagnostic(model))

        await model.emergencyStop()
        #expect(
            model.lastDenial == nil,
            "a successful stop must clear the previous complaint, not leave it standing")
    }

    /// . On the real machine every locked STOP said "STOP incomplete —
    /// hot water off: control is switched off", including one that stopped the
    /// shot cleanly. With control off the app cannot have turned hot water on,
    /// so there is nothing of ours to turn off, and the step is skipped rather
    /// than reported as a failure.
    @Test("A locked STOP of a running shot reports success, not a hot-water refusal")
    func lockedStopOfRunningShotIsComplete() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning, "the shot never started",
            describe: shotDiagnostic(model))

        // Lock control mid-shot: the stop press stays ungated because the
        // machine is observably brewing, and hot water is untouched.
        await model.setControlEnabled(false)
        await model.emergencyStop()
        #expect(
            model.lastDenial == nil,
            "a STOP that stopped the shot must not report itself incomplete: \(model.lastDenial ?? "")")
    }
}
