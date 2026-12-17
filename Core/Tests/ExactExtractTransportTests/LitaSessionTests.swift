import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

// MARK: - Harness

private actor EventRecorder {
    private(set) var events: [MachineEvent] = []
    func record(_ event: MachineEvent) { events.append(event) }
    func contains(_ event: MachineEvent) -> Bool { events.contains(event) }
    func count(of event: MachineEvent) -> Int { events.filter { $0 == event }.count }
    func first(where predicate: @Sendable (MachineEvent) -> Bool) -> MachineEvent? {
        events.first(where: predicate)
    }
}

private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(2),
    _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock().now + timeout
    while ContinuousClock().now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("timed out waiting for: \(description)", sourceLocation: sourceLocation)
}

/// A started session wired to a fresh simulated machine, with every event
/// recorded from before the first connection attempt.
private func makeSession(
    telemetry: [UInt16] = SimulatedLitaPeripheral.nominalTelemetry
) async -> (LitaSession, SimulatedLitaPeripheral, EventRecorder, Task<Void, Never>) {
    let machine = SimulatedLitaPeripheral(telemetry: telemetry)
    let session = LitaSession(
        link: machine,
        queuePolicy: CommandQueue.Policy(
            maximumAttempts: 2, baseBackoff: .milliseconds(1), maximumBackoff: .milliseconds(4)))
    await session.start()

    let recorder = EventRecorder()
    let stream = await session.events()
    let pump = Task {
        for await event in stream { await recorder.record(event) }
    }
    return (session, machine, recorder, pump)
}

/// Records each event **together with the phase the session was in while that
/// event was being handled** — which is what a consumer refreshing its own copy
/// of `state` on every event reads. See `stateLeadsTheStartEvent`.
private actor PhaseRecorder {
    private(set) var seen: [(event: MachineEvent, phase: ShotPhase)] = []
    func record(_ event: MachineEvent, phase: ShotPhase) { seen.append((event, phase)) }
    func contains(_ event: MachineEvent) -> Bool { seen.contains { $0.event == event } }
}

/// Connect and wait for the session to see the link come up, which every
/// telemetry test needs first. The machine needs nothing else before it will
/// answer or, for the simulator's fixture hook, report.
private func connectSession(
    _ session: LitaSession, _ machine: SimulatedLitaPeripheral
) async throws {
    try await session.connect()
    await waitUntil("the session saw the link come up") { await session.state.isConnected }
}

/// Read the release as the first poll does, and wait for the gate to hold it:
/// every write but a stop is refused until it does.
private func readFirmware(_ session: LitaSession) async {
    await session.requestFirmwareVersion()
    await waitUntil("the firmware release was read") { await session.safety.firmware != nil }
}

// MARK: - Tests

@Suite("Session against a simulated machine")
struct LitaSessionTests {

    @Test("An FF55 heartbeat is recorded as a module frame, not as garbage")
    func moduleFrameIsRecorded() async throws {
        // . Before the two channels were separated, this frame
        // reached the Modbus decoder, failed, and landed in
        // `recentUndecodableFrames` — at ~2 Hz, forever, which would have made
        // that buffer useless for spotting the corruption it exists to catch.
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        // Only this test's frames on the channel. Every connect sends the
        // accessory-list query, and the simulator's answer, an 0x8B
        // BOOKOO frame, landed in `lastModuleFrame` at an arbitrary moment:
        // 18 of 20 suite runs failed on it.
        await machine.setAccessoryListReply([])
        try await session.connect()

        await machine.emitEventFrame([
            0xFF, 0x55, 0x02, 0x59, 0x20, 0x00, 0x0C,
            0x00, 0x36, 0x00, 0x03, 0x00, 0x11, 0x02, 0x58, 0x00, 0x0B, 0x03, 0x84,
            0x12,
        ])

        await waitUntil("the module frame was recorded") {
            await session.state.lastModuleFrame?.isAccessoryHeartbeat == true
        }
        #expect(await session.state.recentUndecodableFrames.isEmpty)
        #expect(await session.state.lastModuleFrameAt != nil)
    }

    @Test("A corrupt FF55 frame is surfaced rather than dropped")
    func corruptModuleFrameIsSurfaced() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        // Only this test's frames on the channel. Every connect sends the
        // accessory-list query, and the simulator's answer, an 0x8B
        // BOOKOO frame, landed in `lastModuleFrame` at an arbitrary moment:
        // 18 of 20 suite runs failed on it.
        await machine.setAccessoryListReply([])
        try await session.connect()

        // Valid magic and length, broken checksum. A frame on the module's own
        // channel that fails the module's own checksum is exactly as
        // interesting as a corrupt Modbus reply, so it is reported the same way
        // rather than quietly ignored because "that channel is not ours".
        let corrupt: [UInt8] = [0xFF, 0x55, 0xFF, 0xFF, 0x83, 0x00, 0x01, 0x01, 0x00]
        await machine.emitEventFrame(corrupt)

