/// Modbus function codes used by the Lita.
///
/// The machine speaks a small subset of Modbus RTU; these are the only five
/// codes observed in the vendor app (`docs/04-protocol.md` §Framing).
public enum ModbusFunctionCode: UInt8, Sendable, CaseIterable, Equatable {
    case readCoils = 0x01
    case readHoldingRegisters = 0x03
    case writeSingleCoil = 0x05
    case writeSingleRegister = 0x06
    case writeMultipleRegisters = 0x10
}

/// A Modbus exception code, as carried in an exception response
/// (function code with bit 7 set, followed by one code byte).
public enum ModbusExceptionCode: Sendable, Equatable, Hashable {
    case illegalFunction
    case illegalDataAddress
    case illegalDataValue
    case serverDeviceFailure
    case acknowledge
    case serverDeviceBusy
    case negativeAcknowledge
    case memoryParityError
    case gatewayPathUnavailable
    case gatewayTargetDeviceFailedToRespond
    /// Any code outside the standard table — kept rather than discarded so an
    /// unexpected vendor-specific code still surfaces to the caller.
    case unknown(UInt8)

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0x01: self = .illegalFunction
        case 0x02: self = .illegalDataAddress
        case 0x03: self = .illegalDataValue
        case 0x04: self = .serverDeviceFailure
        case 0x05: self = .acknowledge
        case 0x06: self = .serverDeviceBusy
        case 0x07: self = .negativeAcknowledge
        case 0x08: self = .memoryParityError
        case 0x0A: self = .gatewayPathUnavailable
        case 0x0B: self = .gatewayTargetDeviceFailedToRespond
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: UInt8 {
        switch self {
        case .illegalFunction: 0x01
        case .illegalDataAddress: 0x02
        case .illegalDataValue: 0x03
        case .serverDeviceFailure: 0x04
        case .acknowledge: 0x05
        case .serverDeviceBusy: 0x06
        case .negativeAcknowledge: 0x07
        case .memoryParityError: 0x08
        case .gatewayPathUnavailable: 0x0A
        case .gatewayTargetDeviceFailedToRespond: 0x0B
        case .unknown(let code): code
        }
    }
}

/// Everything the codec can reject. All cases are recoverable at the call site:
/// nothing here traps, and no malformed input reaches a force-unwrap.
public enum ModbusError: Error, Sendable, Equatable, Hashable {
    /// Fewer bytes than the smallest frame of this shape can occupy.
    case frameTooShort(minimum: Int, actual: Int)
    /// The trailing CRC does not match the computed one.
    case crcMismatch(expected: UInt16, actual: UInt16)
    /// Response came from a different slave address than the request.
    case unexpectedSlave(expected: UInt8, actual: UInt8)
    /// Response carries a function code the caller did not ask for.
    case unexpectedFunctionCode(expected: UInt8, actual: UInt8)
    /// Function code is not one this codec implements.
    case unsupportedFunctionCode(UInt8)
    /// The declared byte count disagrees with the bytes actually present.
    case byteCountMismatch(declared: Int, actual: Int)
    /// A register payload had an odd length (registers are 2 bytes each).
    case oddRegisterByteCount(Int)
    /// The machine answered with a Modbus exception response.
    case exception(function: ModbusFunctionCode, code: ModbusExceptionCode)
    /// Quantity outside what the function code permits.
    case invalidQuantity(requested: Int, allowed: ClosedRange<Int>)
    /// `address + quantity` would run past the 16-bit register space.
    case addressRangeOverflow(address: UInt16, quantity: Int)
    /// The available payload cannot hold even a single-register FC10 frame.
    case payloadTooSmall(available: Int, minimum: Int)
    /// A coil-write response echoed a value other than `FF00`/`0000`.
    case invalidCoilValue(UInt16)
    /// Caller asked for more coils than the response can contain.
    case coilCountExceedsPayload(requested: Int, available: Int)
}

/// A parsed response from the machine.
public enum ModbusResponse: Sendable, Equatable {
    /// FC01 — coil states, least-significant bit of the first byte is the coil
    /// at the requested start address.
    case coils([Bool])
    /// FC03 — holding-register values, big-endian decoded.
    case holdingRegisters([UInt16])
    /// FC05 — the machine echoes the coil write back verbatim.
    case coilWritten(address: UInt16, on: Bool)
    /// FC06 — the machine echoes the register write back verbatim.
    case registerWritten(address: UInt16, value: UInt16)
    /// FC10 — the machine echoes address and quantity, not the data.
    case registersWritten(address: UInt16, quantity: UInt16)
    /// Not Modbus: an FF55 frame handed to the module's `…2C10` channel
    ///. The module answers on that event channel, where the session
    /// decodes it, so "written" is all the executor can say.
    case moduleFrameWritten
}

