/// The decoded `0x057C` live-telemetry block.
///
/// This is the Swift mirror of `tools/decode_telemetry.py`, whose decode rules
/// live as data in `tests/vectors/telemetry-057c.json`, and both
/// are exercised against the same five golden vectors in that file. Swift's
/// copies of the raw frames live as literals in
/// `Core/Tests/ExactExtractTransportTests/TestSupport.swift`, transcribed
/// rather than read from the JSON at test time on purpose — see that file's
/// header. `tools/test_golden_vector_parity.py` is what actually
/// keeps the transcription honest: it parses those literals back out and
/// fails if they no longer match the JSON, so an edit to either side alone
/// is caught by the Python suite rather than drifting silently.
///
/// Everything here is derived from static analysis of the vendor app. Nothing
/// has been checked against a running machine, because there is no machine to
/// check it against yet. Confidence per field is recorded in the
/// vector file; the ones marked `likely` rather than `confirmed` are called out
/// in the doc comments below.

// MARK: - Scaling flags

/// The four inputs to the decode that are **not** telemetry registers.
///
/// - Warning: three of these (``isFastTime``, ``isFastSpeed``, ``hasScale``)
///   come from the vendor's *cloud device record*, not from BLE. We cannot read
///   them from the machine at all. Guessing wrong on ``isFastTime`` or
///   ``isFastSpeed`` is a clean 10× error in elapsed time and flow, and wrong on
///   ``hasScale`` silently zeroes the weight fields — so this type has no
///   default initialiser value for them. A caller must state what it believes,
///   and ``litaLA`` documents the belief in one place rather than scattering it.
public struct TelemetryFlags: Sendable, Equatable, Hashable {

    /// `device.is_fast_time`. When set, register 1 counts tenths of a second;
    /// otherwise whole seconds.
    ///
    /// - Note: ⭐ **CONFIRMED from the firmware**. `systick_1ms_tick`
    ///   carries a divide-by-100 and increments register 1 inside it, so the
    ///   register advances once per **100 ms**. Tenths. This is the first of the
    ///   three cloud-sourced flags to be settled from the machine rather than
    ///   inferred from a sample count.
    public var isFastTime: Bool

    /// `device.is_fast_speed`. When set, register 18 is in tenths of a unit;
    /// otherwise whole units.
    ///
    /// - Warning: **the only real-world measurement of this register
    ///   contradicts our default of `true`**. A third party's live
    ///   shot delivered 68 mL over ~25 s of pump-on — an average near
    ///   2.7 mL/s — while register 18 peaked at 0.4 mL/s under the divide-by-10
    ///   reading. A peak cannot sit below its own average, so on that machine
    ///   the register is raw.
    ///
    ///   Not adopted, because this is a per-device field on the vendor's
    ///   *cloud* record and not a register: a LITA-BA may carry 0 where a Lita
    ///   LA carries 1, and both readings would be right for their own machine.
    ///   But theirs is measured and ours is inferred.
    ///
    ///   ``FlowScalingCheck`` performs exactly that check on our own data, so
    ///   the first real shot answers it.
    ///
    /// - Note: ⭐ **Corroborated FALSE by the firmware**. Register 18
    ///   is computed once per second in the firmware **with no ×10 anywhere**.
    ///   That agrees with the Run 02 correction this project already made, from
    ///   the machine's own code rather than from an inference about a peak.
    ///
    ///   The chain behind it is confirmed in the v214 code. The
    ///   flowmeter pulse callback counts raw pulses in the
    ///   runtime bank and writes register 7 as pulses × the Flow Meter Type
    ///   constant (`×10/46` for type 1). Register 18 is the per-second change in
    ///   that same pulse count × the same constant, so it is register 7's rise
    ///   per second in whole mL/s, which is what hardware shows. Both
    ///   depend on the meter type. Register 7 being mL is observed, not yet
    ///   confirmed: three puck-less runs landed ~4 g under it in the cup.
    public var isFastSpeed: Bool

    /// `device.has_call == 1` **or** a BLE scale is connected. Gates the two
    /// weight-derived fields, which are reported as zero when it is clear.
    public var hasScale: Bool

    /// Whether a cleaning cycle is running. App-side state — the machine does
    /// not report it in this block — so it is an input here, not an output.
    /// While set, ``LitaTelemetry/scaleFlow`` is not updated at all.
    public var isCleaning: Bool

