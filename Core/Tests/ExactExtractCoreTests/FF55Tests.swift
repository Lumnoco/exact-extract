import Testing

@testable import ExactExtractCore

/// The FF55 side-channel codec, pinned to `tests/vectors/ff55-frames.json`.
///
/// Frames are transcribed verbatim from that file, the same way
/// `TelemetryVectors` transcribes the Modbus ones: a Swift test that generated
/// its own expectations would only prove the codec agrees with itself.
@Suite("FF55 side-channel frames")
struct FF55Tests {

    // MARK: - Golden frames

    /// `get_request_on` — our own static analysis.
    static let getRequestOn: [UInt8] = [0xFF, 0x55, 0xFF, 0xFF, 0x83, 0x00, 0x01, 0x01, 0xD8]
    /// `get_request_off`.
    static let getRequestOff: [UInt8] = [0xFF, 0x55, 0xFF, 0xFF, 0x83, 0x00, 0x01, 0x00, 0xD7]
    /// `modbus_activity_ping` — captured live by a third party.
    static let activityPing: [UInt8] = [0xFF, 0x55, 0xFF, 0xFF, 0x9A, 0x00, 0x01, 0x01, 0xEF]
    /// `heartbeat_accessory` — captured live by a third party.
    static let heartbeat: [UInt8] = [
        0xFF, 0x55, 0x02, 0x59, 0x20, 0x00, 0x0C,
        0x00, 0x36, 0x00, 0x03, 0x00, 0x11, 0x02, 0x58, 0x00, 0x0B, 0x03, 0x84,
        0x12,
    ]
    /// `grinder_settings_push` — captured live by a third party.
    static let grinderPush: [UInt8] = [
        0xFF, 0x55, 0x02, 0x59, 0x20, 0x00, 0x0A,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x4C, 0x02, 0x37,
        0x5F,
    ]

    // MARK: - Round trips

    @Test("Every golden frame decodes")
    func decodesGoldenFrames() throws {
        let onFrame = try FF55.decode(Self.getRequestOn)
        #expect(onFrame.knownStanding == .module)
        #expect(onFrame.knownCommand == .getRequest)
        #expect(onFrame.payload == [0x01])

        let ping = try FF55.decode(Self.activityPing)
        #expect(ping.knownCommand == .linkModeFlags)

        let beat = try FF55.decode(Self.heartbeat)
        #expect(beat.knownStanding == .accessory)
        #expect(beat.knownCommand == .accessoryData)
        #expect(beat.payload.count == 12)
        #expect(beat.isAccessoryHeartbeat)
    }

    @Test("Encoding a decoded frame reproduces the bytes exactly")
    func roundTripsByteForByte() throws {
        for frame in [
            Self.getRequestOn, Self.getRequestOff, Self.activityPing,
            Self.heartbeat, Self.grinderPush,
        ] {
            #expect(FF55.encode(try FF55.decode(frame)) == frame)
        }
    }

    // MARK: - The framing claims worth pinning

    @Test("Both third-party 'variants' are the same framing with a different standing")
    func variantsAreOneFraming() throws {
        // a third-party reading describes `FF55FFFF<op>…` and
        // `FF55 02 59 20 00 <len>…` as two distinct framings with hard-coded
        // prefixes. They differ only in the standing field, and the second's
        // "fixed header" contains a command byte (0x20) that the grinder link-register map already
        // named from the vendor app as the grinder push. A parser built around
        // two literal prefixes rejects any third standing value.
        let ping = try FF55.decode(Self.activityPing)
        let beat = try FF55.decode(Self.heartbeat)
        #expect(ping.standing == 0xFFFF)
        #expect(beat.standing == 0x0259)
        #expect(beat.command == FF55.Command.accessoryData.rawValue)
    }

    @Test("The length field counts payload bytes, excluding the checksum")
    func lengthExcludesChecksum() throws {
        // The competing claim is that it includes the checksum. The heartbeat
        // settles it: it declares 0x0C, is 20 bytes long, and 20 - 7 header - 1
        // checksum = 12.
        #expect(Self.heartbeat[6] == 0x0C)
        #expect(Self.heartbeat.count == 20)
        #expect(try FF55.decode(Self.heartbeat).payload.count == 12)
    }

    @Test("A payload of 256 bytes or more needs the second length byte")
    func lengthIsSixteenBit() throws {
        // Every frame captured so far has a payload under 256 bytes, which is
        // exactly why a 1-byte length preceded by a constant 0x00 fits them all
        // and why the two readings cannot be told apart from captures alone.
        // They diverge here.
        let frame = FF55.Frame(
            standing: .module, command: .setName, payload: [UInt8](repeating: 0x41, count: 300))
        let bytes = FF55.encode(frame)
        #expect(bytes[5] == 0x01)  // high byte carries 300 >> 8
        #expect(bytes[6] == 0x2C)
        #expect(try FF55.decode(bytes) == frame)
    }

    @Test("The checksum skips the leading FF, and matches the sum-plus-one derivation")
    func checksumDefinition() {
        // We sum from the 0x55 onward. A third party derived it as
        // (sum of the whole frame + 1) mod 256 from live fixtures. Those are
        // the same function, because 0xFF + 1 ≡ 0 (mod 256) — and the fact that
        // two independent derivations agree, on frames neither of us produced,
        // is the strongest evidence this family has.
        for frame in [Self.activityPing, Self.heartbeat, Self.grinderPush] {
            let ours = FF55.checksum(frame[1..<(frame.count - 1)])
            let theirs = UInt8(
                truncatingIfNeeded: frame.dropLast().reduce(0) { $0 + Int($1) } + 1)
            #expect(ours == frame[frame.count - 1])
            #expect(theirs == frame[frame.count - 1])
        }
    }

    // MARK: - Rejection

    @Test("A frame shorter than the minimum is rejected")
    func rejectsShortFrame() {
        #expect(throws: FF55.Error.frameTooShort(minimum: 8, actual: 4)) {
            try FF55.decode([0xFF, 0x55, 0xFF, 0xFF])
        }
    }

    @Test("A Modbus frame is not mistaken for an FF55 frame")
    func rejectsModbus() {
        // `01 05 00 96 FF 00 6C 16` — start a shot. Eight bytes, so it passes
        // the length gate and has to be rejected on magic. This is the frame
        // that must never be misrouted in either direction.
        #expect(throws: FF55.Error.badMagic([0x01, 0x05])) {
            try FF55.decode(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        }
        #expect(!FF55.hasMagic(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true)))
    }

    @Test("A declared length that disagrees with the bytes present is rejected")
    func rejectsLengthMismatch() {
        var frame = Self.heartbeat
        frame[6] = 0x0B
        #expect(throws: FF55.Error.lengthMismatch(declared: 11, available: 12)) {
            try FF55.decode(frame)
        }
    }

    @Test("A flipped bit fails the checksum rather than decoding as another command")
    func rejectsBadChecksum() {
        var frame = Self.heartbeat
        frame[8] ^= 0x01
        #expect(throws: (any Error).self) { try FF55.decode(frame) }
    }

    @Test("An unknown command decodes without being named")
    func unknownCommandStillDecodes() throws {
        // A frame we cannot name is still a well-formed frame. Refusing to
        // decode it would hide traffic from a capture, which is the opposite of
        // what the event channel is for.
        let frame = FF55.Frame(standing: 0xFFFF, command: 0x37, payload: [0x09])
        let decoded = try FF55.decode(FF55.encode(frame))
        #expect(decoded.knownCommand == nil)
        #expect(decoded.command == 0x37)
    }
}
