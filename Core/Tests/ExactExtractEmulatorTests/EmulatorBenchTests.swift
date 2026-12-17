import ExactExtractCore
import ExactExtractTransport
import Testing

@testable import ExactExtractEmulator

/// One scenario, three devices, one clock — the whole point of putting the
/// scale on the same harness as the machine.
@Suite("Emulator bench")
struct EmulatorBenchTests {

    private func startedBench() async throws -> EmulatorBench {
        let bench = EmulatorBench(scenario: try shippedScenario())
        try await bench.connect()
        return bench
    }

    @Test("Reports come out at their cadence, not once per call")
    func cadenceIsPerSecondNotPerCall() async throws {
        // A caller stepping in one-second slices must still produce ten
        // telemetry frames per second of scenario: the app sees the same stream
        // whether it is being driven fast or slow.
        let bench = try await startedBench()
        let frames = FrameCollector(await bench.machine.notifications())
        await bench.step(by: 1)

        let telemetry = try await frames.waitForCount(
            10, where: FrameCollector.onReplyChannel)
        #expect(telemetry.count >= 10)
        let heartbeats = try await frames.waitForCount(
            2, where: FrameCollector.onEventChannel)
        #expect(heartbeats.count >= 2)
    }

    @Test("A scripted shot moves weight on both streams, and they agree")
    func machineAndScaleAgree() async throws {
        // Two measurements of one event. Driving them from separate scripts
        // produces a disagreement on every tick and tests nothing; driving both
        // from one means a disagreement the app sees is the app's own.
        let bench = try await startedBench()
        try await bench.startShot()
        await bench.step(by: 14)

        let machineWeight = await bench.machine.lastSample.weight
        let scaleWeight = await bench.scale.currentWeight
        #expect(abs(machineWeight - 12.0) < 0.2)
        #expect(abs(machineWeight - scaleWeight) < 0.01)
    }

    @Test("The scale timer only runs once the client starts it")
    func scaleTimerNeedsTheClientCommand() async throws {
        // A shot whose timer never runs because the app forgot to send
        // `tareAndStartTimer` should look wrong here too — the bench does not
        // start it on the app's behalf.
        let bench = try await startedBench()
        try await bench.startShot()
        await bench.step(by: 5)
        #expect(await bench.scale.isTimerRunning == false)

        try await bench.scale.write(BookooCommand.tareAndStartTimer.frame)
        await bench.step(by: 5)
        #expect(await bench.scale.isTimerRunning)
    }

    @Test("A whole shot runs from start command to self-stop")
    func fullShotRoundTrip() async throws {
        let bench = try await startedBench()

        try await bench.startShot()
        await bench.step(by: 40)

        // The curve ran out and the machine stopped itself.
        #expect(await bench.machine.shot == .idle)
        #expect(await bench.machine.coil(LitaCoil.make) == false)

        // Somewhere in the run the machine reported a mid-shot elapsed time at
        // nine bar, and later a report carrying no time at all.
        //
        // ⚠️ Asserted against `responseLog`, NOT the notification stream, and the
        // difference is a real property rather than a test convenience.
        // `InboundFrameBroadcaster` buffers `.bufferingNewest(64)` on purpose —
        // a live telemetry consumer should see recent frames and drop stale ones
        // rather than grow without bound. Stepping 40 s of scenario in one burst
        // emits several hundred frames, so the early ones are *discarded by
        // design* before any consumer can read them.
        //
        // The first version of this test read `frames.all` immediately and raced
        // the collector; the second waited on the stream and could never
        // succeed, because the frames it waited for had already been dropped.
        // CI caught both. `responseLog` is unbounded and records what the
        // machine actually reported, which is what this test is about.
        let decoded = await bench.machine.responseLog.compactMap {
            try? LitaTelemetryDecoder.decode(frame: $0, flags: .litaLA)
        }
        #expect(decoded.contains { ($0.elapsedTime ?? 0) > 10 && $0.pressure > 8.5 })
        #expect(decoded.contains { $0.elapsedTime == nil })
    }

    @Test("Grinding and brewing share one clock")
    func grinderRunsOnTheSameClock() async throws {
        let bench = try await startedBench()
        try await bench.grind(sizeMicrons: 320, rpm: 900)
        await bench.step(by: 4)
        #expect(await bench.machine.grinder.isGrinding)

        await bench.step(by: 5)
        #expect(await bench.machine.grinder.history.count == 1)
    }

    @Test("Faults reach the bench's machine")
    func benchCarriesFaults() async throws {
        let bench = EmulatorBench(
            scenario: trivialScenario(),
            faults: FaultProfile(notificationDropProbability: 1))
        try await bench.connect()
        let frames = FrameCollector(await bench.machine.notifications())
        await bench.step(by: 1)
        #expect(await frames.count == 0)
    }
}
