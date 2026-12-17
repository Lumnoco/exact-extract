import Testing

@testable import ExactExtractCore

/// Frames captured from a real `BOOKOO_SC_U 123456` on 2026-08-31 via
/// `tools/ble-probe.sh`, transcribed verbatim.
///
/// These are the strongest fixtures in the project: unlike the Lita vectors,
/// which were constructed from static analysis, these bytes came off hardware.
private enum Captured {
    /// Idle scale, 0.70 g resting on the pan, flow settling negative.
    static let idleNegativeFlow =
        "03 0B 00 00 00 01 2B 00 00 46 2D 00 03 50 00 96 02 00 00 8E"
    /// Same, flow settling positive.
    static let idlePositiveFlow =
        "03 0B 00 00 00 01 2B 00 00 46 2B 00 02 50 00 96 02 00 00 89"
    /// Flow exactly zero.
    static let idleZeroFlow =
        "03 0B 00 00 00 01 2B 00 00 46 2B 00 00 50 00 96 02 00 00 8B"
}

@Suite("Bookoo codec")
struct BookooCodecTests {

    // MARK: Captured frames

    @Test("A captured frame decodes to the values observed on the scale")
    func decodesCapturedFrame() throws {
        let report = try BookooDecoder.decodeWeight(hex(Captured.idleNegativeFlow))

        #expect(report.unit == .grams)
        #expect(report.weight == 0.70)
        #expect(report.flowRate == -0.03)
        #expect(report.batteryPercent == 80)
        #expect(report.buzzerLevel == 2)
        #expect(!report.flowSmoothing)
        #expect(!report.isTimerRunning)
        #expect(report.standby == .seconds(900))  // 150 tenths of a minute = 15 min
    }

    @Test("The sign byte is ASCII, so a negative flow really reads negative")
    func signIsASCII() throws {
        let negative = try BookooDecoder.decodeWeight(hex(Captured.idleNegativeFlow))
        let positive = try BookooDecoder.decodeWeight(hex(Captured.idlePositiveFlow))
        let zero = try BookooDecoder.decodeWeight(hex(Captured.idleZeroFlow))

        // 0x2D is '-', 0x2B is '+'. A decoder treating byte 11 as a boolean
        // reads every one of these as positive — which is exactly the bug this
        // pins, and the weight stays identical across all three so the only
        // thing that moved is the flow sign.
        #expect(negative.flowRate < 0)
        #expect(positive.flowRate > 0)
        #expect(zero.flowRate == 0)
        #expect(negative.weight == positive.weight)
    }

    @Test("Every captured frame's checksum validates")
    func capturedChecksums() {
        for frame in [
            Captured.idleNegativeFlow, Captured.idlePositiveFlow, Captured.idleZeroFlow,
        ] {
            #expect(BookooChecksum.isValid(frame: hex(frame)))
        }
    }

    // MARK: Decoding rules

    @Test("A negative weight decodes as negative")
    func negativeWeight() throws {
        // Same frame with the weight sign flipped to '-' and the checksum
        // recomputed, so this is a legal frame rather than a corrupt one.
        var frame = hex(Captured.idleZeroFlow)
        frame[6] = 0x2D
        frame[19] = BookooChecksum.compute(frame[0..<19])

        let report = try BookooDecoder.decodeWeight(frame)
        #expect(report.weight == -0.70)
    }

    @Test("A running timer is reported in milliseconds")
    func timerDecoding() throws {
        var frame = hex(Captured.idleZeroFlow)
        // 27.5 s = 27500 ms = 0x006B6C
        frame[2] = 0x00
        frame[3] = 0x6B
        frame[4] = 0x6C
        frame[19] = BookooChecksum.compute(frame[0..<19])

        let report = try BookooDecoder.decodeWeight(frame)
        #expect(report.isTimerRunning)
        #expect(abs(report.elapsedSeconds - 27.5) < 1e-9)
    }

    @Test("An unknown unit is preserved, not defaulted to grams")
    func unknownUnitPreserved() throws {
        var frame = hex(Captured.idleZeroFlow)
        frame[5] = 0x09
        frame[19] = BookooChecksum.compute(frame[0..<19])

        // Calling an unrecognised unit "grams" is how a brew-by-weight target
        // ends up wrong by a factor of 28.
        #expect(try BookooDecoder.decodeWeight(frame).unit == .unknown(0x09))
    }

