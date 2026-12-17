import Foundation
import Testing

@testable import ExactExtractCore

/// Every slot-1 upload the vendor app sent on 2026-09-26, transcribed
/// as literals from `captured_uploads` in `tests/vectors/curve-encoding.json`.
///
/// These are the first curve vectors that came off the wire rather than out of
/// the official app, and each one ran on the machine. Matching them byte for
/// byte, CRC included, is the bar for the app sending its own curve instead of
/// running whatever slot 1 last held.
///
/// Literals for the reason `BrewCurveTests` gives. `tools/test_golden_vector_parity.py`
/// parses the `*Ops` literals back out of this file and checks them against
/// the JSON, and `tools/test_curve_codec.py` holds the Python reference to the
/// same frames.
private enum Captured {

    /// Every capture shows the same shape: the header and stage are the only
    /// things that vary. Pressure priority suppresses stage flow to 0, so the
    /// authored flow never reached the wire and is 0 here.
    static func recipe(byWeight: Bool, target: Int, time: Int, bar: Double) -> SlotRecipe {
        SlotRecipe(
            slot: .key1,
            mode: .constantPressure,
            displayMode: .flowVariablePressure,
            brewByWeight: byWeight,
            variableSpeed: true,
            directExtraction: false,
            water: byWeight ? 0 : target,
            weight: byWeight ? target : 0,
            flow: 0,
            autoLinkOpen: 0,
            stages: [BrewStage(time: time, bar: bar, flow: 0, awaitTime: 0, priority: .pressure)])
    }

    // `weight-vs-volume.txt` t=8.107.
    static let weight5g = recipe(byWeight: true, target: 5, time: 24, bar: 2.0)
    static let weight5gOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2048, declaredQuantity: 7, registers: [0, 1, 1, 1, 0, 5, 0]),
        .writeRegisters(address: 2056, declaredQuantity: 6, registers: [24, 20, 0, 0, 1, 0]),
        .writeRegister(address: 87, value: 2),
    ]
    static let weight5gFrames = [
        "0110080000070e0000000100010001000000050000eea3",
        "0110080800060c0018001400000000000100005ab3",
        trailer,
    ]

    // `weight-vs-volume.txt` t=20.245 and t=27.996, identical. 0.0 bar is real.
    static let volume5ml = recipe(byWeight: false, target: 5, time: 4, bar: 0.0)
    static let volume5mlOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2048, declaredQuantity: 7, registers: [1, 1, 1, 1, 5, 0, 0]),
        .writeRegisters(address: 2056, declaredQuantity: 6, registers: [4, 0, 0, 0, 1, 0]),
        .writeRegister(address: 87, value: 2),
    ]
    static let volume5mlFrames = [
        "0110080000070e00010001000100010005000000003023",
        "0110080800060c000400000000000000010000ce23",
        trailer,
    ]

    // `30g-vs-30ml.txt` t=1.930.
    static let weight30g = recipe(byWeight: true, target: 30, time: 24, bar: 2.0)
    static let weight30gOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2048, declaredQuantity: 7, registers: [0, 1, 1, 1, 0, 30, 0]),
        .writeRegisters(address: 2056, declaredQuantity: 6, registers: [24, 20, 0, 0, 1, 0]),
        .writeRegister(address: 87, value: 2),
    ]
    static let weight30gFrames = [
        "0110080000070e00000001000100010000001e00009ea4",
        "0110080800060c0018001400000000000100005ab3",
        trailer,
    ]

    // `30g-vs-30ml.txt` t=17.436.
    static let volume30ml = recipe(byWeight: false, target: 30, time: 26, bar: 2.6)
    static let volume30mlOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2048, declaredQuantity: 7, registers: [1, 1, 1, 1, 30, 0, 0]),
        .writeRegisters(address: 2056, declaredQuantity: 6, registers: [26, 26, 0, 0, 1, 0]),
        .writeRegister(address: 87, value: 2),
    ]
    static let volume30mlFrames = [
        "0110080000070e0001000100010001001e000000005421",
        "0110080800060c001a001a00000000000100001d6b",
        trailer,
    ]

    // `beans-1.txt` t=3.610 and `beans-3.txt` t=21.057, identical.
    static let weight18g = recipe(byWeight: true, target: 18, time: 30, bar: 9.0)
    static let weight18gOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2048, declaredQuantity: 7, registers: [0, 1, 1, 1, 0, 18, 0]),
        .writeRegisters(address: 2056, declaredQuantity: 6, registers: [30, 90, 0, 0, 1, 0]),
        .writeRegister(address: 87, value: 2),
    ]
    static let weight18gFrames = [
        "0110080000070e00000001000100010000001200005ea7",
        "0110080800060c001e005a00000000000100003998",
        trailer,
    ]

    // `beans-2.txt` t=1.666.
    static let volume18ml = recipe(byWeight: false, target: 18, time: 34, bar: 9.1)
    static let volume18mlOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2048, declaredQuantity: 7, registers: [1, 1, 1, 1, 18, 0, 0]),
        .writeRegisters(address: 2056, declaredQuantity: 6, registers: [34, 91, 0, 0, 1, 0]),
        .writeRegister(address: 87, value: 2),
    ]
    static let volume18mlFrames = [
        "0110080000070e00010001000100010012000000004420",
        "0110080800060c0022005b0000000000010000f458",
        trailer,
    ]

    /// `FC06 0x0057 ← 2`, identical in every upload.
    static let trailer = "010600570002b9db"

    /// The `0x0096` press pair the vendor sent ~50 ms after every upload.
    static let thenStart = ["01050096ff006c16", "0105009600002de6"]

    static let all: [(name: String, recipe: SlotRecipe, ops: [CurveWriteOperation], frames: [String])] = [
        ("weight 5 g", weight5g, weight5gOps, weight5gFrames),
        ("volume 5 ml", volume5ml, volume5mlOps, volume5mlFrames),
        ("weight 30 g", weight30g, weight30gOps, weight30gFrames),
        ("volume 30 ml", volume30ml, volume30mlOps, volume30mlFrames),
        ("weight 18 g", weight18g, weight18gOps, weight18gFrames),
        ("volume 18 ml", volume18ml, volume18mlOps, volume18mlFrames),
    ]
}