    public init(isFastTime: Bool, isFastSpeed: Bool, hasScale: Bool, isCleaning: Bool) {
        self.isFastTime = isFastTime
        self.isFastSpeed = isFastSpeed
        self.hasScale = hasScale
        self.isCleaning = isCleaning
    }

    /// What a current-firmware Lita LA with a scale attached is believed to use.
    ///
    /// ⚠️ **`isFastSpeed` was `true` here until 2026-09-04 and it was wrong.**
    /// Run 02 measured a shot on our own Lita LA: 43 mL of pumped volume
    /// (register 7) over a 5.1 s shot is an average near 8.4 mL/s, while
    /// register 18 peaked at `9`. Read raw that is 9.0 mL/s and consistent;
    /// divided by ten it is 0.9 mL/s, a peak sitting **below its own average**,
    /// which cannot happen. That is precisely the check ``FlowScalingCheck``
    /// describes, and it independently reproduces the third-party observation
    /// recorded and this type declined to adopt.
    ///
    /// `isFastTime` is **confirmed** by the same shot: register 1 advanced 9.58
    /// units per second of wall clock across an 11-sample poll, so it counts
    /// tenths, and its peak of 51 reads as 5.1 s against an owner estimate of
    /// 5–7 s.
    ///
    /// Both remain per-device cloud fields we cannot read over BLE. These are
    /// measurements of **one machine**, which is still infinitely better than
    /// the inference they replace.
    public static let litaLA = TelemetryFlags(
        isFastTime: true, isFastSpeed: false, hasScale: true, isCleaning: false)
}

// MARK: - The decoded block

public struct LitaTelemetry: Sendable, Equatable {

    /// Elapsed shot time, seconds. Register 1.
    ///
    /// `nil` when the register decodes to zero or less. The vendor app only
    /// stores a positive value, leaving the previous one in place otherwise;
    /// reporting `nil` says "this report carries no time" rather than inventing
    /// a zero. The state machine reads exactly this to decide whether a shot is
    /// running (``MachineReducer``).
    ///
    /// Confidence: *likely*.
    public var elapsedTime: Double?

    /// Register 2, raw. `0` means no warning. Non-zero indexes the vendor's
    /// `getWarnList()`, whose contents we have not mapped.
    public var warningNumber: Int

    /// Steam-boiler temperature, °C. Register 4 ÷ 10.
    public var steamTemperature: Double

    /// Brew-boiler / group temperature, °C. Register 5 ÷ 10.
    public var brewTemperature: Double

    /// Group pressure, bar. Register 6 ÷ 10, unclamped.
    ///
    /// Confidence: register *confirmed*, app-side name *inferred*.
    public var pressure: Double

    /// The same register as ``pressure``, additionally clamped to 12 bar.
    ///
    /// The vendor app deliberately mirrors present pressure into the "target"
    /// slot — the JS bundle does it too, with the comment 实时压力 ("real-time
    /// pressure"). Kept as its own field so a UI that draws a target line draws
    /// the same thing the vendor app draws, rather than us quietly deciding the
    /// vendor was wrong.
    public var targetPressure: Double

    /// Total volume the pump has put through this shot, mL. Register 7,
    /// unscaled — the one flow-ish field the app does not divide, which is what
    /// a millilitre counter rather than a rate looks like.
    ///
    /// - Important: this is **pre-puck pump throughput, not cup yield**. Around
    ///   1.5–2× the dose mass is absorbed by the grounds before any liquid
    ///   reaches the cup, so this number runs far ahead of what the drinker
    ///   gets — of the order of 80–120 mL by the time a cup reads 36 g. Do not
    ///   label it "yield" or "out" in a UI, and do not stop a shot on it; that
    ///   is the scale's job (``StopAtWeightController``).
    ///
    /// The vendor app calls the field `rflow`. On this reading the `r` is for
    /// *running*, not ratio or return.
    ///
    /// Confidence: register *confirmed*, units *likely* — from a third party's
    /// live shot, not ours. Promote under the hardware capture sessions.
    public var pumpedVolumeMl: Double

