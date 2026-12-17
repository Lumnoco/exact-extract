/// Codec for the Bookoo Themis / Themis Ultra scale.
///
/// Layout from `docs/11-peripherals.md` §3, which was **validated against real
/// hardware** on 2026-08-31: a live `BOOKOO_SC_U 123456` decoded
/// coherently and the checksum held on every sampled frame. So unlike the Lita
/// side of this project, this is a confirmed protocol rather than an inferred
/// one.
///
/// The scale is a separate device with a separate protocol — nothing here is
/// Modbus. It shares only the ``PeripheralLink`` transport underneath, which is
/// the point of that seam.

// MARK: - Checksum

public enum BookooChecksum {
    /// XOR of every byte before the trailer. Verified 5/5 on captured frames.
    public static func compute(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        bytes.reduce(0, ^)
    }

    /// Whether a complete frame's trailing byte matches its body.
    public static func isValid(frame: [UInt8]) -> Bool {
        guard frame.count >= 2 else { return false }
        return compute(frame[0..<(frame.count - 1)]) == frame[frame.count - 1]
    }

    /// Append the trailer to a command body.
    public static func appending(to body: [UInt8]) -> [UInt8] {
        body + [compute(body[0...])]
    }
}

// MARK: - Errors

public enum BookooError: Error, Sendable, Equatable {
    case frameTooShort(expected: Int, actual: Int)
    case checksumMismatch(expected: UInt8, actual: UInt8)
    case unexpectedHeader([UInt8])
    /// A sign byte that was neither ASCII `+` nor `-`.
    case invalidSign(UInt8)
    case unsupportedLength(Int)
}

// MARK: - Weight notification

/// A decoded `03 0B` weight frame.
public struct BookooWeightReport: Sendable, Equatable {

    public enum Unit: Sendable, Equatable {
        case grams
        case ounces
        /// Anything outside the documented `01`/`02`. Preserved rather than
        /// defaulted, because silently calling an unknown unit "grams" is how a
        /// brew-by-weight target ends up wrong by a factor of 28.
        case unknown(UInt8)
    }

    /// The scale's own timer. Zero when it is not running.
    public var elapsed: Duration
    public var unit: Unit
    /// Signed weight in ``unit``.
    public var weight: Double
    /// Signed flow rate, g/s.
    public var flowRate: Double
    /// Battery charge, 0...100.
    public var batteryPercent: Int
    /// Auto-off timeout.
    public var standby: Duration
    /// Buzzer level, 0 = mute, 0...5.
    public var buzzerLevel: Int
    public var flowSmoothing: Bool
    /// The frame this was decoded from, kept for the same reason the Lita
    /// telemetry keeps its registers: byte 19 is documented as `00` and we have
    /// only ever seen `00`, so a capture showing otherwise is evidence.
    public var raw: [UInt8]

    public init(
        elapsed: Duration, unit: Unit, weight: Double, flowRate: Double,
        batteryPercent: Int, standby: Duration, buzzerLevel: Int,
        flowSmoothing: Bool, raw: [UInt8]
    ) {
        self.elapsed = elapsed
        self.unit = unit
        self.weight = weight
        self.flowRate = flowRate
        self.batteryPercent = batteryPercent
        self.standby = standby
        self.buzzerLevel = buzzerLevel
        self.flowSmoothing = flowSmoothing
        self.raw = raw
    }

    /// Elapsed time in seconds, for charting alongside the machine's own clock.
    public var elapsedSeconds: Double {
        Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
    }

    public var isTimerRunning: Bool { elapsed > .zero }
}

