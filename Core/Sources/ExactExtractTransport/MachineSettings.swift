import ExactExtractCore

/// The settings the app may change, as the machine last reported them: one
/// read of the `0x0000` block.
///
/// The whole block is kept, not just the five fields. It is the machine's build
/// descriptor and a wrong write there fails silently, so a write is
/// only ever made against a block we have read, and a read is what shows
/// whether a write took.
public struct MachineSettings: Sendable, Equatable {
    /// The block as read, register 0 first.
    public let registers: [UInt16]

    /// `nil` if the read is too short to hold every setting.
    public init?(registers: [UInt16]) {
        let needed = Self.editable.map { Int($0) }.max() ?? 0
        guard registers.count > needed else { return nil }
        self.registers = registers
    }

    /// The registers the app may write, each within
    /// `SafetyPolicy.mainBlockSettingRanges`.
    public static let editable: [UInt16] = [
        LitaRegister.cleanTime, LitaRegister.cleanStandingTime, LitaRegister.cleanCount,
        LitaRegister.steamSetpoint, LitaRegister.brewSetpoint,
    ]

    /// The raw value of `register` as read.
    public func value(of register: UInt16) -> UInt16? {
        let index = Int(register)
        return registers.indices.contains(index) ? registers[index] : nil
    }

    /// Cleaning time, seconds (register 0 is in 0.1 s).
    public var cleanTime: Double { Double(registers[Int(LitaRegister.cleanTime)]) / 10 }
    /// Standing time, seconds (register 1 is in 0.1 s).
    public var cleanStandingTime: Double {
        Double(registers[Int(LitaRegister.cleanStandingTime)]) / 10
    }
    /// Clean cycles per run.
    public var cleanCount: Int { Int(registers[Int(LitaRegister.cleanCount)]) }
    /// Steam boiler setpoint, whole °C.
    public var steamSetpoint: Int { Int(registers[Int(LitaRegister.steamSetpoint)]) }
    /// Brew boiler setpoint, whole °C.
    public var brewSetpoint: Int { Int(registers[Int(LitaRegister.brewSetpoint)]) }
}
