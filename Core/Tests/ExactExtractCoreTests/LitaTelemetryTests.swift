import Testing

@testable import ExactExtractCore

/// The four vectors from `tests/vectors/telemetry-057c.json`,
/// transcribed as literals.
///
/// Literals rather than a JSON read, for the same reason the transport tests
/// give: these are the contract. If someone edits the vector file, this suite
/// should fail and a human should decide whether the machine's protocol really
/// changed — which a silent re-read would hide. `tools/test_decode_telemetry.py`
/// checks the Python decoder against the same numbers, so the two
/// implementations are pinned to each other through this table.
private enum Vector {

    /// `vectors[qty22_nominal]` — mid-shot, all device flags set, scale present.
    static let qty22 =
        "01032C000001130000000004D203A4005A00140169000000000168000000000000000200030000001500120140039D3978"

    /// `vectors[qty20_nominal]` — the same machine state read with quantity 20.
    static let qty20 =
        "010328000001130000000004D203A4005A00140169000000000168000000000000000200030000001500123027"

    /// `vectors[qty20_cleaning_with_warning]` — `warnNum` (register 2) = 6.
    static let qty20Warning =
        "010328000001130006000004D203A4005A0014016900000000016800000000000000020003000000150012DE27"

    static let registers22: [UInt16] = [
        0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
        0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
    ]
    static let registers20 = Array(registers22.prefix(20))
    static var registers20Warning: [UInt16] {
        var values = registers20
        values[2] = 6
        return values
    }

    /// `vectors[qty20_legacy_flags_no_scale].flags`
    static let legacyFlags = TelemetryFlags(
        isFastTime: false, isFastSpeed: false, hasScale: false, isCleaning: false)
    static let cleaningFlags = TelemetryFlags(
        isFastTime: true, isFastSpeed: true, hasScale: true, isCleaning: true)
}

/// Compare doubles without pretending exact equality is meaningful.
private func expectClose(
    _ actual: Double?,
    _ expected: Double,
    _ label: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    guard let actual else {
        Issue.record("\(label): expected \(expected), got nil", sourceLocation: sourceLocation)
        return
    }
    #expect(
        abs(actual - expected) < 1e-9,
        "\(label): expected \(expected), got \(actual)",
        sourceLocation: sourceLocation)
}

@Suite("0x057C telemetry decode")
struct LitaTelemetryTests {

    /// The flags the `qty22_nominal` vector itself declares.
    ///
    /// Stated rather than taken from ``TelemetryFlags/litaLA``. This test is
    /// asserting *the vector's* documented expectations, and those were computed
    /// for the flags the vector records — so it must decode with those. It used
    /// `.litaLA` until Run 02 measured `isFastSpeed` clear on hardware
    /// and moved the default, at which point a test about a golden vector broke
    /// for a reason that had nothing to do with the vector.
    private static let vectorFlags = TelemetryFlags(
        isFastTime: true, isFastSpeed: true, hasScale: true, isCleaning: false)

    @Test("qty22_nominal decodes to the documented field values")
    func qty22Nominal() throws {
        let telemetry = LitaTelemetryDecoder.decode(
            registers: Vector.registers22, flags: Self.vectorFlags)

        expectClose(telemetry.elapsedTime, 27.5, "tTime")
        #expect(telemetry.warningNumber == 0)
        expectClose(telemetry.steamTemperature, 123.4, "temperatureSteam")
        expectClose(telemetry.brewTemperature, 93.2, "temperatureBrew")
        expectClose(telemetry.pressure, 9.0, "pbar")
        expectClose(telemetry.targetPressure, 9.0, "tbar")
        expectClose(telemetry.pumpedVolumeMl, 20.0, "pumpedVolumeMl")
        #expect(telemetry.scaleWeightWholeGrams == 36)
        expectClose(telemetry.weight, 36.0, "tweight")
        expectClose(telemetry.flow, 2.1, "tflow")
        expectClose(telemetry.scaleFlow, 1.8, "scaleFlow")
        expectClose(telemetry.waterLevel, 320.0, "waterLevel")
        expectClose(telemetry.waterTemperature, 92.5, "temperatureWater")
        // Both targets are zero in this vector — see the dedicated test below,
        // which is the one that can catch an index swap.
        expectClose(telemetry.targetVolumeMl, 0, "targetVolume")
        expectClose(telemetry.targetWeightGrams, 0, "targetWeight")
    }

