import ExactExtractCore
import Testing

@testable import ExactExtractTransport

/// The response builder is the server half of the codec. Its contract is simply
/// that `ModbusDecoder` — the shipping client parser — accepts everything it
/// produces and reads back what went in.
@Suite("Modbus response building")
struct ModbusResponseBuilderTests {

    @Test("A register response round-trips through the decoder")
    func registersRoundTrip() throws {
        let values: [UInt16] = [0, 275, 65535, 1234]
        let frame = ModbusResponseBuilder.holdingRegisters(values)
        #expect(try ModbusDecoder.parseResponse(frame) == .holdingRegisters(values))
    }

    @Test("The telemetry block builds the exact golden frame")
    func telemetryGoldenFrame() {
        let frame = ModbusResponseBuilder.holdingRegisters(TelemetryVectors.nominalRegisters)
        #expect(
            frame == hex(TelemetryVectors.response22),
            "expected \(TelemetryVectors.response22), got \(hexString(frame))")
    }

    @Test("Coils pack LSB-first and round-trip with the padding trimmed")
    func coilsRoundTrip() throws {
        let coils = [true, false, false, true, false, false, false]
        let frame = ModbusResponseBuilder.coils(coils)
        // Seven coils fit in one byte: bits 0 and 3 set = 0x09.
        #expect(frame[2] == 1)
        #expect(frame[3] == 0b0000_1001)
        #expect(
            try ModbusDecoder.parseResponse(frame, expecting: .readCoils, coilCount: 7)
                == .coils(coils))
    }

    @Test("Nine coils spill into a second byte")
    func coilsAcrossTwoBytes() throws {
        let coils = [false, false, false, false, false, false, false, false, true]
        let frame = ModbusResponseBuilder.coils(coils)
        #expect(frame[2] == 2)
        #expect(frame[3] == 0)
        #expect(frame[4] == 1)
        #expect(
            try ModbusDecoder.parseResponse(frame, expecting: .readCoils, coilCount: 9)
                == .coils(coils))
    }

    @Test("An FC05 echo is byte-identical to the request that caused it")
    func coilEchoMatchesRequest() {
        for on in [true, false] {
            let request = ModbusEncoder.writeCoil(address: 0x0096, on: on)
            let echo = ModbusResponseBuilder.coilWriteEcho(address: 0x0096, on: on)
            #expect(echo == request)
        }
    }

    @Test("An FC06 echo is byte-identical to the request that caused it")
    func registerEchoMatchesRequest() {
        let request = ModbusEncoder.writeRegister(address: 0x057C, value: 1)
        let echo = ModbusResponseBuilder.registerWriteEcho(address: 0x057C, value: 1)
        #expect(echo == request)
        #expect(echo == hex(TelemetryVectors.detectionLatchWrite))
    }

    @Test("An FC10 echo carries address and quantity only")
    func multiRegisterEcho() throws {
        let echo = ModbusResponseBuilder.multipleRegisterWriteEcho(address: 0x0800, quantity: 167)
        #expect(echo.count == 8)
        #expect(
            try ModbusDecoder.parseResponse(echo, expecting: .writeMultipleRegisters)
                == .registersWritten(address: 0x0800, quantity: 167))
    }

    @Test("An exception response sets bit 7 of the function code")
    func exceptionFrame() {
        let frame = ModbusResponseBuilder.exception(
            function: .readHoldingRegisters, code: .illegalDataAddress)
        #expect(frame[0] == 0x01)
        #expect(frame[1] == 0x83)
        #expect(frame[2] == 0x02)
        #expect(CRC16Modbus.isValid(frame: frame))
    }

    @Test("The decoder reports an exception response as a thrown exception")
    func exceptionIsDecoded() {
        let frame = ModbusResponseBuilder.exception(
            function: .readHoldingRegisters, code: .serverDeviceBusy)
        #expect(
            throws: ModbusError.exception(
                function: .readHoldingRegisters, code: .serverDeviceBusy)
        ) {
            _ = try ModbusDecoder.parseResponse(frame)
        }
    }

    @Test("A non-default slave address is honoured throughout")
    func nonDefaultSlave() throws {
        let frame = ModbusResponseBuilder.holdingRegisters([1, 2], slave: 0x07)
        #expect(frame[0] == 0x07)
        #expect(try ModbusDecoder.parseResponse(frame, slave: 0x07) == .holdingRegisters([1, 2]))
    }
}

/// The stream fan-out both link implementations depend on.
@Suite("Stream broadcasters")
struct BroadcasterTests {

    private static let channel = BLEUUID("AA01")

    @Test("Every subscriber sees every frame, in order")
    func fanOut() async {
        let hub = InboundFrameBroadcaster()
        var first = hub.stream().makeAsyncIterator()
        var second = hub.stream().makeAsyncIterator()

        hub.broadcast([1, 2], from: Self.channel)
        hub.broadcast([3, 4], from: Self.channel)

        #expect(await first.next()?.bytes == [1, 2])
        #expect(await first.next()?.bytes == [3, 4])
        #expect(await second.next()?.bytes == [1, 2])
        #expect(await second.next()?.bytes == [3, 4])
    }

    @Test("A frame carries the characteristic it arrived on")
    func framesAreTagged() async {
        // the Lita notifies on two characteristics carrying different
        // protocols, so "which channel" has to survive the fan-out. It used to
        // be discarded at the CoreBluetooth delegate.
        let hub = InboundFrameBroadcaster()
        var iterator = hub.stream().makeAsyncIterator()
        let other = BLEUUID("BB02")

        hub.broadcast([1], from: Self.channel)
        hub.broadcast([2], from: other)

        #expect(await iterator.next() == InboundFrame(source: Self.channel, bytes: [1]))
        #expect(await iterator.next() == InboundFrame(source: other, bytes: [2]))
    }

    @Test("Finishing ends every stream")
    func finish() async {
        let hub = InboundFrameBroadcaster()
        var iterator = hub.stream().makeAsyncIterator()
        hub.broadcast([9], from: Self.channel)
        hub.finish()

        #expect(await iterator.next()?.bytes == [9])
        #expect(await iterator.next() == nil)
    }

    @Test("A new state subscriber immediately receives the current state")
    func stateReplay() async {
        let states = LinkStateBroadcaster()
        states.update(.ready)

        var iterator = states.stream().makeAsyncIterator()
        #expect(await iterator.next() == .ready)
    }

    @Test("An unchanged state is not republished")
    func noDuplicateStates() async {
        let states = LinkStateBroadcaster()
        var iterator = states.stream().makeAsyncIterator()
        #expect(await iterator.next() == .disconnected)

        states.update(.disconnected)  // no-op
        states.update(.connecting)
        #expect(await iterator.next() == .connecting)
    }

    @Test("State changes arrive in order")
    func stateOrdering() async {
        let states = LinkStateBroadcaster()
        var iterator = states.stream().makeAsyncIterator()
        #expect(await iterator.next() == .disconnected)

        states.update(.scanning)
        states.update(.connecting)
        states.update(.ready)

        #expect(await iterator.next() == .scanning)
        #expect(await iterator.next() == .connecting)
        #expect(await iterator.next() == .ready)
    }
}
