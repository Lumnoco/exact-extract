/// One FC10 frame's worth of a larger register write.
public struct ModbusRegisterWriteChunk: Sendable, Equatable {
    /// Start address of this chunk — the base address plus everything already sent.
    public let address: UInt16
    /// The register values this chunk carries.
    public let values: [UInt16]
    /// The complete, individually valid RTU frame, CRC included.
    public let frame: [UInt8]
}

/// Splits a large FC10 write into a sequence of individually valid Modbus frames.
///
/// A brew curve segment is 167 registers — 343 bytes as a single FC10 frame,
/// far past any BLE write. Splitting has to happen at the *Modbus* layer, not
/// by slicing one long frame across ATT packets: each chunk is its own frame
/// with its own start address, byte count and CRC, so the machine can accept
/// them independently.
///
/// The size limit is a parameter, not a constant: the ATT MTU is negotiated at
/// connect time and the caller learns it from CoreBluetooth
/// (`maximumWriteValueLength(for:)`).
public enum ModbusChunker {

    /// ATT write overhead: 1 opcode byte + 2 handle bytes. Subtract from a
    /// negotiated ATT MTU to get the usable payload.
    public static let attWriteOverheadBytes = 3

    /// Fixed cost of an FC10 frame around its register data:
    /// slave + FC + address(2) + quantity(2) + byteCount + CRC(2).
    public static let writeRegistersOverheadBytes = 9

    /// How many registers fit in one FC10 frame of at most `maxPayloadBytes`.
    ///
    /// Capped at the Modbus ceiling of 123 registers per FC10 regardless of how
    /// large the MTU is.
    /// - Throws: ``ModbusError/payloadTooSmall(available:minimum:)`` if not even
    ///   one register fits.
    public static func maxRegistersPerFrame(maxPayloadBytes: Int) throws -> Int {
        let minimum = writeRegistersOverheadBytes + 2
        guard maxPayloadBytes >= minimum else {
            throw ModbusError.payloadTooSmall(available: maxPayloadBytes, minimum: minimum)
        }
        let fitting = (maxPayloadBytes - writeRegistersOverheadBytes) / 2
        return min(fitting, ModbusLimits.writeRegistersQuantity.upperBound)
    }

    /// Split `values` into consecutive FC10 chunks, each no larger than
    /// `maxPayloadBytes` on the wire.
    ///
    /// Chunks are returned in ascending address order and must be written in
    /// that order; the caller owns pacing and any per-write acknowledgement.
    ///
    /// ⚠️ **This split is correct as Modbus and unverified against the
    /// firmware**. Every chunk is a valid standalone transaction and
    /// `LitaClient.writeRegisters` checks each echo, so nothing here is
    /// malformed. What nobody has confirmed is that the *Lita* accepts a
    /// 167-register curve slot arriving as several FC10 frames rather than one.
    /// Firmware that validates a recipe on receipt could require a single frame
    /// with `qty == 167` at the slot base and reject fragments — or, worse,
    /// apply a partial write and leave a malformed recipe resident.
    ///
    /// The emulator cannot settle it: `ModbusRegisterFile` accepts any FC10 at
    /// any address, so a round trip through it proves only that we are
    /// self-consistent. Run 06 of a research note that is not in the public release records the
    /// question — count the FC16 frames the vendor app sends for one slot.
    /// Until that capture exists, do not read a green test here as permission
    /// to upload a curve to real hardware.
    public static func writeRegisters(
        address: UInt16,
        values: [UInt16],
        maxPayloadBytes: Int,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) throws -> [ModbusRegisterWriteChunk] {
        guard !values.isEmpty else {
            throw ModbusError.invalidQuantity(
                requested: 0, allowed: ModbusLimits.writeRegistersQuantity)
        }
        guard Int(address) + values.count <= Int(UInt16.max) + 1 else {
            throw ModbusError.addressRangeOverflow(address: address, quantity: values.count)
        }
        let perFrame = try maxRegistersPerFrame(maxPayloadBytes: maxPayloadBytes)

        var chunks: [ModbusRegisterWriteChunk] = []
        chunks.reserveCapacity((values.count + perFrame - 1) / perFrame)
        var offset = 0
        while offset < values.count {
            let slice = Array(values[offset..<min(offset + perFrame, values.count)])
            let chunkAddress = address + UInt16(offset)
            let frame = try ModbusEncoder.writeRegisters(
                address: chunkAddress, values: slice, slave: slave)
            chunks.append(
                ModbusRegisterWriteChunk(address: chunkAddress, values: slice, frame: frame))
            offset += slice.count
        }
        return chunks
    }

    /// Same split, expressed against a negotiated ATT MTU rather than a raw
    /// payload budget.
    public static func writeRegisters(
        address: UInt16,
        values: [UInt16],
        attMTU: Int,
        slave: UInt8 = ModbusLimits.litaSlaveAddress
    ) throws -> [ModbusRegisterWriteChunk] {
        try writeRegisters(
            address: address,
            values: values,
            maxPayloadBytes: attMTU - attWriteOverheadBytes,
            slave: slave)
    }
}
