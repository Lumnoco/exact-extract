import Testing

@testable import ExactExtractCore

/// The free-mode live setpoint: what a slider position becomes on
/// the wire, pinned to the vendor's own frames.
@Suite("Free-mode setpoint")
struct FreeRunPriorityTests {

    @Test("A full slider sends the vendor's captured frames (LITA-058B-SCALE-X10)")
    func fullScaleMatchesTheCapture() throws {
        let flow = try ModbusEncoder.writeRegisters(
            address: LitaRegister.freeModeSetpoint,
            values: FreeRunPriority.flow.setpoint(FreeRunPriority.fullScale))
        #expect(flow == hex("0110058B00020400000078850E"))
        let pressure = try ModbusEncoder.writeRegisters(
            address: LitaRegister.freeModeSetpoint,
            values: FreeRunPriority.pressure.setpoint(FreeRunPriority.fullScale))
        #expect(pressure == hex("0110058B000204007800000535"))
    }

    @Test("The value goes in the priority's half, the other half 0")
    func halves() {
        #expect(FreeRunPriority.pressure.setpoint(7.5) == [75, 0])
        #expect(FreeRunPriority.flow.setpoint(7.5) == [0, 75])
        #expect(FreeRunPriority.pressure.setpoint(0) == [0, 0])
    }

    @Test("Out-of-range and non-finite slider values clamp to 0…120")
    func clamps() {
        #expect(FreeRunPriority.flow.setpoint(13) == [0, 120])
        #expect(FreeRunPriority.flow.setpoint(-1) == [0, 0])
        #expect(FreeRunPriority.flow.setpoint(.nan) == [0, 0])
        #expect(FreeRunPriority.flow.setpoint(.infinity) == [0, 0])
        #expect(FreeRunPriority.pressure.setpoint(7.46) == [75, 0])
    }

    @Test("The priority values are the vendor's: 0 pressure, 1 flow (LITA-05B3-PRIORITY)")
    func priorityValues() {
        #expect(FreeRunPriority.pressure.rawValue == 0)
        #expect(FreeRunPriority.flow.rawValue == 1)
    }
}