        await waitUntil("the corrupt frame was surfaced") {
            await session.state.recentUndecodableFrames == [corrupt]
        }
        #expect(await session.state.lastModuleFrame == nil)
    }

    @Test("Telemetry still decodes while the event channel is chattering")
    func telemetrySurvivesHeartbeats() async throws {
        // The end-to-end version of the notify-subscription fix regression: two protocols
        // interleaved on one link, and the Modbus path has to be untroubled by
        // the other one.
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        for _ in 0..<5 {
            await machine.emitEventFrame([
                0xFF, 0x55, 0x02, 0x59, 0x20, 0x00, 0x0C,
                0x00, 0x36, 0x00, 0x03, 0x00, 0x11, 0x02, 0x58, 0x00, 0x0B, 0x03, 0x84,
                0x12,
            ])
        }
        await machine.emitTelemetryReport()

        await waitUntil("a telemetry report was decoded") {
            await session.state.telemetry != nil
        }
        #expect(await session.state.recentUndecodableFrames.isEmpty)
    }

    @Test("Connecting publishes the link transitions and does not fake a report")
    func connecting() async throws {
        let (session, _, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }

        try await session.connect()

        await waitUntil("ready") { await recorder.contains(.linkStateChanged(.ready)) }
        #expect(await recorder.contains(.linkStateChanged(.connecting)))
        #expect(await session.state.isConnected)
        // A link is not a report. Nothing is known about the machine yet.
        #expect(await session.state.telemetry == nil)
        #expect(await !session.state.isReportingLive)
        // The queue is told about connectivity rather than inferring it from
        // failures.
        #expect(await session.commands.isConnected)
    }

    /// . `01 06 057C 0001` is the vendor engineering page's detection
    /// latch: it drives actuators 0–7 to match coils 100–107, then clears itself
    /// (`LITA-057C-LATCH-CLEARS`). The machine answers polls without it
    /// (`LITA-TELEMETRY-WITHOUT-057C`), so a session sends it on neither the
    /// first connect nor a reconnect.
    @Test("A session sends no 0x057C write on connect or reconnect")
    func connectSendsNoDetectionLatch() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        let query = FF55.encode(FF55.accessoryListQuery)

        try await connectSession(session, machine)
        // The accessory query is the last thing a connect sends, so once it is
        // out, anything else the connect was going to write already has been.
        await waitUntil("the connect-time accessory query went out") {
            await machine.moduleWriteLog.contains(query)
        }
        #expect(await machine.writeLog.isEmpty, "a connect wrote to the machine")

        await machine.simulateDrop(reason: "radio link lost")
        await waitUntil("the queue knows the link is down") {
            await !session.commands.isConnected
        }
        await machine.resetLogs()
        try await session.connect()
        await waitUntil("the reconnect's accessory query went out") {
            await machine.moduleWriteLog.contains(query)
        }
        #expect(await machine.writeLog.isEmpty, "a reconnect wrote to the machine")
        #expect(await !session.state.isReportingLive)
    }

    /// . Both settings blocks and the firmware release are what a shot
    /// is filed with. They are read by the first poll after each connect, not
    /// by the connect itself, which stays silent on Modbus (above).
    @Test("The first poll after each connect reads both settings blocks and the firmware release")
    func pollReadsWhatAShotIsFiledWith() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        let readAll: @Sendable () async -> Bool = {
            let state = await session.state
            return state.settings != nil && state.settingsBlock != nil && state.firmwareBuild != nil
        }

        try await connectSession(session, machine)
        await session.startPolling(every: .milliseconds(20), includeStatusCoils: false)
        await waitUntil("all three were read", readAll)
        let state = await session.state
        #expect(state.settings?.registers == SimulatedLitaPeripheral.benchMainBlock)
        #expect(state.settingsBlock == SimulatedLitaPeripheral.benchSettingsBlock)
        #expect(state.firmwareBuild == .measuredOnOurMachine)
        #expect(state.settingsAt != nil && state.settingsBlockAt != nil && state.firmwareBuildAt != nil)

        // Once per connect, not per poll: the settings block is not re-read
        // while the link stays up.
        let settingsRead = try ModbusEncoder.readHoldingRegisters(
            address: LitaRegister.settingsBlock, quantity: LitaRegister.settingsBlockCount)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await machine.writeLog.filter { $0 == settingsRead }.count == 1)

        // A drop forgets them; the reconnect's first poll reads them again.
        await machine.simulateDrop(reason: "radio link lost")
        await waitUntil("the drop cleared them") { await session.state.settingsBlock == nil }
        try await session.connect()
        await waitUntil("all three were read again", readAll)
    }

    @Test("An unsolicited report becomes state, decoded")
    func unsolicitedReport() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        await machine.emitTelemetryReport()

        await waitUntil("reporting went live") {
            await recorder.contains(.reportingBecameLive)
        }
        let state = await session.state
        #expect(state.isReportingLive)
        // The nominal vector: brew 93.2 °C, 9.0 bar, 36.1 g on the scale.
        #expect(state.telemetry?.brewTemperature == 93.2)
        #expect(state.telemetry?.pressure == 9.0)
        #expect(state.telemetry?.scaleWeightWholeGrams == 36)
        #expect(state.lastReportAt != nil)
    }

    @Test("A polled read arrives on the same path as a self-initiated report")
    func polledReadIsAReport() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        // Nothing was pushed: this is a plain FC03 read. The
        // machine answers by notifying, because it has no read channel, so the
        // reply is indistinguishable from a report — and is treated as one.
        await session.requestTelemetry()

        // Wait on the EVENT, not on the state.
        //
        // These are two different pipes: the session updates `state` directly,
        // while events reach `recorder` through a broadcaster drained by
        // `pump`. Waiting for the state and then asserting on the recorder is
        // a race — the state can be current while the event is still in
        // flight. It won that race on every local run and lost it on CI, which
        // is exactly the class of flake a machine catches and a developer's
        // fast laptop hides.
        await waitUntil("the poll reply was published as a live-reporting event") {
            await recorder.contains(.reportingBecameLive)
        }
        #expect(await session.state.telemetry != nil)
        #expect(await session.state.telemetry?.steamTemperature == 123.4)
    }

    /// . The reply to a read of some *other* block is shaped exactly
    /// like a telemetry report — same function code, and a 22-register answer
    /// either way — and Modbus RTU has no transaction id to tell them apart.
    /// Before this guard the session published such a reply as telemetry, and
    /// the reducer read its register 1 as a shot clock: a phantom shot, on a
    /// dashboard, driven by a settings read.
    ///
    /// This is the exploratory-read phase's failure mode, and that phase is
    /// next.
    @Test("A read of another block is not published as telemetry")
    func otherBlockReadIsNotTelemetry() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        // Deliberately a different block, read at the telemetry block's own
        // length so that nothing about the shape of the reply distinguishes it.
        _ = try? await session.client.readRegisters(
            address: 0x0000, quantity: LitaRegister.telemetryBlockCount)

        // Give any mis-publication time to land. If the guard were absent this
        // is where `telemetry` would become non-nil.
        try? await Task.sleep(for: .milliseconds(150))
        #expect(await session.state.telemetry == nil)
        #expect(await recorder.contains(.reportingBecameLive) == false)
    }

    @Test("A shot starts and ends on what the machine reports")
    func shotLifecycle() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        // Register 1 is the shot clock, in tenths on this firmware. Two reports
        // are needed: the first establishes the baseline and the second moves,
        // which is what starts a shot — a held value is the last
        // shot's duration, not a running one.
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 8)
        await machine.emitTelemetryReport()
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 12)
        await machine.emitTelemetryReport()
        await waitUntil("shot started") { await recorder.contains(.shotStarted) }
        #expect(await session.state.shot.phase == .running)
        #expect(await session.state.shot.elapsed == 1.2)

        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 275)
        await machine.emitTelemetryReport()
        await waitUntil("elapsed advanced") { await session.state.shot.elapsed == 27.5 }
        // One start for one shot, however many reports arrive.
        #expect(await recorder.count(of: .shotStarted) == 1)

        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 0)
        await machine.emitTelemetryReport()
        await waitUntil("shot ended") { await recorder.contains(.shotEnded(duration: 27.5)) }
        #expect(await session.state.shot.phase == .idle)
    }

    /// **The one-event window the test de-flake work turned out to be about.**
    ///
    /// ``ingest`` publishes the observation first and its derivations second,
    /// and the reducer has already run by the time either goes out. So a
    /// consumer that refreshes its copy of ``LitaSession/state`` on every event
    /// — which `DashboardModel` does — reads a **running** shot while handling
    /// the `.telemetryReported` that carried the movement, one whole event
    /// before the `.shotStarted` derived from that same frame reaches it.
    ///
    /// Nothing here is wrong on its own: publishing the cause before the effect
    /// is the documented contract, and it is the right one. What it means is
    /// that "the state says a shot is running" and "the start event has been
    /// handled" are two different moments, and anything a consumer does in
    /// between happens with the start event still queued behind it. A consumer
    /// that resets per-shot state on `.shotStarted` — as the dashboard resets
    /// the operator's STOP — must not assume that reset has already happened
    /// when it sees a running shot.
    ///
    /// This test exists to keep that window *visible*. It is measured, not
    /// argued: a reader who wants to know whether the ordering is real rather
    /// than theoretical can run it.
    @Test("A consumer reads a running shot one event before `.shotStarted` arrives")
    func stateLeadsTheStartEvent() async throws {
        let machine = SimulatedLitaPeripheral()
        let session = LitaSession(link: machine)
        await session.start()

        let seen = PhaseRecorder()
        let stream = await session.events()
        let pump = Task {
            for await event in stream {
                await seen.record(event, phase: await session.state.shot.phase)
            }
        }
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        // Baseline, then movement — the two reports a shot start takes.
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 8)
        await machine.emitTelemetryReport()
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 12)
        await machine.emitTelemetryReport()
        await waitUntil("shot started") { await seen.contains(.shotStarted) }

        let seenEvents = await seen.seen
        let start = try #require(seenEvents.firstIndex { $0.event == .shotStarted })
        try #require(start > 0, "`.shotStarted` arrived with no report before it")

        // The report immediately before it is the frame the start was derived
        // from, and the session already called the shot running while it was
        // being handled.
        let carrier = seenEvents[start - 1]
        #expect(
            carrier.event.isObservation,
            "expected the derivation to follow its own observation, got \(carrier.event)")
        #expect(
            carrier.phase == .running,
            """
            the window this test exists for has closed: a consumer handling the \
            report no longer sees a running shot before `.shotStarted` reaches it
            """)
        // And the start event itself of course sees it too, so a consumer
        // cannot tell the two apart by looking at the state.
        #expect(seenEvents[start].phase == .running)
    }

    @Test("A start-shot command that the machine acknowledges still does not start a shot")
    func acknowledgedCommandDoesNotDriveState() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        let response = try await session.commands.run(
            .bestEffort(.writeCoil(address: LitaCoil.make, on: true)))

        // The write really landed — this is not a test of a no-op.
        #expect(response == .coilWritten(address: LitaCoil.make, on: true))
        #expect(await machine.coil(LitaCoil.make))
        #expect(await machine.writeLog.contains(hex("01 05 00 96 FF 00 6C 16")))

        // And the state machine is unmoved, because the machine has not
        // reported a shot time. This is the whole point of the state-machine and command-queue design: Decent had
        // to rewrite the optimistic version of this.
        #expect(await session.state.shot.phase == .idle)
    }

    @Test("A warning in a report is surfaced, and cleared the same way")
    func warnings() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        await machine.setRegister(LitaRegister.telemetryBlock + 2, to: 6)
        await machine.emitTelemetryReport()
        await waitUntil("warning raised") { await recorder.contains(.warningRaised(6)) }
        #expect(await session.state.warningNumber == 6)

        await machine.setRegister(LitaRegister.telemetryBlock + 2, to: 0)
        await machine.emitTelemetryReport()
        await waitUntil("warning cleared") {
            await recorder.contains(.warningCleared(previous: 6))
        }
        #expect(await session.state.warningNumber == 0)
    }

    /// the reducer files no shot for a clean, but the gate must still
    /// see it running, or the press that stops it would be asked for the
    /// confirmation a start needs.
    @Test("During a clean, the session's gate takes a clean press for the STOP")
    func cleanStopReachesTheGate() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        func clock(_ tenths: UInt16) async {
            await machine.setRegister(LitaRegister.telemetryBlock + 1, to: tenths)
            await machine.emitTelemetryReport()
            await waitUntil("clock at \(tenths)") {
                await session.state.shot.elapsed == Double(tenths) / 10
            }
        }
        await clock(28)
        await clock(4)  // the press restarts the clock
        await machine.setCoil(LitaCoil.cleanRunStatus, to: true)
        await session.requestStatusCoils()
        await waitUntil("clean seen") {
            await session.state.shot.clockCycle == LitaCoil.cleanRunStatus
        }
        await clock(9)

        #expect(await session.state.shot.phase == .idle, "a clean is not a shot")
        #expect(await session.safety.isStoppingPress(LitaCoil.cleanB))
        #expect(await !session.safety.isStoppingPress(LitaCoil.make))
    }

    @Test("The settings block is read through the queue into session state")
    func machineSettingsRead() async throws {
        let (session, _, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await session.requestMachineSettings()
        await waitUntil("settings read") { await session.state.settings != nil }
        let settings = try #require(await session.state.settings)
        #expect(settings.registers == SimulatedLitaPeripheral.benchMainBlock)
        #expect(settings.cleanTime == 5)
        #expect(settings.cleanStandingTime == 5)
        #expect(settings.cleanCount == 3)
        #expect(settings.steamSetpoint == 120)
        #expect(settings.brewSetpoint == 95)
    }

    @Test("A setting is written only against a block already read, then read back")
    func settingWriteReadsBack() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)

        // The block is the machine's build descriptor: nothing goes in unread.
        await #expect(throws: LitaSession.SettingWriteError.notRead) {
            try await session.writeSetting(LitaRegister.cleanCount, to: 2)
        }
        #expect(await machine.register(LitaRegister.cleanCount) == 3)

        await session.requestMachineSettings()
        await waitUntil("settings read") { await session.state.settings != nil }
        try await session.writeSetting(LitaRegister.cleanCount, to: 2)
        #expect(await machine.register(LitaRegister.cleanCount) == 2)
        await waitUntil("read back") { await session.state.settings?.cleanCount == 2 }
    }

    @Test("A temperature write needs its confirmation, and a refusal writes nothing")
    func temperatureWriteNeedsConfirmation() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)
        await session.requestMachineSettings()
        await waitUntil("settings read") { await session.state.settings != nil }

        await #expect(throws: SafetyDenial.confirmationRequired("change the brew temperature")) {
            try await session.writeSetting(LitaRegister.brewSetpoint, to: 93)
        }
        #expect(await machine.register(LitaRegister.brewSetpoint) == 95)

        await session.confirmAction(address: LitaRegister.brewSetpoint)
        try await session.writeSetting(LitaRegister.brewSetpoint, to: 93)
        #expect(await machine.register(LitaRegister.brewSetpoint) == 93)
        await waitUntil("read back") { await session.state.settings?.brewSetpoint == 93 }
    }

    @Test("The status coil block is read through the queue and stored unnamed")
    func statusCoils() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await machine.setCoil(LitaCoil.statusBlockA, to: true)
        await machine.setCoil(LitaCoil.statusBlockA + 4, to: true)
        await session.requestStatusCoils()

        let expected = [true, false, false, false, true, false, false]

        // ⚠️ Waits on BOTH pipes. `session.state` and the event recorder are fed
        // separately, so waiting on the state and then asserting on the recorder
        // is a race — the state can be updated before the event has been
        // published and drained. The CI test-count guard fixed one instance of exactly this and
        // this one survived, passing locally and on two CI runs before failing
        // on a loaded runner.
        await waitUntil("coils in session state") { await session.state.statusCoils != nil }
        await waitUntil("coils on the event stream") {
            await recorder.contains(.statusCoilsReported(expected))
        }

        // Seven bits, in wire order, with no names attached: the bit-to-flag
        // mapping is unknown (docs/04 lists eight candidate names for seven
        // coils) and inventing one would be fabricating evidence.
        #expect(await session.state.statusCoils == expected)
        #expect(await recorder.contains(.statusCoilsReported(expected)))
        // An FC01 reply carries no address, so it is only interpretable in the
        // context of the request — which is why this one path goes through the
        // queue rather than the notification sniffer.
        #expect(await machine.writeLog.contains(hex("01 01 00 B6 00 07 9C 2E")))
    }

    @Test("Bytes that decode as nothing are surfaced rather than swallowed")
    func undecodableFrames() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await machine.injectNotification([0xDE, 0xAD, 0xBE, 0xEF])

        await waitUntil("the junk frame was reported") {
            await recorder.contains(.frameUndecodable([0xDE, 0xAD, 0xBE, 0xEF]))
        }
        #expect(await session.state.recentUndecodableFrames == [[0xDE, 0xAD, 0xBE, 0xEF]])
    }

    @Test("A valid reply to some other command is not mistaken for junk")
    func otherRepliesAreNotJunk() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        // A coil-write echo: well-formed Modbus, not telemetry, and delivered to
        // its caller by the queue.
        _ = try await session.commands.run(
            .bestEffort(.writeCoil(address: LitaCoil.freeMode, on: true)))
        try? await Task.sleep(for: .milliseconds(50))

        #expect(await session.state.recentUndecodableFrames.isEmpty)
        #expect(
            await recorder.first(where: {
                if case .frameUndecodable = $0 { true } else { false }
            }) == nil)
    }

    @Test("Disconnecting makes reporting stale and keeps the last reading for display")
    func disconnect() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)
        await machine.emitTelemetryReport()
        await waitUntil("live") { await session.state.isReportingLive }

        await session.disconnect()

        await waitUntil("stale") { await recorder.contains(.reportingBecameStale) }
        let state = await session.state
        #expect(!state.isReportingLive)
        #expect(!state.isConnected)
        // Retained, so a UI can grey out the last-known values rather than
        // blanking the screen.
        #expect(state.telemetry != nil)
        #expect(await !session.commands.isConnected)
    }

    @Test("A stalled machine goes stale without the link dropping")
    func staleWhileStillConnected() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)
        await machine.emitTelemetryReport()
        await waitUntil("live") { await session.state.isReportingLive }

        // Time passing is not an event, so the staleness check is driven
        // explicitly rather than by waiting out the watchdog's tick.
        await session.pruneStaleReporting(now: Date().addingTimeInterval(60))

        await waitUntil("stale") { await recorder.contains(.reportingBecameStale) }
        #expect(await !session.state.isReportingLive)
        #expect(await session.state.isConnected)
    }

    @Test("Every command outcome reaches the event stream")
    func outcomesAreEvents() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await session.requestTelemetry()

        await waitUntil("an outcome was published") {
            await recorder.first(where: {
                if case .commandCompleted(let outcome) = $0 { outcome.succeeded } else { false }
            }) != nil
        }
    }

    @Test("Polling coalesces rather than piling up behind a slow link")
    func pollingCoalesces() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await session.startPolling(every: .milliseconds(10), includeStatusCoils: false)
        try? await Task.sleep(for: .milliseconds(120))
        await session.stopPolling()

        // Whatever the rate, the queue never grows without bound: a second
        // pending poll replaces the first.
        #expect(await session.commands.pendingCommands.count <= 1)
        #expect(await session.state.telemetry != nil)
    }

    @Test("A throttled write reaches the machine")
    func throttledWriteRoundTrip() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)
        await session.confirmAction(address: LitaRegister.freeModePriority)

        try await session.throttledWrite(
            .writeRegister(address: LitaRegister.freeModePriority, value: 1), key: "freeMode")

        await waitUntil("the write landed") {
            await machine.register(LitaRegister.freeModePriority) == 1
        }
    }

    @Test("A throttled write passes the gate: refused with control off, and nothing is sent")
    func throttledWriteIsGated() async throws {
        // . It used to go to the queue with no authorization, which the
        // queue passes unchecked: this exact write landed with control off.
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await machine.resetLogs()

        await #expect(throws: SafetyDenial.controlDisabled) {
            try await session.throttledWrite(
                .writeRegister(address: LitaRegister.freeModePriority, value: 1), key: "freeMode")
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await machine.register(LitaRegister.freeModePriority) == 0)
        let priorityWrite = hex("01 06 05 B3 00 01 B9 21")
        #expect(await !machine.writeLog.contains(priorityWrite))
    }
}

