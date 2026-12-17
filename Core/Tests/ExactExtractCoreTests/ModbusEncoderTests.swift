import Testing

@testable import ExactExtractCore

@Suite("Frame building")
struct ModbusEncoderTests {

    @Test("FC03 read holding registers")
    func readHoldingRegisters() throws {
        // Telemetry block: 22 registers (0x16) at 0x057C.
        let frame = try ModbusEncoder.readHoldingRegisters(address: 0x057C, quantity: 22)
        #expect(Array(frame.prefix(6)) == hex("01 03 05 7C 00 16"))
        #expect(CRC16Modbus.isValid(frame: frame))
        #expect(frame.count == 8)
    }

    @Test("FC06 write single register")
    func writeSingleRegister() {
        let frame = ModbusEncoder.writeRegister(address: 0x05B3, value: 0x0001)
        #expect(Array(frame.prefix(6)) == hex("01 06 05 B3 00 01"))
        #expect(CRC16Modbus.isValid(frame: frame))
    }

    @Test("FC10 layout: address, quantity, byte count, big-endian data")
    func writeMultipleRegistersLayout() throws {
        let values: [UInt16] = [0x0102, 0xFFFE, 0x0000]
        let frame = try ModbusEncoder.writeRegisters(address: 0x1000, values: values)
        #expect(Array(frame.prefix(7)) == hex("01 10 10 00 00 03 06"))
        #expect(Array(frame[7..<13]) == hex("01 02 FF FE 00 00"))
        #expect(CRC16Modbus.isValid(frame: frame))
        #expect(frame.count == ModbusEncoder.writeRegistersFrameSize(registerCount: 3))
    }

    @Test("A coil write is exactly FF00 or 0000")
    func coilValues() {
        #expect(Array(ModbusEncoder.writeCoil(address: 0x0001, on: true)[4...5]) == [0xFF, 0x00])
        #expect(Array(ModbusEncoder.writeCoil(address: 0x0001, on: false)[4...5]) == [0x00, 0x00])
    }

    @Test("Quantity outside the Modbus limits is rejected")
    func rejectsInvalidQuantity() {
        #expect(throws: ModbusError.self) {
            try ModbusEncoder.readCoils(address: 0, quantity: 0)
        }
        #expect(throws: ModbusError.self) {
            try ModbusEncoder.readCoils(address: 0, quantity: 2001)
        }
        #expect(throws: ModbusError.self) {
            try ModbusEncoder.readHoldingRegisters(address: 0, quantity: 126)
        }
        #expect(throws: ModbusError.self) {
            try ModbusEncoder.writeRegisters(address: 0, values: [])
        }
        #expect(throws: ModbusError.self) {
            try ModbusEncoder.writeRegisters(
                address: 0, values: Array(repeating: 0, count: 124))
        }
    }

    /// A 334-register curve segment cannot go out as one FC10 frame; the
    /// encoder must say so rather than emit something the machine will refuse.
    @Test("A whole curve segment exceeds the FC10 limit")
    func rejectsWholeCurveSegment() {
        let segment = [UInt16](repeating: 0, count: LitaRegister.curveSegmentRegisterCount)
        #expect(throws: ModbusError.self) {
            try ModbusEncoder.writeRegisters(address: 0x1000, values: segment)
        }
    }

    @Test("A write running past the register space is rejected")
    func rejectsAddressOverflow() {
        #expect(throws: ModbusError.self) {
            try ModbusEncoder.readHoldingRegisters(address: 0xFFFF, quantity: 8)
        }
    }

    @Test("The highest register is still writable")
    func allowsLastRegister() throws {
        let frame = try ModbusEncoder.writeRegisters(address: 0xFFFF, values: [0x1234])
        #expect(CRC16Modbus.isValid(frame: frame))
    }

    @Test("A non-default slave address lands in byte 0")
    func honoursSlaveAddress() {
        let frame = ModbusEncoder.writeCoil(address: 0x0096, on: true, slave: 0x07)
        #expect(frame[0] == 0x07)
        #expect(CRC16Modbus.isValid(frame: frame))
        #expect(frame != ModbusEncoder.writeCoil(address: LitaCoil.make, on: true), "a different slave means a different CRC")
    }
}