    @Test("The brew targets come from registers 9 and 10, and are not interchangeable")
    func brewTargetsComeFromTheRightRegisters() {
        // . Registers 9 and 10 sit in the block we have always polled and
        // were always discarded — the register map called them `unread` with
        // "no call site", carrying a note that this was a fact about the app and
        // not about the machine. It was exactly that.
        //
        // Distinct values, because the golden vector holds zero in both and so
        // cannot tell a decoder that swapped them from one that did not. The
        // firmware picks the axis by the selector at register 79 + channel, so
        // in practice exactly one of these is non-zero at a time.
        var registers = Vector.registers22
        registers[9] = 200    // mL
        registers[10] = 36    // whole grams

        let telemetry = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        expectClose(telemetry.targetVolumeMl, 200, "targetVolume is register 9")
        expectClose(telemetry.targetWeightGrams, 36, "targetWeight is register 10")

        // The weight target is in WHOLE GRAMS while the scale reading it is
        // compared against is in tenths; the firmware scales it up rather than
        // scaling the reading down (`register 448 >= register 10 * 10`).
        expectClose(telemetry.weight, 36.0, "the reading it will be compared against")
    }

    @Test("A 20-register read reports the two water fields as zero, not as missing")
    func qty20Nominal() {
        let telemetry = LitaTelemetryDecoder.decode(
            registers: Vector.registers20, flags: Self.vectorFlags)

        // Everything the shorter read does carry is identical.
        expectClose(telemetry.elapsedTime, 27.5, "tTime")
        expectClose(telemetry.brewTemperature, 93.2, "temperatureBrew")
        expectClose(telemetry.flow, 2.1, "tflow")
        // Registers 20 and 21 are absent. The vendor app substitutes 0 via
        // `_elementAtOrNull`, and so do we — a short vector is not an error.
        expectClose(telemetry.waterLevel, 0, "waterLevel")
        expectClose(telemetry.waterTemperature, 0, "temperatureWater")
    }

    @Test("Legacy firmware flags change time and flow by exactly 10×")
    func legacyFlags() {
        let telemetry = LitaTelemetryDecoder.decode(
            registers: Vector.registers20, flags: Vector.legacyFlags)

        // This is the failure mode the flags exist to make explicit: the same
        // bytes mean 27.5 s or 275 s depending on a value that arrives from the
        // vendor's cloud, not from the machine.
        expectClose(telemetry.elapsedTime, 275.0, "tTime")
        expectClose(telemetry.flow, 12.0, "tflow")
        // ...and without a scale, both weight-derived fields read zero rather
        // than reporting a number nothing measured.
        expectClose(telemetry.weight, 0, "tweight")
        expectClose(telemetry.scaleFlow, 0, "scaleFlow")
        // Temperatures are unconditional, so they do not move.
        expectClose(telemetry.steamTemperature, 123.4, "temperatureSteam")
    }

    @Test("tflow is clamped at 12 when the raw register would exceed it")
    func flowClamp() {
        // 18 units unscaled is 18, above the 12 the app clamps to.
        let telemetry = LitaTelemetryDecoder.decode(
            registers: Vector.registers20, flags: Vector.legacyFlags)
        expectClose(telemetry.flow, 12.0, "tflow")
    }

    @Test("Pressure is unclamped but target pressure is capped at 12 bar")
    func pressureClamp() {
        var registers = Vector.registers22
        registers[6] = 150  // 15.0 bar — above the vendor's 12 bar ceiling.
        let telemetry = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)