/// The mode the scale is currently in (byte 2 of a `03 0E`).
///
/// Confirmed 2026-09-02 by switching the scale and re-reading, with the mode
/// known before each run rather than assumed after it:
///
/// | scale shows | byte 2 |
/// | -- | -- |
/// | Weighing | `0x00` |
/// | Ratio | `0x02` |
///
/// The index matches the bit position in ``BookooModeSet``, which is itself
/// confirmed — so ``flowRate`` at `0x01` is the only assignment consistent with
/// both, and it is the one value here **inferred rather than observed**. It is
/// named anyway because the alternative is a hole in the middle of a
/// three-value enum, but the distinction is recorded rather than smoothed over.
///
/// This also retires a small mystery: the unsolicited `03 0E` in the vendor-app
/// capture carried `0x00` and looked like an unexplained state change. The
/// scale was in weighing mode.
public enum BookooMode: Sendable, Equatable {
    case weighing
    /// Inferred from the mask's bit order, never observed directly.
    case flowRate
    case ratio
    /// Any other value, preserved rather than defaulted.
    case other(UInt8)

    init(rawValue: UInt8) {
        switch rawValue {
        case 0x00: self = .weighing
        case 0x01: self = .flowRate
        case 0x02: self = .ratio
        default: self = .other(rawValue)
        }
    }

    public var rawValue: UInt8 {
        switch self {
        case .weighing: 0x00
        case .flowRate: 0x01
        case .ratio: 0x02
        case .other(let raw): raw
        }
    }
}

/// Which of the scale's three modes the vendor app has enabled.
///
/// A bitmask in byte 3 of a `03 0E`. Confirmed by watching it move against
/// changes made in the app:
///
/// | value | bits | enabled |
/// | -- | -- | -- |
/// | `0x05` | `101` | Weighing + Ratio |
/// | `0x04` | `100` | Ratio only |
/// | `0x07` | `111` | all three |
///
/// Three observations, each matching a state the owner independently described,
/// and the third was a stated prediction before the run rather than a reading
/// made afterwards.
public struct BookooModeSet: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let weighing = BookooModeSet(rawValue: 1 << 0)
    public static let flowRate = BookooModeSet(rawValue: 1 << 1)
    public static let ratio = BookooModeSet(rawValue: 1 << 2)
}

/// What ends an automatic-mode shot (command `0x0B`).
///
/// The vendor app offers three choices — *flow rate of 0*, *remove all items*,
/// *remove the filter* — while Bookoo's `protocols.md` documents only two
/// values, `00` "the liquid flow stopping" and `01` "the container being
/// removed".
///
/// ⚠️ **Which app option `01` is remains unknown.** "Remove all items" and
/// "remove the filter" are both plausible readings of "the container being
/// removed", and picking one would be a coin flip recorded as a fact. So the
/// two documented values keep the documentation's own wording, and anything
/// else is carried as ``other(_:)`` rather than being squeezed into a name.
public enum BookooAutoStopCondition: Sendable, Equatable {
    /// `00` — documented as "the liquid flow stopping".
    case flowStops
    /// `01` — documented as "the container being removed". Which of the app's
    /// two removal options this is has **not** been established.
    case containerRemoved
    /// Any other value. The third app option presumably lives here; its
    /// encoding has never been observed on the wire.
    case other(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .flowStops: 0x00
        case .containerRemoved: 0x01
        case .other(let raw): raw
        }
    }
}

/// Auto-mode state from a `03 0D` event.
public enum BookooAutoState: Sendable, Equatable {
    case stopped
    case started
    case ready
    case exitReady
    case exitDone
    case unknown(UInt8)

    init(rawValue: UInt8) {
        switch rawValue {
        case 0x00: self = .stopped
        case 0x01: self = .started
        case 0x02: self = .ready
        case 0x03: self = .exitReady
        case 0x04: self = .exitDone
        default: self = .unknown(rawValue)
        }
    }
}

