import ExactExtractCore
import Testing

@testable import ExactExtractTransport

/// The whole stack, end to end, with no hardware: `LitaClient` → `PeripheralLink`
/// → `SimulatedLitaPeripheral` → `ExactExtractCore` and back. This is what
/// exists to make possible.
@Suite("LitaClient over the simulated peripheral")
struct LitaClientTests {

    private func connectedClient(
        telemetry: [UInt16] = TelemetryVectors.nominalRegisters,
        maximumWriteLength: Int = 180
    ) async throws -> (LitaClient, SimulatedLitaPeripheral) {
        let sim = SimulatedLitaPeripheral(
            telemetry: telemetry, maximumWriteLength: maximumWriteLength)
        let client = LitaClient(link: sim, requestTimeout: .seconds(2))
        try await client.connect()
        return (client, sim)
    }

    // MARK: - Reads

    @Test("Reading telemetry returns the configured register vector")
    func readTelemetry() async throws {
        let (client, _) = try await connectedClient()
        let registers = try await client.readTelemetry()
        #expect(registers == TelemetryVectors.nominalRegisters)
    }

    @Test("A read still completes while the FF55 channel is chattering")
    func readSurvivesEventChannelTraffic() async throws {
        // . The Lita notifies on two characteristics: `…2B10` answers
        // Modbus, and `…2C10` pushes an FF55 status frame roughly twice a
        // second whether or not anything was asked for.
        //
        // Two ways to get this wrong, and this test fails on both. Subscribe
        // to `…2C10` only and no reply ever arrives, so the read times out —
        // that was the shipped behaviour. Subscribe to both but merge them
        // into one untagged stream and the reply is whichever frame happens to
        // parse first, which on a heartbeat-heavy link is a coin flip.
        let (client, sim) = try await connectedClient()

        let heartbeats = Task {
            // A plausible Variant-B heartbeat. Deliberately *not* valid Modbus:
            // the point is that the client never tries to parse it at all.
            for _ in 0..<20 {
                await sim.emitEventFrame([
                    0xFF, 0x55, 0x02, 0x59, 0x20, 0x00, 0x0C, 0x00, 0x36, 0x00,
                    0x03, 0x00, 0x11, 0x02, 0x58, 0x00, 0x0B, 0x03, 0x84, 0x12,
                ])
                await Task.yield()
            }
        }
        defer { heartbeats.cancel() }

        let registers = try await client.readTelemetry()
        #expect(registers == TelemetryVectors.nominalRegisters)
    }

    @Test("Event-channel frames never reach the Modbus reply stream")
    func eventFramesAreNotReplies() async throws {
        let (_, sim) = try await connectedClient()

        var replies = await sim.replies().makeAsyncIterator()
        await sim.emitEventFrame([0xFF, 0x55, 0xFF, 0xFF, 0x9A, 0x00, 0x01, 0x01, 0xEF])
        await sim.injectNotification([0xDE, 0xAD])

        // The FF55 frame was published first and is skipped entirely; the next
        // thing the reply stream yields is the frame sent on the reply
        // channel. If the two channels were merged this would be the FF55
        // bytes.
        #expect(await replies.next() == [0xDE, 0xAD])
    }

    @Test("A qty-20 read returns 20 registers")
    func readTelemetry20() async throws {
        let (client, _) = try await connectedClient()
        let registers = try await client.readTelemetry(quantity: 20)
        #expect(registers == Array(TelemetryVectors.nominalRegisters.prefix(20)))
    }

    @Test("The client sends exactly the documented request frame")
    func requestFrameMatchesVector() async throws {
        let (client, sim) = try await connectedClient()
        _ = try await client.readTelemetry(quantity: 22)
        #expect(await sim.writeLog == [hex(TelemetryVectors.request22)])

        await sim.resetLogs()
        _ = try await client.readTelemetry(quantity: 20)
        #expect(await sim.writeLog == [hex(TelemetryVectors.request20)])
    }

    @Test("Reading the status coil block returns seven trimmed coils")
    func readStatusBlock() async throws {
        let (client, sim) = try await connectedClient()
        await sim.setCoil(LitaCoil.statusBlockA + 1, to: true)

        let coils = try await client.readStatusBlockA()
        #expect(coils.count == 7)
        #expect(coils == [false, true, false, false, false, false, false])
    }

    @Test("Telemetry decoded through the map gives plausible physical values")
    func decodedValues() async throws {
        let (client, _) = try await connectedClient()
        let registers = try await client.readTelemetry()

        // Spot-check three registers against the telemetry-block decode map, applying
        // the documented ÷10. This is not a decoder test — it is a check that
        // the bytes survived the whole round trip in the right order, which a
        // byte-swap bug would break invisibly.
        #expect(Double(registers[4]) / 10 == 123.4)  // temperatureSteam
        #expect(Double(registers[5]) / 10 == 93.2)  // temperatureBrew
        #expect(Double(registers[6]) / 10 == 9.0)  // pbar
    }