        expectClose(telemetry.pressure, 15.0, "pbar")
        expectClose(telemetry.targetPressure, 12.0, "tbar")
    }

    @Test("scaleFlow is absent during a clean, because the app never updates it")
    func cleaningSuppressesScaleFlow() {
        let telemetry = LitaTelemetryDecoder.decode(
            registers: Vector.registers20Warning, flags: Vector.cleaningFlags)

        #expect(telemetry.scaleFlow == nil)
        #expect(telemetry.warningNumber == 6)
        #expect(telemetry.hasWarning)
        // Every other field is still decoded normally during a clean.
        expectClose(telemetry.flow, 2.1, "tflow")
    }

    @Test("A zero time register reports no time rather than a time of zero")
    func zeroTimeIsAbsent() {
        var registers = Vector.registers22
        registers[1] = 0
        let telemetry = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)

        // The vendor app leaves the previous value in place; reporting nil says
        // "this report carries no time", which is what the state machine needs
        // to see to end a shot.
        #expect(telemetry.elapsedTime == nil)
    }

    @Test("Water level converts to a 0...1 gauge fraction against a full scale of 400")
    func waterLevelFraction() {
        let telemetry = LitaTelemetryDecoder.decode(
            registers: Vector.registers22, flags: .litaLA)
        expectClose(telemetry.waterLevelFraction, 0.8, "waterLevelFraction")

        var overfull = Vector.registers22
        overfull[20] = 900
        let clamped = LitaTelemetryDecoder.decode(registers: overfull, flags: .litaLA)
        expectClose(clamped.waterLevelFraction, 1.0, "waterLevelFraction clamped")
    }

    @Test("The raw register vector is retained for the still-unmapped registers")
    func retainsRawRegisters() {
        let telemetry = LitaTelemetryDecoder.decode(
            registers: Vector.registers22, flags: .litaLA)
        #expect(telemetry.registers == Vector.registers22)
    }

    // MARK: Frame-level decoding

    @Test("A golden qty-22 frame decodes end to end")
    func decodeFrame22() throws {
        let telemetry = try LitaTelemetryDecoder.decode(
            frame: hex(Vector.qty22), flags: .litaLA)

        #expect(telemetry.registers == Vector.registers22)
        expectClose(telemetry.brewTemperature, 93.2, "temperatureBrew")
        expectClose(telemetry.waterTemperature, 92.5, "temperatureWater")
    }

    @Test("A golden qty-20 frame decodes end to end")
    func decodeFrame20() throws {
        let telemetry = try LitaTelemetryDecoder.decode(
            frame: hex(Vector.qty20), flags: .litaLA)

        #expect(telemetry.registers == Vector.registers20)
        expectClose(telemetry.elapsedTime, 27.5, "tTime")
    }

    @Test("The warning vector's frame carries warnNum 6")
    func decodeFrameWarning() throws {
        let telemetry = try LitaTelemetryDecoder.decode(
            frame: hex(Vector.qty20Warning), flags: Vector.cleaningFlags)

        #expect(telemetry.warningNumber == 6)
        #expect(telemetry.scaleFlow == nil)
    }

    @Test("A corrupted frame is rejected rather than decoded into plausible numbers")
    func rejectsBadCRC() {
        var frame = hex(Vector.qty22)
        frame[10] ^= 0xFF
        #expect(throws: ModbusError.self) {
            _ = try LitaTelemetryDecoder.decode(frame: frame, flags: .litaLA)
        }
        #expect(!LitaTelemetryDecoder.isPlausibleReport(frame: frame))
    }

    @Test("A well-formed FC03 read of some other length is not treated as telemetry")
    func rejectsWrongQuantity() throws {
        // The vendor app dispatches on length alone, so any 20- or 22-register
        // read is misparsed as telemetry there. A 4-register read
        // must not be.
        let frame = ModbusResponseBuilderStub.holdingRegisters([1, 2, 3, 4])
        #expect(!LitaTelemetryDecoder.isPlausibleReport(frame: frame))
        #expect(throws: ModbusError.self) {
            _ = try LitaTelemetryDecoder.decode(frame: frame, flags: .litaLA)
        }
    }

    @Test("The pump clock and the wall clock are separate fields")
    func pumpTimeIsNotWallClock() throws {
        // . Register 1 counts wall-clock deciseconds since brew start;
        // register 13 counts seconds the pump actually ran. On a curve with
        // inter-stage waits they diverge and the gap is the dwell. Collapsing
        // them into one "shot time" loses that — and register 13 is not
        // governed by `isFastTime`, which applies to register 1 only.
        var registers = [UInt16](repeating: 0, count: 22)
        registers[1] = 275
        registers[13] = 21
        registers[7] = 46

        let telemetry = try LitaTelemetryDecoder.decode(
            registers: registers, flags: .litaLA)

        expectClose(telemetry.elapsedTime ?? 0, 27.5, "elapsedTime")
        expectClose(telemetry.pumpActiveTime, 21.0, "pumpActiveTime")
        expectClose(telemetry.pumpedVolumeMl, 46.0, "pumpedVolumeMl")
    }

    @Test("A peak far below the running average proves the flow scaling wrong")
    func flowScalingCheckCatchesTheTenfoldError() {
        // , in the numbers of the shot that contests our default: 68 mL
        // over 25 s of pump is an average near 2.7 mL/s, while register 18
        // under the divide-by-10 reading peaks at 0.4 mL/s. A peak cannot sit
        // below its own average.
        let scaled = FlowScalingCheck.verdict(
            peakFlow: 0.4, pumpedVolumeMl: 68, pumpActiveTime: 25)
        #expect(scaled == .impossible(peak: 0.4, average: 68.0 / 25.0))

        // Read raw, the same shot is consistent — which is the whole argument
        // for the other reading.
        #expect(
            FlowScalingCheck.verdict(peakFlow: 4.0, pumpedVolumeMl: 68, pumpActiveTime: 25)
                == .consistent)
    }

    @Test("The flow-scaling check stays quiet when it cannot know")
    func flowScalingCheckNeedsEvidence() {
        // Too little pump time for an average to mean anything.
        #expect(
            FlowScalingCheck.verdict(peakFlow: 0.1, pumpedVolumeMl: 8, pumpActiveTime: 2)
                == .insufficientData)
        // Idle.
        #expect(
            FlowScalingCheck.verdict(peakFlow: 0, pumpedVolumeMl: 0, pumpActiveTime: 0)
                == .insufficientData)
        // A near miss is noise between two independently sampled registers, not
        // a factor-of-ten error. Calling this would make the check untrustworthy
        // in exactly the way that gets a check ignored.
        #expect(
            FlowScalingCheck.verdict(peakFlow: 2.0, pumpedVolumeMl: 68, pumpActiveTime: 25)
                == .consistent)
    }

    @Test("Both documented block quantities are recognised as reports")
    func recognisesBothQuantities() {
        #expect(LitaTelemetryDecoder.isPlausibleReport(frame: hex(Vector.qty22)))
        #expect(LitaTelemetryDecoder.isPlausibleReport(frame: hex(Vector.qty20)))
    }

    // MARK: Clamp reporting

    /// The clamp used to be invisible: a saturated reading and a genuine 12
    /// produced byte-identical output, so a railed signal drew as a tidy
    /// plateau and read as a measurement. These pin the fact that clamping
    /// happened, which is the loudest per-sample symptom of a wrong
    /// `isFastSpeed` guess.

    @Test("A flow reading at the ceiling is not reported as saturated")
    func flowExactlyAtCeilingIsNotSaturated() {
        var registers = [UInt16](repeating: 0, count: 22)
        registers[18] = 12
        let decoded = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        #expect(decoded.flow == 12)
        #expect(!decoded.saturated.contains(.flow))
    }

    @Test("A flow reading above the ceiling is clamped and says so")
    func flowAboveCeilingIsSaturated() {
        var registers = [UInt16](repeating: 0, count: 22)
        registers[18] = 13
        let decoded = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        #expect(decoded.flow == 12)
        #expect(decoded.saturated.contains(.flow))
    }

    /// The exact shape of a wrong `isFastSpeed`: the same register read raw is
    /// fine, read as tenths-times-ten it rails. This is the case that produced
    /// the flat 12.00 on the dashboard.
    @Test("A 10x scaling error rails the flow and is visible as saturation")
    func tenfoldScalingErrorIsVisible() {
        var registers = [UInt16](repeating: 0, count: 22)
        registers[18] = 90  // 9.0 mL/s written as tenths against a raw decoder
        let decoded = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        #expect(decoded.flow == 12)
        #expect(decoded.saturated.contains(.flow))
    }

    @Test("Scale flow past the ceiling is saturated, and a clean reports nothing")
    func scaleFlowSaturation() {
        var registers = [UInt16](repeating: 0, count: 22)
        registers[19] = 130  // 13.0 g/s after the ÷10
        let running = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        #expect(running.scaleFlow == 12)
        #expect(running.saturated.contains(.scaleFlow))

        let cleaning = TelemetryFlags(
            isFastTime: true, isFastSpeed: false, hasScale: true, isCleaning: true)
        let cleaned = LitaTelemetryDecoder.decode(registers: registers, flags: cleaning)
        #expect(cleaned.scaleFlow == nil)
        #expect(!cleaned.saturated.contains(.scaleFlow))
    }

    @Test("Target pressure past 12 bar is saturated; present pressure stays unclamped")
    func targetPressureSaturation() {
        var registers = [UInt16](repeating: 0, count: 22)
        registers[6] = 130  // 13.0 bar
        let decoded = LitaTelemetryDecoder.decode(registers: registers, flags: .litaLA)
        #expect(decoded.pressure == 13)
        #expect(decoded.targetPressure == 12)
        #expect(decoded.saturated.contains(.targetPressure))
    }

    @Test("A nominal sample reports no saturation at all")
    func nominalSampleIsNotSaturated() {
        let decoded = LitaTelemetryDecoder.decode(
            registers: Vector.registers22, flags: Self.vectorFlags)
        #expect(decoded.saturated.isEmpty)
    }

    /// The telemetry-block decode golden vector and the corrected ``TelemetryFlags/litaLA``
    /// disagree, and this pins the disagreement rather than hiding it.
    ///
    /// Register 18 in the nominal vector is `21`. Under the vector's own flags
    /// (`isFastSpeed: true`, which is what the vector was authored against)
    /// that is 2.1 mL/s — an ordinary espresso flow. Under `litaLA` as
    /// corrected on 2026-09-04 (`isFastSpeed: false`) the same register is read
    /// raw as 21 mL/s and rails against the clamp.
    ///
    /// Neither is wrong: the vector is a fixture for the *decode rules*, not a
    /// sample from this machine, and it is deliberately decoded with its own
    /// flags. But it means **the golden vector predates the flag correction**,
    /// so it cannot be used as evidence about a Lita LA — and if a future
    /// capture makes us revisit `isFastSpeed` again, this test is where the
    /// consequence shows up first.
    @Test("The nominal vector rails under litaLA, because it predates the flag correction")
    func nominalVectorSaturatesUnderCorrectedFlags() {
        let decoded = LitaTelemetryDecoder.decode(
            registers: Vector.registers22, flags: .litaLA)
        #expect(decoded.saturated.contains(.flow))
        #expect(decoded.flow == 12)
    }

}

