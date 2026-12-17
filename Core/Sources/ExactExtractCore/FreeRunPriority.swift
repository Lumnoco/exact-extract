/// What a free-mode run holds steady, written to
/// ``LitaRegister/freeModePriority`` before the start press (the free-mode work,
/// `LITA-05B3-PRIORITY`).
/// Codable as its raw value, which is what the register holds, so a saved
/// trace does not depend on a case name.
public enum FreeRunPriority: UInt16, Sendable, CaseIterable, Codable {
    case pressure = 0
    case flow = 1

    /// The slider's full scale: 12 bar, or 12 ml/s (`LITA-058B-SCALE-X10`).
    public static let fullScale: Double = 12

    /// The live setpoint for a slider at `value` (bar or ml/s): ×10, clamped to
    /// ``LitaRegister/freeModeSetpointRange``, in this priority's half of
    /// `[pressure, flow]`, the other half 0 as the vendor sends it.
    public func setpoint(_ value: Double) -> [UInt16] {
        let range = LitaRegister.freeModeSetpointRange
        let scaled = value.isFinite ? (value * 10).rounded() : 0
        let tenths = UInt16(min(max(scaled, Double(range.lowerBound)), Double(range.upperBound)))
        switch self {
        case .pressure: return [tenths, 0]
        case .flow: return [0, tenths]
        }
    }
}