@Suite("Session — free mode")
struct LitaSessionFreeRunTests {

    @Test("Start free run sends the vendor's sequence, then a zero setpoint")
    func startSequence() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)
        await session.confirmAction(address: LitaCoil.freeMode)
        await machine.resetLogs()

        try await session.startFreeRun(priority: .flow)

        // LITA-FREE-MODE-SEQUENCE: 0x000F <- 4, 0x05B3 <- priority, a 0x009D
        // pair; then [0, 0] to 0x058B so the run starts on nothing stale.
        let expected: [[UInt8]] = [
            hex("01 06 00 0F 00 04 B8 0A"),
            hex("01 06 05 B3 00 01 B9 21"),
            LitaCommand.freeMode(on: true),
            LitaCommand.freeMode(on: false),
            try ModbusEncoder.writeRegisters(
                address: LitaRegister.freeModeSetpoint, values: [0, 0]),
        ]
        await waitUntil("the setpoint went out") {
            await machine.writeLog.contains(expected[4])
        }
        let log = await machine.writeLog
        let positions = try expected.map { frame in try #require(log.firstIndex(of: frame)) }
        #expect(positions == positions.sorted())
    }

    @Test("Without the hold, free mode sends nothing at all")
    func startNeedsTheConfirmation() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)
        await machine.resetLogs()

        await #expect(throws: SafetyDenial.self) {
            try await session.startFreeRun(priority: .pressure)
        }
        try await Task.sleep(for: .milliseconds(300))
        let writes = await machine.writeLog.filter { $0.count > 1 && $0[1] != 0x01 && $0[1] != 0x03 }
        #expect(writes.isEmpty)
    }

    @Test("The status poll reads 0x00C1 beside 0x00B6, and its bit reaches the state")
    func pollReadsBlockB() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await machine.setCoil(LitaCoil.freeRunStatus, to: true)

        await session.requestStatusCoils()
        await session.requestFreeRunStatus()

        await waitUntil("bit 0 arrived") { await session.state.isFreeRunInProgress }
        #expect(await session.state.freeRunStatusCoils?.first == true)
    }
}