/// Frames one op the way the vendor does. Test-only on purpose: the app-side
/// bridge from ``CurveWriteOperation`` to the command queue is the curve-upload work step 1c,
/// and it will be held to these same frames.
private func rtuFrame(_ op: CurveWriteOperation) throws -> [UInt8] {
    switch op {
    case .writeRegisters(let address, _, let registers):
        try ModbusEncoder.writeRegisters(address: address, values: registers)
    case .writeRegister(let address, let value):
        ModbusEncoder.writeRegister(address: address, value: value)
    case .writeCoil(let address, let on):
        ModbusEncoder.writeCoil(address: address, on: on)
    }
}

private func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

@Suite("Captured vendor curve uploads")
struct CapturedUploadTests {

    @Test("the encoder reproduces every captured upload register for register",
          arguments: Captured.all.map(\.name))
    func opsMatch(name: String) throws {
        let upload = try #require(Captured.all.first { $0.name == name })
        #expect(try BrewCurveEncoder.encode(upload.recipe) == upload.ops)
    }

    @Test("every captured upload frames to the exact bytes on the wire, CRC included",
          arguments: Captured.all.map(\.name))
    func framesMatch(name: String) throws {
        let upload = try #require(Captured.all.first { $0.name == name })
        let framed = try BrewCurveEncoder.encode(upload.recipe).map { hex(try rtuFrame($0)) }
        #expect(framed == upload.frames)
    }

    @Test("the start that follows every upload is the 0x0096 press pair")
    func startIsThePressPair() {
        let press = LitaCoil.make
        #expect([hex(ModbusEncoder.writeCoil(address: press, on: true)),
                 hex(ModbusEncoder.writeCoil(address: press, on: false))] == Captured.thenStart)
    }
}
