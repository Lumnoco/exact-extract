import Foundation

/// A comma-separated list of raw Modbus frames, as `ble-probe --write` takes it.
///
/// This exists because the probe had **two** parsers for one string and they
/// disagreed. `--write` split on the comma and sent each frame in
/// turn; the `--poll` loop handed the same string to a hex parser that filters
/// to hex digits, so the comma was dropped and two 8-byte frames became one
/// 16-byte blob — sent repeatedly, for the whole listen window, at a machine
/// that heats water.
///
/// The cost was not only a malformed frame. It is why the only 256-coil sweep
/// and the only capture containing a water-shortage fault are *separate runs*,
/// and therefore why `LITA-COIL62-CLEARS-ON-FAULT` cannot be settled from
/// anything on disk: the instrument could not read coils and the fault register
/// in one pass, so nobody tried.
///
/// One parser, used by both paths, so they cannot drift again.
public enum ModbusFrameList {

    /// Parse `"0103…,0101…"` into one byte array per frame.
    ///
    /// Empty segments are skipped, so a trailing comma is not a frame. A segment
    /// with an odd number of hex digits yields no frame — the same rule
    /// ``parse(_:)``'s caller already relied on — and is reported by
    /// ``malformedSegments(in:)`` rather than silently becoming a short frame.
    public static func parse(_ string: String) -> [[UInt8]] {
        string.split(separator: ",")
            .map(bytes(of:))
            .filter { !$0.isEmpty }
    }

    /// The segments that are *not* parseable as whole bytes, for a caller that
    /// wants to refuse rather than skip.
    ///
    /// A probe run is evidence, and evidence gathered with a frame the operator
    /// thought they sent and did not is worse than no evidence.
    public static func malformedSegments(in string: String) -> [String] {
        string.split(separator: ",")
            .map(String.init)
            .filter { segment in
                let digits = segment.filter(\.isHexDigit)
                return digits.isEmpty ? !segment.isEmpty : digits.count % 2 != 0
            }
    }

    private static func bytes(of segment: Substring) -> [UInt8] {
        let digits = segment.filter(\.isHexDigit)
        guard digits.count % 2 == 0 else { return [] }
        return stride(from: 0, to: digits.count, by: 2).compactMap { offset in
            let start = digits.index(digits.startIndex, offsetBy: offset)
            let end = digits.index(start, offsetBy: 2)
            return UInt8(digits[start..<end], radix: 16)
        }
    }
}
