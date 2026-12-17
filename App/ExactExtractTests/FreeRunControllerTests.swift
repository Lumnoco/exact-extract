import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// . The Free run control against the demo machine, which models a free
/// run on the captures and the bench check: `0x009D` with `0x000F` at 4 starts
/// it and raises `0x00C1` bit 0, `0x058B` is followed about a second behind,
/// and the machine ends it at 60 s.
///
/// What these pin is what the app **sends**: the sequence, and the absence of
/// any write when the hold was skipped or the slider moved with nothing
/// running. That the machine does the same is (unverified) until the bench.
@Suite("Free run", .serialized)
@MainActor
struct FreeRunControllerTests {

    // MARK: Helpers

    /// A model on the demo machine, the free-mode hold done and a run started.
    private func startedRun(priority: FreeRunPriority = .pressure) async throws -> DashboardModel {
        let model = isolatedModel()
        await startReadingRelease(model)
        model.freeRun.setPriority(priority)
        await model.confirmAction(address: LitaCoil.freeMode)
        await model.freeRun.start()
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(model.state.isFreeRunInProgress, "the machine reports a free run")
        return model
    }

    /// A connected session on a quiet simulated machine: no demo driver, so
    /// nothing reports a run unless the test says so.
    private func quietController() async throws -> (FreeRunController, SimulatedLitaPeripheral, LitaSession) {
        let machine = SimulatedLitaPeripheral(telemetry: DemoMachineDriver.idleTelemetry)
        let session = LitaSession(link: machine)
        await session.start()
        try await session.connect()
        try await settle("the session connects") { await session.state.isConnected }
        await session.enableControl()
        // Every write but a stop is refused until the release is read.
        await session.requestFirmwareVersion()
        try await settle("the release is read") { await session.safety.firmware != nil }
        return (
            FreeRunController(session: session, stopAtWeight: StopAtWeightCoordinator()),
            machine, session
        )
    }

    /// Every coil or register write the machine was sent for `address`.
    private func writes(_ machine: SimulatedLitaPeripheral, to address: UInt16) async -> [[UInt8]] {
        await machine.writeLog.filter {
            $0.count > 3 && [0x05, 0x06, 0x10].contains($0[1])
                && UInt16($0[2]) << 8 | UInt16($0[3]) == address
        }
    }

    /// `waitUntil` for a condition that lives on an actor.
    private func settle(
        _ message: String, sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () async -> Bool
    ) async throws {
        var waited = 0
        while await !condition(), waited < 100 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        try #require(await condition(), Comment(rawValue: "\(message), after 10 s"), sourceLocation: sourceLocation)
    }

    // MARK: Start

    @Test("Without the hold, a start is refused out loud and sends nothing")
    func startNeedsTheHold() async throws {
        let model = isolatedModel()
        await startReadingRelease(model)
        let machine = try #require(model.simulatedMachine)

        await model.freeRun.start()

        #expect(model.lastDenial != nil, "the refusal was not surfaced")
        #expect(!model.freeRun.isRunning)
        #expect(model.armedBackstop == nil)
        try? await Task.sleep(for: .milliseconds(300))
        for address in [LitaRegister.freeModeParam, LitaRegister.freeModePriority, LitaCoil.freeMode] {
            #expect(await writes(machine, to: address).isEmpty, "0x\(String(address, radix: 16)) was written")
        }
    }