/// The numbers the scale computes for itself when an auto-mode shot settles.
///
/// Byte offsets are from Bookoo's own `bookoo_ultra_scale/protocols.md`, which
/// specifies them in full.
///
/// 🚨 **NEVER OBSERVED. This is the only decode in this file with no captured
/// frame behind it.** Bookoo specify it, we implement what they specify, and
/// across every capture we hold — including a vendor-app session where the
/// weight ranged over 1288 g — **not one `03 0D` has ever arrived**. Auto mode
/// evidently needs something we have not done; the scale being in flow-rate
/// mode and receiving a pour is not enough.
///
/// So do not build on this without a capture. Bookoo's document has already
/// been incomplete twice (the buzzer range, and two end conditions where the
/// app offers three), and a spec-only decode of a frame nobody has seen is a
/// hypothesis with types attached. `RecordedShot` must keep deriving its own
/// numbers from the weight stream, which is confirmed, rather than waiting for
/// a settlement that may never come.
///
/// ⚠️ This type also exists because we said for weeks that those offsets did not
/// exist. The old comment on ``BookooMessage/autoMode(state:raw:)`` read *"docs/11
/// describes the settlement payload but gives no byte offsets for it"* — and
/// `docs/11` is **our own summary** of the very file that specifies them. We
/// cited the summary, found it lacking, and never reopened the source we
/// already had on disk. **When a doc says a thing is unknown, check whether it
/// means unknown or merely unsummarised.**
public struct BookooSettlement: Sendable, Equatable {
    /// The scale's timer at settlement.
    public var elapsed: Duration
    /// Signed final weight, grams.
    public var weight: Double
    /// Signed, and **the scale will not say which quantity this is.**
    ///
    /// Bookoo specify it as "Average flow rate **or** ratio result × 100" — one
    /// field carrying either, presumably chosen by the mode the scale is in,
    /// which nothing in the frame reports. Deliberately *not* resolved into
    /// `averageFlow` or `ratio` here: guessing would be a fifty-fifty bet
    /// producing a plausible number under the wrong name, and this is exactly
    /// the class of error that made `pumpedVolumeMl` masquerade as yield
    ///.
    ///
    /// `RecordedShot.brewRatio` stays the source of truth for ratio regardless.
    public var flowOrRatioResult: Double

    public var elapsedSeconds: Double {
        Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
    }
}

/// Anything the scale can send us.
public enum BookooMessage: Sendable, Equatable {
    case weight(BookooWeightReport)
    /// `03 0D` — an auto-mode event, and on settlement the numbers with it.
    ///
    /// `settlement` is `nil` for a frame whose payload is all zeroes, which is
    /// what the non-settling states send. Optional rather than zero-filled: a
    /// 0.00 g final weight is a claim about a shot, and "this event carries no
    /// settlement" is a different statement from "the shot yielded nothing".
    case autoMode(state: BookooAutoState, settlement: BookooSettlement?, raw: [UInt8])
    /// `03 0F` powder weight. Sign plus grams ×100.
    case powderWeight(grams: Double, raw: [UInt8])
    /// `03 0C` — the scale's serial number, as ASCII.
    ///
    /// The reply to command `0x0A`. Captured from the vendor app on 2026-09-02
    /// as `03 0C 01 90` + `"SN0000a0aaa0a0"` + `00` + checksum, and it is the
    /// one frame in this family whose meaning is not in doubt — the payload is
    /// legible ASCII.
    ///
    /// ⚠️ It arrives on **`FF12`**, the characteristic we write to, not on the
    /// notify characteristic. See the note on ``BookooDecoder``.
    case deviceSerial(serial: String, raw: [UInt8])
    /// `03 10` — the dose the scale is holding, in grams.
    ///
    /// The reply to command `0x14`, arriving on **`FF12`**. This is a
    /// *readback* of the value ``BookooCommand/setDoseWeight(grams:)`` sets,
    /// which makes it the only way to ask the scale what it currently believes
    /// rather than telling it.
    ///
    /// Confirmed by changing it: with the dose at 18 g the frame read
    /// `…00 07 08…` (1800), and after `setDoseWeight(20.0)` the same query
    /// returned `…00 07 D0…` (2000), **one byte different plus the checksum**.
    /// A static observation could only ever have suggested this; the change is
    /// what pins both the meaning and the offset.
    ///
    /// - Note: grams ×100, matching ``powderWeight`` and *not* the ×10 the
    ///   command writes. Commands write ×10, replies report ×100 — an
    ///   asymmetry now confirmed on both reply types.
    case doseSetting(grams: Double, raw: [UInt8])
    /// `03 0E` — which modes are enabled, and which one is current.
    ///
    /// The reply to command `0x0F`, on `FF12`, and also pushed unsolicited.
    ///
    /// Both fields are confirmed against the scale, by changing them in the
    /// vendor app and on the device and re-reading — `enabledModes` across
    /// three distinct masks, `current` across two modes.
    ///
    /// Bytes 4 and 5 (`01 01` in everything seen) are carried in `raw` only.
    /// Candidates from the app's settings screen, none tested: the auto-mode
    /// flow-vs-ratio choice, the end condition, flow smoothing, anti-mistouch.
    case modeConfiguration(current: BookooMode, enabledModes: BookooModeSet, raw: [UInt8])
    /// A well-formed frame with a header we do not model.
    ///
    /// Not an error — firmware adds message types across versions, and refusing
    /// to talk to a newer scale would be worse than ignoring one message. The
    /// raw bytes are carried so a later capture can resolve one without a
    /// re-run, which is exactly how `03 0C`, `03 0E` and `03 10` were decoded.
    case unrecognised([UInt8])
}

