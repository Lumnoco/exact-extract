import ExactExtractCore
import Testing

@testable import ExactExtractTransport

/// pulled the Modbus server engine out of `SimulatedLitaPeripheral` so
/// the stateful emulator could share it. Most of it is covered transitively by
/// `SimulatedLitaPeripheralTests`, which now runs through this code; what is
/// *new* is the write-reporting contract, and that is what this suite is for.
///
/// Reporting rather than acting is the whole design: a coil write to `0x0096`
/// means "start a shot" to the emulator and "store a bit" to the simulator, and
/// this type must not be the thing that decides which.
@Suite("Modbus register file")
struct ModbusRegisterFileTests {

    @Test("A coil write is applied and reported")
    func reportsCoilWrites() {
        var file = ModbusRegisterFile()
        let outcome = file.respond(to: ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        #expect(outcome.write == .coil(address: LitaCoil.make, on: true))
        #expect(file[coil: LitaCoil.make])
        #expect(outcome.response != nil)

        let stop = file.respond(to: ModbusEncoder.writeCoil(address: LitaCoil.make, on: false))
        #expect(stop.write == .coil(address: LitaCoil.make, on: false))
        #expect(file[coil: LitaCoil.make] == false)
    }


    @Test("An FC03 for more than 64 registers is dropped, not answered")
    func oversizedReadIsDroppedInSilence() throws {
        // The machine's cap is 64, not the protocol's 125, and it fails by
        // returning NOTHING rather than by an exception response (the register-gap survey, then
        // executed against the firmware in the firmware check). Simulating the exception
        // instead would teach a client that its oversized read is a
        // recoverable protocol error, when on the real machine it is silence.
        var file = ModbusRegisterFile()
        for register in 0..<200 { file[register: UInt16(register)] = UInt16(register) }

        let sixtyFour = try ModbusEncoder.readHoldingRegisters(address: 0, quantity: 64)
        #expect(file.respond(to: sixtyFour).response != nil, "64 is legal")

        let sixtyFive = try ModbusEncoder.readHoldingRegisters(address: 0, quantity: 65)
        #expect(file.respond(to: sixtyFive).response == nil, "65 must be silence")
    }

    @Test("The vendor's own 167-register slot read gets nothing back")
    func theVendorsWholeSlotReadIsDropped() throws {
        // `getCraftRegister` in the official app sends
        // `register: 2048, num: 167`. A hardware capture read the slots successfully only
        // because it chunked at 64 by convention.
        var file = ModbusRegisterFile()
        // Built by hand, because OUR encoder will not emit it: 167 is over the
        // protocol's own 125 cap, so `ModbusEncoder` throws first. Two
        // independent reasons this frame never leaves our client — worth
        // knowing, since only one of them is the machine's.
        let wholeSlot = CRC16Modbus.appending(to: [0x01, 0x03, 0x08, 0x00, 0x00, 0xA7])
        #expect(CRC16Modbus.isValid(frame: wholeSlot), "the vendor's frame is well formed")
        #expect(file.respond(to: wholeSlot).response == nil)

        for (address, quantity) in [(2048, 64), (2112, 64), (2176, 39)] {
            let chunk = try ModbusEncoder.readHoldingRegisters(
                address: UInt16(address), quantity: quantity)
            #expect(file.respond(to: chunk).response != nil, "chunk at \(address) must answer")
        }
    }

    @Test("A fixed-width request one byte too long is dropped, not rejected")
    func anOverlongFixedFrameIsDroppedInSilence() throws {
        // FC01/03/05/06 all have an 8-byte frame and each handler opens with
        // `if (param_4 != 8) return;`. Executed on the firmware emulation rather
        // than read: padding a frame to nine bytes AND recomputing its CRC over
        // all nine still gets silence, so this is the length gate and not the
        // CRC check wearing its clothes.
        var file = ModbusRegisterFile()
        for (name, body) in [
            ("FC01", [UInt8](arrayLiteral: 0x01, 0x01, 0x00, 0x96, 0x00, 0x08)),
            ("FC03", [0x01, 0x03, 0x05, 0x7C, 0x00, 0x16]),
            ("FC05", [0x01, 0x05, 0x00, 0x96, 0xFF, 0x00]),
            ("FC06", [0x01, 0x06, 0x01, 0x2C, 0x12, 0x34]),
        ] {
            let honest = CRC16Modbus.appending(to: body)
            #expect(honest.count == 8)
            #expect(file.respond(to: honest).response != nil, "\(name) at 8 bytes must answer")

            let padded = CRC16Modbus.appending(to: body + [0x00])
            #expect(CRC16Modbus.isValid(frame: padded), "\(name) padded frame is well formed")
            #expect(file.respond(to: padded).response == nil, "\(name) at 9 bytes must be silence")
        }
    }

    @Test("An FC10 whose byte count disagrees with its length is dropped")
    func theVendorsShortModeTwoStageFrameIsDropped() throws {
        // `if (byteCount + 9 != frame_length) return;` — the gate that eats the
        // vendor app's own mode-2 stage frame: byteCount 12, length 19,
        // required 21 (then executed in).
        //
        // Our encoder cannot produce a bad one: `ModbusEncoder` derives the
        // byte count from `values.count`. That is precisely why the frames here
        // are built by hand — a gate nothing we send can trip is a gate no test
        // of ours would ever reach, and it is still the reason a curve written
        // the vendor's way does not upload.
        var file = ModbusRegisterFile()

        let honest = CRC16Modbus.appending(
            to: [0x01, 0x10, 0x00, 0x0A, 0x00, 0x02, 0x04, 0x00, 0x01, 0x00, 0x02])
        #expect(honest.count == 13, "byteCount 4 + 9")
        #expect(file.respond(to: honest).response != nil)

        // Same declaration, one byte fewer of payload.
        let short = CRC16Modbus.appending(
            to: [0x01, 0x10, 0x00, 0x0A, 0x00, 0x02, 0x04, 0x00, 0x01, 0x00])
        #expect(CRC16Modbus.isValid(frame: short))
        #expect(file.respond(to: short).response == nil, "a short payload must be silence")
        #expect(file[register: 10] == 1, "and the honest frame's write is all that landed")

        // ...and one byte more.
        let long = CRC16Modbus.appending(
            to: [0x01, 0x10, 0x00, 0x0A, 0x00, 0x02, 0x04, 0x00, 0x01, 0x00, 0x02, 0x00])
        #expect(file.respond(to: long).response == nil, "an overlong payload must be silence too")
    }

    @Test("We are stricter than the machine about a lying quantity field, and say so")
    func aLyingQuantityFieldIsRefusedHereAndAnsweredThere() throws {
        // The negative half of the gate, and a divergence worth writing down
        // rather than smoothing over.
        //
        // The machine compares `byteCount` against the frame length and
        // **nothing else**. A frame declaring three registers while carrying
        // two passes, is applied, and the echo repeats the lie back — executed
        // on the firmware emulation
        // (`test_fc10_never_checks_the_quantity_field_against_the_byte_count`).
        //
        // This responder refuses it, because it parses through the shipping
        // `ModbusDecoder` and that decoder cross-checks the two fields. Sharing
        // one parser with the client is the deliberate design (see the type's
        // own doc), so the cost is that a quirk living *below* the parser
        // cannot be reproduced here.
        //
        // Asserted rather than left implicit so that the divergence is a fact
        // the suite states, not a gap someone later mistakes for fidelity. The
        // practical consequence for a client stands either way: **an FC10 echo
        // cannot confirm how much the machine actually stored**, because the
        // quantity it repeats is the one the request declared, not one the
        // machine derived. `LitaClient.writeRegisters` compares that echo
        // against `chunk.values.count`, which is a real check on the link — the
        // reply came back and matched — but it is not evidence about the
        // registers. Only reading the slot back is.
        var file = ModbusRegisterFile()
        let lying = CRC16Modbus.appending(
            to: [0x01, 0x10, 0x00, 0x0A, 0x00, 0x03, 0x04, 0x00, 0x01, 0x00, 0x02])
        let outcome = file.respond(to: lying)
        let response = try #require(outcome.response, "the length gate passes this frame")
        #expect(response[1] == 0x90, "we answer an exception where the machine echoes")
        #expect(outcome.write == nil, "and nothing lands")
    }

    @Test("The machine quirks can be switched off for a textbook Modbus slave")
    func quirksAreOptional() throws {
        var file = ModbusRegisterFile()
        file.enforcesMachineQuirks = false
        let oversized = try ModbusEncoder.readHoldingRegisters(address: 0, quantity: 100)
        #expect(file.respond(to: oversized).response != nil,
                "with quirks off it should behave like the protocol says")
    }

