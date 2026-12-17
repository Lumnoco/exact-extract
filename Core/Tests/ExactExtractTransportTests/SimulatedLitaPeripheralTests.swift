import ExactExtractCore
import Testing

@testable import ExactExtractTransport

/// . The simulator is the only end-to-end test surface we have, so it is
/// tested harder than the code it stands in for.
///
/// The strongest assertions here compare simulator output byte-for-byte against
/// the golden frames in `tests/vectors/telemetry-057c.json`. A frame that
/// matches those is one a real machine would have produced, as far as static
/// analysis can establish.
@Suite("Simulated Lita peripheral")
struct SimulatedLitaPeripheralTests {

    /// A connected simulator, ready to answer.
    private func connectedSimulator(
        telemetry: [UInt16] = TelemetryVectors.nominalRegisters,
        maximumWriteLength: Int = 180
    ) async throws -> SimulatedLitaPeripheral {
        let sim = SimulatedLitaPeripheral(
            telemetry: telemetry, maximumWriteLength: maximumWriteLength)
        try await sim.connect()
        return sim
    }

    // MARK: - Lifecycle

    @Test("Starts disconnected and refuses writes")
    func refusesWritesBeforeConnect() async throws {
        let sim = SimulatedLitaPeripheral()
        #expect(await sim.state() == .disconnected)
        await #expect(throws: LinkError.notConnected) {
            try await sim.write(hex(TelemetryVectors.request22))
        }
    }

    @Test("Connect reaches ready; disconnect returns to disconnected")
    func lifecycle() async throws {
        let sim = try await connectedSimulator()
        #expect(await sim.state() == .ready)
        await sim.disconnect()
        #expect(await sim.state() == .disconnected)
    }

    @Test("State updates replay the current state to a new subscriber")
    func stateReplay() async throws {
        let sim = try await connectedSimulator()
        var stream = await sim.stateUpdates().makeAsyncIterator()
        #expect(await stream.next() == .ready)
    }

    @Test("It presents the Lita profile")
    func profile() async {
        let sim = SimulatedLitaPeripheral()
        #expect(sim.profile == .lita)
    }

    // MARK: - FC03 telemetry reads, against the golden frames

    @Test("A qty-22 telemetry read returns the exact golden frame")
    func telemetryRead22() async throws {
        let sim = try await connectedSimulator()
        let response = try await requestResponse(sim, hex(TelemetryVectors.request22))
        #expect(
            response == hex(TelemetryVectors.response22),
            "expected \(TelemetryVectors.response22), got \(hexString(response))")
    }

    @Test("A qty-20 telemetry read returns the exact golden frame")
    func telemetryRead20() async throws {
        let sim = try await connectedSimulator()
        let response = try await requestResponse(sim, hex(TelemetryVectors.request20))
        #expect(
            response == hex(TelemetryVectors.response20),
            "expected \(TelemetryVectors.response20), got \(hexString(response))")
    }

    @Test("The register vector is configurable and shows up in the frame")
    func configurableRegisters() async throws {
        let sim = try await connectedSimulator()
        // The `qty20_cleaning_with_warning` vector: register 2 (`warnNum`) = 6.
        var registers = TelemetryVectors.nominalRegisters
        registers[2] = 6
        await sim.setTelemetryRegisters(registers)

        let response = try await requestResponse(sim, hex(TelemetryVectors.request20))
        #expect(
            response == hex(TelemetryVectors.response20Warning),
            "expected \(TelemetryVectors.response20Warning), got \(hexString(response))")
    }

    @Test("A short vector zero-fills rather than truncating the block")
    func shortVectorZeroFills() async throws {
        let sim = try await connectedSimulator(telemetry: [1, 2, 3])
        let response = try await requestResponse(sim, hex(TelemetryVectors.request22))
        guard case .holdingRegisters(let values) = try ModbusDecoder.parseResponse(response)
        else {
            Issue.record("expected holding registers")
            return
        }
        #expect(values.count == 22)
        #expect(Array(values.prefix(3)) == [1, 2, 3])
        #expect(values.dropFirst(3).allSatisfy { $0 == 0 })
    }

    @Test("Replacing a 22-register vector with a 20-register one clears the tail")
    func replacingVectorClearsTail() async throws {
        let sim = try await connectedSimulator()
        // Registers 20 and 21 start non-zero (320, 925).
        #expect(await sim.register(LitaRegister.telemetryBlock + 20) == 320)
        await sim.setTelemetryRegisters(Array(TelemetryVectors.nominalRegisters.prefix(20)))
        #expect(await sim.register(LitaRegister.telemetryBlock + 20) == 0)
        #expect(await sim.register(LitaRegister.telemetryBlock + 21) == 0)
    }

    @Test("Every response frame carries a valid CRC")
    func responsesAreCRCValid() async throws {
        let sim = try await connectedSimulator()
        for request in [TelemetryVectors.request20, TelemetryVectors.request22] {
            let response = try await requestResponse(sim, hex(request))
            #expect(CRC16Modbus.isValid(frame: response))
        }
    }

    // MARK: - The 0x057C detection latch

    /// On the machine, `0x057C ← 1` is the vendor engineering page's detection
    /// latch: the firmware applies coils 100–107 to the actuators and writes 0
    /// back. Bench, 2026-10-07: a 1 read back as 0, a 2 read back as 2
    /// (`LITA-057C-LATCH-CLEARS`).
    @Test("0x057C <- 1 is echoed, and the register reads back 0")
    func latchWriteEchoesAndClears() async throws {
        let sim = try await connectedSimulator()

        let echo = try await requestResponse(sim, hex(TelemetryVectors.detectionLatchWrite))
        // FC06 echoes the request verbatim: the clear happens after the reply.
        #expect(echo == hex(TelemetryVectors.detectionLatchWrite))
        #expect(await sim.register(LitaRegister.telemetryBlock) == 0)

        // So the block reads exactly as the golden frame, register 0 included.
        let response = try await requestResponse(sim, hex(TelemetryVectors.request22))
        #expect(response == hex(TelemetryVectors.response22))
    }

    @Test("0x057C <- 2 is echoed, and the register reads back 2")
    func otherValuesPersist() async throws {
        let sim = try await connectedSimulator()
        let write = ModbusEncoder.writeRegister(address: LitaRegister.telemetryBlock, value: 2)

        let echo = try await requestResponse(sim, write)
        #expect(echo == write)
        #expect(await sim.register(LitaRegister.telemetryBlock) == 2)

        let response = try await requestResponse(sim, hex(TelemetryVectors.request22))
        #expect(response == Self.latchValueTwoFrame)
    }

    /// The golden qty-22 frame with register 0 holding a 2 the latch left alone.
    /// Built rather than hardcoded so it stays tied to the vector it derives
    /// from.
    private static let latchValueTwoFrame: [UInt8] = {
        var registers = TelemetryVectors.nominalRegisters
        registers[0] = 2
        return ModbusResponseBuilder.holdingRegisters(registers)
    }()

    // MARK: - Unsolicited reports

    /// The real machine never pushes, and needs no write to answer a
    /// poll. `emitTelemetryReport` is a fixture hook, so it is
    /// ungated.
    @Test("An unsolicited report can be emitted with no write from the client")
    func reportNeedsNoEnable() async throws {
        let sim = try await connectedSimulator()
        let frame = await sim.emitTelemetryReport()
        #expect(frame == hex(TelemetryVectors.response22))
    }

    @Test("An emitted report reaches a subscriber")
    func reportReachesSubscriber() async throws {
        let sim = try await connectedSimulator()

        let stream = await sim.replies()
        var iterator = stream.makeAsyncIterator()
        await sim.emitTelemetryReport()
        let received = await iterator.next()
        #expect(received == hex(TelemetryVectors.response22))
    }

    // MARK: - FC01 coil reads

    @Test("The monitor-loop coil read 01 01 00B6 0007 is answered")
    func coilRead() async throws {
        let sim = try await connectedSimulator()
        let request = try ModbusEncoder.readCoils(
            address: LitaCoil.statusBlockA, quantity: LitaCoil.statusBlockACount)
        // Matches the documented monitor-loop frame.
        #expect(hexString(request).replacingOccurrences(of: " ", with: "").hasPrefix("010100B60007"))

        let response = try await requestResponse(sim, request)
        let parsed = try ModbusDecoder.parseResponse(
            response, expecting: .readCoils, coilCount: LitaCoil.statusBlockACount)
        guard case .coils(let coils) = parsed else {
            Issue.record("expected coils, got \(parsed)")
            return
        }
        // Seven coils requested, seven returned — the byte padding is trimmed.
        #expect(coils.count == 7)
        #expect(coils.allSatisfy { $0 == false })
    }

    @Test("Coil state set on the simulator is reflected in the read")
    func coilReadReflectsState() async throws {
        let sim = try await connectedSimulator()
        await sim.setCoil(LitaCoil.statusBlockA, to: true)
        await sim.setCoil(LitaCoil.statusBlockA + 3, to: true)

        let request = try ModbusEncoder.readCoils(
            address: LitaCoil.statusBlockA, quantity: LitaCoil.statusBlockACount)
        let parsed = try ModbusDecoder.parseResponse(
            try await requestResponse(sim, request),
            expecting: .readCoils, coilCount: LitaCoil.statusBlockACount)
        guard case .coils(let coils) = parsed else {
            Issue.record("expected coils")
            return
        }
        #expect(coils == [true, false, false, true, false, false, false])
    }

    // MARK: - Write echoes

    @Test("FC05 start-shot is echoed verbatim and moves the coil")
    func coilWriteEcho() async throws {
        let sim = try await connectedSimulator()
        let start = ModbusEncoder.writeCoil(address: LitaCoil.make, on: true)
        let echo = try await requestResponse(sim, start)
        // The machine echoes an FC05 write back byte-for-byte.
        #expect(echo == start)
        #expect(await sim.coil(LitaCoil.make))

        let stop = ModbusEncoder.writeCoil(address: LitaCoil.make, on: false)
        #expect(try await requestResponse(sim, stop) == stop)
        #expect(await sim.coil(LitaCoil.make) == false)
    }

    @Test("FC06 is echoed verbatim and stores the value")
    func registerWriteEcho() async throws {
        let sim = try await connectedSimulator()
        let frame = ModbusEncoder.writeRegister(address: 0x0183, value: 0x1234)
        #expect(try await requestResponse(sim, frame) == frame)
        #expect(await sim.register(0x0183) == 0x1234)
    }

    @Test("FC10 echoes address and quantity, not the data")
    func multipleRegisterWriteEcho() async throws {
        let sim = try await connectedSimulator()
        let values: [UInt16] = [10, 20, 30, 40]
        let frame = try ModbusEncoder.writeRegisters(address: 0x0800, values: values)
        let echo = try await requestResponse(sim, frame)

        let parsed = try ModbusDecoder.parseResponse(echo, expecting: .writeMultipleRegisters)
        #expect(parsed == .registersWritten(address: 0x0800, quantity: 4))
        // The echo is shorter than the request: it does not repeat the payload.
        #expect(echo.count == 8)
        for (offset, value) in values.enumerated() {
            #expect(await sim.register(0x0800 + UInt16(offset)) == value)
        }
    }

    @Test("Every echo the simulator produces round-trips through ModbusDecoder")
    func echoesRoundTripThroughTheShippingDecoder() async throws {
        // This is the anti-drift test: the simulator and the client codec must
        // agree on frame layout, or the simulator is testing a protocol the app
        // does not speak.
        let sim = try await connectedSimulator()
        let cases: [([UInt8], ModbusFunctionCode, ModbusResponse)] = [
            (ModbusEncoder.writeCoil(address: LitaCoil.make, on: true), .writeSingleCoil, .coilWritten(address: 0x0096, on: true)),
            (
                ModbusEncoder.writeRegister(address: 0x05A1, value: 7), .writeSingleRegister,
                .registerWritten(address: 0x05A1, value: 7)
            ),
            (
                try ModbusEncoder.writeRegisters(address: 0x0A00, values: [1, 2]),
                .writeMultipleRegisters,
                .registersWritten(address: 0x0A00, quantity: 2)
            ),
        ]
        for (request, function, expected) in cases {
            let response = try await requestResponse(sim, request)
            #expect(try ModbusDecoder.parseResponse(response, expecting: function) == expected)
        }
    }

    // MARK: - Bad input

    @Test("A frame with a bad CRC is silently discarded, as real RTU does")
    func badCRCIsSilent() async throws {
        let sim = try await connectedSimulator()
        var corrupt = hex(TelemetryVectors.request22)
        corrupt[corrupt.count - 1] ^= 0xFF

        try await sim.write(corrupt)
        // No answer at all — a corrupt frame's address field cannot be trusted,
        // so a real device cannot even know who to send an exception to. The
        // client sees a timeout, which is the symptom real hardware gives.
        #expect(await sim.responseLog.isEmpty)
    }

    @Test("A frame for another slave is ignored")
    func wrongSlaveIsIgnored() async throws {
        let sim = try await connectedSimulator()
        let frame = try ModbusEncoder.readHoldingRegisters(
            address: LitaRegister.telemetryBlock, quantity: 22, slave: 0x02)
        try await sim.write(frame)
        #expect(await sim.responseLog.isEmpty)
    }

    @Test("An unsupported function code gets an illegal-function exception")
    func unsupportedFunction() async throws {
        let sim = try await connectedSimulator()
        // FC04, read input registers — not in the Lita's subset.
        let frame = CRC16Modbus.appending(to: [0x01, 0x04, 0x05, 0x7C, 0x00, 0x16])
        let response = try await requestResponse(sim, frame)

        #expect(response[1] == 0x84)  // 0x04 | 0x80
        #expect(response[2] == ModbusExceptionCode.illegalFunction.rawValue)
        #expect(CRC16Modbus.isValid(frame: response))
        // The client decoder strips the exception bit, finds 0x04 is not a
        // function it implements, and says so — rather than reporting a
        // malformed frame. That is the right failure for a code the Lita's
        // subset does not include.
        #expect(throws: ModbusError.unsupportedFunctionCode(0x04)) {
            _ = try ModbusDecoder.parseResponse(response)
        }
    }

    @Test("A payload larger than the simulated MTU is rejected")
    func payloadTooLarge() async throws {
        let sim = try await connectedSimulator(maximumWriteLength: 20)
        let frame = try ModbusEncoder.writeRegisters(
            address: 0x0800, values: Array(repeating: 0, count: 30))
        await #expect(throws: LinkError.self) {
            try await sim.write(frame)
        }
    }

    // MARK: - Logs

    @Test("The write log records what the client actually sent")
    func writeLog() async throws {
        let sim = try await connectedSimulator()
        _ = try await requestResponse(sim, hex(TelemetryVectors.detectionLatchWrite))
        _ = try await requestResponse(sim, ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))

        let log = await sim.writeLog
        #expect(log.count == 2)
        #expect(log[0] == hex(TelemetryVectors.detectionLatchWrite))
        #expect(log[1] == ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))

        await sim.resetLogs()
        #expect(await sim.writeLog.isEmpty)
    }

    // MARK: - Helper

    /// Write a frame and return the simulator's answer.
    ///
    /// Reads the answer off `responseLog` rather than racing the notification
    /// stream, so these tests stay deterministic. `LitaClientTests` exercises
    /// the streaming path.
    private func requestResponse(
        _ sim: SimulatedLitaPeripheral,
        _ frame: [UInt8]
    ) async throws -> [UInt8] {
        let before = await sim.responseLog.count
        try await sim.write(frame)
        let log = await sim.responseLog
        guard log.count > before else {
            throw LinkError.timedOut
        }
        return log[before]
    }
}