@Suite("Session safety gate")
struct LitaSessionSafetyTests {

    @Test("A control write is refused by default and nothing is queued")
    func controlRefusedByDefault() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await machine.resetLogs()

        await #expect(throws: SafetyDenial.controlDisabled) {
            try await session.sendControl(.pressCoil(address: LitaCoil.make))
        }

        // Nothing queued means nothing can be sent later by accident. Only the
        // refused press is checked: the connect-time accessory query
        // may legitimately still be in the queue at this instant.
        #expect(await !session.commands.pendingCommands.contains {
            $0.operation == .pressCoil(address: LitaCoil.make)
        })
        #expect(await machine.writeLog.isEmpty)
        #expect(await !machine.coil(LitaCoil.make))
    }

    @Test("With control on, a per-action confirmation lets it through")
    func controlAllowedAfterGates() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await session.enableControl()
        await readFirmware(session)
        await session.confirmAction(address: LitaCoil.make)

        try await session.sendControl(.pressCoil(address: LitaCoil.make))

        // A press is both halves, ON before OFF. Polls may
        // interleave, so this checks order rather than adjacency.
        let on = hex("01 05 00 96 FF 00 6C 16"), off = hex("01 05 00 96 00 00 2D E6")
        await waitUntil("the press was released") { await machine.writeLog.contains(off) }
        let log = await machine.writeLog
        let pressed = try #require(log.firstIndex(of: on))
        let released = try #require(log.lastIndex(of: off))
        #expect(pressed < released)
    }

    @Test("A confirmation is spent by the send it permits, and the next start is refused")
    func confirmationIsNotStanding() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await session.enableControl()
        await readFirmware(session)
        await session.confirmAction(address: LitaCoil.make)
        try await session.sendControl(.pressCoil(address: LitaCoil.make))
        await waitUntil("the press was released") {
            await machine.writeLog.contains(hex("01 05 00 96 00 00 2D E6"))
        }

        // A bare OFF is never gated, and spends nothing.
        try await session.sendControl(.writeCoil(address: LitaCoil.make, on: false))

        // Starting again without confirming again is refused. This is
        // the code path the app does not currently take — which is exactly why
        // the hole was invisible.
        await #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
            try await session.sendControl(.pressCoil(address: LitaCoil.make))
        }
        #expect(await !session.safety.confirmedActions.contains(LitaCoil.make))
    }

    @Test("Disconnecting clears the action confirmations")
    func gatesResetOnDisconnect() async throws {
        let (session, _, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await session.enableControl()
        await readFirmware(session)
        await session.confirmAction(address: LitaCoil.make)

        let epoch = await session.linkEpoch
        await session.disconnect()
        // Wait on the gate itself, not on the link state: the reset happens a
        // couple of awaits after the state flips, so watching `isConnected`
        // would race.
        await waitUntil("gates cleared") { await session.linkEpoch > epoch }
        #expect(await session.safety.confirmedActions.isEmpty)

        // A confirmation attests to a machine someone was standing next to.
        await #expect(throws: SafetyDenial.self) {
            try await session.sendControl(.pressCoil(address: LitaCoil.make))
        }
    }

    // MARK: The firmware gate

    @Test("Nothing is written before the release is read, nor on an untested one")
    func firmwareGatesEveryWrite() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        await machine.setRegister(LitaRegister.firmwareVersion, to: 216)
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await session.confirmAction(address: LitaCoil.make)

        await #expect(throws: SafetyDenial.firmwareUnread) {
            try await session.sendControl(.pressCoil(address: LitaCoil.make))
        }
        await readFirmware(session)
        await machine.resetLogs()
        await #expect(throws: SafetyDenial.firmwareUntested(FirmwareBuild(version: 216))) {
            try await session.sendControl(.pressCoil(address: LitaCoil.make))
        }
        #expect(await machine.writeLog.isEmpty)
    }

    @Test("A new link forgets the release until it is read again")
    func newLinkForgetsTheRelease() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await readFirmware(session)
        #expect(await session.safety.firmware == .measuredOnOurMachine)

        // An update can only land while we are not connected.
        let epoch = await session.linkEpoch
        await machine.simulateDrop(reason: "outage")
        await waitUntil("the link epoch moved") { await session.linkEpoch > epoch }
        try await session.connect()
        await waitUntil("connected again") { await session.state.isConnected }
        #expect(await session.safety.firmware == nil)
    }

    @Test("The first poll hears the release before the first reading")
    func releaseIsReadBeforeTheFirstReading() async throws {
        // So a reading on screen means a control can be judged: a tap that
        // follows it is not refused for a read still in the queue.
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)
        await session.startPolling(every: .milliseconds(20), includeStatusCoils: false)
        await waitUntil("a reading arrived") {
            await recorder.first { if case .telemetryReported = $0 { true } else { false } } != nil
        }
        let events = await recorder.events
        let release = events.firstIndex { if case .firmwareVersionReported = $0 { true } else { false } }
        let reading = events.firstIndex { if case .telemetryReported = $0 { true } else { false } }
        #expect(release != nil)
        #expect((release ?? .max) < (reading ?? .min))
    }

    // MARK: Authorisation at execute time

    /// Get the link down with the gates satisfied, so a vital command can be
    /// enqueued and *stay* enqueued — the only state in which this defect
    /// exists. A command accepted against a live link is written before there
    /// is anything to re-check it against.
    private func downWithTheGatesSatisfied(
        _ session: LitaSession, _ machine: SimulatedLitaPeripheral
    ) async {
        // The release is kept while the link is down.
        await readFirmware(session)
        let epoch = await session.linkEpoch
        await machine.simulateDrop(reason: "first outage")
        // The epoch, not `isConnected`. `handle(linkState:)` flips the queue to
        // disconnected first and only a few awaits later, after
        // `rateLimiter.cancelAll()`, drops the action confirmations and moves
        // the epoch. A confirmation made in between is wiped with them, and the
        // caller's next `sendControl` throws `.confirmationRequired`.
        // The same wait as `gatesResetOnDisconnect`.
        await waitUntil("the link epoch moved") { await session.linkEpoch > epoch }
        await waitUntil("the queue knows the link is down") {
            await !session.commands.isConnected
        }
        await session.enableControl()
    }

    @Test("A vital actuating command queued before an outage is not written after the reconnect")
    func vitalActuatingCommandIsNotReplayedPastAPolicyReset() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await downWithTheGatesSatisfied(session, machine)
        // A level write, not a press: since the outage stop-press fix a press is not held through
        // an outage at all, so it never reaches this re-check.
        await session.confirmAction(address: LitaRegister.hotWaterToggle)
        // Authorised with someone standing at the machine.
        try await session.sendControl(
            .writeRegister(address: LitaRegister.hotWaterToggle, value: 1), vital: true)
        #expect(await session.commands.pendingCommands.count == 1)

        // Then the link drops, and `handle(linkState:)` revokes every fact that
        // authorisation rested on.
        let epoch = await session.linkEpoch
        await machine.simulateDrop(reason: "second outage")
        await waitUntil("the link epoch moved") { await session.linkEpoch > epoch }

        await machine.resetLogs()
        try await session.connect()
        await waitUntil("the queue is draining again") { await session.commands.isConnected }
        await waitUntil("the command was refused") {
            await recorder.first(where: Self.wasRefused) != nil
        }

        // Minutes may have passed. Nobody is necessarily still standing there
        // to see hot water start.
        #expect(await session.commands.pendingCommands.isEmpty)
        #expect(await machine.writeLog.isEmpty)
    }

    // MARK: Revoking a confirmation

    @Test("A revoked confirmation no longer authorises anything")
    func revokeWithdrawsAnUnspentConfirmation() async throws {
        let (session, _, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)

        await session.confirmAction(address: LitaCoil.make)
        await session.revokeAction(address: LitaCoil.make)

        await #expect(throws: SafetyDenial.self) {
            try await session.sendControl(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("Revoking something that was never confirmed is harmless")
    func revokingNothingIsSafe() async throws {
        let (session, _, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await session.revokeAction(address: LitaCoil.make)
        #expect(await session.safety.confirmedActions.isEmpty)
    }

    /// An outcome that the gate refused at execute time, as it reaches the
    /// session's one event stream. There is no logging framework in this repo,
    /// so this is the whole of the record.
    private static let wasRefused: @Sendable (MachineEvent) -> Bool = { event in
        guard case .commandCompleted(let outcome) = event,
            case .unauthorized = outcome.failure
        else { return false }
        return true
    }

    @Test("A vital read queued before an outage is still replayed after it")
    func vitalReadStillReplaysPastAPolicyReset() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await downWithTheGatesSatisfied(session, machine)
        let read = LitaOperation.readRegisters(
            address: LitaRegister.telemetryBlock, quantity: 22)
        try await session.sendControl(read, vital: true)

        let epoch = await session.linkEpoch
        await machine.simulateDrop(reason: "second outage")
        await waitUntil("the link epoch moved") { await session.linkEpoch > epoch }

        await machine.resetLogs()
        try await session.connect()

        // Retaining a vital command across an outage is correct behaviour and
        // the re-check must not quietly undo it: you cannot scald anyone by
        // asking a question, so a new link is no reason to refuse a
        // read.
        await waitUntil("the read was sent after the reconnect") {
            await !machine.writeLog.isEmpty
        }
        #expect(await machine.writeLog.first == hex(TelemetryVectors.request22))
        #expect(await recorder.first(where: Self.wasRefused) == nil)
    }

    @Test("Re-authorisation does not undo the stopping-press bypass")
    func stoppingPressSurvivesReAuthorization() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)

        // Two advancing reports: the machine is *observably* brewing, which is
        // the only evidence that makes a press a STOP rather than a START
        //.
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 8)
        await machine.emitTelemetryReport()
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 12)
        await machine.emitTelemetryReport()
        await waitUntil("the shot is running") { await recorder.contains(.shotStarted) }

        // Control off: exactly the state a fresh app session is
        // in when it joins a shot someone started at the machine's own button.
        // hoisted the bypass above both gates so that a STOP works here,
        // and the authorise-at-execute fix re-check runs against the same policy — so it must
        // reach the same answer rather than quietly reinstating the refusal.
        #expect(await !session.safety.allowsControl)

        await machine.resetLogs()
        let id = try await session.sendControl(
            .pressCoil(address: LitaCoil.make), vital: true)

        await waitUntil("the press was written") {
            await recorder.first(where: { event in
                guard case .commandCompleted(let outcome) = event, outcome.id == id
                else { return false }
                return outcome.succeeded
            }) != nil
        }
        #expect(await recorder.first(where: Self.wasRefused) == nil)
        #expect(await !machine.writeLog.isEmpty)
    }

    /// , end to end. With the link down the gate has no fresh evidence
    /// that a press would be a stop, so it refuses it at once rather than
    /// queueing it; nothing is written when the link returns. The path that
    /// did survive an outage, a press already queued when the link dropped, is
    /// closed in the queue (`pendingPressIsDroppedOnDisconnect`).
    @Test("A stop asked for during an outage is refused, not sent late")
    func stopAskedForDuringAnOutageIsNotSentLate() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 8)
        await machine.emitTelemetryReport()
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 12)
        await machine.emitTelemetryReport()
        await waitUntil("the shot is running") { await recorder.contains(.shotStarted) }

        await machine.simulateDrop(reason: "outage mid-shot")
        await waitUntil("the queue knows the link is down") {
            await !session.commands.isConnected
        }
        await #expect(throws: SafetyDenial.self) {
            try await session.sendControl(.pressCoil(address: LitaCoil.make), vital: true)
        }
        #expect(await session.commands.pendingCommands.isEmpty)

        await machine.resetLogs()
        try await session.connect()
        await waitUntil("the queue is draining again") { await session.commands.isConnected }
        await session.requestTelemetry()
        await waitUntil("a read went out after the reconnect") { await !machine.writeLog.isEmpty }
        #expect(
            await !machine.writeLog.contains { $0.starts(with: [0x01, 0x05, 0x00, 0x96]) },
            "a stop went out late, onto a machine that may be idle")
    }

    // MARK: The priority lane

    @Test("A stop is put in the priority lane without the caller having to ask")
    func stopsJumpTheQueueByDefault() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }

        await downWithTheGatesSatisfied(session, machine)
        let queued = LitaOperation.readRegisters(
            address: LitaRegister.telemetryBlock, quantity: LitaRegister.telemetryBlockCount)
        try await session.sendControl(queued, vital: true)
        // Turning a known actuating coil off needs no confirmation, and needs
        // no `urgent:` either — a stop is urgent by definition, so neither the
        // STOP button nor the stop-at-weight controller has to remember to say
        // so.
        try await session.sendControl(.writeCoil(address: LitaCoil.make, on: false), vital: true)

        let pending = await session.commands.pendingCommands
        #expect(
            pending.map(\.operation) == [
                .writeCoil(address: LitaCoil.make, on: false), queued,
            ])
        #expect(pending.first?.isUrgent == true)
        // Urgency is ordering, not permission: it still carries the gate's
        // authorisation and is still re-checked before the write.
        #expect(pending.first?.authorization != nil)
    }
}

