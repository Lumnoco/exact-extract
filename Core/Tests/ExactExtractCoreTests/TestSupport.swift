import Testing

@testable import ExactExtractCore

/// Parse a hex string such as `"01 05 00 96 FF 00 6C 16"` into bytes.
/// Whitespace is ignored so test vectors can be pasted straight from
/// `docs/04-protocol.md`.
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

/// Assert a frame matches its documented hex vector, reporting both sides in
/// hex rather than as arrays of decimal integers.
func expectFrame(
    _ actual: [UInt8],
    _ expected: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let expectedBytes = hex(expected)
    #expect(
        actual == expectedBytes,
        "expected \(hexString(expectedBytes)), got \(hexString(actual))",
        sourceLocation: sourceLocation)
}