// MARK: - Decoder

public enum BookooDecoder {

    public static let weightFrameLength = 20
    static let weightHeader: [UInt8] = [0x03, 0x0B]
    static let autoModeHeader: [UInt8] = [0x03, 0x0D]
    static let powderHeader: [UInt8] = [0x03, 0x0F]
    static let serialHeader: [UInt8] = [0x03, 0x0C]
    static let doseSettingHeader: [UInt8] = [0x03, 0x10]
    static let modeConfigurationHeader: [UInt8] = [0x03, 0x0E]

    /// Bytes 2–3 of a `03 0C` frame, before the ASCII begins.
    ///
    /// `01 90` in the one capture we have. Skipped rather than decoded: two
    /// bytes from a single observation are not enough to name, and guessing
    /// would put a field in the model that nothing verified.
    static let serialPrefixLength = 2

    /// Decode any inbound notification.
    ///
    /// - Throws: ``BookooError`` for a malformed or corrupt frame. A frame with
    ///   a header we do not model is **not** an error — it decodes as
    ///   ``BookooMessage/unrecognised(_:)``, because the scale's firmware adds
    ///   message types across versions and refusing to talk to a newer scale
    ///   would be worse than ignoring one message.
    public static func decode(_ frame: [UInt8]) throws -> BookooMessage {
        guard frame.count >= 3 else {
            throw BookooError.frameTooShort(expected: 3, actual: frame.count)
        }
        guard BookooChecksum.isValid(frame: frame) else {
            throw BookooError.checksumMismatch(
                expected: BookooChecksum.compute(frame[0..<(frame.count - 1)]),
                actual: frame[frame.count - 1])
        }

        switch Array(frame.prefix(2)) {
        case weightHeader:
            return .weight(try decodeWeight(frame))
        case autoModeHeader:
            return .autoMode(
                state: BookooAutoState(rawValue: frame[2]),
                settlement: try decodeSettlement(frame),
                raw: frame)
        case powderHeader:
            // Same sign-then-u24 shape as the weight field in `03 0B`.
            guard frame.count >= 7 else {
                throw BookooError.frameTooShort(expected: 7, actual: frame.count)
            }
            let sign = try signMultiplier(frame[2])
            let raw = UInt32(frame[3]) << 16 | UInt32(frame[4]) << 8 | UInt32(frame[5])
            return .powderWeight(grams: sign * Double(raw) / 100, raw: frame)
        case serialHeader:
            // Printable ASCII between the two-byte prefix and the checksum,
            // stopping at the first NUL — the captured frame is zero-padded to
            // 20 bytes and a serial that carried the padding into a `String`
            // would compare unequal to the same serial read anywhere else.
            let body = frame.dropFirst(2 + serialPrefixLength).dropLast()
            let text = body.prefix { $0 != 0x00 }
            guard !text.isEmpty, text.allSatisfy({ (0x20...0x7E).contains($0) }) else {
                // A `03 0C` whose payload is not text is not a serial number,
                // whatever the header says. Better unrecognised than a String
                // built out of arbitrary bytes.
                return .unrecognised(frame)
            }
            return .deviceSerial(
                serial: String(decoding: text, as: UTF8.self), raw: frame)
        case modeConfigurationHeader:
            guard frame.count >= 4 else {
                throw BookooError.frameTooShort(expected: 4, actual: frame.count)
            }
            return .modeConfiguration(
                current: BookooMode(rawValue: frame[2]),
                enabledModes: BookooModeSet(rawValue: frame[3]),
                raw: frame)
        case doseSettingHeader:
            guard frame.count >= 10 else {
                throw BookooError.frameTooShort(expected: 10, actual: frame.count)
            }
            // Bytes 2–5 are `01 02 00 02` in every frame seen, at two
            // different doses. Unknown, and left alone rather than guessed at.
            //
            // The dose is a u24 at byte 6. Reading it as a u16 at byte 7 fits
            // the evidence identically — byte 6 could only go non-zero at
            // 655.36 g, past what the scale weighs — so the two readings agree
            // for every dose that can exist and the choice is arbitrary. u24
            // matches the shape `powderWeight` already uses for the same
            // quantity.
            let raw = UInt32(frame[6]) << 16 | UInt32(frame[7]) << 8 | UInt32(frame[8])
            return .doseSetting(grams: Double(raw) / 100, raw: frame)
        default:
            return .unrecognised(frame)
        }
    }