    @Test("With the hold: the vendor's sequence goes out in order, and the 65 s backstop is armed")
    func startSendsTheSequence() async throws {
        let model = try await startedRun()
        let machine = try #require(model.simulatedMachine)

        // LITA-FREE-MODE-SEQUENCE: 0x000F <- 4, 0x05B3 <- priority, a 0x009D
        // press pair, then the setpoint [0, 0].
        let expected: [[UInt8]] = [
            ModbusEncoder.writeRegister(address: LitaRegister.freeModeParam, value: 4),
            ModbusEncoder.writeRegister(address: LitaRegister.freeModePriority, value: 0),
            LitaCommand.freeMode(on: true),
            LitaCommand.freeMode(on: false),
            try ModbusEncoder.writeRegisters(address: LitaRegister.freeModeSetpoint, values: [0, 0]),
        ]
        try await settle("the setpoint went out") { await machine.writeLog.contains(expected[4]) }
        let log = await machine.writeLog
        let positions = try expected.map { frame in try #require(log.firstIndex(of: frame)) }
        #expect(positions == positions.sorted())

        #expect(model.freeRun.isRunning)
        #expect(model.armedBackstop == ShotBackstop.freeRun)
        // Filed as the shot it is, so the dashboard draws it.
        try await waitUntil(
            model.state.shot.isRunning, "the free run is filed as a shot",
            describe: shotDiagnostic(model))
    }

    // MARK: Slider

    @Test("A slider move with nothing running sends nothing")
    func idleSliderSendsNothing() async throws {
        let model = isolatedModel()
        await startReadingRelease(model)
        let machine = try #require(model.simulatedMachine)

        await model.freeRun.valueChanged(6)
        await model.freeRun.released()

        #expect(model.freeRun.value == 6, "the slider should still move")
        try? await Task.sleep(for: .milliseconds(400))
        #expect(
            await writes(machine, to: LitaRegister.freeModeSetpoint).isEmpty,
            "a setpoint went to the machine with no run")
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
    }

    @Test("A slider move in a run goes to the half of 0x058B the priority names")
    func liveSliderReachesTheMachine() async throws {
        let model = try await startedRun(priority: .flow)
        let machine = try #require(model.simulatedMachine)

        await model.freeRun.valueChanged(6.5)
        await model.freeRun.released()

        let frame = try ModbusEncoder.writeRegisters(
            address: LitaRegister.freeModeSetpoint, values: [0, 65])
        try await settle("the flow setpoint [0, 65] went out") { await machine.writeLog.contains(frame) }
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
    }

    @Test("A burst of fader moves is sent in order, and the last value is the last one out")
    func burstEndsOnTheLastValue() async throws {
        let model = try await startedRun(priority: .pressure)
        let machine = try #require(model.simulatedMachine)
        // As a drag delivers them: synchronously, faster than a send completes.
        for tenths in stride(from: 10, through: 90, by: 5) {
            model.freeRun.move(to: Double(tenths) / 10)
        }
        await model.freeRun.released()

        let last = try ModbusEncoder.writeRegisters(
            address: LitaRegister.freeModeSetpoint, values: [90, 0])
        try await settle("the last value went out") { await machine.writeLog.contains(last) }
        try await Task.sleep(for: .milliseconds(400))
        let setpoints = await writes(machine, to: LitaRegister.freeModeSetpoint)
        #expect(setpoints.last == last, "a stale value went out after the last one")
    }

    @Test("The demo follows the pressure setpoint")
    func demoFollowsTheSetpoint() async throws {
        let model = try await startedRun(priority: .pressure)

        await model.freeRun.valueChanged(6)
        await model.freeRun.released()

        // About a second behind it, so well short of 6 at first, and there
        // within a few seconds. The demo's numbers are invented.
        try await waitUntil(
            (model.state.telemetry?.pressure ?? 0) > 4.5,
            "the reported pressure follows a 6 bar setpoint",
            describe: "pressure=\(model.state.telemetry?.pressure ?? -1)")
        #expect((model.state.telemetry?.pressure ?? 99) < 7)
    }

    // MARK: Priority

    @Test("The priority cannot change while a run is on, and can after it")
    func priorityIsLockedWhileRunning() async throws {
        let model = try await startedRun(priority: .pressure)

        model.freeRun.setPriority(.flow)
        #expect(model.freeRun.priority == .pressure)

        await model.emergencyStop()
        try await waitUntil(!model.freeRun.isRunning, "the run ends after STOP")
        model.freeRun.setPriority(.flow)
        #expect(model.freeRun.priority == .flow)
    }

    // MARK: Stop

