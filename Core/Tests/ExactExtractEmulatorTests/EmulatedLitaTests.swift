import ExactExtractCore
import ExactExtractTransport
import Testing

@testable import ExactExtractEmulator

/// The round trip this whole module exists for: a command goes out, something
/// changes, and a report comes back saying so.
@Suite("Emulated Lita")
struct EmulatedLitaTests {

    private func connected(
        scenario: Scenario? = nil,
        faults: FaultProfile = .none,
        seed: UInt64 = 0
    ) async throws -> EmulatedLita {
        let machine = EmulatedLita(
            scenario: scenario ?? trivialScenario(), faults: faults, seed: seed)
        try await machine.connect()
        return machine
    }

    // MARK: - Modbus half

    @Test("The firmware read answers a release the gate lets a client write to")
    func reportsATestedRelease() async throws {
        // a client refuses every write until it reads a tested
        // release, so an emulator without one could never be driven.
        let machine = try await connected()
        let frames = FrameCollector(await machine.notifications())
        try await machine.write(hex("010305A10001D524"))
        let reply = try await frames.first(
            where: FrameCollector.onReplyChannel, describedAs: "a Modbus reply")
        guard case .holdingRegisters(let registers) = try ModbusDecoder.parseResponse(reply.bytes)
        else {
            Issue.record("not a register read: \(reply.bytes)")
            return
        }
        #expect(registers.first.map { FirmwareBuild(version: Int($0)).isTestedForControl } == true)
    }

    @Test("A telemetry read comes back as a frame the shipping decoder accepts")
    func answersTelemetryReads() async throws {
        let machine = try await connected(scenario: try shippedScenario())
        let frames = FrameCollector(await machine.notifications())
        try await machine.write(hex("0103057C00160510"))
        // Filtered: the machine also pushes an FF55 ping on the *other*
        // characteristic on first activity, and a consumer that cannot tell the
        // two apart will try to CRC-check a heartbeat.
        let reply = try await frames.first(
            where: FrameCollector.onReplyChannel, describedAs: "a Modbus reply")

        let telemetry = try LitaTelemetryDecoder.decode(frame: reply.bytes, flags: .litaLA)
        #expect(reply.source == BLEDeviceProfile.lita.replyCharacteristicUUID)
        #expect(abs(telemetry.brewTemperature - 93.2) < 0.05)
        #expect(telemetry.elapsedTime == nil)
    }

    /// . The real machine never pushes and answers polls with
    /// no write before them, so the fixture hook that pushes a report asks
    /// nothing of the client.
    @Test("An unsolicited report can be emitted with no write from the client")
    func emitTelemetryReportIsUngated() async throws {
        let machine = try await connected()
        #expect(await machine.emitTelemetryReport() != nil)
    }

    /// On hardware (2026-10-07) `0x057C <- 1` read back as 0, so the vendor's
    /// detection latch ran and cleared it (`LITA-057C-LATCH-CLEARS`).
    /// The reply is built first, so the write still echoes verbatim.
    @Test("0x057C <- 1 is echoed, and the register reads back 0")
    func detectionLatchClears() async throws {
        let machine = try await connected()
        let write = hex("0106057C0001891E")

        try await machine.write(write)

        #expect(await machine.responseLog.contains(write), "the write was not echoed")
        #expect(await machine.register(LitaRegister.telemetryBlock) == 0)
    }

    @Test("0x057C <- 2 is echoed, and the register reads back 2")
    func otherValuesAreLeftAlone() async throws {
        let machine = try await connected()
        let write = ModbusEncoder.writeRegister(address: LitaRegister.telemetryBlock, value: 2)

        try await machine.write(write)

        #expect(await machine.responseLog.contains(write), "the write was not echoed")
        #expect(await machine.register(LitaRegister.telemetryBlock) == 2)
        // The scenario rewrites the block as time passes; it has nothing to say
        // about register 0, so the 2 survives that.
        await machine.advance(to: 1)
        #expect(await machine.register(LitaRegister.telemetryBlock) == 2)
    }

