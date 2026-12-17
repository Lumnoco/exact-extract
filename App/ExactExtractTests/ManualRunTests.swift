import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// . A run started at the machine's own M button, against the demo
/// machine, which raises status coil `0x00BA` and none of the app-run bits for
/// as long as the button is held (the bench journal of 2026-09-27 showed the
/// same: OBSERVED, the profiled-run STOP fix, not confirmed).
///
/// The owner cleaned that day by pressing M on an empty basket, three short
/// pulses, and the app filed two of them as shots and left the third on screen
/// in the done state. These tests drive the same pulses through the model.
///
/// What the owner chose (2026-11-02): an M run is still filed, so nothing is
/// lost, but tagged, kept out of History's list unless asked for, and never
/// left on screen in the done state.
@Suite("M-button runs", .serialized)
@MainActor
struct ManualRunTests {

    /// Stepped on a ``ManualClock``: the demo moves only when the test
    /// ticks it.
    private func startedModel() async throws
        -> (DashboardModel, SimulatedLitaPeripheral, ManualClock)
    {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await model.start()
        let machine = try #require(model.simulatedMachine)
        return (model, machine, clock)
    }

    /// One press of M: held until the shot clock has really moved, released,
    /// then left alone past the stall window, where the reducer would call the
    /// run over.
    private func pulse(
        _ model: DashboardModel, _ machine: SimulatedLitaPeripheral, _ clock: ManualClock
    ) async throws {
        await machine.setCoil(LitaCoil.manualRunStatus, to: true)
        try await tickUntil(
            clock, RunOrigin.from(statusCoils: model.state.latestStatusCoils) == .manual,
            "the app never read the M run from its status coils",
            describe: shotDiagnostic(model))
        try await tickUntil(
            clock, (model.state.telemetry?.pumpActiveTime ?? 0) >= 1.5,
            "the M run never got going",
            describe: shotDiagnostic(model))
        await machine.setCoil(LitaCoil.manualRunStatus, to: false)
        try await tickUntil(
            clock, RunOrigin.from(statusCoils: model.state.latestStatusCoils) == nil,
            "the app never saw M released",
            describe: shotDiagnostic(model))
        // Past the stall window, where the reducer calls the run over; and then
        // until the model has *filed* it, which is what the screen waits on.
        // Not `tickUntilShotEnded`: `.shotEnded` sets "shot ended at" and only
        // then awaits the filing before it says "M-button run filed", so that
        // wait can return with the run still unfiled.
        try await tickUntil(
            clock,
            !model.state.shot.isRunning && model.lastEventDescription == "M-button run filed",
            "the M run was never filed", describe: shotDiagnostic(model),
            realTimePerTick: .milliseconds(25))
    }

    /// The dashboard's phase, as `DashboardView` derives it. Qualified because
    /// the transport package has a `ShotPhase` of its own.
    private func phase(_ model: DashboardModel) -> ExactExtract.ShotPhase {
        ExactExtract.ShotPhase.current(
            isRunning: model.state.shot.isRunning, shotOnScreen: model.canClearShotView)
    }

    @Test("A finished M run does not put the dashboard in the done state")
    func notDone() async throws {
        let (model, machine, clock) = try await startedModel()
        try await pulse(model, machine, clock)

        #expect(!model.state.shot.isRunning, "the run should be over by now")
        #expect(
            phase(model) != .done,
            "an M run reads as a finished shot: \(shotDiagnostic(model))")
        #expect(!model.canClearShotView, "the M run is left on screen: \(shotDiagnostic(model))")
    }

    @Test("M runs are filed and tagged, and the history list leaves them out")
    func filedButHidden() async throws {
        let (model, machine, clock) = try await startedModel()
        // Two, so that the second one's start has its chance to file the first
        // (what happened to the owner's first two pulses).
        try await pulse(model, machine, clock)
        try await pulse(model, machine, clock)
        await model.clearShotView()

        let store = try #require(model.store)
        #expect(model.savedShotCount == 2, "an M run was lost: \(shotDiagnostic(model))")
        #expect(
            try await store.summaries().isEmpty,
            "M runs are listed as shots: \(shotDiagnostic(model))")
        let all = try await store.summaries(includeManualRuns: true)
        #expect(all.count == 2)
        let allTagged = all.allSatisfy { $0.isManualRun }
        #expect(allTagged, "an M run was filed without its tag")
    }

    /// The other direction, which is the costly one: a real shot that is hidden
    /// is a shot the owner cannot find.
    @Test("A shot the app starts is still a shot, listed and untagged")
    func appShotIsListed() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(clock, model.state.shot.isRunning, "the shot never started")
        try await tickUntil(
            clock, (model.state.telemetry?.pumpActiveTime ?? 0) >= 2, "the shot never got going",
            describe: shotDiagnostic(model))
        // The machine's own end, as ExtractionBoundaryTests does it: a press the
        // app did not send.
        let machine = try #require(model.simulatedMachine)
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        try await tickUntilShotEnded(clock, model, "the machine never stopped")

        #expect(phase(model) == .done, "a finished shot should wait on screen: \(shotDiagnostic(model))")
        await model.clearShotView()

        let store = try #require(model.store)
        let listed = try await store.summaries()
        #expect(listed.count == 1, "the shot is not in History: \(shotDiagnostic(model))")
        #expect(listed.first?.isManualRun == false)
    }
}
