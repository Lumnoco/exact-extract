import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// . The demo drivers wait on an injected clock, so a test steps them
/// instead of sleeping for them.
///
/// Nothing here waits on the wall clock: every assertion follows an `advance`
/// that returns only once the drivers it woke are asleep again. The one
/// wall-clock reading is the bound in ``aThirtySecondShotTakesNoRealTime()``,
/// which exists to show that a shot of 30 simulated seconds was not played in
/// real ones.
@Suite("Demo drivers on a stepped clock", .serialized)
@MainActor
struct DemoClockTests {

    // MARK: The clock itself

    @Test("A sleeper wakes when its time comes and not before")
    func sleeperWakesOnItsDeadline() async throws {
        let clock = ManualClock()
        let woken = Counter()
        // Loops, as the drivers do: `advance` waits for a woken task to sleep
        // again, so a task that ended after one wake would hang it.
        let sleeper = Task {
            while !Task.isCancelled {
                try? await clock.sleep(for: .milliseconds(100))
                woken.increment()
            }
        }
        await clock.untilSleeping()

        await clock.advance(by: .milliseconds(99))
        await Task.yield()
        #expect(woken.value == 0, "woke 1 ms early")

        await clock.advance(by: .milliseconds(1))
        #expect(woken.value == 1)

        sleeper.cancel()
    }

    @Test("Sleepers wake one at a time, in the order they went to sleep")
    func sleepersWakeInOrder() async {
        let clock = ManualClock()
        let log = Log()
        func loop(_ name: String) -> Task<Void, Never> {
            Task {
                while !Task.isCancelled {
                    try? await clock.sleep(for: .milliseconds(100))
                    log.append(name)
                }
            }
        }
        let first = loop("a")
        await clock.untilSleeping(1)
        let second = loop("b")
        await clock.untilSleeping(2)

        await clock.advance(by: .milliseconds(300))
        #expect(log.entries == ["a", "b", "a", "b", "a", "b"])

        first.cancel()
        second.cancel()
    }

    @Test("A cancelled sleep ends instead of waiting for a time that never comes")
    func cancelledSleepEnds() async {
        let clock = ManualClock()
        let sleeper = Task { try await clock.sleep(for: .seconds(60)) }
        await clock.untilSleeping()
        sleeper.cancel()
        let result = await sleeper.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(clock.sleeperCount == 0)
    }

    // MARK: The machine driver

    /// Register 1 of the telemetry block: the shot clock, in tenths of a second.
    private static let shotClock = LitaRegister.telemetryBlock + 1

    private func press(_ coil: UInt16, on machine: SimulatedLitaPeripheral) async throws {
        try await machine.write(ModbusEncoder.writeCoil(address: coil, on: true))
    }

    @Test("The demo machine does nothing until the clock moves, then follows a press")
    func machineMovesOnlyWhenTheClockDoes() async throws {
        let clock = ManualClock()
        let machine = SimulatedLitaPeripheral(telemetry: DemoMachineDriver.idleTelemetry)
        try await machine.connect()
        let driver = DemoMachineDriver(machine: machine, clock: clock)
        await driver.start()
        await clock.untilSleeping()

        try await press(LitaCoil.make, on: machine)
        for _ in 0..<20 { await Task.yield() }
        #expect(await driver.isBrewing == false, "the driver ticked without being told to")

        await clock.advance(by: .milliseconds(100))
        #expect(await driver.isBrewing, "one tick after the press, the shot should be running")
        #expect(await machine.coil(LitaCoil.curveRunStatus))
        #expect(await machine.register(Self.shotClock) == 1, "the shot clock is in tenths")

        await driver.stop()
    }

