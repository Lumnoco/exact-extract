/// Builds Modbus RTU request frames.
///
/// Pure and synchronous: no I/O, no CoreBluetooth, no shared state. Every
/// function returns the complete frame — slave address, function code, payload
/// and the little-endian CRC — ready to hand to a BLE write.
public enum ModbusEncoder {

    // MARK: - Reads

    /// FC01 — read `quantity` consecutive coils starting at `address`.
    public static func readCoils(
        address: UInt16,
        quantity: Int,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) throws -> [UInt8] {
        try validate(quantity: quantity, allowed: ModbusLimits.readCoilsQuantity)
        try validateRange(address: address, quantity: quantity)
        return frame(slave: slave, function: .readCoils,
                     payload: address.bigEndianBytes + UInt16(quantity).bigEndianBytes)
    }

    /// FC03 — read `quantity` consecutive holding registers starting at `address`.
    public static func readHoldingRegisters(
        address: UInt16,
        quantity: Int,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) throws -> [UInt8] {
        try validate(quantity: quantity, allowed: ModbusLimits.readRegistersQuantity)
        try validateRange(address: address, quantity: quantity)
        return frame(slave: slave, function: .readHoldingRegisters,
                     payload: address.bigEndianBytes + UInt16(quantity).bigEndianBytes)
    }

    // MARK: - Writes

    /// FC05 — write a single coil. `on` maps to `FF00`, off to `0000`.
    ///
    /// Cannot fail: every address and both values are representable.
    public static func writeCoil(
        address: UInt16,
        on: Bool,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        let value = on ? ModbusLimits.coilOn : ModbusLimits.coilOff
        return frame(slave: slave, function: .writeSingleCoil,
                     payload: address.bigEndianBytes + value.bigEndianBytes)
    }

    /// FC06 — write a single holding register.
    public static func writeRegister(
        address: UInt16,
        value: UInt16,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        frame(slave: slave, function: .writeSingleRegister,
              payload: address.bigEndianBytes + value.bigEndianBytes)
    }

    /// FC10 — write a block of consecutive holding registers in one frame.
    ///
    /// This does **not** chunk: a curve segment is 167 registers and will not
    /// fit in any BLE write. Use ``ModbusChunker`` for those.
    public static func writeRegisters(
        address: UInt16,
        values: [UInt16],
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) throws -> [UInt8] {
        try validate(quantity: values.count, allowed: ModbusLimits.writeRegistersQuantity)
        try validateRange(address: address, quantity: values.count)
        var payload = address.bigEndianBytes
        payload += UInt16(values.count).bigEndianBytes
        payload.append(UInt8(values.count * 2))
        payload.reserveCapacity(payload.count + values.count * 2)
        for value in values {
            payload += value.bigEndianBytes
        }
        return frame(slave: slave, function: .writeMultipleRegisters, payload: payload)
    }

    // MARK: - Byte count

    /// Total wire size of the FC10 frame that would carry `registerCount`
    /// registers: slave + FC + address + quantity + byte count + data + CRC.
    public static func writeRegistersFrameSize(registerCount: Int) -> Int {
        9 + registerCount * 2
    }

    // MARK: - Internals

    /// Assemble body + CRC. Shared by every builder so there is exactly one
    /// place where the CRC is appended.
    static func frame(slave: UInt8, function: ModbusFunctionCode, payload: [UInt8]) -> [UInt8] {
        CRC16Modbus.appending(to: [slave, function.rawValue] + payload)
    }

    private static func validate(quantity: Int, allowed: ClosedRange<Int>) throws {
        guard allowed.contains(quantity) else {
            throw ModbusError.invalidQuantity(requested: quantity, allowed: allowed)
        }
    }

    private static func validateRange(address: UInt16, quantity: Int) throws {
        guard Int(address) + quantity <= Int(UInt16.max) + 1 else {
            throw ModbusError.addressRangeOverflow(address: address, quantity: quantity)
        }
    }
}
