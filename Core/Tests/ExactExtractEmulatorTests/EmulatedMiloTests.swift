import ExactExtractCore
import ExactExtractTransport
import Testing

@testable import ExactExtractEmulator

/// The grinder is state behind the machine, driven from two protocols on one
/// link — Modbus for the auto-link parameters, `FF55` for everything else.
///
/// The strongest assertion in here is the one against the live
/// `grinder_settings_push` vector: a frame a third party actually captured
/// decodes, through our parser, to the size and RPM the vendor app's own call
/// site says it should carry.
@Suite("Emulated Milo grinder")
struct EmulatedMiloTests {

    private func connected() async throws -> EmulatedLita {
        let machine = EmulatedLita(scenario: trivialScenario(grindSeconds: 8))
        try await machine.connect()
        return machine
    }

    // MARK: - The captured frame

    @Test("The captured grind push decodes to the size and RPM the app sends")
    func capturedPushDecodes() throws {
        // tests/vectors/ff55-frames.json → grinder_settings_push, observed live.
        // Payload is `[0, 0, 0, size, rpm]` as five big-endian u16.
        let captured = hex("FF5502592000 0A 00000000000000 4C 0237 5F")
        var grinder = EmulatedMilo()
        grinder.link(deviceId: "MILO")
        grinder.apply(try FF55.decode(captured), now: 0)

        #expect(grinder.sizeMicrons == 0x004C)
        #expect(grinder.rpm == 0x0237)
        #expect(grinder.isGrinding)
    }

    @Test("Our builder produces a frame our parser reads back")
    func builderRoundTrips() throws {
        let frame = MiloCommand.grind(sizeMicrons: 300, rpm: 850)
        let decoded = try FF55.decode(frame)
        #expect(decoded.knownCommand == .accessoryData)
        #expect(decoded.knownStanding == .accessory)
        #expect(decoded.payload.count == 10)

        var grinder = EmulatedMilo()
        grinder.link(deviceId: "MILO")
        grinder.apply(decoded, now: 0)
        #expect(grinder.sizeMicrons == 300)
        #expect(grinder.rpm == 850)
    }

    // MARK: - Running a dose

    @Test("A grind push through the machine starts a dose and finishes on time")
    func grindRunsAndCompletes() async throws {
        let machine = try await connected()
        try await machine.write(MiloCommand.grind(sizeMicrons: 250, rpm: 900))
        #expect(await machine.grinder.isGrinding)

        await machine.advance(to: 7.9)
        #expect(await machine.grinder.isGrinding)

        await machine.advance(to: 8.1)
        let grinder = await machine.grinder
        #expect(grinder.phase == .idle)
        #expect(grinder.history.count == 1)
        #expect(grinder.history[0].sizeMicrons == 250)
        #expect(grinder.history[0].rpm == 900)
    }

    @Test("An RPM below the vendor's own floor is recorded, not quietly clamped")
    func recordsRpmBelowFloor() throws {
        // The vendor app clamps to 200 before sending, so a lower value reaching
        // the wire means the *client* skipped the clamp. Clamping here would
        // hide the bug this exists to catch.
        var grinder = EmulatedMilo()
        grinder.link(deviceId: "MILO")
        let payload: [UInt8] = [0, 0, 0, 0, 0, 0, 0x00, 0x64, 0x00, 0x32]
        grinder.apply(
            FF55.Frame(standing: .accessory, command: .accessoryData, payload: payload), now: 0)
        #expect(grinder.rpm == 50)
        #expect(grinder.sawRpmBelowFloor)
    }

    @Test("Our own builder never sends below the floor")
    func builderHonoursTheFloor() throws {
        let decoded = try FF55.decode(MiloCommand.grind(sizeMicrons: 100, rpm: 10))
        let rpm = UInt16(decoded.payload[8]) << 8 | UInt16(decoded.payload[9])
        #expect(rpm == MiloLimits.minimumRpm)
    }

    @Test("A grind with no grinder linked goes to the error state")
    func unlinkedGrindErrors() async throws {
        let machine = try await connected()
        await machine.withGrinder { $0.isConnected = false }
        try await machine.write(MiloCommand.grind(sizeMicrons: 250, rpm: 900))
        #expect(await machine.grinder.phase == .error)
    }

    // MARK: - Modbus half