    @Test("A 30 s shot runs to its end on the clock and holds the clock register")
    func shotRunsToItsEnd() async throws {
        let clock = ManualClock()
        let machine = SimulatedLitaPeripheral(telemetry: DemoMachineDriver.idleTelemetry)
        try await machine.connect()
        let driver = DemoMachineDriver(machine: machine, clock: clock)
        await driver.start()
        await clock.untilSleeping()

        try await press(LitaCoil.make, on: machine)
        await clock.advance(by: .seconds(29))
        #expect(await driver.isBrewing, "ended before the 30 s the profile runs for")

        await clock.advance(by: .seconds(2))
        #expect(await driver.isBrewing == false, "still pumping past its end")
        #expect(await machine.coil(LitaCoil.curveRunStatus) == false)
        // Held, not zeroed: the reducer ends a shot on the clock
        // standing still, so a zero here would send it down a path the real
        // machine never takes.
        #expect(
            await machine.register(Self.shotClock) >= 299, "the shot clock was not held at its end")

        await driver.stop()
    }

    @Test("A second press ends the shot early")
    func secondPressEndsIt() async throws {
        let clock = ManualClock()
        let machine = SimulatedLitaPeripheral(telemetry: DemoMachineDriver.idleTelemetry)
        try await machine.connect()
        let driver = DemoMachineDriver(machine: machine, clock: clock)
        await driver.start()
        await clock.untilSleeping()

        try await press(LitaCoil.make, on: machine)
        await clock.advance(by: .seconds(5))
        #expect(await driver.isBrewing)

        try await press(LitaCoil.make, on: machine)
        await clock.advance(by: .milliseconds(100))
        #expect(await driver.isBrewing == false)

        await driver.stop()
    }

    @Test("A 30 s shot takes no real time to play")
    func aThirtySecondShotTakesNoRealTime() async throws {
        let clock = ManualClock()
        let machine = SimulatedLitaPeripheral(telemetry: DemoMachineDriver.idleTelemetry)
        try await machine.connect()
        let driver = DemoMachineDriver(machine: machine, clock: clock)
        await driver.start()
        await clock.untilSleeping()
        try await press(LitaCoil.make, on: machine)

        let real = await ContinuousClock().measure {
            await clock.advance(by: .seconds(31))
        }
        #expect(await driver.isBrewing == false)
        // Generous: this is 31 s of simulated time, and what is asserted is
        // only that it was not played at that speed.
        #expect(real < .seconds(20), "31 simulated seconds took \(real)")

        await driver.stop()
    }

    // MARK: The scale driver

    @Test("The demo scale pours while the machine pumps, on the same clock")
    func scaleFollowsTheMachine() async throws {
        let clock = ManualClock()
        let machine = SimulatedLitaPeripheral(telemetry: DemoMachineDriver.idleTelemetry)
        try await machine.connect()
        let scale = SimulatedBookooScale()
        try await scale.connect()
        let machineDriver = DemoMachineDriver(machine: machine, clock: clock)
        let scaleDriver = DemoScaleDriver(scale: scale, machine: machineDriver, clock: clock)
        await machineDriver.start()
        await scaleDriver.start()
        await clock.untilSleeping(2)

        await clock.advance(by: .seconds(5))
        #expect(await scale.currentWeight == 0, "the scale poured with the machine idle")

        try await press(LitaCoil.make, on: machine)
        await clock.advance(by: .seconds(5))
        #expect(await scale.currentWeight > 0, "no liquid reached the cup after 5 s of pumping")
        #expect(await scale.isTimerRunning, "the scale's timer did not start with the shot")

        // A full cup stops the pour and the timer, and the weight stands.
        await clock.advance(by: .seconds(35))
        let yield = await scale.currentWeight
        #expect(yield >= 42, "the cup never filled: \(yield) g")
        #expect(await scale.isTimerRunning == false)

        await scaleDriver.stop()
        await machineDriver.stop()
    }
}

/// A count a sleeping task can bump and a test can read, without a hop.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    var entries: [String] { lock.withLock { all } }
    func append(_ entry: String) { lock.withLock { all.append(entry) } }
}
