import ExactExtractCore
import Foundation

/// A Modbus server's memory, and the rules for answering a request against it.
///
/// Extracted from ``SimulatedLitaPeripheral`` under the emulator so that the
/// stateless simulator and the stateful emulator answer requests through **one**
/// engine. Two responders is one more than the codebase can keep honest: the
/// whole argument for reusing `ExactExtractCore.ModbusDecoder` here rather than
/// re-parsing — if the encoder and decoder ever disagree about a frame layout,
/// the server fails with them instead of papering over it with a second parser —
/// applies just as much to a second *server*.
///
/// Pure and synchronous. It has no clock, no notion of a shot, and no side
/// effects: ``respond(to:slave:)`` reports the write it applied and leaves
/// deciding what that write *means* to the caller. That is what keeps this
/// usable by both a simulator that models nothing and an emulator that models a
/// machine.
public struct ModbusRegisterFile: Sendable, Equatable {

    /// Holding registers. Sparse: anything never written reads as 0, which is
    /// what a real Modbus device does for an implemented-but-unset register.
    public private(set) var registers: [UInt16: UInt16]

    /// Coils, same sparse rule.
    public private(set) var coils: [UInt16: Bool]

    public init(registers: [UInt16: UInt16] = [:], coils: [UInt16: Bool] = [:]) {
        self.registers = registers
        self.coils = coils
    }

    // MARK: - Direct access

    public subscript(register address: UInt16) -> UInt16 {
        get { registers[address] ?? 0 }
        set { registers[address] = newValue }
    }

    public subscript(coil address: UInt16) -> Bool {
        get { coils[address] ?? false }
        set { coils[address] = newValue }
    }

    /// Registers `address..<address+count`, zero-filling gaps.
    public func read(from address: UInt16, count: Int) -> [UInt16] {
        (0..<count).map { registers[address &+ UInt16($0)] ?? 0 }
    }

    /// Write a contiguous run, as FC16 does.
    public mutating func write(from address: UInt16, values: [UInt16]) {
        for (offset, value) in values.enumerated() {
            registers[address &+ UInt16(offset)] = value
        }
    }

    /// Merge a register map in, overwriting collisions.
    public mutating func merge(_ other: [UInt16: UInt16]) {
        registers.merge(other) { _, new in new }
    }

    // MARK: - Answering a request

    /// What a request changed, if anything.
    ///
    /// Reported rather than acted on: a coil write to `0x0096` is "start a shot"
    /// to the emulator and "store a bit" to the simulator, and this type is not
    /// the place that decides which.
    public enum AppliedWrite: Sendable, Equatable, Hashable {
        case coil(address: UInt16, on: Bool)
        case register(address: UInt16, value: UInt16)
        case registers(address: UInt16, values: [UInt16])
    }

    /// The result of offering one request frame to the server.
    public struct Outcome: Sendable, Equatable {
        /// The frame to send back, or `nil` where a real device stays silent.
        public let response: [UInt8]?
        /// The memory change the request caused, if any.
        public let write: AppliedWrite?

        static let silent = Outcome(response: nil, write: nil)
        static func answering(_ response: [UInt8]) -> Outcome {
            Outcome(response: response, write: nil)
        }
    }

    /// Decide the reply to one request frame, applying it to memory.
    ///
    /// Returns a `nil` response when the machine would stay silent. Real Modbus
    /// RTU discards a frame whose CRC fails or which is addressed to another
    /// slave — it does *not* answer with an exception, because a corrupt frame's
    /// address field cannot be trusted either. Reproducing that means a client
    /// with a CRC bug sees a timeout, which is the symptom it would see on real
    /// hardware.
    /// Whether to model this machine's departures from the protocol, as
    /// against a textbook Modbus slave. On by default: the thing being
    /// simulated is a Lita, and a simulator that is kinder than the machine
    /// teaches a client habits the machine will punish.
    public var enforcesMachineQuirks = true

