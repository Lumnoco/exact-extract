import ExactExtractCore
import Testing

@testable import ExactExtractEmulator

/// The encoder is tested by round-tripping through the **shipping** decoder,
/// never by asserting register values by hand.
///
/// That is the same trick `SimulatedLitaPeripheral` plays on `ModbusDecoder`,
/// and for the same reason: an encoder tested against hand-written expectations
/// agrees with whatever the test author believed, while one tested against the
/// decoder agrees with what the app will actually read. If the two ever disagree
/// about a scale factor, this fails instead of the emulator quietly reporting
/// the wrong number forever.
@Suite("Telemetry encoding")
struct TelemetryEncoderTests {

    private func sample() -> MachineSample {
        var sample = MachineSample()
        sample.brewTemperature = 93.2
        sample.steamTemperature = 123.4
        sample.pressure = 9.0
        sample.flow = 2.1
        sample.pumpedVolumeMl = 78
        sample.pumpActiveTime = 22
        sample.weight = 26.4
        sample.scaleFlow = 1.8
        sample.waterLevel = 317
        sample.waterTemperature = 92.4
        sample.warningNumber = 0
        return sample
    }

    @Test("Every field survives a round trip through the shipping decoder")
    func roundTrips() {
        // Round-tripped under fast-speed, where register 18 carries tenths and
        // 2.1 mL/s survives. Under the real machine's raw scaling it would not —
        // see `rawFlowCostsResolution`, which is that fact as its own test
        // rather than a loosened tolerance hiding it here.
        let flags = TelemetryFlags(
            isFastTime: true, isFastSpeed: true, hasScale: true, isCleaning: false)
        let original = sample()
        let registers = TelemetryEncoder.registers(
            for: original, elapsedSeconds: 22.4, flags: flags)
        let decoded = LitaTelemetryDecoder.decode(registers: registers, flags: flags)

        #expect(abs((decoded.elapsedTime ?? 0) - 22.4) < 0.05)
        #expect(abs(decoded.brewTemperature - original.brewTemperature) < 0.05)
        #expect(abs(decoded.steamTemperature - original.steamTemperature) < 0.05)
        #expect(abs(decoded.pressure - original.pressure) < 0.05)
        #expect(abs(decoded.flow - original.flow) < 0.05)
        #expect(abs(decoded.pumpedVolumeMl - original.pumpedVolumeMl) < 0.5)
        #expect(abs(decoded.pumpActiveTime - original.pumpActiveTime) < 0.5)
        #expect(abs(decoded.weight - original.weight) < 0.05)
        #expect(abs((decoded.scaleFlow ?? 0) - original.scaleFlow) < 0.05)
        #expect(abs(decoded.waterLevel - original.waterLevel) < 0.5)
        #expect(abs(decoded.waterTemperature - original.waterTemperature) < 0.05)
    }

    @Test("Register 8 decodes as the floored whole-gram reading")
    func wholeGramReading() {
        var sample = MachineSample()
        sample.weight = 26.9
        let registers = TelemetryEncoder.registers(
            for: sample, elapsedSeconds: nil, flags: .litaLA)
        let decoded = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        #expect(decoded.scaleWeightWholeGrams == 26)
        #expect(abs(decoded.weight - 26.9) < 0.05)
    }

    @Test("No shot means register 1 is zero, which decodes back to no time")
    func noElapsedTime() {
        // The two ends have to agree that the report carries *no* time rather
        // than a time of zero — `MachineReducer` decides whether a shot is
        // running from exactly this.
        let registers = TelemetryEncoder.registers(
            for: sample(), elapsedSeconds: nil, flags: .litaLA)
        #expect(registers[1] == 0)
        #expect(LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA).elapsedTime == nil)
    }

    @Test("The fast-time and fast-speed flags change the encoding by 10x")
    func flagsScale() {
        // Getting these wrong is a clean 10x error that no amount of protocol
        // correctness catches, so the encoder must honour them rather than
        // assume the Lita LA defaults.
        let slow = TelemetryFlags(
            isFastTime: false, isFastSpeed: false, hasScale: true, isCleaning: false)
        // Stated, not `.litaLA`. This test is about the flags *changing* the
        // encoding, so it must own both sides of the comparison — a hardware capture
        // moved `litaLA.isFastSpeed` to false and a test named for the 10x
        // difference stopped having a 10x difference in it.
        let fast = TelemetryFlags(
            isFastTime: true, isFastSpeed: true, hasScale: true, isCleaning: false)

        let slowRegisters = TelemetryEncoder.registers(
            for: sample(), elapsedSeconds: 20, flags: slow)
        let fastRegisters = TelemetryEncoder.registers(
            for: sample(), elapsedSeconds: 20, flags: fast)

        #expect(slowRegisters[1] == 20)
        #expect(fastRegisters[1] == 200)
        #expect(slowRegisters[18] == 2)
        #expect(fastRegisters[18] == 21)

        #expect(LitaTelemetryDecoder.decode(registers: slowRegisters, flags: slow).elapsedTime == 20)
        #expect(LitaTelemetryDecoder.decode(registers: fastRegisters, flags: fast).elapsedTime == 20)
    }

    @Test("Unmapped registers are left at zero rather than invented")
    func unmappedRegistersStayZero() {
        // leaves these nine unidentified. They are not zero on a real
        // machine — we simply have no idea, and the only honest thing an encoder
        // can do with a register whose meaning is unknown is decline to fill it.
        let registers = TelemetryEncoder.registers(
            for: sample(), elapsedSeconds: 12, flags: .litaLA)
        for index in [0, 3, 9, 10, 12, 14, 15, 16, 17] {
            #expect(registers[index] == 0, "register \(index) should be left alone")
        }
        #expect(registers.count == LitaRegister.telemetryBlockCount)
    }

    @Test("Raw flow scaling costs a decimal place, and that is the machine's fault")
    func rawFlowCostsResolution() {
        // A hardware capture measured `isFastSpeed` CLEAR on our Lita LA, so register
        // 18 carries whole units and reported flow has 1 mL/s resolution — 2.1
        // is simply not representable. That is a real consequence of a real
        // measurement, not an encoder defect, and it belongs in a test that says
        // so rather than in a widened tolerance somewhere else.
        var sample = MachineSample()
        sample.flow = 2.1
        let registers = TelemetryEncoder.registers(
            for: sample, elapsedSeconds: nil, flags: .litaLA)
        #expect(registers[18] == 2)
        let decoded = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        #expect(decoded.flow == 2.0)
    }

    @Test("Out-of-range values clamp instead of trapping")
    func clampsRatherThanTraps() {
        // A scenario author will eventually write a negative flow or a
        // ridiculous temperature. That should produce a saturated register, not
        // a crashed test run that says nothing about what was wrong.
        var wild = MachineSample()
        wild.pressure = -5
        wild.steamTemperature = 100_000
        let registers = TelemetryEncoder.registers(
            for: wild, elapsedSeconds: nil, flags: .litaLA)
        #expect(registers[6] == 0)
        #expect(registers[4] == UInt16.max)
    }
}