    /// A pump-time **estimate**, register 13.
    ///
    /// - Warning: ⚠️ **This is derived, not measured, and an earlier version of
    ///   this comment was wrong about it.** The firmware computes it as
    ///   `register 13 = register 7 / 3` — the
    ///   cumulative pumped volume divided by three, i.e. seconds implied by a
    ///   nominal 3 units/second.
    ///
    ///   It used to say the difference between this and ``elapsedTime`` "is
    ///   exactly the dwell", because this excludes inter-stage waits. **A value
    ///   computed from volume carries no information about dwell time.** Do not
    ///   compute a bloom duration from it; use the curve's `awaitTime`, which
    ///   the firmware reads at stage offset +3 and multiplies by 1000.
    ///
    /// The vendor app never reads this register — there is no call site — so
    /// nothing in the official app names it. It costs nothing: it is already inside the
    /// 22-register block we poll, and as a volume-derived estimate it is still
    /// worth recording.
    ///
    /// Confidence: **confirmed** as `register 7 / 3` (`our-firmware-re`,
    /// ). The third-party live observation behind the telemetry-semantics work is consistent
    /// with it.
    public var pumpActiveTime: Double

    /// Whole-gram scale weight from register 8 (÷ 10, floored). This is what
    /// the vendor's scale-calibration page shows.
    ///
    /// Confidence: *likely* — the divide is inferred, not read off an opcode.
    public var scaleWeightWholeGrams: Int

    /// Brew-by-weight reading, grams. Register 11 ÷ 10, zeroed when
    /// ``TelemetryFlags/hasScale`` is clear.
    public var weight: Double

    /// The **volume target** the running shot will stop at, mL. Register 9.
    ///
    /// Zero when the shot is on the weight axis, or when no shot has run since
    /// power-on. Compare against ``pumpedVolumeMl``, which is register 7 — the
    /// firmware's own terminus is `register 9 <= register 7`.
    ///
    /// Confidence: **confirmed** by execution (`our-firmware-re`).
    /// The firmware writes the per-slot setpoint (register 358 + channel)
    /// into this register when the axis selector register 79 + channel is
    /// non-zero, and the shot ends when the accumulator reaches it. Driving
    /// the firmware with a setpoint of 36 puts 36 here.
    public var targetVolumeMl: Double

    /// The **weight target** the running shot will stop at, whole grams.
    /// Register 10.
    ///
    /// Zero when the shot is on the volume axis. The firmware compares it
    /// against the *raw* scale reading, scaled: `register 448 >= register 10
    /// × 10`, so this field is in grams while register 448 is in tenths.
    ///
    /// Confidence: **confirmed** by execution (`our-firmware-re`) —
    /// the same setpoint lands here instead when the axis selector is zero.
    public var targetWeightGrams: Double

    /// Present flow rate. Register 18, ÷ 10 when ``TelemetryFlags/isFastSpeed``,
    /// clamped to 12.
    ///
    /// Units are mL/s or g/s depending on a `GlobalBleState` field we could not
    /// identify (`derived_fields.tflowUnit`). Not modelled — a unit we
    /// cannot determine is better absent than guessed.
    public var flow: Double

    /// Flow derived from the scale, g/s. Register 19 ÷ 10, clamped to 12,
    /// zeroed without a scale.
    ///
    /// - Note: the ÷10 is **derived, not guessed**. the firmware
    ///   runs once per second and sets register 19 to the per-second delta of
    ///   register 8, which is in 0.1 g — so the register is tenths of a gram per
    ///   second and ÷10 is g/s.
    ///
    /// `nil` while ``TelemetryFlags/isCleaning`` — the app does not touch this
    /// field during a clean, so the last value is stale rather than current, and
    /// `nil` says so.
    public var scaleFlow: Double?

    /// Water-tank level in raw counts. Register 20, unscaled. Only present in a
    /// 22-register read; reported as `0` for a 20-register read, as the app does.
    ///
    /// Divide by ``waterLevelFullScale`` for a 0...1 gauge fraction.
    /// Confidence: *likely*.
    public var waterLevel: Double

    /// Tank-side water temperature, °C. Register 21 ÷ 10. Only in a 22-register
    /// read. Confidence: *likely*.
    public var waterTemperature: Double

    /// The registers this was decoded from, verbatim.
    ///
    /// Kept because half the block is still unmapped: a capture that shows one
    /// of the `unread` registers moving is the evidence that resolves the hardware capture sessions,
    /// and it is only available if we never throw the raw vector away.
    public var registers: [UInt16]

