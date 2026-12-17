import Testing

@testable import ExactExtractCore

/// . The probe had two parsers for one string, and the difference between
/// them is why a claim cannot be settled from anything on disk.
@Suite("Modbus frame list")
struct ModbusFrameListTests {

    /// The bug, stated as a test: a hex parser that filters to hex digits drops
    /// the comma, so two frames become one. That blob is what a polling loop was
    /// sending at the machine.
    @Test("Two comma-separated frames parse as two frames, never one concatenated blob")
    func commaSeparatedFramesStaySeparate() {
        // The real frames from the water-fault capture runsheet, CRCs verified against the
        // golden vectors in tests/vectors — so a frame copied out of this test
        // is a frame that can actually be sent.
        let coils = "0101000001003D9A"
        let register = "010305B900089525"

        let frames = ModbusFrameList.parse("\(coils),\(register)")

        #expect(frames.count == 2)
        #expect(frames[0].count == 8)
        #expect(frames[1].count == 8)
        // The concatenation signature: one frame of both frames' length.
        #expect(!frames.contains { $0.count == 16 })
        // Each still starts its own Modbus transaction — unit 01, then the
        // function code. A blob would have 01 01 … 01 03 inside one frame.
        #expect(frames[0][1] == 0x01, "first frame is not FC01")
        #expect(frames[1][1] == 0x03, "second frame is not FC03")
    }

    @Test("A single frame with no comma is unaffected")
    func singleFrame() {
        #expect(ModbusFrameList.parse("010305B900089525").count == 1)
    }

    @Test("Whitespace inside a frame is ignored, so a pasted frame works")
    func whitespaceTolerated() {
        let spaced = ModbusFrameList.parse("01 03 05 B9 00 08 95 25")
        #expect(spaced == [[0x01, 0x03, 0x05, 0xB9, 0x00, 0x08, 0x95, 0x25]])
    }

    @Test("A trailing comma is not a frame")
    func trailingComma() {
        #expect(ModbusFrameList.parse("010305B900089525,").count == 1)
    }

    /// Reported rather than skipped: a run whose operator believes they sent a
    /// frame they did not is worse than a run that refused to start.
    @Test("An odd number of hex digits is reported as malformed, not silently shortened")
    func oddDigitsReported() {
        let odd = "010305B90008952"
        #expect(ModbusFrameList.parse(odd).isEmpty)
        #expect(ModbusFrameList.malformedSegments(in: odd) == [odd])
        #expect(ModbusFrameList.malformedSegments(in: "010305B900089525").isEmpty)
    }
}
