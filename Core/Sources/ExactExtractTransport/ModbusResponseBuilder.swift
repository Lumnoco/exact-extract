import ExactExtractCore
import Foundation

/// Builds Modbus RTU *response* frames — the server half of the protocol.
///
/// `ExactExtractCore.ModbusEncoder` builds requests (what a client sends) and
/// `ModbusDecoder` parses responses (what a client receives). This fills in the
/// remaining quadrant so a simulated machine can answer. It lives here rather
/// than in `ExactExtractCore` because only the simulator needs it: the real app
/// never sends a response, and keeping it out of the codec module keeps that
/// module's surface exactly as large as the client requires.
///
/// Pure and synchronous, like everything it mirrors. Frames come out complete,
/// including the little-endian CRC trailer.
public enum ModbusResponseBuilder {

    /// FC01 — coil states.
    ///
    /// Coils pack LSB-first: `coils[0]` is bit 0 of the first byte. The last
    /// byte is zero-padded, which is why a reader has to be told the requested
    /// quantity to trim it (`ModbusDecoder.parseResponse(coilCount:)`).
    public static func coils(
        _ coils: [Bool],
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        let byteCount = (coils.count + 7) / 8
        var data = [UInt8](repeating: 0, count: byteCount)
        for (index, isOn) in coils.enumerated() where isOn {
            data[index / 8] |= UInt8(1 << (index % 8))
        }
        return frame(slave: slave, function: .readCoils, payload: [UInt8(byteCount)] + data)
    }

    /// FC03 — holding-register values, big-endian, preceded by a byte count.
    public static func holdingRegisters(
        _ values: [UInt16],
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        var payload: [UInt8] = [UInt8(truncatingIfNeeded: values.count * 2)]
        payload.reserveCapacity(1 + values.count * 2)
        for value in values {
            payload += value.responseBigEndianBytes
        }
        return frame(slave: slave, function: .readHoldingRegisters, payload: payload)
    }

    /// FC05 — the machine echoes a coil write back verbatim.
    public static func coilWriteEcho(
        address: UInt16,
        on: Bool,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        let value = on ? ModbusLimits.coilOn : ModbusLimits.coilOff
        return frame(
            slave: slave, function: .writeSingleCoil,
            payload: address.responseBigEndianBytes + value.responseBigEndianBytes)
    }

    /// FC06 — the machine echoes a register write back verbatim.
    public static func registerWriteEcho(
        address: UInt16,
        value: UInt16,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        frame(
            slave: slave, function: .writeSingleRegister,
            payload: address.responseBigEndianBytes + value.responseBigEndianBytes)
    }

    /// FC10 — the machine echoes address and quantity, **not** the data.
    public static func multipleRegisterWriteEcho(
        address: UInt16,
        quantity: UInt16,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        frame(
            slave: slave, function: .writeMultipleRegisters,
            payload: address.responseBigEndianBytes + quantity.responseBigEndianBytes)
    }

    /// An exception response: the function code with bit 7 set, then the code.
    public static func exception(
        function: UInt8,
        code: ModbusExceptionCode,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        CRC16Modbus.appending(to: [slave, function | 0x80, code.rawValue])
    }

    /// An exception response for a known function code.
    public static func exception(
        function: ModbusFunctionCode,
        code: ModbusExceptionCode,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> [UInt8] {
        exception(function: function.rawValue, code: code, slave: slave)
    }

    // MARK: - Internals

    private static func frame(
        slave: UInt8,
        function: ModbusFunctionCode,
        payload: [UInt8]
    ) -> [UInt8] {
        CRC16Modbus.appending(to: [slave, function.rawValue] + payload)
    }
}

extension UInt16 {
    /// High byte first, as Modbus puts values on the wire.
    ///
    /// `ExactExtractCore` has an identical helper, but it is `internal` to that
    /// module, so this one is needed here. Kept file-private in spirit —
    /// deliberately not `public` — so it does not become a second public API for
    /// the same idea.
    var responseBigEndianBytes: [UInt8] {
        [UInt8(truncatingIfNeeded: self >> 8), UInt8(truncatingIfNeeded: self)]
    }
}
