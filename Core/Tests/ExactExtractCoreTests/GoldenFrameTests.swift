import Testing

@testable import ExactExtractCore

/// Every frame here is quoted verbatim from `docs/04-protocol.md`, recovered
/// from the vendor app. They are the contract: if one of these changes, the
/// machine is being told something different from what the stock app says.
@Suite("Golden frames from docs/04-protocol.md")
struct GoldenFrameTests {

    /// One press both starts and stops a shot, so the old
    /// start-shot and stop-shot frames are now the two halves of this command.
    @Test("Press shot: FF00 then 0000")
    func pressShot() {
        let frames = LitaCommand.pressShot()
        #expect(frames.count == 2)
        expectFrame(frames[0], "01 05 00 96 FF 00 6C 16")
        expectFrame(frames[1], "01 05 00 96 00 00 2D E6")
    }

    @Test("Cleaning action A on")
    func manualRunOn() {
        expectFrame(LitaCommand.manualRun(on: true), "01 05 00 9A FF 00 AC 15")
    }

    @Test("Cleaning action A off")
    func manualRunOff() {
        expectFrame(LitaCommand.manualRun(on: false), "01 05 00 9A 00 00 ED E5")
    }

    @Test("Cleaning action B on")
    func cleanBOn() {
        expectFrame(LitaCommand.cleanB(on: true), "01 05 00 9B FF 00 FD D5")
    }

    @Test("Cleaning action B off")
    func cleanBOff() {
        expectFrame(LitaCommand.cleanB(on: false), "01 05 00 9B 00 00 BC 25")
    }

    @Test("Free mode on")
    func freeModeOn() {
        expectFrame(LitaCommand.freeMode(on: true), "01 05 00 9D FF 00 1D D4")
    }

    @Test("Free mode off")
    func freeModeOff() {
        expectFrame(LitaCommand.freeMode(on: false), "01 05 00 9D 00 00 5C 24")
    }

    @Test("Read the 7-coil status block")
    func readStatusBlockA() throws {
        expectFrame(try LitaCommand.readStatusBlockA(), "01 01 00 B6 00 07 9C 2E")
    }

    @Test("Read the 8-coil status block")
    func readStatusBlockB() throws {
        expectFrame(try LitaCommand.readStatusBlockB(), "01 01 00 C1 00 08 6C 30")
    }

    /// The generic builders must produce the same bytes as the named commands —
    /// the sugar in `LitaCommand` must not be a second implementation.
    @Test("Named commands and generic builders agree")
    func sugarMatchesBuilders() throws {
        #expect(
            LitaCommand.pressShot() == [
                ModbusEncoder.writeCoil(address: 0x0096, on: true),
                ModbusEncoder.writeCoil(address: 0x0096, on: false),
            ])
        #expect(
            try LitaCommand.readStatusBlockA()
                == ModbusEncoder.readCoils(address: 0x00B6, quantity: 7))
    }

    /// Every golden frame must survive a decode/re-encode round trip.
    @Test(
        "Golden frames decode and re-encode identically",
        arguments: [
            "01 05 00 96 FF 00 6C 16",
            "01 05 00 96 00 00 2D E6",
            "01 05 00 9A FF 00 AC 15",
            "01 05 00 9A 00 00 ED E5",
            "01 05 00 9B FF 00 FD D5",
            "01 05 00 9B 00 00 BC 25",
            "01 05 00 9D FF 00 1D D4",
            "01 05 00 9D 00 00 5C 24",
            "01 01 00 B6 00 07 9C 2E",
            "01 01 00 C1 00 08 6C 30",
        ])
    func roundTrip(vector: String) throws {
        let original = hex(vector)
        let request = try ModbusDecoder.parseRequest(original)
        let reencoded: [UInt8] =
            switch request {
            case .readCoils(let address, let quantity):
                try ModbusEncoder.readCoils(address: address, quantity: Int(quantity))
            case .readHoldingRegisters(let address, let quantity):
                try ModbusEncoder.readHoldingRegisters(address: address, quantity: Int(quantity))
            case .writeCoil(let address, let on):
                ModbusEncoder.writeCoil(address: address, on: on)
            case .writeRegister(let address, let value):
                ModbusEncoder.writeRegister(address: address, value: value)
            case .writeRegisters(let address, let values):
                try ModbusEncoder.writeRegisters(address: address, values: values)
            }
        #expect(reencoded == original, "round trip changed \(vector) to \(hexString(reencoded))")
    }
}