// MARK: - Starting a chosen shot

/// `startShot(with:)` against the vendor's own bytes. The expected frames are
/// the `beans-1` capture (`captured_uploads` in `tests/vectors/curve-encoding.json`),
/// so a pass means the app puts on the wire exactly what the vendor app did.
@Suite("Session — start a chosen shot")
struct StartShotTests {

    /// The 18 g / 9 bar weight recipe the vendor uploaded in `beans-1` and `beans-3`.
    static let beans = SlotRecipe(
        slot: .key1, mode: .constantPressure, brewByWeight: true, variableSpeed: true,
        directExtraction: false, water: 0, weight: 18, flow: 0, autoLinkOpen: 0,
        stages: [BrewStage(time: 30, bar: 9.0, flow: 0, awaitTime: 0, priority: .pressure)])

    static let vendorStart = [
        "0110080000070e00000001000100010000001200005ea7",
        "0110080800060c001e005a00000000000100003998",
        "010600570002b9db",
        "01050096ff006c16",
        "0105009600002de6",
    ]

    private func unlocked(confirmingStart: Bool = true) async throws
        -> (LitaSession, SimulatedLitaPeripheral, Task<Void, Never>)
    {
        let (session, machine, _, pump) = await makeSession()
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)
        // The release read is not part of the vendor's sequence.
        await machine.resetLogs()
        if confirmingStart { await session.confirmAction(address: LitaCoil.make) }
        return (session, machine, pump)
    }

    private func hexLog(_ machine: SimulatedLitaPeripheral) async -> [String] {
        await machine.writeLog.map { $0.map { String(format: "%02x", $0) }.joined() }
    }

    @Test("START puts the vendor's captured sequence on the wire, byte for byte")
    func startMatchesTheVendor() async throws {
        let (session, machine, pump) = try await unlocked()
        defer { pump.cancel(); Task { await session.stop() } }

        try await session.startShot(with: Self.beans)

        // No polling runs in this harness, so the log is exactly our writes.
        #expect(await hexLog(machine) == Self.vendorStart)
        #expect(await machine.register(0x0805) == 18)
        #expect(await machine.register(0x0809) == 90)
        // One confirmation bought one shot, upload included.
        #expect(await !session.safety.confirmedActions.contains(LitaCoil.make))
    }

    /// . On the bench one FC10 header got no echo (`214116Z`) and Start
    /// gave up before the press. A curve write is idempotent, the same values to
    /// the same registers, so a lost echo is retried; the press never is.
    @Test("A curve write whose echo is lost is retried, and the shot still starts")
    func lostUploadEchoIsRetried() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await readFirmware(session)
        await machine.resetLogs()
        await session.confirmAction(address: LitaCoil.make)
        await machine.dropNextUploadEchoes(1)

        try await session.startShot(with: Self.beans)

        let log = await hexLog(machine)
        // The header twice (the first echo lost), then the rest exactly once.
        #expect(log == [Self.vendorStart[0]] + Self.vendorStart)
        #expect(log.filter { $0.hasPrefix("01050096ff00") }.count == 1, "one press, never retried")
    }

    @Test("A recipe stored under another key still goes to slot 1")
    func alwaysSlotOne() async throws {
        let (session, machine, pump) = try await unlocked()
        defer { pump.cancel(); Task { await session.stop() } }
        var keyThree = Self.beans
        keyThree.slot = .key3

        try await session.startShot(with: keyThree)

        #expect(await hexLog(machine) == Self.vendorStart)
    }

    @Test("An unconfirmed START sends nothing, not even the upload")
    func refusedStartTouchesNothing() async throws {
        let (session, machine, pump) = try await unlocked(confirmingStart: false)
        defer { pump.cancel(); Task { await session.stop() } }

        await #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
            try await session.startShot(with: Self.beans)
        }
        #expect(await machine.writeLog.isEmpty)
    }

    @Test("A mode-2 recipe is refused before anything is sent")
    func modeTwoNeverLeaves() async throws {
        let (session, machine, pump) = try await unlocked()
        defer { pump.cancel(); Task { await session.stop() } }
        var modeTwo = Self.beans
        modeTwo.mode = .variablePressure

        await #expect(throws: LitaSession.StartShotError.self) {
            try await session.startShot(with: modeTwo)
        }
        #expect(await machine.writeLog.isEmpty)
        // Refused before the gate spent anything: the operator's tick survives.
        #expect(await session.safety.confirmedActions.contains(LitaCoil.make))
    }
}