    @Test("The auto-link parameters land on their registers through a real write")
    func autoLinkRegisters() async throws {
        // FC16 quantity 1 at 0x01C8, then quantity 2 at 0x01CA.
        // Sent as the app sends them, so the register addresses are exercised
        // rather than asserted.
        let machine = try await connected()
        try await machine.write(
            try ModbusEncoder.writeRegisters(
                address: MiloRegister.autoLinkErrorCount, values: [3]))
        try await machine.write(
            try ModbusEncoder.writeRegisters(
                address: MiloRegister.autoLinkTargetTime, values: [280, 20]))

        let settings = await machine.grinder.autoLink
        #expect(settings.errorCount == 3)
        #expect(settings.targetTenths == 280)
        #expect(settings.errorTenths == 20)
        // 0x01C9 sits between the two writes and is skipped by both. Its purpose
        // is unknown, so nothing here touches it.
        #expect(await machine.register(0x01C9) == 0)
    }

    // MARK: - Link management

    @Test("Link-mode flags decode from the payload tail, and the raw bytes survive")
    func linkModeFlags() throws {
        // The `0x9A` command byte is confirmed; its eight-element payload is
        // marked *guess* in the grinder link-register map. Keeping the raw payload means a test can
        // assert on the frame rather than on the guess.
        var grinder = EmulatedMilo()
        let payload: [UInt8] = [0, 0, 0, 0, 0, 1, 0, 1]
        grinder.apply(
            FF55.Frame(standing: .module, command: .linkModeFlags, payload: payload), now: 0)
        #expect(grinder.linkModes.scaleOpen)
        #expect(grinder.linkModes.operateOpen == false)
        #expect(grinder.linkModes.autoOpen)
        #expect(grinder.lastLinkModePayload == payload)
    }

    @Test("Disconnecting by ASCII device id unlinks it")
    func disconnectByAsciiId() throws {
        // `method: "strToHex"` — the payload is the id's ASCII code points.
        var grinder = EmulatedMilo()
        grinder.link(deviceId: "MILO-1")
        grinder.link(deviceId: "MILO-2")
        grinder.apply(
            FF55.Frame(
                standing: .module, command: .disconnectDevice,
                payload: Array("MILO-1".utf8)), now: 0)
        #expect(grinder.linkedDeviceIds == ["MILO-2"])
        #expect(grinder.isConnected)
    }

    @Test("Forgetting the last linked device leaves the grinder disconnected")
    func forgetLastDevice() throws {
        var grinder = EmulatedMilo()
        grinder.link(deviceId: "MILO-1")
        grinder.apply(
            FF55.Frame(standing: .module, command: .forgetDevice, payload: [0x00, 0x00]),
            now: 0)
        #expect(grinder.linkedDeviceIds.isEmpty)
        #expect(grinder.isConnected == false)
    }

    @Test("A link-list refresh gets no invented reply")
    func refreshGetsNoInventedReply() async throws {
        // The response layout was never isolated statically — the grinder link-register map calls
        // it unresolved and says a pairing capture is what settles it. Emitting
        // a reply here would put bytes on the wire that no machine has produced
        // and a client written against them would fail on hardware, which is
        // precisely what this module exists to prevent.
        let machine = try await connected()
        // Counted from AFTER connect, because connecting itself now emits the
        // measured FF55 ping (Run 00). What this test is about is the
        // refresh drawing no *reply*.
        let before = await machine.responseLog.count
        let frames = FrameCollector(await machine.notifications())
        try await machine.write(
            FF55.encode(FF55.Frame(standing: .module, command: .refreshLinkIds)))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await frames.count == 0)
        #expect(await machine.responseLog.count == before)
    }

    @Test("An FF55 frame with a bad checksum is ignored, like a bad CRC")
    func badChecksumIgnored() async throws {
        let machine = try await connected()
        var frame = MiloCommand.grind(sizeMicrons: 250, rpm: 900)
        frame[frame.count - 1] &+= 1
        try await machine.write(frame)
        #expect(await machine.grinder.isGrinding == false)
        #expect(await machine.grinder.frameLog.isEmpty)
    }

    @Test("The closed loop is deliberately absent; the inputs for one are not")
    func closedLoopIsNotEmulated() async throws {
        // docs/11 §2 documents the auto-grind loop but not where it runs, and
        // the step size is unknown either way. An emulator running it would be
        // asserting firmware behaviour we have not established, and would fight
        // a client that also runs it. The parameters and the history are here so
        // a client-side loop can be tested against this.
        let machine = try await connected()
        try await machine.write(
            try ModbusEncoder.writeRegisters(
                address: MiloRegister.autoLinkErrorCount, values: [1]))
        try await machine.write(MiloCommand.grind(sizeMicrons: 250, rpm: 900))
        await machine.advance(to: 9)

        let grinder = await machine.grinder
        #expect(grinder.history.count == 1)
        // The size is exactly what was sent. Nothing stepped it.
        #expect(grinder.sizeMicrons == 250)
    }
}