    @Test("A single-register write is applied and reported")
    func reportsRegisterWrites() throws {
        var file = ModbusRegisterFile()
        let outcome = file.respond(
            to: try ModbusEncoder.writeRegister(address: 0x057C, value: 1))
        #expect(outcome.write == .register(address: 0x057C, value: 1))
        #expect(file[register: 0x057C] == 1)
    }

    @Test("A multiple-register write reports the whole run")
    func reportsMultipleRegisterWrites() throws {
        var file = ModbusRegisterFile()
        let outcome = file.respond(
            to: try ModbusEncoder.writeRegisters(address: 0x01CA, values: [28, 2]))
        #expect(outcome.write == .registers(address: 0x01CA, values: [28, 2]))
        #expect(file[register: 0x01CA] == 28)
        #expect(file[register: 0x01CB] == 2)
    }

    @Test("A read reports no write")
    func readsReportNothing() throws {
        var file = ModbusRegisterFile()
        let outcome = file.respond(to: try LitaCommand.readTelemetry())
        #expect(outcome.write == nil)
        #expect(outcome.response != nil)
    }

    @Test("A bad CRC produces neither a response nor a write")
    func badCRCIsWhollyIgnored() throws {
        var file = ModbusRegisterFile()
        var frame = try ModbusEncoder.writeRegister(address: 0x057C, value: 1)
        frame[frame.count - 1] &+= 1
        let outcome = file.respond(to: frame)
        #expect(outcome.response == nil)
        #expect(outcome.write == nil)
        // And crucially the write did *not* land: a frame we cannot trust the
        // CRC of is a frame whose address field we cannot trust either.
        #expect(file[register: 0x057C] == 0)
    }

    @Test("A frame for another slave is ignored entirely")
    func foreignSlaveIsIgnored() throws {
        var file = ModbusRegisterFile()
        var frame = try ModbusEncoder.writeRegister(address: 0x057C, value: 1)
        frame[0] = 0x02
        frame = CRC16Modbus.appending(to: Array(frame.dropLast(2)))
        let outcome = file.respond(to: frame, slave: 0x01)
        #expect(outcome.response == nil)
        #expect(file[register: 0x057C] == 0)
    }

    @Test("Unwritten addresses read as zero, as a real device does")
    func sparseReadsAreZero() {
        var file = ModbusRegisterFile()
        file[register: 0x0100] = 7
        #expect(file.read(from: 0x00FF, count: 3) == [0, 7, 0])
        #expect(file[coil: 0xABCD] == false)
    }
}