    /// The settlement numbers on a `03 0D`, or `nil` if it carries none.
    ///
    /// Byte offsets from Bookoo's `protocols.md`: milliseconds `u24` at 3,
    /// weight sign at 6 with grams ×100 `u24` at 7, result sign at 10 with the
    /// flow-or-ratio `u16` ×100 at 11.
    ///
    /// A short frame returns `nil` rather than throwing. The auto-mode events
    /// that are not settlements are the common case, our own
    /// `SimulatedBookooScale.emitAutoMode` emits a six-byte frame, and a
    /// decoder that rejected those would turn "no settlement here" into an
    /// error on the ordinary path.
    static func decodeSettlement(_ frame: [UInt8]) throws -> BookooSettlement? {
        guard frame.count >= 13 else { return nil }
        // An all-zero payload is a state change with nothing settled. Reading
        // it as 0 ms / 0.00 g would put a fabricated shot into the archive.
        guard frame[3...12].contains(where: { $0 != 0 }) else { return nil }

        let milliseconds = UInt32(frame[3]) << 16 | UInt32(frame[4]) << 8 | UInt32(frame[5])
        let weightSign = try signMultiplier(frame[6])
        let weightRaw = UInt32(frame[7]) << 16 | UInt32(frame[8]) << 8 | UInt32(frame[9])
        let resultSign = try signMultiplier(frame[10])
        let resultRaw = UInt16(frame[11]) << 8 | UInt16(frame[12])

        return BookooSettlement(
            elapsed: .milliseconds(Int(milliseconds)),
            weight: weightSign * Double(weightRaw) / 100,
            flowOrRatioResult: resultSign * Double(resultRaw) / 100)
    }

    /// Decode a `03 0B` weight frame.
    public static func decodeWeight(_ frame: [UInt8]) throws -> BookooWeightReport {
        guard frame.count == weightFrameLength else {
            throw BookooError.unsupportedLength(frame.count)
        }
        guard Array(frame.prefix(2)) == weightHeader else {
            throw BookooError.unexpectedHeader(Array(frame.prefix(2)))
        }

        // Byte numbering in docs/11 §3 is 1-based; these indices are 0-based.
        let milliseconds = UInt32(frame[2]) << 16 | UInt32(frame[3]) << 8 | UInt32(frame[4])
        let unit: BookooWeightReport.Unit =
            switch frame[5] {
            case 0x01: .grams
            case 0x02: .ounces
            default: .unknown(frame[5])
            }
        let weightSign = try signMultiplier(frame[6])
        let weightRaw = UInt32(frame[7]) << 16 | UInt32(frame[8]) << 8 | UInt32(frame[9])
        let flowSign = try signMultiplier(frame[10])
        let flowRaw = UInt16(frame[11]) << 8 | UInt16(frame[12])
        let standbyTenths = UInt16(frame[14]) << 8 | UInt16(frame[15])

        return BookooWeightReport(
            elapsed: .milliseconds(Int(milliseconds)),
            unit: unit,
            weight: weightSign * Double(weightRaw) / 100,
            flowRate: flowSign * Double(flowRaw) / 100,
            batteryPercent: Int(frame[13]),
            // Documented as "min ×10", i.e. tenths of a minute.
            standby: .seconds(Double(standbyTenths) * 6),
            buzzerLevel: Int(frame[16]),
            flowSmoothing: frame[17] != 0,
            raw: frame)
    }

