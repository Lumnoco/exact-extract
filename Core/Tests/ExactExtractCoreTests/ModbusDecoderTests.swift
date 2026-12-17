import Testing

@testable import ExactExtractCore

@Suite("Response parsing")
struct ModbusDecoderTests {

    /// Build a valid frame from a documented body, so each test states only the
    /// bytes that matter and the CRC follows from them.
    private func framed(_ body: String) -> [UInt8] {
        CRC16Modbus.appending(to: hex(body))
    }

    // MARK: - Happy paths

    @Test("FC01 coil response, LSB first")
    func parsesCoils() throws {
        // One data byte 0b0100_0101 → coils 0, 2 and 6 set.
        let response = try ModbusDecoder.parseResponse(framed("01 01 01 45"))
        #expect(
            response
                == .coils([true, false, true, false, false, false, true, false]))
    }

    @Test("Requested coil count trims the byte padding")
    func trimsCoilPadding() throws {
        // The 7-coil status block at 0x00B6 comes back as one padded byte.
        let response = try ModbusDecoder.parseResponse(
            framed("01 01 01 45"), expecting: .readCoils, coilCount: 7)
        guard case .coils(let coils) = response else {
            Issue.record("expected coils, got \(response)")
            return
        }
        #expect(coils.count == 7)
        #expect(coils == [true, false, true, false, false, false, true])
    }

    @Test("Multi-byte coil response spans bytes in order")
    func parsesMultiByteCoils() throws {
        let response = try ModbusDecoder.parseResponse(
            framed("01 01 02 01 80"), coilCount: 16)
        guard case .coils(let coils) = response else {
            Issue.record("expected coils, got \(response)")
            return
        }
        #expect(coils.count == 16)
        #expect(coils[0] == true, "first byte's LSB is the first coil")
        #expect(coils[15] == true, "second byte's MSB is the sixteenth coil")
        #expect(coils[1...14].allSatisfy { $0 == false })
    }

    @Test("FC03 register response is decoded big-endian")
    func parsesRegisters() throws {
        let response = try ModbusDecoder.parseResponse(
            framed("01 03 04 00 6E 01 F4"), expecting: .readHoldingRegisters)
        #expect(response == .holdingRegisters([0x006E, 0x01F4]))
    }

    @Test("FC05 echo")
    func parsesCoilEcho() throws {
        #expect(
            try ModbusDecoder.parseResponse(hex("01 05 00 96 FF 00 6C 16"))
                == .coilWritten(address: 0x0096, on: true))
        #expect(
            try ModbusDecoder.parseResponse(hex("01 05 00 96 00 00 2D E6"))
                == .coilWritten(address: 0x0096, on: false))
    }

    @Test("FC06 echo")
    func parsesRegisterEcho() throws {
        #expect(
            try ModbusDecoder.parseResponse(framed("01 06 05 7C 00 01"))
                == .registerWritten(address: 0x057C, value: 0x0001))
    }

    @Test("FC10 echo reports address and quantity, not data")
    func parsesMultiWriteEcho() throws {
        #expect(
            try ModbusDecoder.parseResponse(framed("01 10 10 00 00 4E"))
                == .registersWritten(address: 0x1000, quantity: 78))
    }

    // MARK: - Exceptions

    @Test("Exception responses decode to a typed error")
    func parsesException() throws {
        let frame = framed("01 83 02")
        #expect(throws: ModbusError.exception(
            function: .readHoldingRegisters, code: .illegalDataAddress)
        ) {
            try ModbusDecoder.parseResponse(frame, expecting: .readHoldingRegisters)
        }
    }

    @Test(
        "Every standard exception code maps to its case",
        arguments: [
            (UInt8(0x01), ModbusExceptionCode.illegalFunction),
            (0x02, .illegalDataAddress),
            (0x03, .illegalDataValue),
            (0x04, .serverDeviceFailure),
            (0x05, .acknowledge),
            (0x06, .serverDeviceBusy),
            (0x0B, .gatewayTargetDeviceFailedToRespond),
        ])
    func mapsExceptionCodes(raw: UInt8, expected: ModbusExceptionCode) {
        #expect(ModbusExceptionCode(rawValue: raw) == expected)
        #expect(expected.rawValue == raw)
    }

    @Test("An unrecognised exception code is preserved, not discarded")
    func preservesUnknownExceptionCode() {
        let frame = framed("01 85 7F")
        #expect(throws: ModbusError.exception(
            function: .writeSingleCoil, code: .unknown(0x7F))
        ) {
            try ModbusDecoder.parseResponse(frame)
        }
    }

    /// An exception is reported as an exception even when the caller was
    /// expecting a specific function code — masking it as a code mismatch would
    /// hide why the machine refused.
    @Test("Exception wins over the expected-function-code check")
    func exceptionBeatsMismatch() {
        #expect(throws: ModbusError.exception(
            function: .readCoils, code: .illegalDataAddress)
        ) {
            try ModbusDecoder.parseResponse(framed("01 81 02"), expecting: .readHoldingRegisters)
        }
    }

    // MARK: - Rejections

    @Test("A corrupted frame is rejected on CRC")
    func rejectsBadCRC() {
        var frame = framed("01 03 04 00 6E 01 F4")
        frame[4] ^= 0xFF
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(frame)
        }
        // And specifically as a CRC failure, not some downstream confusion.
        do {
            _ = try ModbusDecoder.parseResponse(frame)
            Issue.record("expected a throw")
        } catch let error as ModbusError {
            guard case .crcMismatch = error else {
                Issue.record("expected crcMismatch, got \(error)")
                return
            }
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    /// BLE notifications can be delivered fragmented or empty. Nothing shorter
    /// than a whole frame may reach an index.
    @Test("Truncated input is rejected rather than crashing")
    func rejectsTruncatedInput() {
        let whole = framed("01 03 04 00 6E 01 F4")
        for length in 0..<whole.count {
            let truncated = Array(whole.prefix(length))
            #expect(throws: ModbusError.self, "length \(length) should be rejected") {
                try ModbusDecoder.parseResponse(truncated)
            }
        }
    }

    @Test("A byte count that disagrees with the payload is rejected")
    func rejectsByteCountMismatch() {
        // Declares 6 data bytes, carries 4.
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(framed("01 03 06 00 6E 01 F4"))
        }
    }

    @Test("An odd register payload is rejected")
    func rejectsOddRegisterPayload() {
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(framed("01 03 03 00 6E 01"))
        }
    }

    @Test("A response from another slave is rejected")
    func rejectsWrongSlave() {
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(framed("02 06 05 7C 00 01"))
        }
    }

    @Test("A response with the wrong function code is rejected")
    func rejectsWrongFunctionCode() {
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(
                framed("01 03 04 00 6E 01 F4"), expecting: .readCoils)
        }
    }

    @Test("An unimplemented function code is rejected")
    func rejectsUnsupportedFunctionCode() {
        // FC04 (read input registers) — valid Modbus, not part of this protocol.
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(framed("01 04 02 00 01"))
        }
    }

    @Test("Asking for more coils than the payload holds is rejected")
    func rejectsOverlongCoilCount() {
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(framed("01 01 01 45"), coilCount: 9)
        }
    }

    @Test("A coil echo with a value other than FF00/0000 is rejected")
    func rejectsInvalidCoilValue() {
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseResponse(framed("01 05 00 96 12 34"))
        }
    }

    // MARK: - Request parsing

    @Test("Request parsing rejects a truncated FC10 frame")
    func rejectsTruncatedWriteRequest() throws {
        let whole = try ModbusEncoder.writeRegisters(address: 0x1000, values: [1, 2, 3])
        for length in 0..<whole.count {
            #expect(throws: ModbusError.self, "length \(length) should be rejected") {
                try ModbusDecoder.parseRequest(Array(whole.prefix(length)))
            }
        }
    }

    @Test("Request parsing rejects a byte count that lies about the quantity")
    func rejectsLyingByteCount() {
        // Says 3 registers, byte count 6, but only carries 2 registers.
        let frame = CRC16Modbus.appending(to: hex("01 10 10 00 00 03 06 00 01 00 02"))
        #expect(throws: ModbusError.self) {
            try ModbusDecoder.parseRequest(frame)
        }
    }
}