/// A parsed *request* frame.
///
/// Not needed to talk to the machine — the app only ever builds requests — but
/// it makes chunked writes verifiable (decode the chunks, reassemble, compare)
/// and gives the BLE layer something to log captures against.
public enum ModbusRequest: Sendable, Equatable {
    case readCoils(address: UInt16, quantity: UInt16)
    case readHoldingRegisters(address: UInt16, quantity: UInt16)
    case writeCoil(address: UInt16, on: Bool)
    case writeRegister(address: UInt16, value: UInt16)
    case writeRegisters(address: UInt16, values: [UInt16])
}

// MARK: - Wire limits

public enum ModbusLimits {
    /// Slave address the Lita always uses (`docs/04-protocol.md`).
    public static let litaSlaveAddress: UInt8 = 0x01

    /// FC01 read-coils quantity range.
    public static let readCoilsQuantity = 1...2000
    /// FC03 read-holding-registers quantity range.
    public static let readRegistersQuantity = 1...125
    /// FC10 write-multiple-registers quantity range.
    public static let writeRegistersQuantity = 1...123

    /// FC05 coil "on" value on the wire.
    public static let coilOn: UInt16 = 0xFF00
    /// FC05 coil "off" value on the wire.
    public static let coilOff: UInt16 = 0x0000
}

/// Limits this particular machine enforces, as against the protocol's.
///
/// Modbus allows an FC03 of up to 125 registers. The Lita's STM32 allows
/// **64**, and a request for more is **dropped in silence** — no exception
/// response, nothing on the wire, indistinguishable from a client that never
/// transmitted:
///
/// *(firmware excerpt omitted from the public release)*
///
/// Read out of the firmware and then executed against it:
/// 64 answers, 65 does not. It matters because the **vendor's own** slot read
/// asks for 167 — `getCraftRegister` — so a client
/// copying the vendor gets silence, and a hardware capture only read the slots because it
/// happened to chunk at 64.
public enum LitaLimits {
    /// The most registers one FC03 can ask this machine for.
    public static let readRegistersQuantity = 1...64

    /// Whether this machine will answer an FC03 of this size at all.
    public static func answersReadOf(quantity: Int) -> Bool {
        readRegistersQuantity.contains(quantity)
    }

    /// The exact length this machine requires of a fixed-width request.
    ///
    /// FC01, FC03, FC05 and FC06 all have a fixed 8-byte frame, and each
    /// handler opens by checking for exactly that — `if (param_4 != 8) return;`.
    /// A ninth byte is not tolerated and not answered.
    public static let fixedFrameLength = 8

    /// Function codes whose handler requires ``fixedFrameLength`` exactly.
    public static let fixedLengthFunctions: Set<UInt8> = [
        ModbusFunctionCode.readCoils.rawValue,
        ModbusFunctionCode.readHoldingRegisters.rawValue,
        ModbusFunctionCode.writeSingleCoil.rawValue,
        ModbusFunctionCode.writeSingleRegister.rawValue,
    ]

    /// Whether this machine will look at a frame at all, or drop it in silence.
    ///
    /// Two gates, both **checked** against the machine's firmware
    /// rather than read out of the code alone:
    ///
    /// - A fixed-width request must be **exactly 8 bytes**. Padding a
    ///   CRC-correct FC03 to nine is dropped, so this is a length gate and not
    ///   the CRC check in disguise.
    /// - FC10 must satisfy `byteCount + 9 == frameLength`. This is the gate
    ///   that eats the **vendor's own** mode-2 stage frame: byteCount 12,
    ///   length 19, required 21.
    ///
    /// ⚠️ And note what is *not* checked. FC10's declared **quantity** is never
    /// compared against its byte count: a frame declaring 3 registers while
    /// carrying 2 is answered, and the echo repeats the lie back. A client
    /// cannot use the echo to confirm how much it wrote.
    ///
    /// Every drop here is silent — no exception response, nothing on the wire,
    /// indistinguishable from a frame that was never transmitted.
    public static func answersFrame(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 2 else { return false }
        let function = bytes[1]
        if fixedLengthFunctions.contains(function) {
            return bytes.count == fixedFrameLength
        }
        if function == ModbusFunctionCode.writeMultipleRegisters.rawValue {
            guard bytes.count >= 7 else { return false }
            return Int(bytes[6]) + 9 == bytes.count
        }
        return true
    }
}

// MARK: - Big-endian helpers

extension UInt16 {
    /// Split into wire order: high byte first. Modbus values are big-endian on
    /// the wire even though the frame's trailing CRC is little-endian.
    var bigEndianBytes: [UInt8] {
        [UInt8(truncatingIfNeeded: self >> 8), UInt8(truncatingIfNeeded: self)]
    }

    /// Recombine two wire bytes (high, low) into a value.
    init(bigEndianHigh high: UInt8, low: UInt8) {
        self = (UInt16(high) << 8) | UInt16(low)
    }
}