// MARK: - Two stops, one press

@Suite("Session — a second stop press does not restart the machine")
struct SecondStopPressTests {

    /// The hardware sequence from journal `224539Z`: the backstop's press and
    /// the operator's STOP in the same second, with no report between them.
    /// The first stopped the shot; the second, still judged a stop because the
    /// clock had moved under 5 s earlier, started a new one.
    @Test("Two stopping presses back to back put one press on the wire")
    func onePressForTwoStops() async throws {
        let (session, machine, recorder, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await connectSession(session, machine)
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 380)
        await machine.emitTelemetryReport()
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 381)
        await machine.emitTelemetryReport()
        await waitUntil("shot running") { await recorder.contains(.shotStarted) }

        let press = hex("01 05 00 96 FF 00 6C 16")
        _ = try? await session.sendControl(.pressCoil(address: LitaCoil.make), vital: true)
        _ = try? await session.sendControl(.pressCoil(address: LitaCoil.make), vital: true)
        await waitUntil("the first press went out") { await machine.writeLog.contains(press) }
        // Let the queue drain whatever else it was given.
        try await Task.sleep(for: .milliseconds(300))

        #expect(await machine.writeLog.filter { $0 == press }.count == 1)
    }
}

// MARK: - Accessory links

/// The Bookoo and the Milo are accessories of the machine; their link state is
/// only on the FF55 channel. The simulator answers the query with the vendor
/// capture's frames (`SimulatedLitaPeripheral.capturedAccessoryList`).
@Suite("Session accessory links")
struct AccessoryLinkSessionTests {