    /// Which values hit a clamp on the way out of the decoder.
    ///
    /// Three fields are clamped to 12 — ``flow``, ``scaleFlow`` and
    /// ``targetPressure``. Before this existed the clamp was invisible: a
    /// saturated reading and a genuine 12 produced identical output, so a
    /// railed signal rendered as a tidy plateau and looked like a measurement.
    ///
    /// That is not a hypothetical. `isFastSpeed` is one of the three flags that
    /// cannot be read over BLE (see ``TelemetryFlags``), and guessing it wrong
    /// scales flow by 10× — which lands every sample on the clamp. **A value
    /// that is persistently saturated is the loudest available symptom of a
    /// wrong scaling guess**, and it was being silently discarded. `FlowScalingCheck`
    /// detects the same error statistically; this catches it per-sample.
    ///
    /// Callers rendering a saturated value must show it as saturated rather
    /// than as a reading.
    public struct Saturation: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let flow = Saturation(rawValue: 1 << 0)
        public static let scaleFlow = Saturation(rawValue: 1 << 1)
        public static let targetPressure = Saturation(rawValue: 1 << 2)
    }

    /// Which fields were clamped when this sample was decoded. Empty is the
    /// normal case. See ``Saturation``.
    public var saturated: Saturation

    /// The ceiling every clamped field shares.
    public static let clampCeiling: Double = 12

    /// What the vendor's tank gauge treats as a full tank (`waterLevel / 400.0`).
    ///
    /// ⚠️ **The vendor's UI divisor, and nothing more. Never measured against
    /// water, and it cannot be settled from the firmware**.
    ///
    /// the firmware — one of the two bank-sync routines — writes register 1424
    /// as a **10-sample rolling mean of a raw ADC channel**:
    /// `bank[0xB20] = sum / count`. The divisor in that line is the *sample
    /// count*, not a scale, and there is no full-scale constant anywhere in the
    /// image. The machine has no opinion about what a full tank reads.
    ///
    /// So every percentage the gauge has ever shown rests on one unverified
    /// number. If the real full-tank reading is 250 or 800, the gauge is wrong
    /// by that ratio — a one-line fix nobody can make without the measurement.
    /// Two readings settle it, and a research note that is not in the public release §3c-bis
    /// takes them while the tank is already being drained for the fault test.
    public static let waterLevelFullScale: Double = 400

    /// ``waterLevel`` as a 0...1 fraction of a full tank.
    public var waterLevelFraction: Double {
        min(max(waterLevel / Self.waterLevelFullScale, 0), 1)
    }

    /// Whether this report carries a warning.
    public var hasWarning: Bool { warningNumber != 0 }

    public init(
        elapsedTime: Double?,
        warningNumber: Int,
        steamTemperature: Double,
        brewTemperature: Double,
        pressure: Double,
        targetPressure: Double,
        pumpedVolumeMl: Double,
        pumpActiveTime: Double,
        scaleWeightWholeGrams: Int,
        weight: Double,
        targetVolumeMl: Double,
        targetWeightGrams: Double,
        flow: Double,
        scaleFlow: Double?,
        waterLevel: Double,
        waterTemperature: Double,
        registers: [UInt16],
        saturated: Saturation = []
    ) {
        self.elapsedTime = elapsedTime
        self.warningNumber = warningNumber
        self.steamTemperature = steamTemperature
        self.brewTemperature = brewTemperature
        self.pressure = pressure
        self.targetPressure = targetPressure
        self.pumpedVolumeMl = pumpedVolumeMl
        self.pumpActiveTime = pumpActiveTime
        self.scaleWeightWholeGrams = scaleWeightWholeGrams
        self.weight = weight
        self.targetVolumeMl = targetVolumeMl
        self.targetWeightGrams = targetWeightGrams
        self.flow = flow
        self.scaleFlow = scaleFlow
        self.waterLevel = waterLevel
        self.waterTemperature = waterTemperature
        self.registers = registers
        self.saturated = saturated
    }
}

// MARK: - Decoder

public enum LitaTelemetryDecoder {

    /// Register quantities the machine answers a `0x057C` read with. 22 is
    /// current firmware; 20 omits the two water registers.
    public static let supportedQuantities = [20, 22]

