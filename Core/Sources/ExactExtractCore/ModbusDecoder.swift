/// Parses Modbus RTU frames.
///
/// Pure and synchronous, and total: every malformed input produces a
/// ``ModbusError``, never a trap. Notification payloads arrive from a radio and
/// are assumed hostile — nothing here indexes without first proving the length.
public enum ModbusDecoder {

    /// Smallest frame that can carry meaning: slave + function + one byte + CRC.
    static let minimumFrameSize = 5

    // MARK: - Responses

    /// Parse a response frame from the machine.
    ///
    /// - Parameters:
    ///   - bytes: the complete RTU frame including its trailing CRC.
    ///   - expecting: if given, the function code the caller asked for; a
    ///     mismatch is an error rather than a silently different result.
    ///   - slave: expected slave address.
    ///   - coilCount: for FC01 only. A coil response is byte-padded, so the
    ///     wire cannot say whether the last 7 bits are real. Pass the quantity
    ///     that was requested to trim the padding; omit it to get all bits.
    /// - Throws: ``ModbusError/exception(function:code:)`` when the machine
    ///   returned a Modbus exception, or another ``ModbusError`` for a frame
    ///   that is short, corrupt, or not addressed to us.
    public static func parseResponse(
        _ bytes: [UInt8],
        expecting: ModbusFunctionCode? = nil,
        slave: UInt8 = ModbusLimits.litaSlaveAddress,
        coilCount: Int? = nil
    ) throws -> ModbusResponse {
        let function = try validateEnvelope(bytes, slave: slave, expecting: expecting)

        switch function {
        case .readCoils:
            let data = try dataBlock(bytes)
            var coils: [Bool] = []
            coils.reserveCapacity(data.count * 8)
            for byte in data {
                for bit: UInt8 in 0..<8 {
                    coils.append(byte & (1 << bit) != 0)
                }
            }
            if let coilCount {
                guard coilCount >= 0, coilCount <= coils.count else {
                    throw ModbusError.coilCountExceedsPayload(
                        requested: coilCount, available: coils.count)
                }
                coils = Array(coils.prefix(coilCount))
            }
            return .coils(coils)

        case .readHoldingRegisters:
            let data = try dataBlock(bytes)
            guard data.count % 2 == 0 else {
                throw ModbusError.oddRegisterByteCount(data.count)
            }
            return .holdingRegisters(registers(from: data))

        case .writeSingleCoil:
            let (address, value) = try addressAndValue(bytes)
            switch value {
            case ModbusLimits.coilOn: return .coilWritten(address: address, on: true)
            case ModbusLimits.coilOff: return .coilWritten(address: address, on: false)
            default: throw ModbusError.invalidCoilValue(value)
            }

        case .writeSingleRegister:
            let (address, value) = try addressAndValue(bytes)
            return .registerWritten(address: address, value: value)

        case .writeMultipleRegisters:
            let (address, quantity) = try addressAndValue(bytes)
            return .registersWritten(address: address, quantity: quantity)
        }
    }

    // MARK: - Requests

    /// Parse a request frame — the shape this codec emits.
    ///
    /// Used to verify chunked writes and to decode captures; the app itself
    /// never receives requests.
    public static func parseRequest(
        _ bytes: [UInt8],
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) throws -> ModbusRequest {
        let function = try validateEnvelope(bytes, slave: slave, expecting: nil)

        switch function {
        case .readCoils:
            let (address, quantity) = try addressAndValue(bytes)
            return .readCoils(address: address, quantity: quantity)

        case .readHoldingRegisters:
            let (address, quantity) = try addressAndValue(bytes)
            return .readHoldingRegisters(address: address, quantity: quantity)

        case .writeSingleCoil:
            let (address, value) = try addressAndValue(bytes)
            switch value {
            case ModbusLimits.coilOn: return .writeCoil(address: address, on: true)
            case ModbusLimits.coilOff: return .writeCoil(address: address, on: false)
            default: throw ModbusError.invalidCoilValue(value)
            }

        case .writeSingleRegister:
            let (address, value) = try addressAndValue(bytes)
            return .writeRegister(address: address, value: value)

        case .writeMultipleRegisters:
            // slave, FC, addrHi, addrLo, qtyHi, qtyLo, byteCount, data…, CRC×2
            let headerSize = 7
            guard bytes.count >= headerSize + 2 else {
                throw ModbusError.frameTooShort(minimum: headerSize + 2, actual: bytes.count)
            }
            let address = UInt16(bigEndianHigh: bytes[2], low: bytes[3])
            let quantity = Int(UInt16(bigEndianHigh: bytes[4], low: bytes[5]))
            let declared = Int(bytes[6])
            let payload = Array(bytes[headerSize..<(bytes.count - 2)])
            guard declared == payload.count else {
                throw ModbusError.byteCountMismatch(declared: declared, actual: payload.count)
            }
            guard declared % 2 == 0 else {
                throw ModbusError.oddRegisterByteCount(declared)
            }
            guard declared / 2 == quantity else {
                throw ModbusError.byteCountMismatch(declared: declared, actual: quantity * 2)
            }
            return .writeRegisters(address: address, values: registers(from: payload))
        }
    }