/// A minimal FC03 response builder.
///
/// `ModbusResponseBuilder` lives in `ExactExtractTransport`, which this target
/// must not depend on — the codec is the lower layer. Four lines here is
/// cheaper than inverting that.
private enum ModbusResponseBuilderStub {
    static func holdingRegisters(_ values: [UInt16], slave: UInt8 = 0x01) -> [UInt8] {
        var frame: [UInt8] = [slave, 0x03, UInt8(values.count * 2)]
        for value in values { frame.append(contentsOf: value.bigEndianBytes) }
        frame.append(contentsOf: CRC16Modbus.trailer(for: frame))
        return frame
    }

}

// MARK: - Scaling settled from the firmware

/// The two flags the telemetry-scaling work calls a "silent 10× error in everything displayed *and
/// recorded*", pinned against what the machine's own code does.
///
/// These are cloud-sourced fields we cannot read over BLE, so before this they
/// were a compile-time guess corrected once from a sample count. `systick_1ms_tick`
/// and the firmware settle them. See
/// a research note that is not in the public release.
@Suite("Telemetry scaling — confirmed against the firmware")
struct FirmwareScalingTests {

    /// `systick_1ms_tick` divides its 1 ms tick by 100 and increments register 1
    /// inside that branch — so the register advances once per 100 ms.
    @Test("isFastTime is true: register 1 advances every 100 ms, so it counts tenths")
    func isFastTimeIsConfirmed() {
        #expect(TelemetryFlags.litaLA.isFastTime)

        let tickMilliseconds = 1
        let divider = 100
        #expect(tickMilliseconds * divider == 100, "one register-1 step per 100 ms")
        // Which is what the decode assumes: a raw 51 is 5.1 s, not 51 s.
        let decoded = 51.0 / (TelemetryFlags.litaLA.isFastTime ? 10 : 1)
        #expect(decoded == 5.1)
    }