    @Test("A corrupt frame is rejected rather than decoded into plausible numbers")
    func rejectsBadChecksum() {
        var frame = hex(Captured.idleZeroFlow)
        frame[8] ^= 0xFF

        #expect(throws: BookooError.self) { try BookooDecoder.decode(frame) }
        #expect(!BookooChecksum.isValid(frame: frame))
    }

    @Test("A bad sign byte is rejected rather than assumed positive")
    func rejectsBadSign() {
        var frame = hex(Captured.idleZeroFlow)
        frame[6] = 0x01  // a 0/1 flag, which is what the wrong reading expects
        frame[19] = BookooChecksum.compute(frame[0..<19])

        #expect(throws: BookooError.invalidSign(0x01)) {
            try BookooDecoder.decodeWeight(frame)
        }
    }

    @Test("A short frame is rejected by length, not read out of bounds")
    func rejectsShortFrame() {
        let short = BookooChecksum.appending(to: [0x03, 0x0B, 0x00])
        #expect(throws: BookooError.self) { try BookooDecoder.decodeWeight(short) }
    }

    // MARK: Message dispatch

    @Test("A weight frame dispatches as a weight message")
    func dispatchWeight() throws {
        guard case .weight = try BookooDecoder.decode(hex(Captured.idleZeroFlow)) else {
            Issue.record("expected a weight message")
            return
        }
    }

    @Test("Auto-mode states decode; the settlement payload is left raw")
    func dispatchAutoMode() throws {
        let expected: [(UInt8, BookooAutoState)] = [
            (0x00, .stopped), (0x01, .started), (0x02, .ready),
            (0x03, .exitReady), (0x04, .exitDone), (0x77, .unknown(0x77)),
        ]
        for (byte, state) in expected {
            let frame = BookooChecksum.appending(to: [0x03, 0x0D, byte, 0, 0, 0])
            guard case .autoMode(let decoded, let settlement, let raw) = try BookooDecoder.decode(frame) else {
                Issue.record("expected an auto-mode message")
                return
            }
            #expect(decoded == state)
            // A six-byte state-change frame carries no settlement.
            #expect(settlement == nil)
            #expect(raw == frame)
        }
    }

    @Test("An auto-mode settlement decodes weight, time and the result field")
    func decodesSettlement() throws {
        // 🚨 SYNTHETIC. Every other fixture in this file came off hardware;
        // this one is constructed from Bookoo's spec, because no capture has
        // ever contained a 03 0D — not ours, and not the vendor app's own
        // sessions. So this test pins our reading of the documentation, and
        // nothing more. It cannot fail in a way that tells us the device
        // disagrees, which is exactly what makes it the weakest test here.
        //
        // Built from Bookoo's own protocols.md, which specifies every offset:
        // ms u24 at 3, weight sign at 6 + grams×100 u24 at 7, result sign at
        // 10 + result×100 u16 at 11.
        //   27.5 s = 27500 = 0x006B6C ; 36.20 g = 3620 = 0x000E24 ; 2.01 = 201
        var frame: [UInt8] = [
            0x03, 0x0D, 0x04,
            0x00, 0x6B, 0x6C,
            0x2B, 0x00, 0x0E, 0x24,
            0x2B, 0x00, 0xC9,
        ]
        frame.append(contentsOf: [UInt8](repeating: 0, count: 6))
        let complete = BookooChecksum.appending(to: frame)

        guard case .autoMode(let state, let settlement, _) =
            try BookooDecoder.decode(complete)
        else {
            Issue.record("expected an auto-mode message")
            return
        }
        #expect(state == .exitDone)
        #expect(settlement?.weight == 36.20)
        #expect(settlement?.flowOrRatioResult == 2.01)
        #expect(abs((settlement?.elapsedSeconds ?? 0) - 27.5) < 1e-9)
    }

    @Test("An all-zero payload settles nothing, rather than settling zero")
    func emptyPayloadIsNotAZeroShot() throws {
        // The distinction that matters: "this event carries no settlement" is
        // a different statement from "the shot yielded 0.00 g in 0.0 s", and
        // only one of them is a claim about a shot.
        var frame: [UInt8] = [0x03, 0x0D, 0x02]
        frame.append(contentsOf: [UInt8](repeating: 0, count: 16))
        let complete = BookooChecksum.appending(to: frame)

        guard case .autoMode(let state, let settlement, _) =
            try BookooDecoder.decode(complete)
        else {
            Issue.record("expected an auto-mode message")
            return
        }
        #expect(state == .ready)
        #expect(settlement == nil)
    }

    @Test("A negative settlement weight stays negative")
    func settlementSignIsHonoured() throws {
        var frame: [UInt8] = [
            0x03, 0x0D, 0x04, 0x00, 0x00, 0x01,
            0x2D, 0x00, 0x0E, 0x24,
            0x2D, 0x00, 0xC9,
        ]
        frame.append(contentsOf: [UInt8](repeating: 0, count: 6))

        guard case .autoMode(_, let settlement, _) =
            try BookooDecoder.decode(BookooChecksum.appending(to: frame))
        else {
            Issue.record("expected an auto-mode message")
            return
        }
        #expect(settlement?.weight == -36.20)
        #expect(settlement?.flowOrRatioResult == -2.01)
    }

    @Test("Powder weight decodes sign plus grams ×100")
    func dispatchPowderWeight() throws {
        // 18.5 g = 1850 = 0x00073A
        let frame = BookooChecksum.appending(to: [0x03, 0x0F, 0x2B, 0x00, 0x07, 0x3A])
        guard case .powderWeight(let grams, _) = try BookooDecoder.decode(frame) else {
            Issue.record("expected a powder-weight message")
            return
        }
        #expect(grams == 18.5)
    }

    // MARK: The FF12 reply family
    //
    // Every frame below is real: captured from the vendor app driving the
    // owner's Themis Ultra, 2026-09-02, on the characteristic we *write* to.
    // We had recorded that FF12 never notifies — it does, in reply to commands
    // we do not send.

    /// `03 0C`, the reply to command `0x0A`. Captured, with the serial swapped for a
    /// same-length placeholder whose XOR checksum is unchanged.
    static let capturedSerialFrame: [UInt8] = [
        0x03, 0x0C, 0x01, 0x90,
        0x53, 0x4E, 0x30, 0x30, 0x30, 0x30, 0x61, 0x30,
        0x61, 0x61, 0x61, 0x30, 0x61, 0x30, 0x00, 0xD2,
    ]

    @Test("The captured serial frame's checksum validates")
    func capturedSerialChecksum() {
        // If this fails, the bytes were transcribed wrong and everything else
        // in this section is testing a fiction.
        #expect(BookooChecksum.isValid(frame: Self.capturedSerialFrame))
    }

    @Test("A 03 0C frame decodes to the scale's serial number")
    func decodesDeviceSerial() throws {
        guard case .deviceSerial(let serial, let raw) =
            try BookooDecoder.decode(Self.capturedSerialFrame)
        else {
            Issue.record("expected a device-serial message")
            return
        }
        #expect(serial == "SN0000a0aaa0a0")
        #expect(raw == Self.capturedSerialFrame)
    }

    @Test("The zero padding is not carried into the serial string")
    func serialStopsAtTheFirstNul() throws {
        // The frame is padded to 20 bytes. A serial that dragged the padding
        // along would compare unequal to the same serial read anywhere else,
        // and the failure would only show up wherever it was matched.
        guard case .deviceSerial(let serial, _) =
            try BookooDecoder.decode(Self.capturedSerialFrame)
        else {
            Issue.record("expected a device-serial message")
            return
        }
        #expect(!serial.contains("\0"))
        #expect(serial.count == 14)
    }

    @Test("A 03 0C carrying non-text is unrecognised, not a serial")
    func nonTextSerialIsRejected() throws {
        // The header alone does not make a payload a serial number. Building a
        // String out of arbitrary bytes would produce a plausible-looking
        // identifier from a frame we had misread.
        let frame = BookooChecksum.appending(to: [0x03, 0x0C, 0x01, 0x90, 0xFF, 0xFE])
        guard case .unrecognised = try BookooDecoder.decode(frame) else {
            Issue.record("expected an unrecognised message")
            return
        }
    }

    /// The same `0x14` query answered at two different doses, 2026-09-02.
    ///
    /// This pair is the whole proof. Either frame alone is a number that
    /// happens to match a dose; the pair is a field that *moved when the dose
    /// moved*, which is what pins the meaning and the offset together.
    static let capturedDoseSettingReplies: [(Double, [UInt8])] = [
        (18.0, [0x03, 0x10, 0x01, 0x02, 0x00, 0x02, 0x00, 0x07, 0x08, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x1D]),
        (20.0, [0x03, 0x10, 0x01, 0x02, 0x00, 0x02, 0x00, 0x07, 0xD0, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xC5]),
    ]

    @Test("A 03 10 reply decodes to the dose the scale is holding")
    func decodesDoseSetting() throws {
        for (grams, frame) in Self.capturedDoseSettingReplies {
            #expect(BookooChecksum.isValid(frame: frame))
            guard case .doseSetting(let read, let raw) = try BookooDecoder.decode(frame) else {
                Issue.record("expected a dose-setting message for \(grams) g")
                continue
            }
            #expect(read == grams)
            #expect(raw == frame)
        }
    }

    @Test("Exactly one payload byte separates the two doses")
    func onlyTheDoseByteMoved() {
        // Guards the offset rather than the value. 1800 and 2000 differ only
        // in their low byte, so if the field were ever re-read from somewhere
        // else in the frame this pair would stop being evidence — and this
        // test would stop passing.
        let (_, at18) = Self.capturedDoseSettingReplies[0]
        let (_, at20) = Self.capturedDoseSettingReplies[1]

        let differing = zip(at18, at20).enumerated().filter { $0.element.0 != $0.element.1 }

        // Byte 8 is the dose's low byte; byte 19 is the checksum following it.
        #expect(differing.map(\.offset) == [8, 19])
    }

    @Test("The dose readback is ×100, unlike the ×10 the command writes")
    func doseReadbackScaleDiffersFromTheCommand() throws {
        // The asymmetry that would otherwise be a 10x bug waiting to happen:
        // setDoseWeight(20) puts 200 on the wire, and the readback answers
        // 2000. Same quantity, two scales, one round trip.
        let command = BookooCommand.setDoseWeight(grams: 20.0).frame
        #expect(UInt16(command[3]) << 8 | UInt16(command[4]) == 200)

        let (_, reply) = Self.capturedDoseSettingReplies[1]
        #expect(UInt32(reply[6]) << 16 | UInt32(reply[7]) << 8 | UInt32(reply[8]) == 2000)

        guard case .doseSetting(let grams, _) = try BookooDecoder.decode(reply) else {
            Issue.record("expected a dose-setting message")
            return
        }
        #expect(grams == 20.0)
    }

    /// Every `03 0E` seen, with the mode set the owner independently reported.
    ///
    /// `(frame, enabled modes)`. Three distinct masks across four real frames —
    /// and `0x07` was a **stated prediction** before the run that produced it,
    /// not a reading explained afterwards.
    static let capturedModeFrames: [([UInt8], BookooModeSet)] = [
        // Vendor app, 15:58 — Weighing + Ratio enabled.
        ([0x03, 0x0E, 0x02, 0x05, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0A],
         [.weighing, .ratio]),
        // The same, pushed unsolicited 9.7 s after the last write, byte 2 = 00.
        ([0x03, 0x0E, 0x00, 0x05, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08],
         [.weighing, .ratio]),
        // Ratio only — the owner had disabled the others.
        ([0x03, 0x0E, 0x02, 0x04, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0B],
         [.ratio]),
        // All three re-enabled in the app.
        ([0x03, 0x0E, 0x02, 0x07, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x08],
         [.weighing, .flowRate, .ratio]),
        // The decisive one: the owner put the scale into WEIGHING mode and said
        // so before the run, then this came back. Byte 2 went 0x02 -> 0x00
        // while the mask held at 0x07, so the two fields moved independently
        // and neither reading is explaining the other.
        ([0x03, 0x0E, 0x00, 0x07, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0A],
         [.weighing, .flowRate, .ratio]),
    ]

    @Test("Every captured 03 0E decodes to the mode set the owner had enabled")
    func decodesEnabledModes() throws {
        for (frame, expected) in Self.capturedModeFrames {
            #expect(BookooChecksum.isValid(frame: frame))
            guard case .modeConfiguration(_, let enabled, let raw) =
                try BookooDecoder.decode(frame)
            else {
                Issue.record("expected a mode-configuration message")
                continue
            }
            #expect(enabled == expected)
            #expect(raw == frame)
        }
    }

    @Test("The mode set is a mask, so enabling one mode sets exactly one bit")
    func modeSetIsABitmask() {
        // 0x04 -> 0x07 is the observed transition: ratio only, then all three.
        // If these were an enum of whole values rather than a mask, that would
        // be two unrelated numbers instead of two bits appearing.
        #expect(BookooModeSet(rawValue: 0x04) == [.ratio])
        #expect(BookooModeSet(rawValue: 0x05) == [.weighing, .ratio])
        #expect(BookooModeSet(rawValue: 0x07) == [.weighing, .flowRate, .ratio])
        #expect(BookooModeSet(rawValue: 0x07).subtracting([.ratio]) == [.weighing, .flowRate])
    }

    @Test("An unknown mode bit is preserved rather than dropped")
    func unknownModeBitSurvives() throws {
        // The scale has three modes today. A firmware that added a fourth would
        // set a bit we do not name, and losing it would make the frame read as
        // fewer modes than are actually enabled.
        var frame: [UInt8] = [0x03, 0x0E, 0x02, 0x0F, 0x01, 0x01]
        frame.append(contentsOf: [UInt8](repeating: 0, count: 13))
        let complete = BookooChecksum.appending(to: frame)

        guard case .modeConfiguration(_, let enabled, _) =
            try BookooDecoder.decode(complete)
        else {
            Issue.record("expected a mode-configuration message")
            return
        }
        #expect(enabled.rawValue == 0x0F)
        #expect(enabled.contains(.ratio))
    }

    @Test("Byte 2 is the mode the scale is in, confirmed by switching it")
    func decodesCurrentMode() throws {
        // Two runs with the scale's mode known BEFORE each, not inferred after:
        // ratio -> 0x02, weighing -> 0x00. The second was a stated prediction.
        //
        // 0x00 also retires the "unexplained" unsolicited frame in the vendor
        // capture — the scale was simply in weighing mode.
        // Deliberately the frames whose mode was KNOWN before the run, not the
        // spontaneous one whose mode was reconstructed afterwards.
        let (inRatio, _) = Self.capturedModeFrames[3]
        let (inWeighing, _) = Self.capturedModeFrames[4]

        guard case .modeConfiguration(let ratio, _, _) = try BookooDecoder.decode(inRatio),
            case .modeConfiguration(let weighing, _, _) = try BookooDecoder.decode(inWeighing)
        else {
            Issue.record("expected mode-configuration messages")
            return
        }
        #expect(ratio == .ratio)
        #expect(weighing == .weighing)
    }

    @Test("An unknown mode value is preserved rather than defaulted")
    func unknownModeIsPreserved() throws {
        // Defaulting an unrecognised mode to `.weighing` would report the scale
        // as being in a mode it is not in, which is worse than admitting we do
        // not know.
        var frame: [UInt8] = [0x03, 0x0E, 0x09, 0x07, 0x01, 0x01]
        frame.append(contentsOf: [UInt8](repeating: 0, count: 13))

        guard case .modeConfiguration(let current, _, _) =
            try BookooDecoder.decode(BookooChecksum.appending(to: frame))
        else {
            Issue.record("expected a mode-configuration message")
            return
        }
        #expect(current == .other(0x09))
        #expect(current.rawValue == 0x09)
    }

    @Test("The mode index matches its bit position in the enabled mask")
    func modeIndexMatchesMaskBit() {
        // The relationship that makes flowRate = 0x01 the only assignment
        // consistent with both halves of the frame. If a future capture broke
        // it, this is where that shows up rather than in a silent mis-decode.
        #expect(BookooMode.weighing.rawValue == 0)
        #expect(BookooModeSet.weighing.rawValue == 1 << 0)
        #expect(BookooMode.flowRate.rawValue == 1)
        #expect(BookooModeSet.flowRate.rawValue == 1 << 1)
        #expect(BookooMode.ratio.rawValue == 2)
        #expect(BookooModeSet.ratio.rawValue == 1 << 2)
    }

    /// The vendor app setting four different doses, captured 2026-09-02.
    ///
    /// `(requested grams, command frame, echo frame)`. These bytes were
    /// produced by the **vendor's** app, not ours — the strongest evidence
    /// available short of a spec, because nothing about them was generated by
    /// the code they are testing.
    static let capturedDoseExchanges: [(Double, [UInt8], [UInt8])] = [
        (20.0, [0x03, 0x0A, 0x0D, 0x00, 0xC8, 0xCC],
         [0x03, 0x0F, 0x2B, 0x00, 0x07, 0xD0, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0]),
        (22.0, [0x03, 0x0A, 0x0D, 0x00, 0xDC, 0xD8],
         [0x03, 0x0F, 0x2B, 0x00, 0x08, 0x98, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xB7]),
        (24.0, [0x03, 0x0A, 0x0D, 0x00, 0xF0, 0xF4],
         [0x03, 0x0F, 0x2B, 0x00, 0x09, 0x60, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x4E]),
        (18.0, [0x03, 0x0A, 0x0D, 0x00, 0xB4, 0xB0],
         [0x03, 0x0F, 0x2B, 0x00, 0x07, 0x08, 0x00, 0x00, 0x00, 0x00,
          0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x28]),
    ]

    @Test("Our setDoseWeight frames are byte-identical to the vendor app's")
    func doseCommandsMatchTheVendorApp() {
        // Four doses, four exact matches. Until this capture the ×10 encoding
        // rested on our own reading of the app plus one echo we
        // provoked ourselves; now it rests on the vendor app's bytes.
        for (grams, command, _) in Self.capturedDoseExchanges {
            #expect(BookooCommand.setDoseWeight(grams: grams).frame == command)
        }
    }

    @Test("The vendor app's dose echoes decode to the doses it asked for")
    func doseEchoesDecodeToTheRequestedValue() throws {
        // The round trip that matters for ScaleDoseTracker: what we would send
        // and what the scale sends back are two different scales — ×10 out,
        // ×100 in — and this is the pairing that proves both at once.
        for (grams, _, echo) in Self.capturedDoseExchanges {
            guard case .powderWeight(let echoed, _) = try BookooDecoder.decode(echo) else {
                Issue.record("expected a powder-weight message for \(grams) g")
                continue
            }
            #expect(echoed == grams)
        }
    }

    @Test("Every captured dose exchange has a valid checksum in both directions")
    func doseExchangeChecksums() {
        // If these fail the bytes were transcribed wrong and the two tests
        // above are asserting against a fiction.
        for (_, command, echo) in Self.capturedDoseExchanges {
            #expect(BookooChecksum.isValid(frame: command))
            #expect(BookooChecksum.isValid(frame: echo))
        }
    }

    @Test("An unmodelled header is ignored, not treated as an error")
    func unrecognisedHeaderIsNotAnError() throws {
        // Firmware adds message types across versions; refusing to talk to a
        // newer scale would be worse than ignoring one message.
        let frame = BookooChecksum.appending(to: [0x03, 0xEE, 0x01, 0x02])
        guard case .unrecognised(let raw) = try BookooDecoder.decode(frame) else {
            Issue.record("expected an unrecognised message")
            return
        }
        #expect(raw == frame)
    }

    // MARK: Commands

    @Test("Commands are six bytes with a valid checksum")
    func commandShape() {
        let commands: [BookooCommand] = [
            .tare, .startTimer, .stopTimer, .resetTimer, .tareAndStartTimer,
            .calibrate, .shutdown, .setBuzzer(level: 3), .setAutoOffMinutes(10),
            .setFlowSmoothing(true), .setAutoStopCondition(.containerRemoved),
            .setDoseWeight(grams: 18),
        ]
        for command in commands {
            let frame = command.frame
            #expect(frame.count == 6)
            #expect(Array(frame.prefix(2)) == [0x03, 0x0A])
            #expect(BookooChecksum.isValid(frame: frame))
        }
    }

    @Test("Tare-and-start is command 07, the recommended shot opener")
    func tareAndStartFrame() {
        // Tare and timer-start together, so the two cannot drift apart.
        expectFrame(BookooCommand.tareAndStartTimer.frame, "03 0A 07 00 00 0E")
    }

    @Test("Plain tare is command 01")
    func tareFrame() {
        expectFrame(BookooCommand.tare.frame, "03 0A 01 00 00 08")
    }

    @Test("Dose weight encodes grams ×10, big-endian")
    func doseWeightEncoding() {
        // 18.5 g -> 185 -> 0x00B9
        let frame = BookooCommand.setDoseWeight(grams: 18.5).frame
        #expect(frame[3] == 0x00)
        #expect(frame[4] == 0xB9)
    }

    @Test("Documented ranges are clamped rather than sent through")
    func rangesAreClamped() {
        // These are the scale's own limits. Sending outside them asks for
        // undefined behaviour from a device we cannot inspect.
        #expect(BookooCommand.setBuzzer(level: 99).frame[4] == 5)
        #expect(BookooCommand.setBuzzer(level: -3).frame[4] == 0)
        #expect(BookooCommand.setAutoOffMinutes(1).frame[4] == 5)
        #expect(BookooCommand.setAutoOffMinutes(600).frame[4] == 30)
        #expect(BookooCommand.setDoseWeight(grams: -5).frame[4] == 0)
    }

    @Test("Command round-trips: what we build validates as what we would accept")
    func commandsSelfValidate() {
        for command in [BookooCommand.tare, .shutdown, .setDoseWeight(grams: 21.3)] {
            #expect(BookooChecksum.isValid(frame: command.frame))
        }
    }
}
