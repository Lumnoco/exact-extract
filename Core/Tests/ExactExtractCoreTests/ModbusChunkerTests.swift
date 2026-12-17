import Testing

@testable import ExactExtractCore

@Suite("Chunked FC10 writes")
struct ModbusChunkerTests {

    /// A curve segment: 167 registers with distinguishable values, so a
    /// reordered or dropped chunk cannot pass.
    private var curveSegment: [UInt16] {
        (0..<LitaRegister.curveSegmentRegisterCount).map { UInt16($0 &* 7 &+ 1) }
    }

    /// Decode every chunk as a real Modbus frame and stitch the register values
    /// back together, checking each chunk starts where the previous one ended.
    private func reassemble(
        _ chunks: [ModbusRegisterWriteChunk],
        expectedBase: UInt16
    ) throws -> [UInt16] {
        var values: [UInt16] = []
        var nextAddress = expectedBase
        for chunk in chunks {
            guard case .writeRegisters(let address, let decoded) =
                try ModbusDecoder.parseRequest(chunk.frame)
            else {
                Issue.record("chunk was not an FC10 write")
                return values
            }
            #expect(address == nextAddress, "chunks must be contiguous and in order")
            #expect(address == chunk.address, "reported address must match the frame")
            #expect(decoded == chunk.values, "reported values must match the frame")
            values += decoded
            nextAddress = address + UInt16(decoded.count)
        }
        return values
    }

    @Test(
        "A curve segment reassembles exactly, at any MTU",
        arguments: [23, 64, 100, 185, 244, 512])
    func reassemblesAtVariousMTUs(mtu: Int) throws {
        let segment = curveSegment
        let chunks = try ModbusChunker.writeRegisters(
            address: 0x1000, values: segment, attMTU: mtu)

        #expect(!chunks.isEmpty)
        for chunk in chunks {
            #expect(
                chunk.frame.count <= mtu - ModbusChunker.attWriteOverheadBytes,
                "chunk of \(chunk.frame.count) bytes exceeds the MTU budget")
            #expect(CRC16Modbus.isValid(frame: chunk.frame), "every chunk is a valid frame")
        }
        #expect(try reassemble(chunks, expectedBase: 0x1000) == segment)
    }

    @Test("The MTU is a parameter: a bigger MTU means fewer, larger frames")
    func mtuDrivesChunkCount() throws {
        let segment = curveSegment
        let small = try ModbusChunker.writeRegisters(
            address: 0x1000, values: segment, maxPayloadBytes: 20)
        let large = try ModbusChunker.writeRegisters(
            address: 0x1000, values: segment, maxPayloadBytes: 244)
        #expect(small.count > large.count)
        #expect(try reassemble(small, expectedBase: 0x1000) == segment)
        #expect(try reassemble(large, expectedBase: 0x1000) == segment)
    }

    @Test("Registers per frame is (payload - 9) / 2, capped at the Modbus limit")
    func registerBudget() throws {
        #expect(try ModbusChunker.maxRegistersPerFrame(maxPayloadBytes: 11) == 1)
        #expect(try ModbusChunker.maxRegistersPerFrame(maxPayloadBytes: 12) == 1)
        #expect(try ModbusChunker.maxRegistersPerFrame(maxPayloadBytes: 13) == 2)
        #expect(try ModbusChunker.maxRegistersPerFrame(maxPayloadBytes: 20) == 5)
        // Beyond 123 registers FC10 itself is the limit, not the radio.
        #expect(try ModbusChunker.maxRegistersPerFrame(maxPayloadBytes: 10_000) == 123)
    }

    @Test("A payload too small for even one register is rejected")
    func rejectsTinyPayload() {
        #expect(throws: ModbusError.self) {
            try ModbusChunker.maxRegistersPerFrame(maxPayloadBytes: 10)
        }
        #expect(throws: ModbusError.self) {
            try ModbusChunker.writeRegisters(
                address: 0x1000, values: [1, 2, 3], maxPayloadBytes: 0)
        }
        #expect(throws: ModbusError.self) {
            try ModbusChunker.writeRegisters(address: 0x1000, values: [1], attMTU: 3)
        }
    }

    @Test("An empty write is rejected")
    func rejectsEmptyWrite() {
        #expect(throws: ModbusError.self) {
            try ModbusChunker.writeRegisters(
                address: 0x1000, values: [], maxPayloadBytes: 244)
        }
    }

    @Test("A write that would run past the register space is rejected")
    func rejectsOverflow() {
        #expect(throws: ModbusError.self) {
            try ModbusChunker.writeRegisters(
                address: 0xFFF0, values: Array(repeating: 0, count: 32), maxPayloadBytes: 244)
        }
    }

    @Test("A write that fits produces exactly one chunk")
    func singleChunkWhenItFits() throws {
        let values: [UInt16] = [1, 2, 3, 4]
        let chunks = try ModbusChunker.writeRegisters(
            address: 0x1000, values: values, maxPayloadBytes: 244)
        #expect(chunks.count == 1)
        #expect(chunks[0].frame == (try ModbusEncoder.writeRegisters(
            address: 0x1000, values: values)))
    }

    @Test("Chunk addresses advance by register count, not by byte count")
    func addressesAdvanceByRegisters() throws {
        let chunks = try ModbusChunker.writeRegisters(
            address: 0x1000, values: Array(repeating: 0xABCD, count: 10), maxPayloadBytes: 13)
        #expect(chunks.count == 5, "2 registers per frame at 13 payload bytes")
        #expect(chunks.map(\.address) == [0x1000, 0x1002, 0x1004, 0x1006, 0x1008])
    }

    @Test("All four curve segment bases chunk from the documented address")
    func curveSegmentBases() throws {
        let segment = curveSegment
        for index in 1...4 {
            let chunks = try LitaCommand.uploadCurveSegment(
                index, registers: segment, maxPayloadBytes: 244)
            let base = LitaRegister.curveSegmentBases[index - 1]
            #expect(chunks.first?.address == base)
            #expect(try reassemble(chunks, expectedBase: base) == segment)
        }
    }

    @Test("An out-of-range curve segment index is rejected")
    func rejectsBadSegmentIndex() {
        for index in [0, 5, -1] {
            #expect(throws: ModbusError.self) {
                try LitaCommand.uploadCurveSegment(
                    index, registers: [1, 2, 3], maxPayloadBytes: 244)
            }
        }
    }
}