    /// The sign bytes are **ASCII** `+` (`0x2B`) and `-` (`0x2D`), not a 0/1
    /// flag. Confirmed on hardware in the CoreBluetooth hardware validation. A decoder that treats these as a
    /// boolean reads every weight as positive, which is why this rejects
    /// anything else rather than guessing.
    static func signMultiplier(_ byte: UInt8) throws -> Double {
        switch byte {
        case 0x2B: 1
        case 0x2D: -1
        default: throw BookooError.invalidSign(byte)
        }
    }
}

// MARK: - Commands

/// Commands the scale accepts, as `03 0A <cmd> <d2> <d3> <xor>`.
public enum BookooCommand: Sendable, Equatable {
    /// Ignored while the scale is in auto mode.
    case tare
    /// `0` mutes.
    case setBuzzer(level: Int)
    /// Auto-off, 5...30 minutes.
    case setAutoOffMinutes(Int)
    /// Start the clock.
    ///
    /// - Warning: a **no-op against an already-running timer** — the clock
    ///   continues unbroken rather than restarting. Use ``tareAndStartTimer``
    ///   at shot start, which re-zeros unconditionally.
    case startTimer
    case stopTimer
    /// Zero the clock.
    ///
    /// - Warning: **silently ignored while the timer is running.** Measured on
    ///   a Themis Ultra: sent mid-run, the clock kept climbing for 780 ms with
    ///   no error and no acknowledgement. The required sequence is
    ///   ``stopTimer`` then ``resetTimer`` — stopped, it zeroes in ~210 ms.
    ///   Nothing on the wire distinguishes "ignored" from "applied", so a
    ///   caller that wants certainty must watch the clock (docs/11).
    case resetTimer
    /// The recommended way to begin a shot — and, measured on a Themis Ultra,
    /// the *only* timer command that is unconditional: whatever state the clock
    /// is in, it ends up running from zero. Sent against a timer already at
    /// 35.8 s it restarted at 0.0 s in ~240 ms.
    ///
    /// Prefer this over ``startTimer`` at shot start. ``startTimer`` on an
    /// already-running clock is a **no-op** — it does not re-zero — so if
    /// anything started the timer beforehand the shot would be recorded against
    /// a clock that was already counting. The re-zero also produces the
    /// backwards jump `ShotRecorder` uses to begin a new series.
    ///
    /// Tare and start the timer together,
    /// so the two cannot drift apart.
    case tareAndStartTimer
    case setFlowSmoothing(Bool)
    /// Weight mode only.
    case calibrate
    /// What ends an automatic-mode shot.
    ///
    /// ⚠️ **Was a `Bool` until 2026-09-02, and that was wrong.** Bookoo's
    /// `protocols.md` documents `00`/`01` only, so a two-valued type looked
    /// right — but the vendor app offers **three** end conditions: *flow rate
    /// of 0*, *remove all items*, and *remove the filter*. A `Bool` cannot say
    /// the third, and worse, it made the question stop being asked.
    ///
    /// This is trap #2 in this project, the same shape as `BLEDeviceProfile`
    /// carrying one notify UUID for a device with two: **when a finding is
    /// richer than the type that stores it, change the type.**
    case setAutoStopCondition(BookooAutoStopCondition)
    /// Tell the scale the input dose, so its own display can show a brew ratio.
    ///
    /// The one command on this device that answers: a `03 0F` powder frame
    /// arrives on `FF11` in ~190 ms **echoing the value applied**, and powder
    /// frames are never spontaneous. That makes it the only place in the whole
    /// peripheral surface where confirmation is free — see ``ScaleDoseTracker``,
    /// which is what consumes the echo.
    ///
    /// - Warning: the wire carries grams ×10, so the value the scale applies is
    ///   this one **quantised to 0.1 g**. Compare the echo against
    ///   ``BookooCommand/quantisedDoseGrams(_:)``, never against the number you
    ///   asked for, or a request of 18.04 g reads as a mismatch against a scale
    ///   that did exactly what it was told.
    ///
    /// - Note: firmware ≥ V3.2.4 beta / V4.0.0. An older scale is expected to
    ///   ignore it silently, and the **absence** of the echo is the only way we
    ///   would find that out.
    case setDoseWeight(grams: Double)
    /// Firmware ≥ V4.0.0. Refused by the scale while charging.
    case shutdown