    /// Decode an already-parsed register vector.
    ///
    /// Registers past the end of `registers` read as `0`, which is what the
    /// vendor app's `_elementAtOrNull` plus its zero-substituting call sites do
    /// on a 20-register read. Any length is accepted for that reason; use
    /// ``decode(frame:flags:)`` when the wire framing should be validated too.
    public static func decode(registers: [UInt16], flags: TelemetryFlags) -> LitaTelemetry {
        func reg(_ index: Int) -> Double {
            index < registers.count ? Double(registers[index]) : 0
        }

        // tTime: divide only on fast-time firmware, then drop a non-positive
        // result. The order matters — the positivity test runs *after* the
        // divide, which is what the reference decoder does.
        let rawTime = flags.isFastTime ? reg(1) / 10 : reg(1)
        let elapsedTime: Double? = rawTime > 0 ? rawTime : nil

        let pressure = reg(6) / 10

        // Every clamp below records itself. The clamped *value* is
        // unchanged — this only adds the fact that clamping happened, which was
        // previously thrown away, making a railed reading indistinguishable
        // from a real one at the ceiling.
        var saturated: LitaTelemetry.Saturation = []
        let ceiling = LitaTelemetry.clampCeiling

        // scaleFlow is left untouched during a clean, so there is no current
        // value to report.
        let rawScaleFlow = reg(19) / 10
        let scaleFlow: Double? =
            flags.isCleaning
            ? nil
            : (flags.hasScale ? min(rawScaleFlow, ceiling) : 0)
        if !flags.isCleaning, flags.hasScale, rawScaleFlow > ceiling {
            saturated.insert(.scaleFlow)
        }

        let rawFlow = flags.isFastSpeed ? reg(18) / 10 : reg(18)
        if rawFlow > ceiling { saturated.insert(.flow) }
        if pressure > ceiling { saturated.insert(.targetPressure) }

        return LitaTelemetry(
            elapsedTime: elapsedTime,
            warningNumber: Int(reg(2)),
            steamTemperature: reg(4) / 10,
            brewTemperature: reg(5) / 10,
            pressure: pressure,
            targetPressure: min(pressure, ceiling),
            pumpedVolumeMl: reg(7),
            pumpActiveTime: reg(13),
            scaleWeightWholeGrams: Int((reg(8) / 10).rounded(.down)),
            weight: flags.hasScale ? reg(11) / 10 : 0,
            targetVolumeMl: reg(9),
            targetWeightGrams: reg(10),
            flow: min(rawFlow, ceiling),
            scaleFlow: scaleFlow,
            waterLevel: reg(20),
            // ⚠️ The ÷10 is ours, not the machine's. the firmware
            // writes register 21 the **same way it writes register 20** — a
            // 10-sample mean of a raw ADC channel, same routine, same tick — and
            // we decode one as raw counts and the other as tenths of a degree.
            //
            // Not changed on a static read: a thermistor channel averaged this
            // way would look exactly like this, and ÷10 for °C is the house
            // scaling everywhere else in this block. It is simply not *supported*
            // by the firmware either. Run 10 §3c-bis reads it against a known
            // water temperature, which answers it for free.
            waterTemperature: reg(21) / 10,
            registers: registers,
            saturated: saturated)
    }

    /// Decode a complete FC03 response frame.
    ///
    /// Framing, CRC and slave address are checked by ``ModbusDecoder`` rather
    /// than re-implemented here, so there is exactly one parser in the codebase.
    ///
    /// - Throws: a `ModbusError` if the frame is malformed, or
    ///   ``ModbusError/invalidQuantity(requested:allowed:)`` if it is a
    ///   well-formed FC03 response that is not a telemetry block. The second
    ///   case matters: the vendor app dispatches on length alone, so *any*
    ///   20- or 22-register read is misread as telemetry there. We
    ///   reject other lengths instead of guessing.
    public static func decode(frame: [UInt8], flags: TelemetryFlags) throws -> LitaTelemetry {
        let response = try ModbusDecoder.parseResponse(frame, expecting: .readHoldingRegisters)
        guard case .holdingRegisters(let registers) = response else {
            throw ModbusError.unexpectedFunctionCode(
                expected: ModbusFunctionCode.readHoldingRegisters.rawValue, actual: frame[1])
        }
        guard supportedQuantities.contains(registers.count) else {
            throw ModbusError.invalidQuantity(requested: registers.count, allowed: 20...22)
        }
        return decode(registers: registers, flags: flags)
    }