    // MARK: - Writes

    @Test("A 0x057C write echoes, and the simulator clears the latch behind it")
    func detectionLatchWriteEchoes() async throws {
        let (client, sim) = try await connectedClient()
        let response = try await client.writeRegister(
            address: LitaRegister.telemetryBlock, value: 1)
        #expect(response == .registerWritten(address: LitaRegister.telemetryBlock, value: 1))
        #expect(await sim.writeLog == [hex(TelemetryVectors.detectionLatchWrite)])
        #expect(await sim.register(LitaRegister.telemetryBlock) == 0)
    }

    @Test("Start and stop shot move the make coil")
    func startStopShot() async throws {
        let (client, sim) = try await connectedClient()

        let started = try await client.writeCoil(address: LitaCoil.make, on: true)
        #expect(started == .coilWritten(address: LitaCoil.make, on: true))
        #expect(await sim.coil(LitaCoil.make))

        let stopped = try await client.writeCoil(address: LitaCoil.make, on: false)
        #expect(stopped == .coilWritten(address: LitaCoil.make, on: false))
        #expect(await sim.coil(LitaCoil.make) == false)
    }

    @Test("A 167-register curve segment uploads in chunks and lands intact")
    func curveSegmentUpload() async throws {
        // The real shape of the problem: a curve segment does not fit in one
        // BLE write at any MTU, so this exercises chunker + transport + echo
        // verification together.
        let (client, sim) = try await connectedClient(maximumWriteLength: 100)
        let base = LitaRegister.curveSegmentBases[0]
        let values = (0..<UInt16(LitaRegister.curveSegmentRegisterCount)).map { $0 &* 3 }

        let chunkCount = try await client.writeRegisters(address: base, values: values)
        #expect(chunkCount > 1, "a 167-register segment must not fit in one 100-byte write")

        for (offset, expected) in values.enumerated() {
            #expect(await sim.register(base + UInt16(offset)) == expected)
        }
    }

    @Test("A smaller MTU produces more chunks, and still lands intact")
    func curveSegmentUploadSmallMTU() async throws {
        let (client, sim) = try await connectedClient(maximumWriteLength: 40)
        let base = LitaRegister.curveSegmentBases[1]
        let values = (0..<UInt16(LitaRegister.curveSegmentRegisterCount)).map { 1000 &+ $0 }

        let chunks = try await client.writeRegisters(address: base, values: values)
        #expect(chunks > 10)
        for (offset, expected) in values.enumerated() {
            #expect(await sim.register(base + UInt16(offset)) == expected)
        }
    }

    // MARK: - Correlation and failure

