import Foundation

/// gzip (RFC 1952) from the system's raw DEFLATE, so the package keeps no
/// dependencies. Apple's `.zlib` algorithm is raw DEFLATE with no
/// header; gzip is that plus a 10-byte header and a CRC-32/length trailer.
/// gzip rather than bare DEFLATE because the Pi's copy should open with
/// standard tools.
enum Gzip {

    enum Failure: Error { case notGzip, corrupt }

    static func compress(_ data: Data) throws -> Data {
        let deflated = try (data as NSData).compressed(using: .zlib) as Data
        var out = Data([0x1f, 0x8b, 0x08, 0, 0, 0, 0, 0, 0, 0xff])
        out.append(deflated)
        appendLittleEndian(crc32(data), to: &out)
        appendLittleEndian(UInt32(truncatingIfNeeded: data.count), to: &out)
        return out
    }

    static func decompress(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
            throw Failure.notGzip
        }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0 {  // FEXTRA
            guard index + 2 <= bytes.count else { throw Failure.corrupt }
            index += 2 + (Int(bytes[index]) | (Int(bytes[index + 1]) << 8))
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {  // FNAME, FCOMMENT
            while index < bytes.count && bytes[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 0x02 != 0 { index += 2 }  // FHCRC
        guard index <= bytes.count - 8 else { throw Failure.corrupt }
        let body = Data(bytes[index..<(bytes.count - 8)])
        let inflated = try (body as NSData).decompressed(using: .zlib) as Data
        let trailer = bytes.count - 8
        let crc = readLittleEndian(bytes, at: trailer)
        guard crc == crc32(inflated) else { throw Failure.corrupt }
        return inflated
    }

    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }

    private static func appendLittleEndian(_ value: UInt32, to data: inout Data) {
        for shift in stride(from: 0, to: 32, by: 8) { data.append(UInt8((value >> shift) & 0xff)) }
    }

    private static func readLittleEndian(_ bytes: [UInt8], at index: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[index + $1]) << (8 * $1) }
    }
}