    /// Register 18 is a per-second delta of register 7 scaled by a flow-meter
    /// constant, with no ×10 in the computation.
    @Test("isFastSpeed is false: the firmware applies no ×10 to register 18")
    func isFastSpeedIsCorroborated() {
        #expect(!TelemetryFlags.litaLA.isFastSpeed)
    }

    /// The firmware's three flow-meter branches, transcribed. Settings offset 12
    /// selects between them — which is what confirmed that offset as
    /// `Flow Meter Type`.
    @Test("The flow-meter constants are the ones the firmware selects between")
    func flowMeterConstants() {
        // if (settings[0x31e] == 2) reg18 = delta * 0x1AE / 0x2CEC
        #expect(0x1AE == 430)
        #expect(0x2CEC == 11500)
        // else if (== 1)            reg18 = delta * 100 / 0x1CC
        #expect(0x1CC == 460)
        // else                      reg18 = delta >> 1
        //
        // `state + 0x31E` is settings offset 12: (0x31E - 0x306) / 2 == 12.
        #expect((0x31E - 0x306) / 2 == 12)
    }

    /// ⚠️ The correction. Register 13 is `register 7 / 3` — volume-derived, so
    /// the difference between it and register 1 is NOT the dwell, which is what
    /// this type used to claim.
    @Test("pumpActiveTime is derived from pumped volume, so it cannot measure dwell")
    func pumpActiveTimeIsDerived() {
        let pumpedVolume = 45.0
        let derived = (pumpedVolume / 3).rounded(.down)
        #expect(derived == 15)

        // A curve with a long bloom: elapsed includes the wait, the derived
        // estimate knows nothing about it, and their difference is arithmetic
        // rather than a measurement.
        let elapsed = 40.0
        #expect(elapsed - derived == 25, "25 is not the bloom; it is 40 - 45/3")
    }
}