    @Test("A silently-dropped frame surfaces as a timeout, not a wrong answer")
    func timeoutOnSilence() async throws {
        let sim = SimulatedLitaPeripheral()
        let client = LitaClient(link: sim, requestTimeout: .milliseconds(150))
        try await client.connect()

        // A bad CRC makes the simulator discard the frame, exactly as real
        // hardware would. The client must time out rather than hang or invent
        // a result.
        var corrupt = hex(TelemetryVectors.request22)
        corrupt[corrupt.count - 1] ^= 0xFF

        await #expect(throws: LinkError.timedOut) {
            _ = try await client.request(corrupt, expecting: .readHoldingRegisters)
        }
    }

    @Test("An unsolicited telemetry report is not mistaken for a request's reply")
    func unsolicitedReportDoesNotSatisfyAWrongRequest() async throws {
        // The vendor app dispatches purely on `_data.length ∈ {20, 22}`
        //, so any 20/22-register read is misread as telemetry. We
        // correlate by function code within a serialised request instead. Here
        // a coil read must not be satisfied by a register report arriving on
        // the same stream.
        let (client, sim) = try await connectedClient()

        async let coils = client.readStatusBlockA()
        // Fire a telemetry report into the same notification stream while the
        // coil read is outstanding.
        await sim.emitTelemetryReport()
        let result = try await coils

        #expect(result.count == 7, "the FC03 report must not answer an FC01 request")
    }

    @Test(
        "An unsolicited telemetry report does not satisfy a differently-sized outstanding FC03 read"
    )
    func unsolicitedTelemetryDoesNotSatisfyMismatchedRegisterCount() async throws {
        // . Function code alone does not distinguish an unsolicited
        // telemetry push from the answer to a *different* FC03 read: both are
        // 0x03. This is the shape of the exploratory reads the next phase
        // issues — a 37-register read of an unmapped block — while reporting
        // is on. A 22-register telemetry report landing mid-read must not be
        // mistaken for the 37-register answer; the real 37-register reply
        // that follows must be.
        //
        // Both replies are injected by hand, in a fixed order, rather than
        // racing the simulator's own auto-response against an emitted report
        // — with two same-function-code frames in flight, which one the
        // simulator's engine would answer first is not something this test
        // should depend on. The request frame is deliberately corrupted so
        // the simulator's Modbus engine stays silent and never answers it
        // itself (same trick as ``timeoutOnSilence``).
        let sim = SimulatedLitaPeripheral()
        let client = LitaClient(link: sim, requestTimeout: .seconds(2))
        try await client.connect()

        var corrupted = try ModbusEncoder.readHoldingRegisters(address: 0x0000, quantity: 37)
        corrupted[corrupted.count - 1] ^= 0xFF

        async let read = client.request(
            corrupted, expecting: .readHoldingRegisters, registerCount: 37)

        // Wait for the request to actually reach the link before injecting
        // anything: `request()` subscribes to replies before writing, so once
        // the write is logged, the subscription is guaranteed to already be
        // in place and nothing injected from here can be lost.
        while await sim.writeLog.isEmpty {
            await Task.yield()
        }

        // First, an unsolicited 22-register telemetry report — the shape the
        // machine pushes once reporting is on.
        await sim.injectNotification(
            ModbusResponseBuilder.holdingRegisters(
                SimulatedLitaPeripheral.nominalTelemetry, slave: ModbusLimits.litaSlaveAddress))

        // Then the real 37-register reply.
        let real: [UInt16] = (0..<37).map { UInt16($0 + 1) }
        await sim.injectNotification(
            ModbusResponseBuilder.holdingRegisters(real, slave: ModbusLimits.litaSlaveAddress))

        let response = try await read
        guard case .holdingRegisters(let values) = response else {
            Issue.record("expected holding registers, got \(response)")
            return
        }
        #expect(
            values == real,
            "the 22-register telemetry report must not answer the 37-register read")
    }

    @Test("The 0x057C telemetry read still matches function code and count unchanged")
    func telemetryReadStillMatchesOnCountAndFunction() async throws {
        // Unchanged behaviour: this is the one read whose requested and
        // returned counts always coincide (22 in, 22 out), so the new count
        // check must not disturb it.
        let (client, _) = try await connectedClient()
        let registers = try await client.readTelemetry(quantity: 22)
        #expect(registers == TelemetryVectors.nominalRegisters)
        #expect(registers.count == 22)
    }

    @Test(
        "A register-count mismatch is rejected in either direction — short or long — not silently accepted"
    )
    func mismatchedRegisterCountRejectedBothDirections() async throws {
        let sim = SimulatedLitaPeripheral()
        let client = LitaClient(link: sim, requestTimeout: .milliseconds(150))
        try await client.connect()

        // The simulator answers a plain qty-22 read with exactly 22
        // registers. Asking `request(...)` for a different count than what
        // actually comes back must not be satisfied by that reply — with
        // nothing else arriving, it must time out rather than return the
        // wrong-length payload.
        let frame = try ModbusEncoder.readHoldingRegisters(address: 0x0000, quantity: 22)

        await #expect(throws: LinkError.timedOut) {
            _ = try await client.request(frame, expecting: .readHoldingRegisters, registerCount: 23)
        }
        await #expect(throws: LinkError.timedOut) {
            _ = try await client.request(frame, expecting: .readHoldingRegisters, registerCount: 21)
        }
    }

    @Test("Concurrent requests are serialised, and each gets its own answer")
    func concurrentRequestsAreSerialised() async throws {
        let (client, sim) = try await connectedClient()

        // Deliberately no write to 0x057C here: that address is also telemetry
        // register 0, so a concurrent write to it would race the
        // read and make the expected value depend on completion order. The
        // make coil is independent of the telemetry block.
        async let telemetry = client.readTelemetry()
        async let statuses = client.readStatusBlockA()
        async let started = client.writeCoil(address: LitaCoil.make, on: true)

        let (t, s, r) = try await (telemetry, statuses, started)
        #expect(t == TelemetryVectors.nominalRegisters)
        #expect(s.count == 7)
        #expect(r == .coilWritten(address: LitaCoil.make, on: true))
        // Three requests in, three frames written — nothing lost, nothing doubled.
        #expect(await sim.writeLog.count == 3)
    }

    @Test("Writing before connect fails rather than silently queueing")
    func writeBeforeConnect() async throws {
        let sim = SimulatedLitaPeripheral()
        let client = LitaClient(link: sim, requestTimeout: .milliseconds(200))
        await #expect(throws: (any Error).self) {
            _ = try await client.readTelemetry()
        }
    }

    @Test("The client works through the protocol, not the concrete simulator")
    func drivenThroughTheProtocolExistential() async throws {
        // The point of the CoreBluetooth central layer's abstraction: app code holds `any PeripheralLink`
        // and cannot tell a simulator from a radio.
        let link: any PeripheralLink = SimulatedLitaPeripheral()
        let client = LitaClient(link: link)
        try await client.connect()
        #expect(await link.state() == .ready)
        #expect(try await client.readTelemetry().count == 22)
        await client.disconnect()
        #expect(await link.state() == .disconnected)
    }
}