    @Test("Connecting sends the approved query to 2C10, and the answer lands in state")
    func connectQueriesAccessories() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("the scale reads linked") {
            await session.state.accessories.scale.isLinked
        }
        #expect(await machine.moduleWriteLog == [hex("ff55ffff8b000100df")])
        #expect(await machine.writeLog.isEmpty, "the query must not go to the Modbus channel")
        #expect(await session.state.accessories.grinder.name == "Milo rng1a2b3")
    }

    @Test("A pushed disconnect unlinks the scale; a dropped link forgets it")
    func disconnectThenDrop() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("linked") { await session.state.accessories.scale.isLinked }

        await machine.emitEventFrame(
            hex("ff55ffff880012424f4f4b4f4f5f53435f5520313233343536b4"))
        await waitUntil("unlinked") {
            await session.state.accessories.scale.status == .unlinked
        }

        await machine.simulateDrop(reason: "outage")
        await waitUntil("forgotten") {
            await session.state.accessories.scale.status == .unknown
        }
    }

    @Test("FF55 frames are journaled as unsolicited, the query as outbound")
    func framesAreJournaled() async throws {
        let (session, _, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        let journal = FrameJournal()
        await session.attach(journal: journal)
        try await session.connect()
        await waitUntil("the three list frames were journaled") {
            await journal.count(of: .unsolicited) >= 3
        }
        #expect(await journal.count(of: .outbound) >= 1)
    }
}