    // MARK: - Shared validation

    /// Length, CRC, slave address, exception responses, and function-code
    /// support — everything true of any frame regardless of function code.
    private static func validateEnvelope(
        _ bytes: [UInt8],
        slave: UInt8,
        expecting: ModbusFunctionCode?
    ) throws -> ModbusFunctionCode {
        guard bytes.count >= minimumFrameSize else {
            throw ModbusError.frameTooShort(minimum: minimumFrameSize, actual: bytes.count)
        }
        let computed = CRC16Modbus.compute(bytes.dropLast(2))
        let carried = UInt16(bytes[bytes.count - 2]) | (UInt16(bytes[bytes.count - 1]) << 8)
        guard computed == carried else {
            throw ModbusError.crcMismatch(expected: computed, actual: carried)
        }
        guard bytes[0] == slave else {
            throw ModbusError.unexpectedSlave(expected: slave, actual: bytes[0])
        }

        let rawFunction = bytes[1]

        // Exception response: original function code with bit 7 set, then one
        // exception-code byte. Checked before the `expecting` comparison so an
        // exception surfaces as itself rather than as a mismatch.
        if rawFunction & 0x80 != 0 {
            let base = rawFunction & 0x7F
            guard let function = ModbusFunctionCode(rawValue: base) else {
                throw ModbusError.unsupportedFunctionCode(base)
            }
            guard bytes.count == 5 else {
                throw ModbusError.frameTooShort(minimum: 5, actual: bytes.count)
            }
            throw ModbusError.exception(
                function: function, code: ModbusExceptionCode(rawValue: bytes[2]))
        }

        guard let function = ModbusFunctionCode(rawValue: rawFunction) else {
            throw ModbusError.unsupportedFunctionCode(rawFunction)
        }
        if let expecting, expecting != function {
            throw ModbusError.unexpectedFunctionCode(
                expected: expecting.rawValue, actual: rawFunction)
        }
        return function
    }

    /// The data block of a byte-count-prefixed response (FC01/FC03):
    /// slave, FC, byteCount, data…, CRC×2.
    private static func dataBlock(_ bytes: [UInt8]) throws -> [UInt8] {
        let headerSize = 3
        guard bytes.count >= headerSize + 2 else {
            throw ModbusError.frameTooShort(minimum: headerSize + 2, actual: bytes.count)
        }
        let declared = Int(bytes[2])
        let available = bytes.count - headerSize - 2
        guard declared == available else {
            throw ModbusError.byteCountMismatch(declared: declared, actual: available)
        }
        return Array(bytes[headerSize..<(bytes.count - 2)])
    }

    /// The two big-endian 16-bit fields of a fixed 8-byte frame
    /// (FC05/FC06 echoes, FC10 echo, and every read request).
    private static func addressAndValue(_ bytes: [UInt8]) throws -> (UInt16, UInt16) {
        guard bytes.count == 8 else {
            throw ModbusError.frameTooShort(minimum: 8, actual: bytes.count)
        }
        return (
            UInt16(bigEndianHigh: bytes[2], low: bytes[3]),
            UInt16(bigEndianHigh: bytes[4], low: bytes[5])
        )
    }

    /// Decode a big-endian register payload. Caller has already proven the
    /// length is even.
    private static func registers(from data: [UInt8]) -> [UInt16] {
        stride(from: 0, to: data.count, by: 2).map {
            UInt16(bigEndianHigh: data[$0], low: data[$0 + 1])
        }
    }
}