    public mutating func respond(
        to bytes: [UInt8],
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) -> Outcome {
        guard bytes.count >= 4, CRC16Modbus.isValid(frame: bytes) else { return .silent }
        guard bytes[0] == slave else { return .silent }

        // The machine's own **length gates**, applied where the firmware
        // applies them: on the raw frame, before a byte of it is parsed.
        //
        // A fixed-width request must be exactly 8 bytes, and an FC10 must
        // satisfy `byteCount + 9 == frameLength`. Either way the machine
        // returns without answering.
        //
        // This is the gate that eats the **vendor's own** mode-2 stage frame
        //, so it is not a hypothetical a client can ignore: it is the
        // difference between a curve that uploads and one that silently does
        // not. Our own encoder cannot emit a bad one — `ModbusEncoder` derives
        // the byte count from `values.count` — which is exactly why this needs
        // a simulator that can produce one, rather than a comment saying we are
        // fine.
        //
        // Kept separate from the parser's own validation on purpose. Our
        // protocol layer answers a malformed frame with an `illegalDataValue`
        // exception, which would teach a client that an over-long frame is a
        // recoverable protocol error. On the machine it is silence.
        if enforcesMachineQuirks, !LitaLimits.answersFrame(bytes) { return .silent }

        // The machine's own FC03 cap, applied where the firmware applies it:
        // on the raw frame, before anything is parsed or validated.
        //
        //     if (0x40 < CONCAT11(param_1[4], param_1[5])) return;
        //
        // Order matters. Our protocol layer would answer 167 with an
        // `illegalDataValue` exception because 167 is over Modbus's own 125;
        // the machine has no 125 check at all and simply stops reading. A
        // simulator that answered with an exception would teach a client that
        // its oversized read is a recoverable protocol error, when on the real
        // machine it is indistinguishable from a lost frame.
        if enforcesMachineQuirks, bytes.count >= 6,
           bytes[1] == ModbusFunctionCode.readHoldingRegisters.rawValue {
            let quantity = Int(bytes[4]) << 8 | Int(bytes[5])
            guard LitaLimits.answersReadOf(quantity: quantity) else { return .silent }
        }

        let functionByte = bytes[1]
        guard let function = ModbusFunctionCode(rawValue: functionByte) else {
            return .answering(
                ModbusResponseBuilder.exception(
                    function: functionByte, code: .illegalFunction, slave: slave))
        }

        let request: ModbusRequest
        do {
            request = try ModbusDecoder.parseRequest(bytes, slave: slave)
        } catch {
            return .answering(
                ModbusResponseBuilder.exception(
                    function: function, code: .illegalDataValue, slave: slave))
        }

        switch request {
        case .readCoils(let address, let quantity):
            guard ModbusLimits.readCoilsQuantity.contains(Int(quantity)) else {
                return .answering(
                    ModbusResponseBuilder.exception(
                        function: function, code: .illegalDataValue, slave: slave))
            }
            let values = (0..<Int(quantity)).map { coils[address &+ UInt16($0)] ?? false }
            return .answering(ModbusResponseBuilder.coils(values, slave: slave))

        case .readHoldingRegisters(let address, let quantity):
            guard ModbusLimits.readRegistersQuantity.contains(Int(quantity)) else {
                return .answering(
                    ModbusResponseBuilder.exception(
                        function: function, code: .illegalDataValue, slave: slave))
            }
            return .answering(
                ModbusResponseBuilder.holdingRegisters(
                    read(from: address, count: Int(quantity)), slave: slave))

        case .writeCoil(let address, let on):
            coils[address] = on
            return Outcome(
                response: ModbusResponseBuilder.coilWriteEcho(
                    address: address, on: on, slave: slave),
                write: .coil(address: address, on: on))

        case .writeRegister(let address, let value):
            registers[address] = value
            return Outcome(
                response: ModbusResponseBuilder.registerWriteEcho(
                    address: address, value: value, slave: slave),
                write: .register(address: address, value: value))

        case .writeRegisters(let address, let values):
            write(from: address, values: values)
            return Outcome(
                response: ModbusResponseBuilder.multipleRegisterWriteEcho(
                    address: address, quantity: UInt16(values.count), slave: slave),
                write: .registers(address: address, values: values))
        }
    }
}