/// , the two follow-ups: the relay's scale state and the re-query.
@Suite("Relayed scale state and the accessory re-query")
struct RelayedScaleStateTests {

    @Test("The relayed scale is ready only when the module says linked")
    func relayedScaleLinkFollowsTheModule() {
        var state = MachineState()
        #expect(state.relayedScaleLink == .disconnected, "machine down: the machine's link")
        state.link = .ready
        #expect(state.relayedScaleLink == .connecting, "not yet reported is not ready")
        state.accessories.apply(.listed(kind: 2, linked: true, name: "BOOKOO_SC_U 123456"))
        #expect(state.relayedScaleLink == .ready)
        state.accessories.apply(.disconnected(name: "BOOKOO_SC_U 123456"))
        #expect(state.relayedScaleLink == .disconnected)
    }

    @Test("Polling re-asks the module for its accessory list")
    func pollingRequeries() async throws {
        let machine = SimulatedLitaPeripheral(telemetry: SimulatedLitaPeripheral.nominalTelemetry)
        let session = LitaSession(link: machine, accessoryRequeryInterval: 0.05)
        await session.start()
        defer { Task { await session.stop() } }
        try await session.connect()
        await waitUntil("the connect query went out") { await machine.moduleWriteLog.count == 1 }
        await session.startPolling(every: .milliseconds(20))
        await waitUntil("polling asked again, more than once") {
            await machine.moduleWriteLog.count >= 3
        }
        await session.stopPolling()
    }
}

/// the Milo's heartbeat reaches state, and the push reaches 2C10.
@Suite("Session Milo link")
struct MiloSessionTests {

    @Test("A heartbeat lands in state; the push goes to 2C10 as the vendor's bytes")
    func heartbeatAndPush() async throws {
        let (session, machine, _, pump) = await makeSession()
        defer { pump.cancel(); Task { await session.stop() } }
        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await machine.emitEventFrame(hex("FF55025920000C005A000300000258000B01F493"))
        await waitUntil("heartbeat decoded") { await session.state.milo?.gapMicrons == 90 }

        await session.enableControl()
        await readFirmware(session)
        try await session.sendControl(.ff55(FF55.miloLinkedGrind(microns: 123, rpm: 777)))
        await waitUntil("the push was written") {
            await machine.moduleWriteLog.contains(hex("ff55025920000a000000000000007b030961"))
        }
    }
}
