import Testing

@testable import ExactExtractCore

@Suite("CRC-16/MODBUS")
struct CRC16ModbusTests {

    @Test("Empty input is the seed value")
    func emptyInput() {
        #expect(CRC16Modbus.compute([]) == 0xFFFF)
    }

    /// The canonical CRC-16/MODBUS check value: the string "123456789".
    @Test("Standard check vector \"123456789\" == 0x4B37")
    func standardCheckVector() {
        let ascii: [UInt8] = Array("123456789".utf8)
        #expect(CRC16Modbus.compute(ascii) == 0x4B37)
    }

    /// The CRC is appended low byte first, while the frame's own 16-bit fields
    /// are big-endian. Getting these two backwards is the classic Modbus bug,
    /// so assert the byte order directly rather than only via golden frames.
    @Test("CRC is appended little-endian")
    func crcIsLittleEndian() {
        let body = hex("01 05 00 96 FF 00")
        let crc = CRC16Modbus.compute(body)
        #expect(crc == 0x166C)

        let frame = CRC16Modbus.appending(to: body)
        #expect(frame.count == body.count + 2)
        #expect(frame[frame.count - 2] == 0x6C, "low byte first")
        #expect(frame[frame.count - 1] == 0x16, "high byte second")
    }

    @Test("Register values stay big-endian while the CRC stays little-endian")
    func mixedEndiannessInOneFrame() {
        // FC06: write 0x0001 to register 0x057C ("enable reporting").
        let frame = ModbusEncoder.writeRegister(address: 0x057C, value: 0x0001)
        #expect(frame[2] == 0x05, "address high byte first")
        #expect(frame[3] == 0x7C, "address low byte second")
        #expect(frame[4] == 0x00, "value high byte first")
        #expect(frame[5] == 0x01, "value low byte second")

        let crc = CRC16Modbus.compute(frame.dropLast(2))
        #expect(frame[6] == UInt8(truncatingIfNeeded: crc))
        #expect(frame[7] == UInt8(truncatingIfNeeded: crc >> 8))
        #expect(frame[6] != frame[7], "vector must actually distinguish the two orders")
    }

    @Test("A well-formed frame validates")
    func validatesGoodFrame() {
        #expect(CRC16Modbus.isValid(frame: hex("01 05 00 96 FF 00 6C 16")))
    }

    @Test("Corrupting any single byte invalidates the frame")
    func rejectsCorruptedFrame() {
        let good = hex("01 05 00 96 FF 00 6C 16")
        for index in good.indices {
            var corrupted = good
            corrupted[index] ^= 0x01
            #expect(
                !CRC16Modbus.isValid(frame: corrupted),
                "flipping a bit in byte \(index) should invalidate the frame")
        }
    }

    @Test("Swapping the CRC bytes invalidates the frame")
    func rejectsSwappedCRC() {
        var swapped = hex("01 05 00 96 FF 00 6C 16")
        swapped.swapAt(6, 7)
        #expect(!CRC16Modbus.isValid(frame: swapped))
    }

    @Test("Runt input is rejected rather than trapping", arguments: [0, 1, 2])
    func rejectsRuntInput(length: Int) {
        let runt = Array(hex("01 05 00 96 FF 00 6C 16").prefix(length))
        #expect(!CRC16Modbus.isValid(frame: runt))
    }
}