    var code: UInt8 {
        switch self {
        case .tare: 0x01
        case .setBuzzer: 0x02
        case .setAutoOffMinutes: 0x03
        case .startTimer: 0x04
        case .stopTimer: 0x05
        case .resetTimer: 0x06
        case .tareAndStartTimer: 0x07
        case .setFlowSmoothing: 0x08
        case .calibrate: 0x09
        case .setAutoStopCondition: 0x0B
        case .setDoseWeight: 0x0D
        case .shutdown: 0x15
        }
    }

    /// The two data bytes. Clamped where the documented range is known — these
    /// are the scale's own limits, and sending outside them is asking for
    /// undefined behaviour from a device we cannot inspect.
    var data: (UInt8, UInt8) {
        switch self {
        case .setBuzzer(let level):
            return (0, UInt8(clamping: min(max(level, 0), 5)))
        case .setAutoOffMinutes(let minutes):
            return (0, UInt8(clamping: min(max(minutes, 5), 30)))
        case .setFlowSmoothing(let on):
            return (on ? 1 : 0, 0)
        case .setAutoStopCondition(let condition):
            // Not clamped. The documented values are 00 and 01, but the vendor
            // app offers a third condition whose encoding we have never seen —
            // so clamping to 0...1 would make the one value worth discovering
            // impossible to send.
            return (condition.rawValue, 0)
        case .setDoseWeight(let grams):
            // grams ×10, big-endian across both data bytes.
            let scaled = Self.scaledDose(grams)
            return (UInt8(truncatingIfNeeded: scaled >> 8), UInt8(truncatingIfNeeded: scaled))
        case .tare, .startTimer, .stopTimer, .resetTimer, .tareAndStartTimer,
            .calibrate, .shutdown:
            return (0, 0)
        }
    }

    /// The dose the scale will actually hold, given a requested one.
    ///
    /// ``setDoseWeight`` puts grams ×10 on the wire, so 0.1 g is the finest
    /// distinction the scale can be told about and anything finer is rounded
    /// away before it leaves us. Exposed because the echo has to be compared
    /// against *this*, not against the request: without it a caller asking for
    /// 18.04 g would see 18.00 g come back and report a scale that had in fact
    /// obeyed exactly.
    ///
    /// Negatives clamp to zero, matching the encoder — a negative dose is not a
    /// quantity the frame can express.
    public static func quantisedDoseGrams(_ grams: Double) -> Double {
        Double(scaledDose(grams)) / 10
    }

    /// Grams ×10, as the two data bytes carry it.
    ///
    /// The single source of the rounding, shared by the encoder and by
    /// ``quantisedDoseGrams(_:)``. Two copies of this arithmetic that drifted
    /// apart would make every echo compare against a value we never sent, and
    /// the symptom would be a permanent mismatch warning on a scale doing
    /// nothing wrong.
    static func scaledDose(_ grams: Double) -> UInt16 {
        UInt16(clamping: Int((max(grams, 0) * 10).rounded()))
    }

    /// The complete frame, checksum included.
    public var frame: [UInt8] {
        let (d2, d3) = data
        return BookooChecksum.appending(to: [0x03, 0x0A, code, d2, d3])
    }
}
