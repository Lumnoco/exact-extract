import Foundation

/// Parse a hex string such as `"01 05 00 96 FF 00 6C 16"` into bytes.
/// Whitespace is ignored so vectors can be pasted straight from
/// `tests/vectors/telemetry-057c.json` or `docs/`.
func hex(_ string: String) -> [UInt8] {
    let digits = string.filter { !$0.isWhitespace }
    precondition(digits.count % 2 == 0, "hex string must have an even number of digits")
    return stride(from: 0, to: digits.count, by: 2).map { offset in
        let start = digits.index(digits.startIndex, offsetBy: offset)
        let end = digits.index(start, offsetBy: 2)
        guard let byte = UInt8(digits[start..<end], radix: 16) else {
            preconditionFailure("invalid hex digits in \(digits[start..<end])")
        }
        return byte
    }
}

/// Render bytes as spaced uppercase hex, so a failed comparison is readable.
func hexString(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789ABCDEF")
    return bytes.map { byte in
        String([digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
    }.joined(separator: " ")
}

/// Golden frames, quoted verbatim from `tests/vectors/telemetry-057c.json`
///.
///
/// Duplicated here as literals rather than loaded from the JSON on purpose:
/// these are the *contract*. If the vector file changes, these tests should
/// fail loudly and a human should decide whether the machine's protocol really
/// changed — which is exactly what a silent re-read of the file would hide.
enum TelemetryVectors {
    /// `block.request_frames["20"]` — FC03 read of 0x057C, quantity 20.
    static let request20 = "0103057C001484D1"
    /// `block.request_frames["22"]` — FC03 read of 0x057C, quantity 22.
    static let request22 = "0103057C00160510"
    /// `block.enable_reporting_frame` — FC06 write of 1 to 0x057C. The
    /// vendor's engineering-page detection latch, not an "enable reporting"
    /// switch; the app never sends it.
    static let detectionLatchWrite = "0106057C0001891E"

    /// `vectors[qty22_nominal].raw_registers`
    static let nominalRegisters: [UInt16] = [
        0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
        0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
    ]

    /// `vectors[qty22_nominal].frame`
    static let response22 =
        "01032C000001130000000004D203A4005A00140169000000000168000000000000000200030000001500120140039D3978"

    /// `vectors[qty20_nominal].frame`
    static let response20 =
        "010328000001130000000004D203A4005A0014016900000000016800000000000000020003000000150012" + "3027"

    /// `vectors[qty20_cleaning_with_warning].frame` — same block with
    /// `warnNum` (register 2) set to 6.
    static let response20Warning =
        "010328000001130006000004D203A4005A0014016900000000016800000000000000020003000000150012" + "DE27"
}