    @Test("STOP ends a free run by pressing 0x009D again, and the slider goes back to zero")
    func stopPressesTheFreeModeCoil() async throws {
        let model = try await startedRun()
        let machine = try #require(model.simulatedMachine)
        await model.freeRun.valueChanged(4)

        await model.emergencyStop()

        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(!model.state.isFreeRunInProgress, "the machine reports the run over")
        try await waitUntil(!model.freeRun.isRunning, "the control follows the machine")
        #expect(model.freeRun.value == 0)
        // Two presses (frame pairs): the start, and the stop.
        let presses = await machine.writeLog.filter { $0 == LitaCommand.freeMode(on: true) }.count
        #expect(presses == 2, "expected the start press and one stop press, saw \(presses)")
    }

    @Test("A Bookoo disconnect during a free run does not stop it: nothing in it waits on weight")
    func scaleLossDoesNotStopAFreeRun() async throws {
        let connection = isolatedConnection()
        connection.scaleSource = .machineRelay
        let model = isolatedModel(connection: connection)
        await startReadingRelease(model)
        try await waitUntil(model.state.accessories.scale.isLinked, "the simulator lists the Bookoo")
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.freeMode)
        await model.freeRun.start()
        try await waitUntil(model.state.isFreeRunInProgress, "the machine reports a free run")
        try await waitUntil(model.state.shot.isRunning, "the free run is a shot")
        let machine = try #require(model.simulatedMachine)
        let pressesBefore = await machine.writeLog.filter { $0 == LitaCommand.freeMode(on: true) }.count

        // The module's 0x88 frame: the Bookoo is no longer linked.
        let unlinked = "ff55ffff880012424f4f4b4f4f5f53435f5520313233343536b4"
        await machine.emitEventFrame(
            stride(from: 0, to: unlinked.count, by: 2).map { offset in
                let start = unlinked.index(unlinked.startIndex, offsetBy: offset)
                return UInt8(unlinked[start..<unlinked.index(start, offsetBy: 2)], radix: 16)!
            })
        try await waitUntil(
            model.state.accessories.scale.status == .unlinked, "the machine says the Bookoo went")
        try await Task.sleep(for: .milliseconds(500))

