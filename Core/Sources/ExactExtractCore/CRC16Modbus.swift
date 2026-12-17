/// CRC-16/MODBUS.
///
/// Parameters (per `docs/04-protocol.md`, confirmed against the vendor app's
/// CRC routine):
///
/// - initial value `0xFFFF`
/// - reflected polynomial `0xA001` (i.e. reversed `0x8005`)
/// - no final XOR, input and output reflected
/// - **appended to the frame little-endian** (low byte first), while every
///   16-bit *value* inside a Modbus frame is big-endian on the wire.
public enum CRC16Modbus {

    /// Compute the CRC over an arbitrary byte sequence.
    public static func compute<Bytes: Sequence>(_ bytes: Bytes) -> UInt16
    where Bytes.Element == UInt8 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if crc & 0x0001 != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    /// The two CRC bytes in wire order: low byte first, then high byte.
    public static func trailer<Bytes: Sequence>(for bytes: Bytes) -> [UInt8]
    where Bytes.Element == UInt8 {
        let crc = compute(bytes)
        return [UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8)]
    }

    /// Return `body` with its little-endian CRC appended — a complete RTU frame.
    public static func appending(to body: [UInt8]) -> [UInt8] {
        body + trailer(for: body)
    }

    /// Check a complete frame (body + 2 CRC bytes).
    ///
    /// Returns `false` for anything shorter than three bytes, which cannot be a
    /// valid frame regardless of its CRC.
    public static func isValid(frame: [UInt8]) -> Bool {
        guard frame.count >= 3 else { return false }
        let body = frame.dropLast(2)
        let expected = compute(body)
        let actual = UInt16(frame[frame.count - 2]) | (UInt16(frame[frame.count - 1]) << 8)
        return expected == actual
    }
}