    @Test("A frame with a bad CRC gets silence on the Modbus channel")
    func badCRCIsIgnored() async throws {
        // Asserted per-channel, not on the whole response log. The corrupt frame
        // is still *activity*, and the module's FF55 ping fires on the first
        // activity after connect — nothing observed says the module
        // checks a Modbus CRC before noticing traffic, and it plausibly cannot:
        // the CRC is the STM32's business, not the BLE module's.
        // Adding a "valid frames only" rule to make this assertion simpler would
        // be inventing behaviour to suit a test.
        let machine = try await connected()
        let frames = FrameCollector(await machine.notifications())
        var corrupt = hex("0103057C00160510")
        corrupt[corrupt.count - 1] &+= 1
        try await machine.write(corrupt)
        try? await Task.sleep(for: .milliseconds(50))

        #expect(await frames.all.filter(FrameCollector.onReplyChannel).isEmpty)
    }

    @Test("A payload beyond the ATT limit is refused, not truncated")
    func rejectsOversizedWrite() async throws {
        let machine = try await connected(
            faults: FaultProfile(maximumWriteLength: 20))
        await #expect(throws: LinkError.payloadTooLarge(bytes: 40, maximum: 20)) {
            try await machine.write([UInt8](repeating: 0, count: 40))
        }
    }

    // MARK: - The shot

    @Test("Writing the start coil begins a shot and the clock runs")
    func startCoilStartsShot() async throws {
        let machine = try await connected(scenario: try shippedScenario())
        #expect(await machine.elapsedShotSeconds == nil)

        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        #expect(await machine.shot == .brewing(startedAt: 0))

        await machine.advance(to: 8)
        #expect(await machine.elapsedShotSeconds == 8)
        // t=8 on the shipped brew timeline is the top of the ramp.
        #expect(abs(await machine.lastSample.pressure - 9.0) < 0.05)
    }

    @Test("Telemetry read mid-shot reports the elapsed time and the curve")
    func telemetryFollowsTheCurve() async throws {
        let machine = try await connected(scenario: try shippedScenario())
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        await machine.advance(to: 14)

        let frames = FrameCollector(await machine.notifications())
        try await machine.write(hex("0103057C00160510"))
        let reply = try await frames.first(
            where: FrameCollector.onReplyChannel, describedAs: "a Modbus reply")
        let telemetry = try LitaTelemetryDecoder.decode(frame: reply.bytes, flags: .litaLA)

        #expect(abs((telemetry.elapsedTime ?? 0) - 14) < 0.05)
        #expect(abs(telemetry.pressure - 9.0) < 0.05)
        #expect(abs(telemetry.weight - 12.0) < 0.05)
        #expect(abs(telemetry.pumpedVolumeMl - 48) < 0.5)
    }

    @Test("A lone off-write does NOT stop a shot — it is the release half")
    func loneOffWriteIsInert() async throws {
        // , and this is the bug that made the app's STOP button a no-op.
        // Measured on hardware: the vendor app's `OFF` at t=6.638 was followed by
        // nine more seconds of brewing. `0000` is the button coming back up.
        let machine = try await connected(scenario: try shippedScenario())
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        await machine.advance(to: 10)

        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: false))

        #expect(await machine.shot == .brewing(startedAt: 0))
        #expect(await machine.elapsedShotSeconds == 10)
    }

    @Test("A finished shot goes on being reported, it is not zeroed")
    func telemetryFreezesAfterTheShot() async throws {
        // , holding the phantom-shot fix. The Lita does not zero its telemetry
        // when a shot ends — it freezes the accumulators and reports them until
        // the next shot starts. Measured three independent ways in Run 04 §6.
        //
        // This emulator used to drop straight back onto the idle timeline, so
        // every shot ended with `elapsedTime == nil` and the reducer went down
        // its `reported == nil` branch — a branch the real machine has never
        // been observed taking. `DemoMachineDriver` was fixed for exactly this
        // under the idle-register demo fix; the emulator was not, and this is that half.
        let machine = try await connected(scenario: try shippedScenario())
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        await machine.advance(to: 14)
        let duringShot = await machine.lastSample

        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        #expect(await machine.shot == .idle)

        let frames = FrameCollector(await machine.notifications())
        try await machine.write(hex("0103057C00160510"))
        let reply = try await frames.first(
            where: FrameCollector.onReplyChannel, describedAs: "a Modbus reply")
        let idle = try LitaTelemetryDecoder.decode(frame: reply.bytes, flags: .litaLA)

        let held = try #require(
            idle.elapsedTime,
            """
            the idle machine reported no shot time at all. Register 1 was \
            zeroed, which is exactly what the phantom-shot fix measured hardware not doing.
            """)
        #expect(abs(held - 14) < 0.05, "and it holds the duration the shot actually ran")
        #expect(abs(idle.weight - duringShot.weight) < 0.05)
        #expect(abs(idle.pumpedVolumeMl - duringShot.pumpedVolumeMl) < 0.5)

        // ...and the channels that genuinely do fall, fall.
        #expect(idle.pressure == 0, "pressure is not held — the pump really has stopped")
    }

    @Test("The freeze holds while the machine sits idle, it does not decay")
    func theFrozenTelemetryDoesNotDrift() async throws {
        // The freeze lasted eighty seconds on hardware. A value that decays on
        // the next tick is the failure this is looking for, and it is invisible
        // to any assertion taken once.
        let machine = try await connected(scenario: try shippedScenario())
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        await machine.advance(to: 14)
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }

        let atStop = await machine.lastSample.weight
        // Asserted before the loop, because "it never changed" is satisfied by
        // a value that was zero the whole time — which is the very regression
        // this suite is guarding against.
        #expect(atStop > 0, "there is nothing to hold if the stop already zeroed it")
        for time in stride(from: 20.0, through: 120.0, by: 20.0) {
            await machine.advance(to: time)
            #expect(
                await machine.lastSample.weight == atStop,
                "the held weight drifted \(time - 14) s after the shot ended")
        }
    }

    @Test("A shot that runs off the end of its profile freezes there too")
    func theProfileExhaustedPathFreezesAtItsTerminus() async throws {
        // The other way a shot ends. The machine ends its own shot when the
        // curve ends and there is no reason that terminus would zero
        // what a stop press does not — but it is a separate code path, and the
        // first version of this change froze only the press.
        let machine = try await connected(scenario: try shippedScenario())
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        await machine.advance(to: await machine.scenario.brew.duration + 5)

        #expect(await machine.shot == .idle)
        let elapsed = await machine.scenario.brew.duration
        let frames = FrameCollector(await machine.notifications())
        try await machine.write(hex("0103057C00160510"))
        let reply = try await frames.first(
            where: FrameCollector.onReplyChannel, describedAs: "a Modbus reply")
        let idle = try LitaTelemetryDecoder.decode(frame: reply.bytes, flags: .litaLA)

        let held = try #require(idle.elapsedTime)
        #expect(
            abs(held - elapsed) < 0.05,
            "an exhausted profile should freeze at the curve's own length")
    }

    @Test("Starting the next shot clears the freeze rather than resuming it")
    func thenextShotStartsFromZero() async throws {
        // Run 04 watched register 1 "reset to `0.5` at the start", and the
        // totals ramp from zero. A freeze that survived into the next shot
        // would be a worse bug than the zeroing it replaced: the reducer would
        // see a clock that never moved and call a live shot idle.
        let machine = try await connected(scenario: try shippedScenario())
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        await machine.advance(to: 14)
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        #expect(await machine.lastSample.weight > 0, "frozen, as the test above asserts")

        await machine.advance(to: 100)
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        #expect(await machine.elapsedShotSeconds == 0)
        #expect(await machine.lastSample.weight == 0, "the new shot starts from nothing")
        #expect(await machine.lastSample.pumpedVolumeMl == 0)
    }

    @Test("A press stops a running shot")
    func pressStopsShot() async throws {
        let machine = try await connected(scenario: try shippedScenario())
        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        await machine.advance(to: 10)
        #expect(await machine.shot == .brewing(startedAt: 0))

        for frame in LitaCommand.pressShot() { try await machine.write(frame) }
        #expect(await machine.shot == .idle)
        #expect(await machine.elapsedShotSeconds == nil)
        // Back on the idle timeline, so pressure is gone.
        #expect(await machine.lastSample.pressure == 0)
    }

    @Test("A shot that runs past the end of its curve stops itself, coil and all")
    func curveExhaustionEndsShot() async throws {
        // A machine executing a stored profile ends the shot when the profile
        // ends. A client polling coil state must see the same ending the
        // telemetry shows, or the two disagree about whether it is still going.
        let machine = try await connected(scenario: try shippedScenario())
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        #expect(await machine.coil(LitaCoil.make))

        await machine.advance(to: 40)
        #expect(await machine.shot == .idle)
        #expect(await machine.coil(LitaCoil.make) == false)
    }

    @Test("A second press toggles — it stops, it does not restart")
    func pressIsAToggleNotAnIdempotentStart() async throws {
        // This test used to assert that a second start was idempotent, which is
        // what a level-held coil would do. The machine toggles: press to start,
        // press again to stop. There is no separate stop command, which is
        // precisely why `SafetyPolicy` now has to know what the machine is doing
        // before it can tell a START from a STOP.
        let machine = try await connected()
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        await machine.advance(to: 5)
        #expect(await machine.elapsedShotSeconds == 5)

        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        #expect(await machine.shot == .idle)
    }

    // MARK: - The second protocol

    @Test("The three sibling preset coils start their own recipe slots")
    func presetCoilsStartShots() async throws {
        // 0x96 is slot 1's trigger and 0x97/0x98/0x99 are its siblings.
        // Before this, a client using 0x98 got nothing here while the real
        // machine would have brewed — the emulator was kinder than the machine,
        // which is the failure mode this module exists to avoid.
        for coil in [LitaCoil.presetSlot2, LitaCoil.presetSlot3, LitaCoil.presetSlot4] {
            let machine = try await connected()
            try await machine.write(LitaCommand.press(coil: coil).first!)
            #expect(await machine.elapsedShotSeconds != nil, "coil \(coil) should brew")
        }
    }

    @Test("A preset coil is a toggle too, not just a start")
    func presetCoilsToggle() async throws {
        let machine = try await connected()
        try await machine.write(LitaCommand.press(coil: LitaCoil.presetSlot3).first!)
        #expect(await machine.elapsedShotSeconds != nil)
        try await machine.write(LitaCommand.press(coil: LitaCoil.presetSlot3).first!)
        #expect(await machine.elapsedShotSeconds == nil, "the second press stops it")
    }

    @Test("Writing the OTA address echoes and then the machine goes away")
    func otaEntryReboots() async throws {
        // ⛔ the register-gap survey. The shape of the failure is the point: the write is
        // acknowledged like any other FC06, and the link dies a moment later. A
        // client that cannot tell those apart will misdiagnose a fat-fingered
        // address as a dropped connection.
        let machine = try await connected()
        try await machine.write(LitaCommand.press(coil: LitaCoil.make).first!)
        #expect(await machine.elapsedShotSeconds != nil, "a shot is running")

        // `01 06 FF00 00FF` — the write that resets the machine into its bootloader.
        try await machine.write(hex("0106FF0000FFF99E"))
        #expect(await machine.state() == .ready, "the echo lands while still connected")

        await machine.advance(to: 1)
        #expect(await machine.state() != .ready, "and then the machine is gone")
        #expect(await machine.elapsedShotSeconds == nil, "the shot went with it")
    }

    @Test("Connecting alone draws the FF55 ping on 2C10 — no Modbus needed")
    func connectPing() async throws {
        // Run 00 measured this. The prior-art review read the same command byte as
        // firing on "the first Modbus activity after connect", and this test used
        // to assert that; our own machine pushed it ~1.5 s after `.ready` with
        // the client having written NOTHING. The trigger is connect.
        //
        // The payload byte also varies — `05` on ours, `01` in the third-party
        // capture — so it is a field, not a constant, and we have two samples of
        // it and no key.
        let machine = EmulatedLita(scenario: trivialScenario())
        let frames = FrameCollector(await machine.notifications())
        try await machine.connect()

        let first = try await frames.first(describedAs: "the connect ping")
        #expect(first.source == BLEDeviceProfile.litaEventCharacteristicUUID)
        #expect(first.bytes == hex("FF55FFFF9A000105F3"))
        // Nothing was written, and that is the point of the test.
        #expect(await machine.writeLog.isEmpty)
    }

    @Test("The heartbeat is the captured frame, byte for byte")
    func heartbeatMatchesCapture() async throws {
        // Emitted unchanged rather than synthesised: exactly one of its twelve
        // payload bytes has ever been identified, and writing live values into
        // the other eleven would be inventing a decode nobody has.
        let machine = try await connected()
        let frame = await machine.emitHeartbeat()
        // OUR capture (Run 00), which replaced the prior-art review third-party
        // frame under the rule that our own hardware outranks a third party's.
        #expect(frame == hex("FF55025920000C0063000300000258000B01F49C"))

        let decoded = try FF55.decode(frame ?? [])
        #expect(decoded.isAccessoryHeartbeat)
    }

    @Test("A dropped radio reports failure, not a clean hangup")
    func simulatedDropIsAFailure() async throws {
        let machine = try await connected()
        await machine.simulateDrop(reason: "phone left the kitchen")
        #expect(await machine.state() == .failed(.disconnected("phone left the kitchen")))
    }
}