        #expect(model.lastDenial?.hasPrefix(StartShotGate.scaleLostMidShot) != true)
        let pressesAfter = await machine.writeLog.filter { $0 == LitaCommand.freeMode(on: true) }.count
        #expect(pressesAfter == pressesBefore, "no stop press")
        #expect(model.state.isFreeRunInProgress)
    }

    // MARK: Trace

    /// The shot clock a test moves by hand.
    private final class Clock {
        var seconds: Double?
    }

    private func points(_ run: FreeRunController) -> [FreeRunTrace.Point]? {
        run.lastTrace?.points
    }

    @Test("A run opens a trace at (0, 0); setpoints are appended, and repeats at one clock coalesce")
    func traceIsRecorded() async throws {
        let (run, _, session) = try await quietController()
        let clock = Clock()
        run.shotClock = { clock.seconds }
        #expect(run.lastTrace == nil, "a trace before any run")

        run.setPriority(.flow)
        await session.confirmAction(address: LitaCoil.freeMode)
        await run.start()
        #expect(run.lastTrace == FreeRunTrace(priority: .flow, points: [.init(clock: 0, value: 0)]))

        clock.seconds = 1
        await run.valueChanged(3)
        clock.seconds = 1  // the drag outpaced the clock: the later value stands
        await run.valueChanged(4)
        clock.seconds = 2.5
        await run.valueChanged(6)
        await run.released()  // let go at the same clock: still one point

        #expect(
            points(run) == [
                .init(clock: 0, value: 0), .init(clock: 1, value: 4), .init(clock: 2.5, value: 6),
            ], "\(String(describing: points(run)))")
        #expect(run.lastTrace?.priority == .flow)
    }

    @Test("The trace outlives the run, the next start replaces it, and the last clock is not the new one")
    func traceSurvivesTheRun() async throws {
        let (run, _, session) = try await quietController()
        let clock = Clock()
        run.shotClock = { clock.seconds }
        await session.confirmAction(address: LitaCoil.freeMode)
        await run.start()
        clock.seconds = 5
        await run.valueChanged(2)
        let first = run.lastTrace

        // The machine reports the run, then reports it over at 9 s.
        run.observe(machineReportsRun: true)
        clock.seconds = 9
        run.observe(machineReportsRun: false)
        #expect(!run.isRunning)
        #expect(run.lastTrace?.points == first?.points, "the trace went with the run")
        #expect(points(run) == [.init(clock: 0, value: 0), .init(clock: 5, value: 2)])
        // Its last setpoint held to the end, which a saved profile needs.
        #expect(first?.endClock == nil)
        #expect(run.lastTrace?.endClock == 9)

        // The next run starts with the clock still frozen at 9, as the machine
        // leaves it: that reading is the old run's, so the new run is at 0.
        await session.confirmAction(address: LitaCoil.freeMode)
        await run.start()
        #expect(points(run) == [.init(clock: 0, value: 0)], "the next start did not replace it")
        await run.valueChanged(3)
        #expect(points(run) == [.init(clock: 0, value: 3)], "a frozen clock was read as the new run's")
        clock.seconds = 0.4
        await run.valueChanged(1)
        #expect(points(run) == [.init(clock: 0, value: 3), .init(clock: 0.4, value: 1)])
    }

    // MARK: Following the machine

    @Test("A run counts as on for the grace, then the machine's own report decides")
    func graceThenTheMachineDecides() async throws {
        let (run, _, session) = try await quietController()
        await session.confirmAction(address: LitaCoil.freeMode)
        await run.start()
        #expect(run.isRunning)

        // No poll can have seen it yet: still on.
        run.observe(machineReportsRun: false, now: Date())
        #expect(run.isRunning)

        // Past the grace and never reported: it did not begin.
        run.observe(
            machineReportsRun: false,
            now: Date().addingTimeInterval(SafetyPolicy.freeRunStartGrace + 1))
        #expect(!run.isRunning)
        #expect(run.value == 0)
    }

    @Test("Once the machine has reported a run, its silence ends it at once")
    func reportedRunEndsWithoutGrace() async throws {
        let (run, _, session) = try await quietController()
        await session.confirmAction(address: LitaCoil.freeMode)
        await run.start()
        run.observe(machineReportsRun: true)

        run.observe(machineReportsRun: false, now: Date())

        #expect(!run.isRunning, "the grace held a run the machine said was over")
    }

    /// Started behind the controller's back, the way the vendor app would. The
    /// gate would let a setpoint through to it (the machine reports a run), so
    /// what stops one here is the controller.
    @Test("A run begun elsewhere can be stopped here but is not steered")
    func foreignRunIsNotSteered() async throws {
        let model = isolatedModel()
        await startReadingRelease(model)
        let machine = try #require(model.simulatedMachine)
        await model.confirmAction(address: LitaCoil.freeMode)
        await model.send(.writeRegister(address: LitaRegister.freeModeParam, value: 4))
        // `send` returns once the write is queued. The press spends the hold,
        // and a write still queued behind it is then refused at execute.
        try await settle("the mode register lands") {
            await machine.register(LitaRegister.freeModeParam) == 4
        }
        await model.send(.pressCoil(address: LitaCoil.freeMode))
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(model.state.isFreeRunInProgress, "the machine reports a free run")
        let run = model.freeRun
        try await waitUntil(run.isRunning, "the control follows the machine")

        #expect(!run.canAdjust)
        await run.valueChanged(5)
        await run.released()
        run.setPriority(.flow)

        try? await Task.sleep(for: .milliseconds(400))
        #expect(
            await writes(machine, to: LitaRegister.freeModeSetpoint).isEmpty,
            "a setpoint went into a run this app did not start")
        #expect(run.priority == .pressure, "the priority moved under a run")
        // Stopping it is the one thing the app does for a run it did not start.
        await model.emergencyStop()
        try await waitUntil(!run.isRunning, "STOP ends it")
    }
}