    /// Whether a frame *looks* like a telemetry report, cheaply and without
    /// throwing.
    ///
    /// Used by ``LitaSession`` to tell an unsolicited report apart from other
    /// inbound traffic. Deliberately conservative: it is a length-and-shape
    /// test, and it inherits the vendor's ambiguity — a 20- or 22-register read
    /// of some *other* block would pass, and nothing in the frame distinguishes
    /// them — Modbus RTU carries no transaction id.
    ///
    /// So this function is **not** sufficient on its own, and until the plausibility-precondition fix the
    /// comment here claimed a precondition the caller did not actually honour:
    /// `LitaSession.start()` fed it every frame from `replies()`, replies to
    /// our own requests included. `LitaSession.handle(frame:)` now enforces it
    /// — a frame arriving while a request is outstanding is never read as
    /// telemetry — and that guard, not this check, is what makes the ambiguity
    /// safe. Any other caller must enforce the same thing or accept that a
    /// same-shaped read of another block will be misread as a shot in progress.
    public static func isPlausibleReport(frame: [UInt8]) -> Bool {
        guard frame.count >= 5, frame[1] == ModbusFunctionCode.readHoldingRegisters.rawValue
        else { return false }
        let byteCount = Int(frame[2])
        guard byteCount % 2 == 0, frame.count == 3 + byteCount + 2 else { return false }
        return supportedQuantities.contains(byteCount / 2) && CRC16Modbus.isValid(frame: frame)
    }
}


/// A consistency check on the flow scaling, over a whole shot.
///
/// ``TelemetryFlags/isFastSpeed`` decides whether register 18 is divided by 10,
/// it is not readable from the machine, and getting it wrong is a silent 10×
/// error in every flow number we report. The only real-world
/// measurement we have contradicts our default.
///
/// The registers can answer it themselves. Pumped volume (register 7) and
/// pump-active time (register 13) give an average rate that owes nothing to
/// `isFastSpeed`, and a peak below its own average is impossible. So one real
/// shot settles what no amount of static analysis could.
///
/// - Important: this needs the **peak over a shot**, not a single report. A
///   single sample proves nothing: instantaneous flow is legitimately below the
///   running average through the whole tail of a shot, and a check that fired
///   there would be wrong far more often than right. That is why this is not a
///   property on ``LitaTelemetry``.
public enum FlowScalingCheck: Sendable {

    /// The verdict.
    public enum Verdict: Sendable, Equatable {
        /// Not enough of a shot to say anything.
        case insufficientData
        /// The peak is at or above the average, as it must be. Consistent with
        /// the scaling used — though not proof of it, since an over-large
        /// divisor is not detectable this way.
        case consistent
        /// The peak is far below the average, which cannot happen. The reported
        /// flow is scaled down by roughly this factor too much.
        case impossible(peak: Double, average: Double)
    }

    /// Minimum pump-on seconds before the average means anything.
    public static let minimumPumpSeconds: Double = 5

    /// How far below the average the peak must sit before we call it. A 10×
    /// error is the failure being detected; anything nearer is noise between
    /// registers the machine samples independently, and calling that would make
    /// the check untrustworthy in exactly the way that gets a check ignored.
    public static let margin: Double = 5

    /// Check a completed (or in-progress) shot.
    ///
    /// - Parameters:
    ///   - peakFlow: the largest ``LitaTelemetry/flow`` observed, as decoded —
    ///     i.e. already divided if ``TelemetryFlags/isFastSpeed`` was set.
    ///   - pumpedVolumeMl: the latest ``LitaTelemetry/pumpedVolumeMl``.
    ///   - pumpActiveTime: the latest ``LitaTelemetry/pumpActiveTime``.
    public static func verdict(
        peakFlow: Double,
        pumpedVolumeMl: Double,
        pumpActiveTime: Double
    ) -> Verdict {
        guard pumpActiveTime >= minimumPumpSeconds, pumpedVolumeMl > 0, peakFlow > 0 else {
            return .insufficientData
        }
        let average = pumpedVolumeMl / pumpActiveTime
        if peakFlow * margin <= average {
            return .impossible(peak: peakFlow, average: average)
        }
        return .consistent
    }
}
