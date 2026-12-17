import Foundation
import Testing

@testable import ExactExtractCore

/// The worked examples from `tests/vectors/curve-encoding.json`,
/// transcribed as literals.
///
/// Literals rather than a JSON read, for the same reason `LitaTelemetryTests`
/// gives: these numbers are the contract. If someone edits the vector file this
/// suite should fail and a human should decide whether the vendor's encoding
/// really changed — which a silent re-read would hide.
/// `tools/test_curve_codec.py` checks the Python reference against the same
/// four examples.
///
/// That used to be followed by a claim that the two implementations "cannot
/// drift apart" through this table. They could, and the mechanism was backwards
/// (the same defect  fixed for telemetry): `Package.swift`
/// declares no test resources, so Swift cannot read the JSON at all, and every
/// reference to it from here is a comment. Editing the vector file had no
/// effect on this suite whatsoever.
///
/// What closes the loop is `tools/test_golden_vector_parity.py`, which parses
/// the `*Ops` literals back out of this file and asserts they still equal the
/// `ops` arrays in the vector file. Edit either side alone and the Python suite
/// fails and names which file to fix. `examples[3]` (the free curve) is pinned
/// here through its block addresses rather than an `ops` array, and is not yet
/// covered by that cross-check.
private enum Vector {

    /// `examples[0]` — "two-stage constant-pressure recipe on key 1".
    static let twoStage = SlotRecipe(
        name: "two-stage",
        slot: .key1,
        mode: .constantPressure,
        displayMode: .flowVariablePressure,
        brewByWeight: false,
        variableSpeed: true,
        directExtraction: false,
        water: 36,
        weight: 0,
        flow: 4.0,
        autoLinkOpen: 0,
        stages: [
            BrewStage(time: 8, bar: 3.0, flow: 4.5, awaitTime: 2, priority: .pressure),
            BrewStage(time: 22, bar: 9.0, flow: 2.0, awaitTime: 0, priority: .pressure),
        ])

    static let twoStageOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2048, declaredQuantity: 7, registers: [1, 1, 1, 1, 36, 0, 0]),
        .writeRegisters(address: 2056, declaredQuantity: 6, registers: [8, 30, 0, 2, 0, 0]),
        .writeRegisters(address: 2065, declaredQuantity: 6, registers: [22, 90, 0, 0, 1, 0]),
        .writeRegister(address: 87, value: 2),
    ]

    // MARK: The one vector that came off a machine

    /// `read_back.examples[0]` — slot 2 of the owner's Lita, read over FC03.
    ///
    /// Every other vector in this file is derived from the official app's behaviour.
    /// This one is a real, vendor-*authored* curve read off real hardware in
    /// Run 09, which makes it the only ground truth the codec has ever had.
    ///
    /// Laid out one record per line so the geometry is visible: a 7-register
    /// header, one pad, then a 6-register stage record every 9 with three
    /// reserved registers between. Registers 32…166 are all zero in the
    /// capture, so the tail is padded rather than transcribed.
    static let slotTwoReadBack: [UInt16] = {
        let head: [UInt16] = [
            0, 1, 1, 1, 0, 36, 0,   // header: scale, constant-pressure, multi-stage, 36 g
            0,                      // pad
            10, 10, 0, 10, 0, 0,    // stage 0 — 10 s @ 1.0 bar, then a 10 s wait
            0, 0, 0,                // reserved
            10, 80, 0, 0, 0, 0,     // stage 1 — 10 s @ 8.0 bar
            0, 0, 0,                // reserved
            50, 60, 0, 0, 1, 0,     // stage 2 — 50 s @ 6.0 bar, end marker set
        ]
        return head + Array(
            repeating: 0, count: BrewCurveLayout.slotCapacity - head.count)
    }()

    /// What re-windowing that block must produce.
    static let slotTwoReadBackOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2560, declaredQuantity: 7, registers: [0, 1, 1, 1, 0, 36, 0]),
        .writeRegisters(address: 2568, declaredQuantity: 6, registers: [10, 10, 0, 10, 0, 0]),
        .writeRegisters(address: 2577, declaredQuantity: 6, registers: [10, 80, 0, 0, 0, 0]),
        .writeRegisters(address: 2586, declaredQuantity: 6, registers: [50, 60, 0, 0, 1, 0]),
    ]

    /// `examples[1]` — "single flow-priority stage on key 3, brew-by-weight".
    static let flowPriority = SlotRecipe(
        slot: .key3,
        mode: .constantPressure,
        displayMode: .flowVariablePressure,
        brewByWeight: true,
        variableSpeed: true,
        directExtraction: false,
        water: 0,
        weight: 40,
        flow: 3.0,
        autoLinkOpen: 0,
        stages: [BrewStage(time: 30, bar: 9.0, flow: 2.5, awaitTime: 0, priority: .flow)])

    static let flowPriorityOps: [CurveWriteOperation] = [
        .writeRegisters(address: 3048, declaredQuantity: 7, registers: [0, 1, 1, 1, 0, 40, 0]),
        .writeRegisters(address: 3056, declaredQuantity: 6, registers: [30, 0, 25, 0, 1, 1]),
        // 2, not the JavaScript's real_mode 3: what the vendor app sends.
        .writeRegister(address: 89, value: 2),
    ]

    /// `examples[2]` — "mode 2 variable pressure - demonstrates the 5-vs-6
    /// quantity anomaly". Priority 2 on both stages, which is one of the two
    /// values whose effect nobody has established.
    static let modeTwo = SlotRecipe(
        slot: .key2,
        mode: .variablePressure,
        displayMode: .flowVariablePressure,
        brewByWeight: false,
        variableSpeed: true,
        directExtraction: false,
        water: 30,
        weight: 0,
        flow: 3.0,
        autoLinkOpen: 0,
        stages: [
            BrewStage(
                time: 5, flow: 3.5, awaitTime: 3, priority: StageTargetPriority(rawValue: 2)),
            BrewStage(
                time: 20, flow: 2.0, awaitTime: 0, priority: StageTargetPriority(rawValue: 2)),
        ])

    static let modeTwoOps: [CurveWriteOperation] = [
        .writeRegisters(address: 2560, declaredQuantity: 7, registers: [1, 0, 1, 1, 30, 0, 0]),
        .writeRegisters(address: 2568, declaredQuantity: 6, registers: [5, 35, 3, 0, 0]),
        .writeRegisters(address: 2577, declaredQuantity: 6, registers: [20, 20, 0, 1, 0]),
        .writeRegister(address: 88, value: 2),
    ]

    /// `examples[3]` — "free curve, 3 authored points padded to 128".
    static let free = FreeCurve(
        slot: .key1,
        displayMode: .freeVariablePressure,
        brewByWeight: false,
        water: 36,
        weight: 0,
        flowPriority: .pressure,
        autoLinkOpen: 0,
        points: [
            CurvePoint(bar: 2.0, flow: 4.0, rflow: 0, weight: 0, time: 0),
            CurvePoint(bar: 9.0, flow: 2.5, rflow: 1, weight: 18, time: 10),
            CurvePoint(bar: 6.0, flow: 1.5, rflow: 2, weight: 36, time: 25),
        ])
}

/// Pull the FC10 registers written at `address`, or nil.
private func registers(_ ops: [CurveWriteOperation], at address: UInt16) -> [UInt16]? {
    for case .writeRegisters(let opAddress, _, let values) in ops where opAddress == address {
        return values
    }
    return nil
}

@Suite("Brew curve model and codec")
struct BrewCurveTests {

    // MARK: - Worked examples, pinned to the Python reference

    @Test("examples[0]: a two-stage constant-pressure recipe encodes register for register")
    func twoStageMatchesVector() throws {
        #expect(try BrewCurveEncoder.encode(Vector.twoStage) == Vector.twoStageOps)
    }

    @Test("examples[1]: a flow-priority stage on key 3 encodes register for register")
    func flowPriorityMatchesVector() throws {
        #expect(try BrewCurveEncoder.encode(Vector.flowPriority) == Vector.flowPriorityOps)
    }

    @Test("examples[2]: a mode-2 recipe encodes register for register, anomaly included")
    func modeTwoMatchesVector() throws {
        #expect(try BrewCurveEncoder.encode(Vector.modeTwo) == Vector.modeTwoOps)
    }

    @Test("examples[3]: the free curve's eight column blocks land on the vendor's addresses")
    func freeCurveBlockAddresses() throws {
        let ops = try BrewCurveEncoder.encode(Vector.free)
        let blocks = ops.prefix(8).map(\.address)
        // 1500/1564 rather than 1144/1208. The vendor resets the address before
        // block 7 and this reproduces that verbatim; "fixing" it to a continuous
        // run would put the flow columns somewhere the machine does not read.
        #expect(blocks == [760, 824, 888, 952, 1016, 1080, 1500, 1564])
    }

    @Test("examples[3]: each free column is scaled and padded as the vector says")
    func freeCurveColumnContents() throws {
        let ops = try BrewCurveEncoder.encode(Vector.free)
        // bar ×10, then the last authored point repeated to fill 64.
        #expect(Array(registers(ops, at: 760)!.prefix(5)) == [20, 90, 60, 60, 60])
        // rflow is written ×1 — and forced to 0 on every padded copy, which is
        // why index 3 onwards is 0 rather than the last authored 2.
        #expect(Array(registers(ops, at: 888)!.prefix(5)) == [0, 1, 2, 0, 0])
        #expect(Array(registers(ops, at: 1016)!.prefix(5)) == [0, 18, 36, 36, 36])
        // flow ×10, in the block that lives at 1500.
        #expect(Array(registers(ops, at: 1500)!.prefix(5)) == [40, 25, 15, 15, 15])
        let blockQuantities = ops.prefix(8).compactMap { op -> Int? in
            if case .writeRegisters(_, let quantity, _) = op { quantity } else { nil }
        }
        #expect(blockQuantities == Array(repeating: 64, count: 8))
    }

    @Test("examples[3]: the free trailer is six writes ending in a coil pulse")
    func freeCurveTrailer() throws {
        let ops = try BrewCurveEncoder.encode(Vector.free)
        #expect(
            Array(ops.suffix(7)) == [
                .writeRegisters(address: 79, declaredQuantity: 1, registers: [1]),
                .writeRegisters(address: 87, declaredQuantity: 1, registers: [4]),
                .writeRegister(address: 362, value: 0),
                .writeRegister(address: 358, value: 36),
                .writeRegister(address: 366, value: 0),
                // ble_action_js writes the coil on then off: a pulse is two
                // frames, not one, and a decoder that saw only the first would
                // conclude the machine had been left in a held state.
                .writeCoil(address: 158, on: true),
                .writeCoil(address: 158, on: false),
            ])
    }

    // MARK: - The smi trap

    @Test("The slot bases are the undoubled values, and agree with LitaRegister")
    func slotBasesAreUndoubled() {
        // Every one of these appeared doubled in the first draft of the protocol
        // doc, because our analysis tooling printed integers as `value << 1`. A regression
        // here would silently write a curve into a region we know nothing about.
        #expect(BrewCurveLayout.slotBases == [0x0800, 0x0A00, 0x0BE8, 0x0DE8])
        #expect(BrewCurveLayout.slotBases == LitaRegister.curveSegmentBases)
        #expect(BrewSlot.allCases.map(\.baseAddress) == [2048, 2560, 3048, 3560])
    }

    @Test("A slot holds 167 registers, not the smi-doubled 334")
    func slotCapacityIsNot334() {
        #expect(BrewCurveLayout.slotCapacity == 167)
        #expect(BrewCurveLayout.slotCapacity == LitaRegister.curveSegmentRegisterCount)
    }

    @Test("The free slot is 760 × 64, not 1520 × 128")
    func freeSlotIsUndoubled() {
        #expect(BrewCurveLayout.freeBase == 0x02F8)
        #expect(BrewCurveLayout.freeBlockWidth == 64)
        #expect(BrewCurveLayout.freePointCount == 128)  // points, not registers
    }

    @Test("No encoded frame ever carries 167 or 334 registers")
    func noFrameCarriesTheCapacity() throws {
        // 167 is a slot *capacity*. A frame that carried it would mean someone
        // had confused the reserved space for a payload — the original reading
        // of this encoding, and the one that made everything else wrong.
        for curve: BrewCurve in [
            .slot(Vector.twoStage), .slot(Vector.flowPriority), .slot(Vector.modeTwo),
            .free(Vector.free),
        ] {
            for case .writeRegisters(_, let quantity, let values) in try BrewCurveEncoder.encode(curve) {
                #expect(values.count != 167 && values.count != 334)
                #expect(quantity != 167 && quantity != 334)
            }
        }
    }

    @Test("The last stage's end marker is 1, not the smi-doubled 2")
    func endMarkerIsOne() throws {
        let ops = try BrewCurveEncoder.encode(Vector.twoStage)
        #expect(registers(ops, at: 2056)![4] == 0)
        #expect(registers(ops, at: 2065)![4] == 1)
    }

    // MARK: - Slot geometry

    @Test("Eighteen stages fit the 167-register slot exactly, with nothing left over")
    func eighteenStagesFitExactly() {
        // 8 + 9·17 + 6 == 167. The exact fit is the strongest corroboration we
        // have that the header width, the stride and the record width are all
        // right; if any one of them were wrong this would not land on the nose.
        #expect(BrewCurveLayout.maxStages == 18)
        let lastStart =
            BrewCurveLayout.stageOffset + BrewCurveLayout.stageStride * (BrewCurveLayout.maxStages - 1)
        #expect(lastStart + BrewCurveLayout.stageDeclaredCount == BrewCurveLayout.slotCapacity)
    }

    @Test("A full 18-stage recipe writes right up to the slot boundary and no further")
    func fullSlotStaysInsideCapacity() throws {
        var recipe = Vector.twoStage
        recipe.stages = Array(repeating: recipe.stages[0], count: BrewCurveLayout.maxStages)
        let ops = try BrewCurveEncoder.encode(recipe)
        let base = Int(BrewSlot.key1.baseAddress)
        let end = ops.compactMap { op -> Int? in
            guard case .writeRegisters(let address, _, let values) = op, address >= base else {
                return nil
            }
            return Int(address) + values.count
        }.max()
        #expect(end.map { $0 - base } == BrewCurveLayout.slotCapacity)
    }

    @Test("A nineteenth stage is refused rather than written past the slot")
    func nineteenStagesIsRejected() {
        var recipe = Vector.twoStage
        recipe.stages = Array(repeating: recipe.stages[0], count: 19)
        #expect(throws: CurveCodecError.tooManyStages(supplied: 19, limit: 18)) {
            try BrewCurveEncoder.encode(recipe)
        }
    }

    @Test("The stage-time ceiling is 65 s — the machine's own, not a round guess")
    func stageTimeCeilingIsTheMachines() throws {
        // . `brew_state_machine` copies the curve at shot start with
        // `working[i * 9 + 8] = slot[i * 9 + 8] * 1000`, seconds into
        // milliseconds, into a 16-bit register-file slot. 65535 ms is the
        // ceiling. This rail used to allow 600 s, which encodes as
        // 600000 & 0xFFFF = 10176 ms — a ten-minute stage delivered as a
        // ten-second one, silently. The rail is the only defence: the machine
        // range-checks nothing it is sent.
        #expect(CurveLimits.time == 0...65)
        #expect(CurveLimits.awaitTime == CurveLimits.time)
        #expect(600 * 1000 % 65536 == 10176, "the wrap this limit exists to prevent")

        var recipe = Vector.twoStage
        recipe.stages[0].time = 65
        _ = try BrewCurveEncoder.encode(recipe)  // the ceiling itself is legal

        for tooLong in [66, 600] {
            recipe.stages[0].time = tooLong
            #expect(throws: (any Error).self) { try BrewCurveEncoder.encode(recipe) }
        }

        recipe.stages[0].time = 5
        recipe.stages[0].awaitTime = 66
        #expect(throws: (any Error).self) { try BrewCurveEncoder.encode(recipe) }
    }

    @Test("The 450-second shot cap is recorded, and no authorable curve can reach it")
    func shotCapIsRecorded() {
        // The third terminus: register 1405 ticks every 100 ms and the shot is
        // cut off at 0x1194 = 4500 ticks. Nothing a client sends extends it.
        #expect(CurveLimits.shotSeconds == 450)
        // 18 stages, each capped at 65 s of run plus 65 s of wait, is 2340 s —
        // so a legal curve CAN outrun the cap, and the machine will cut it off
        // mid-stage rather than refuse it up front.
        let longest = BrewCurveLayout.maxStages
            * (CurveLimits.time.upperBound + CurveLimits.awaitTime.upperBound)
        #expect(longest > CurveLimits.shotSeconds)
    }

    @Test("Stage records advance on a stride of nine, not six")
    func stageStrideIsNine() throws {
        // Three of every nine registers are reserved and never written. Packing
        // records at stride 6 would put every stage after the first at the wrong
        // address while still looking structurally plausible.
        let ops = try BrewCurveEncoder.encode(Vector.twoStage)
        let stageAddresses = ops.compactMap { op -> UInt16? in
            guard case .writeRegisters(let address, _, _) = op, address > 2048, address < 2048 + 167
            else { return nil }
            return address
        }
        #expect(stageAddresses == [2056, 2065])
    }

    // MARK: - The mode-2 frame investigation

    @Test("A mode-2 stage declares six registers and supplies five, exactly as the vendor does")
    func modeTwoShipsFiveUnderSix() throws {
        // This is the mode-2 frame investigation in one assertion. Both vendor implementations do this;
        // a "corrected" frame is a *different* frame, and which one the machine
        // accepts is the open question. Do not make this test pass by fixing the
        // encoder.
        let ops = try BrewCurveEncoder.encode(Vector.modeTwo)
        for case .writeRegisters(let address, let quantity, let values) in ops
        where address == 2568 || address == 2577 {
            #expect(quantity == 6)
            #expect(values.count == 5)
        }
    }

    @Test("The mode-2 shortfall is reported as an inconsistent operation, not hidden")
    func modeTwoOperationsAreFlaggedInconsistent() throws {
        let modeTwo = try BrewCurveEncoder.encode(Vector.modeTwo)
        #expect(modeTwo.contains { !$0.isSelfConsistent })
        // And mode 1 is clean, so the flag means something.
        let modeOneIsClean = try BrewCurveEncoder.encode(Vector.twoStage).allSatisfy(\.isSelfConsistent)
        #expect(modeOneIsClean)
    }

    @Test("Mode 2 is the only mode flagged as having an unresolved encoding")
    func onlyModeTwoIsUnresolved() {
        #expect(CurveMode.variablePressure.requiresCorrectedEncoding)
        #expect(!CurveMode.constantPressure.requiresCorrectedEncoding)
        #expect(!CurveMode.free.requiresCorrectedEncoding)
        #expect(BrewCurveLayout.mode2RegisterShortfall == 1)
    }

    // MARK: - Rounding

    @Test("Scaling uses banker's rounding, matching Python's round() rather than Swift's")
    func scalingUsesBankersRounding() {
        // The reference does `int(round(value * scale))`. Python 3 rounds half
        // to even; Swift's `.rounded()` rounds half away from zero. 0.25 bar is
        // the smallest input where they disagree, and disagreeing there means
        // one register different on the wire — precisely the silent drift the
        // two-implementation convention exists to catch.
        #expect(BrewCurveEncoder.scaled(0.25, by: 10) == 2)  // not 3
        #expect(BrewCurveEncoder.scaled(0.35, by: 10) == 4)  // 3.5 → 4, ties to even
        #expect(BrewCurveEncoder.scaled(0.45, by: 10) == 4)  // not 5
        #expect(BrewCurveEncoder.scaled(9.0, by: 10) == 90)
    }

    // MARK: - What the encoding destroys

    @Test("A flow-priority stage loses its authored pressure target on the wire")
    func flowPrioritySuppressesPressure() throws {
        // The recipe says 9 bar; the register says 0, because priority 1 zeroes
        // it. Anyone building an editor needs to know their pressure setting
        // silently evaporated, which is what the lost-field report is for.
        let ops = try BrewCurveEncoder.encode(Vector.flowPriority)
        #expect(registers(ops, at: 3056)![1] == 0)

        let decoded = try BrewCurveDecoder.decode(ops)
        guard case .slot(let recipe) = decoded.curve else { Issue.record("not a slot"); return }
        #expect(recipe.stages[0].bar == 0)
        #expect(decoded.lostFields.contains(.pressureTarget(stageIndex: 0)))
    }

    @Test("A pressure-priority stage loses its authored flow target on the wire")
    func pressurePrioritySuppressesFlow() throws {
        let ops = try BrewCurveEncoder.encode(Vector.twoStage)
        // Both stages author a flow; both encode to 0 because priority is 0.
        #expect(registers(ops, at: 2056)![2] == 0)
        #expect(registers(ops, at: 2065)![2] == 0)

        let decoded = try BrewCurveDecoder.decode(ops)
        #expect(decoded.lostFields.contains(.flowTarget(stageIndex: 0)))
        #expect(decoded.lostFields.contains(.flowTarget(stageIndex: 1)))
    }

    @Test("Mode 2 does not persist stage priority at all, and the decoder says so")
    func modeTwoLosesPriority() throws {
        // The authored priority was 2. Mode 2 hard-zeroes that register, so the
        // decoded stage's priority is a default, not the author's value — a
        // decoder that returned 0 without flagging it would be quietly lying.
        let decoded = try BrewCurveDecoder.decode(Vector.modeTwoOps)
        #expect(decoded.lostFields.contains(.stagePriority(stageIndex: 0)))
        #expect(decoded.lostFields.contains(.stagePriority(stageIndex: 1)))
    }

    @Test("With variable speed off, every stage carries the recipe flow instead of its own")
    func constantSpeedOverwritesPerStageFlow() throws {
        var recipe = Vector.twoStage
        recipe.variableSpeed = false
        recipe.flow = 2.5
        let ops = try BrewCurveEncoder.encode(recipe)
        // 25 in both, regardless of the 4.5 and 2.0 the stages asked for.
        #expect(registers(ops, at: 2056)![2] == 25)
        #expect(registers(ops, at: 2065)![2] == 25)

        let decoded = try BrewCurveDecoder.decode(ops)
        #expect(decoded.lostFields.contains(.perStageFlow))
        guard case .slot(let back) = decoded.curve else { Issue.record("not a slot"); return }
        #expect(back.flow == 2.5)
    }

    @Test("A wait authored on the final stage is dropped, as the vendor drops it")
    func finalStageWaitIsDropped() throws {
        var recipe = Vector.twoStage
        recipe.stages[1].awaitTime = 15
        let ops = try BrewCurveEncoder.encode(recipe)
        #expect(registers(ops, at: 2065)![3] == 0)
        #expect(try BrewCurveDecoder.decode(ops).lostFields.contains(.finalStageWait))
    }

    @Test("Free-curve point times never reach a register")
    func freePointTimesAreNeverWritten() throws {
        var curve = Vector.free
        curve.points[0].time = 999
        let ops = try BrewCurveEncoder.encode(curve)
        var withTimeChanged = Vector.free
        withTimeChanged.points[0].time = 7
        // Changing a time changes nothing on the wire at all.
        #expect(try BrewCurveEncoder.encode(withTimeChanged) == ops)
        #expect(try BrewCurveDecoder.decode(ops).lostFields == [.pointTimes])
    }

    // MARK: - Round trips

    @Test("A constant-pressure recipe round-trips through encode and decode")
    func slotRecipeRoundTrips() throws {
        let decoded = try BrewCurveDecoder.decode(BrewCurveEncoder.encode(Vector.twoStage))
        guard case .slot(let back) = decoded.curve else { Issue.record("not a slot"); return }
        #expect(back.slot == .key1)
        #expect(back.mode == .constantPressure)
        #expect(back.displayMode == .flowVariablePressure)
        #expect(back.brewByWeight == false)
        #expect(back.variableSpeed == true)
        #expect(back.water == 36)
        #expect(back.stages.count == 2)
        #expect(back.stages.map(\.time) == [8, 22])
        #expect(back.stages.map(\.bar) == [3.0, 9.0])
        #expect(back.stages[0].awaitTime == 2)
    }

    @Test("Brew-by-weight survives the header's inverted polarity in both directions")
    func brewByWeightPolarityRoundTrips() throws {
        // Register 0 is 0 when a scale *is* present. Getting this backwards
        // would swap the volume and weight targets on every recipe, and the
        // resulting curve would still look completely well-formed.
        let ops = try BrewCurveEncoder.encode(Vector.flowPriority)
        #expect(registers(ops, at: 3048)![0] == 0)
        let decoded = try BrewCurveDecoder.decode(ops)
        guard case .slot(let back) = decoded.curve else { Issue.record("not a slot"); return }
        #expect(back.brewByWeight)
        #expect(back.weight == 40)
        #expect(back.water == 0)
    }

    @Test("Direct extraction round-trips, carrying only the recipe flow")
    func directExtractionRoundTrips() throws {
        var recipe = Vector.twoStage
        recipe.directExtraction = true
        recipe.flow = 4.0
        let ops = try BrewCurveEncoder.encode(recipe)
        #expect(registers(ops, at: 2056) == [0, 0, 40, 0, 1])

        let decoded = try BrewCurveDecoder.decode(ops)
        guard case .slot(let back) = decoded.curve else { Issue.record("not a slot"); return }
        #expect(back.directExtraction)
        #expect(back.flow == 4.0)
        // The stages were never written, so there is nothing to read back.
        #expect(back.stages.isEmpty)
    }

    @Test("An empty recipe writes the vendor's placeholder, not a zeroed stage")
    func emptyRecipeWritesPlaceholder() throws {
        var recipe = Vector.twoStage
        recipe.stages = []
        let ops = try BrewCurveEncoder.encode(recipe)
        // [0,0,0,0,1,0] — end marker set, everything else zero. A single zeroed
        // stage would encode to [0,0,0,0,1,0] as well *only by coincidence*;
        // this pins the placeholder path rather than the stage path.
        #expect(registers(ops, at: 2056) == [0, 0, 0, 0, 1, 0])
        let decoded = try BrewCurveDecoder.decode(ops)
        guard case .slot(let back) = decoded.curve else { Issue.record("not a slot"); return }
        #expect(back.stages.isEmpty)
    }

    @Test("A free curve round-trips through encode and decode")
    func freeCurveRoundTrips() throws {
        let decoded = try BrewCurveDecoder.decode(BrewCurveEncoder.encode(Vector.free))
        guard case .free(let back) = decoded.curve else { Issue.record("not a free curve"); return }
        #expect(back.points.count == 128)
        #expect(back.points[0].bar == 2.0)
        #expect(back.points[1].bar == 9.0)
        #expect(back.points[1].weight == 18)
        #expect(back.points[1].flow == 2.5)
        // Padding: the last authored point repeated, with rflow forced to 0.
        #expect(back.points[127].bar == 6.0)
        #expect(back.points[127].rflow == 0)
        #expect(back.displayMode == .freeVariablePressure)
        #expect(back.water == 36)
        #expect(back.slot == .key1)
    }

    @Test("Padding repeats the last point to 128, zeroing time and rflow")
    func paddingMatchesTheDartBuild() {
        let padded = BrewCurveEncoder.padded(Vector.free.points)
        #expect(padded.count == 128)
        #expect(padded[3].bar == 6.0)
        #expect(padded[3].weight == 36)
        // Zeroed on every copy — the JavaScript has no equivalent, so this is
        // the Dart build's behaviour we are matching, not the JS's.
        #expect(padded[3].rflow == 0)
        #expect(padded[3].time == 0)
    }

    // MARK: - Validation

    @Test("Values outside the guard rails are refused rather than wrapped through 16 bits")
    func outOfRangeIsRejected() {
        // Without the guard, 7000 bar × 10 = 70000 wraps to 4464 through the
        // vendor's 16-bit mask and looks like a perfectly ordinary pressure.
        var recipe = Vector.twoStage
        recipe.stages[0].bar = 7000
        #expect(throws: CurveCodecError.self) { try BrewCurveEncoder.encode(recipe) }

        var wide = Vector.twoStage
        wide.water = 9000
        #expect(throws: CurveCodecError.self) { try BrewCurveEncoder.encode(wide) }
    }

    @Test("A non-finite value is refused up front rather than trapping in the conversion")
    func nonFiniteIsRejected() {
        // NaN slips through the Python reference's range check (`NaN < low` and
        // `NaN > high` are both false) and fails later inside int(); in Swift
        // `Int(Double.nan)` is a trap, not a throw. Checked explicitly so the
        // two implementations reject the same inputs even though they would
        // otherwise fail in different places.
        var recipe = Vector.twoStage
        recipe.stages[0].bar = .nan
        #expect(throws: CurveCodecError.valueNotFinite(field: "stages[0].bar")) {
            try BrewCurveEncoder.encode(recipe)
        }
    }

    @Test("A mode-2 recipe's unused bar is not range-checked, matching the reference")
    func modeTwoDoesNotValidateBar() throws {
        // The value never reaches the wire, so rejecting it would be stricter
        // than the vendor and stricter than tools/curve_codec.py — a divergence
        // that would show up as one implementation refusing a curve the other
        // encodes happily.
        var recipe = Vector.modeTwo
        recipe.stages[0].bar = 9999
        #expect(try BrewCurveEncoder.encode(recipe) == Vector.modeTwoOps)
    }

    @Test("The free encoder refuses a curve with no points")
    func freeCurveNeedsPoints() {
        var curve = Vector.free
        curve.points = []
        #expect(throws: CurveCodecError.pointCountOutOfRange(supplied: 0, limit: 128)) {
            try BrewCurveEncoder.encode(curve)
        }
    }

    @Test("The slot encoder refuses a free-mode curve, and vice versa")
    func encodersRefuseTheWrongMode() {
        var recipe = Vector.twoStage
        recipe.mode = .free
        #expect(throws: CurveCodecError.wrongEncoderForMode(.free)) {
            try BrewCurveEncoder.encode(recipe)
        }
    }

    @Test("Decoding something that is not a curve fails rather than inventing one")
    func decodingNonsenseFails() {
        #expect(throws: CurveCodecError.self) {
            try BrewCurveDecoder.decode([.writeRegister(address: 1, value: 1)])
        }
    }

    // MARK: - Uncertainty

    @Test("A mode-2 recipe surfaces ; a mode-1 one does not")
    func uncertaintyTracksTheCurve() {
        // The caveat list has to change with what the user authored. A list that
        // says the same thing for every recipe is a list people stop reading.
        //
        // The mode-2 caveat is no longer `mode2Shortfall` — that is answered —
        // but mode 2 still has one, and it is the one that survives being able
        // to upload: a variable-pressure stage chooses which pumps run and
        // carries no pressure target at all.
        let modeTwo = CurveUncertainty.affecting(.slot(Vector.modeTwo))
        #expect(modeTwo.contains(.modeTwoPressureSource))
        #expect(!modeTwo.contains(.mode2Shortfall), "resolved, and off the user's list")
        #expect(modeTwo.contains(.undocumentedPriority))  // priority 2

        let modeOne = CurveUncertainty.affecting(.slot(Vector.twoStage))
        #expect(!modeOne.contains(.modeTwoPressureSource))
        #expect(!modeOne.contains(.undocumentedPriority))
    }

    @Test("Every curve surfaces the caveats that hold regardless of what was authored")
    func universalUncertaintiesAlwaysApply() {
        for curve: BrewCurve in [.slot(Vector.twoStage), .free(Vector.free)] {
            let found = CurveUncertainty.affecting(curve)
            // Our limits are not the machine's, and nobody knows what an
            // untouched slot holds. None of that depends on the recipe.
            #expect(found.contains(.limitsUnverified))
            #expect(found.contains(.unwrittenSlot))
            // Settled by the weight-vs-volume target study, so no longer shown.
            #expect(!found.contains(.displayModeDivergence))
        }
    }

    @Test("The slot trailer writes 2 to 87+k whatever the recipe's display mode")
    func slotTrailerAlwaysWritesVendorValue() throws {
        // The vendor app wrote 2 for weight and volume targets alike
        // (LITA-87K-IGNORES-TARGET-AXIS); 0/1/3 are values it never sends.
        for mode in CurveDisplayMode.allCases {
            for byWeight in [false, true] {
                var recipe = Vector.twoStage
                recipe.displayMode = mode
                recipe.brewByWeight = byWeight
                if byWeight { recipe.weight = 30 }
                let trailer = try BrewCurveEncoder.encode(recipe).last
                #expect(trailer == .writeRegister(address: 87, value: 2), "mode \(mode), byWeight \(byWeight)")
            }
        }
    }

    @Test("Priority 2 and 3 are carried, not normalised to a documented value")
    func undocumentedPriorityIsPreserved() throws {
        let three = StageTargetPriority(rawValue: 3)
        #expect(!three.isDocumented)
        // Neither target is suppressed, so both reach the machine — which is
        // the observable behaviour, and all we know.
        #expect(!three.suppressesPressureTarget)
        #expect(!three.suppressesFlowTarget)

        var recipe = Vector.twoStage
        recipe.stages[0].priority = three
        let ops = try BrewCurveEncoder.encode(recipe)
        #expect(registers(ops, at: 2056)![5] == 3)
        #expect(registers(ops, at: 2056)![1] == 30)  // bar kept
        #expect(registers(ops, at: 2056)![2] == 45)  // flow kept
    }

    @Test("A zero brew target is refused on whichever axis is live")
    func rejectsZeroBrewTarget() throws {
        // . The machine accepts a profile with a zero target — every
        // register write echoes a normal Modbus response — and then coil 150
        // does nothing. No exception, nothing on the wire. The encoder has to
        // be the thing that says no.
        var byVolume = Vector.twoStage
        byVolume.brewByWeight = false
        byVolume.water = 0
        // The open-ended ceilings are the answer to "then what do I write?",
        // and they have to be authorable or the guard above just blocks the
        // case it was meant to redirect.
        #expect(CurveLimits.water.contains(CurveLimits.openEndedVolumeCeiling))
        #expect(CurveLimits.weight.contains(CurveLimits.openEndedWeightCeiling))

        #expect(throws: CurveCodecError.brewTargetIsZero(field: "water")) {
            _ = try BrewCurveEncoder.encode(byVolume)
        }

        var byWeight = Vector.twoStage
        byWeight.brewByWeight = true
        byWeight.weight = 0
        #expect(throws: CurveCodecError.brewTargetIsZero(field: "weight")) {
            _ = try BrewCurveEncoder.encode(byWeight)
        }
    }

    @Test("A zero on the inactive axis is normal and allowed")
    func allowsZeroOnInactiveAxis() throws {
        // The encoder hard-zeroes whichever axis is not live, so a zero there
        // is the expected case, not an error.
        var byVolume = Vector.twoStage
        byVolume.brewByWeight = false
        byVolume.water = 36
        byVolume.weight = 0
        _ = try BrewCurveEncoder.encode(byVolume)

        var byWeight = Vector.twoStage
        byWeight.brewByWeight = true
        byWeight.water = 0
        byWeight.weight = 40
        _ = try BrewCurveEncoder.encode(byWeight)
    }

}

// MARK: - The lost-flow-target fix

/// The encoder suppresses a flow target in **every** mode; the decoder used to
/// only look for that in `constantPressure`. The asymmetry meant an authored
/// flow target in variable-pressure mode was zeroed on the wire and **not
/// reported lost** — decoded as a plausible `0` with nothing to say it had been
/// destroyed. Silent loss is the one outcome this codec exists to prevent, and
/// the curve editor's "Lost on the wire" section under-reported because of it.
@Suite("Curve codec — flow-target loss is reported in every mode")
struct FlowTargetLossTests {

    private static func recipe(mode: CurveMode, priority: StageTargetPriority) -> SlotRecipe {
        SlotRecipe(
            name: "the lost-flow-target fix",
            slot: .key1,
            mode: mode,
            displayMode: .flowVariablePressure,
            brewByWeight: false,
            variableSpeed: true,
            directExtraction: false,
            water: 36,
            weight: 0,
            flow: 4.0,
            autoLinkOpen: 0,
            stages: [BrewStage(time: 10, bar: 9.0, flow: 2.5, awaitTime: 0, priority: priority)])
    }

    private static func roundTrip(_ recipe: SlotRecipe) throws -> DecodedCurve {
        try BrewCurveDecoder.decode(BrewCurveEncoder.encode(recipe))
    }

    /// The regression. Before the fix this decoded to `0.0` with `lostFields`
    /// carrying only `stagePriority` and `finalStageWait`.
    @Test("A destroyed flow target is reported lost in variable-pressure mode")
    func variablePressureReportsLoss() throws {
        let decoded = try Self.roundTrip(Self.recipe(mode: .variablePressure, priority: .pressure))
        guard case .slot(let recipe) = decoded.curve else {
            Issue.record("expected a slot recipe")
            return
        }
        #expect(recipe.stages[0].flow == 0)
        #expect(decoded.lostFields.contains(.flowTarget(stageIndex: 0)))
    }

    /// The behaviour that was already right must not regress.
    @Test("Constant-pressure mode still reports the loss it always did")
    func constantPressureStillReportsLoss() throws {
        let decoded = try Self.roundTrip(Self.recipe(mode: .constantPressure, priority: .pressure))
        #expect(decoded.lostFields.contains(.flowTarget(stageIndex: 0)))
    }

    /// A surviving target must not be reported as lost — otherwise the section
    /// becomes noise and stops being read, which is the failure mode the
    /// filtering in the editor exists to avoid.
    @Test("A flow target that survives is not reported lost")
    func survivingTargetIsNotReported() throws {
        let decoded = try Self.roundTrip(Self.recipe(mode: .constantPressure, priority: .flow))
        guard case .slot(let recipe) = decoded.curve else {
            Issue.record("expected a slot recipe")
            return
        }
        #expect(recipe.stages[0].flow == 2.5)
        #expect(!decoded.lostFields.contains(.flowTarget(stageIndex: 0)))
    }
}


// MARK: - Reading a slot back off the machine

/// The codec's first validation against a real machine-authored curve.
///
/// Everything else in this file is the codec checked against the vendor's own
/// JavaScript — two readings of one source. These tests check it against the
/// Lita: the curve that was sitting on the owner's shortcut key 2, read over
/// FC03 in Run 09, decoded here, and then *independently confirmed by watching
/// the machine run it*. A blind-basket shot of that same profile traced ~1.0
/// bar of pre-infusion, ~8 s at zero pressure, a ramp to a ~8.0 bar hold and a
/// ~6.0 bar tail — which is this decode, in water.
///
/// See a research note that is not in the public release §3 and §3c.
@Suite("Curve codec — a slot read back off the machine")
struct ReadBackBlockTests {

    private func recipe(_ decoded: DecodedCurve) throws -> SlotRecipe {
        guard case .slot(let recipe) = decoded.curve else {
            Issue.record("expected a slot recipe")
            throw CurveCodecError.notDecodable("not a slot recipe")
        }
        return recipe
    }

    @Test("The fixture is the whole 167-register slot, not just the interesting part")
    func fixtureIsTheFullSlot() {
        // A vector trimmed to the first 32 registers would still decode, and
        // would stop exercising the thing most likely to break: walking to an
        // end marker across a long zero tail.
        #expect(Vector.slotTwoReadBack.count == 167)
        #expect(Vector.slotTwoReadBack.count == BrewCurveLayout.slotCapacity)
    }

    @Test("The block re-windows to one operation per stage on the 9-register stride")
    func blockRewindows() throws {
        let ops = try BrewCurveDecoder.operations(block: Vector.slotTwoReadBack, from: .key2)
        #expect(ops == Vector.slotTwoReadBackOps)
    }

    @Test("It decodes to the resident slot-2 profile")
    func decodesToTheResidentProfile() throws {
        let recipe = try recipe(
            try BrewCurveDecoder.decode(block: Vector.slotTwoReadBack, from: .key2))
        #expect(recipe.slot == .key2)
        #expect(recipe.mode == .constantPressure)
        #expect(recipe.brewByWeight)
        #expect(recipe.variableSpeed)
        #expect(!recipe.directExtraction)
        #expect(recipe.weight == 36)
        #expect(recipe.water == 0)
        #expect(recipe.stages.count == 3)
    }

    /// The assertion that makes this a hardware validation rather than a
    /// self-consistency check: these three numbers were later measured.
    @Test("The decoded pressures are the plateaus the machine actually ran")
    func pressuresMatchTheMeasuredPlateaus() throws {
        let recipe = try recipe(
            try BrewCurveDecoder.decode(block: Vector.slotTwoReadBack, from: .key2))
        #expect(recipe.stages.map(\.bar) == [1.0, 8.0, 6.0])
        #expect(recipe.stages.map(\.time) == [10, 10, 50])
        // Stage 0's wait is the ~8 s at zero pressure between pre-infusion and
        // the ramp — the machine's "10 second bloom wait", in a register.
        #expect(recipe.stages.map(\.awaitTime) == [10, 0, 0])
    }

    /// The bug this path exists to prevent, pinned so it cannot come back.
    @Test("Contiguous slicing mis-columns every stage after the first")
    func contiguousSlicingMisColumns() throws {
        // Stride 6 instead of 9: stage 0 still lands, so the failure looks like
        // a plausible profile rather than an error. That is what makes it worth
        // a test of its own.
        var naive: [CurveWriteOperation] = [
            .writeRegisters(
                address: 2560, declaredQuantity: 7,
                registers: Array(Vector.slotTwoReadBack[0..<7]))
        ]
        for index in 0..<3 {
            let low = 8 + 6 * index
            naive.append(
                .writeRegisters(
                    address: UInt16(2568 + 6 * index), declaredQuantity: 6,
                    registers: Array(Vector.slotTwoReadBack[low..<(low + 6)])))
        }
        let bars = try recipe(try BrewCurveDecoder.decode(naive)).stages.map(\.bar)
        #expect(bars == [1.0, 0.0, 0.0])
        #expect(bars != [1.0, 8.0, 6.0])
    }

    /// The strongest check available: it closes the loop against registers
    /// nobody in this project wrote.
    @Test("Decode then re-encode reproduces the machine's own registers")
    func roundTripsToTheSameRegisters() throws {
        var recipe = try recipe(
            try BrewCurveDecoder.decode(block: Vector.slotTwoReadBack, from: .key2))
        recipe.flow = 0   // carried by no register in this profile
        let reencoded = try BrewCurveEncoder.encode(recipe).filter {
            if case .writeRegisters = $0 { return true }
            return false
        }
        #expect(reencoded == Vector.slotTwoReadBackOps)
    }

    @Test("The display mode is reported missing rather than guessed")
    func displayModeIsReportedMissing() throws {
        // Register 87+k is outside the slot, so a block read cannot carry it.
        let decoded = try BrewCurveDecoder.decode(block: Vector.slotTwoReadBack, from: .key2)
        #expect(decoded.lostFields.contains(.displayModeOutsideBlock))
    }

    /// Keys 1, 3 and 4 read all-zero on the owner's machine.
    @Test("An unwritten slot is refused, not decoded into a plausible recipe")
    func unwrittenSlotIsRefused() {
        for slot in [BrewSlot.key1, .key3, .key4] {
            #expect(throws: CurveCodecError.slotIsEmpty(slot)) {
                try BrewCurveDecoder.decode(
                    block: Array(repeating: 0, count: 167), from: slot)
            }
        }
    }

    /// Decoding an empty slot would produce a brew-by-weight direct-extraction
    /// recipe with a 0 g target — plausible-looking, and exactly the zero-target
    /// profile the machine accepts and then silently refuses to brew.
    @Test("…and what it would have decoded to is the dangerous shape")
    func whatAnEmptySlotWouldHaveDecodedTo() throws {
        let empty: [UInt16] = Array(repeating: 0, count: 167)
        let header = Array(empty[0..<7])
        #expect(header[0] == 0)   // reads as "scale present"
        #expect(header[2] == 0)   // reads as "direct extraction"
        #expect(header[5] == 0)   // reads as a 0 g target
    }

    @Test("A block with no end marker is refused rather than truncated")
    func missingEndMarkerIsRefused() {
        var registers = Vector.slotTwoReadBack
        registers[30] = 0   // clear the only end marker
        #expect(throws: CurveCodecError.self) {
            try BrewCurveDecoder.decode(block: registers, from: .key2)
        }
    }

    @Test("A block too short to hold a header and a stage is refused")
    func shortBlockIsRefused() {
        #expect(throws: CurveCodecError.self) {
            try BrewCurveDecoder.decode(block: [0, 1, 1, 1, 0, 36, 0], from: .key2)
        }
    }

    /// Only the marker ends the walk. Nothing in the observed profile exercises
    /// this, so it is constructed.
    @Test("The walk stops at the end marker, not at the first zeroed stage")
    func walkStopsAtTheMarkerNotTheFirstZeroStage() throws {
        var registers = [UInt16](repeating: 0, count: 167)
        registers[1] = 1
        registers[2] = 1
        registers[3] = 1
        registers[5] = 36
        registers[8] = 5
        registers[9] = 20                       // stage 0 — 5 s @ 2.0 bar
        // stage 1's window (17…22) stays entirely zero
        registers[26] = 40
        registers[27] = 70
        registers[30] = 1                       // stage 2 — 40 s @ 7.0 bar, end marker
        let recipe = try recipe(try BrewCurveDecoder.decode(block: registers, from: .key2))
        #expect(recipe.stages.count == 3)
        #expect(recipe.stages.map(\.bar) == [2.0, 0.0, 7.0])
    }
}

// MARK: - What the machine does with a mode-2 frame

/// The firmware settled the mode-2 frame investigation, and these pin the consequences.
///
/// `modbus_rtu_slave_uart4_esp32`'s FC10 branch opens with
/// `if ((byte)param_1[6] + 9 != param_4) return;` — byteCount against the
/// received frame length. The vendor's mode-2 stage write declares 12 data
/// bytes and carries 10, so it is **silently discarded**: no exception
/// response, nothing on the wire. See
/// a research note that is not in the public release.
@Suite("Curve codec — the mode-2 frame the machine rejects")
struct ModeTwoFrameTests {

    /// A full FC10 frame is `byteCount + 9` bytes: slave, function, address×2,
    /// quantity×2, byteCount, data, CRC×2. This is the firmware's own check.
    private func framedLength(registerCount: Int) -> Int { 1 + 1 + 2 + 2 + 1 + registerCount * 2 + 2 }
    private func requiredLength(declaredQuantity: Int) -> Int { declaredQuantity * 2 + 9 }

    @Test("A mode-1 stage satisfies the firmware's length gate")
    func modeOnePasses() throws {
        let ops = try BrewCurveEncoder.encode(Vector.twoStage)
        for case .writeRegisters(_, let quantity, let registers) in ops {
            #expect(framedLength(registerCount: registers.count)
                == requiredLength(declaredQuantity: quantity))
        }
    }

    /// ⚠️ The whole issue, in one assertion.
    @Test("A mode-2 stage is two bytes short of what it declares, and is dropped")
    func modeTwoIsDropped() throws {
        let ops = try BrewCurveEncoder.encode(Vector.modeTwo)
        let stages = ops.filter {
            if case .writeRegisters(let address, _, _) = $0 { return address != 2560 }
            return false
        }
        #expect(!stages.isEmpty, "the vector must still produce stage writes")

        for case .writeRegisters(_, let quantity, let registers) in stages {
            #expect(quantity == 6, "the vendor hardcodes onePassageNum = 6")
            #expect(registers.count == 5, "…while pushing only five registers in mode 2")
            let actual = framedLength(registerCount: registers.count)
            let required = requiredLength(declaredQuantity: quantity)
            #expect(actual == 19)
            #expect(required == 21)
            #expect(actual != required, "this frame is what the firmware discards")
        }
    }

    /// The header is well-formed, which is what makes the failure so quiet: a
    /// vendor mode-2 upload leaves a slot whose header describes a curve whose
    /// stages never arrived.
    @Test("The mode-2 header is well formed even though its stages are not")
    func modeTwoHeaderIsFine() throws {
        let ops = try BrewCurveEncoder.encode(Vector.modeTwo)
        guard case .writeRegisters(let address, let quantity, let registers) = ops[0] else {
            Issue.record("expected a header write")
            return
        }
        #expect(address == BrewSlot.key2.baseAddress)
        #expect(quantity == registers.count)
        #expect(framedLength(registerCount: registers.count)
            == requiredLength(declaredQuantity: quantity))
    }

    /// Our own frames cannot be malformed this way at all.
    ///
    /// `LitaOperation.writeRegisters` carries no declared quantity — the byte
    /// count is derived from the values — so the vendor's shape exists in this
    /// codebase only as `CurveWriteOperation.declaredQuantity`, which has no
    /// bridge to the wire. `isSelfConsistent` is how that is surfaced, and it
    /// now has a confirmed meaning: **the machine will drop this**.
    @Test("isSelfConsistent marks exactly the frames the firmware discards")
    func selfConsistencyMatchesTheFirmwareGate() throws {
        for op in try BrewCurveEncoder.encode(Vector.twoStage) {
            #expect(op.isSelfConsistent)
        }
        let modeTwo = try BrewCurveEncoder.encode(Vector.modeTwo)
        #expect(modeTwo.contains { !$0.isSelfConsistent })
        for case .writeRegisters(_, let quantity, let registers) in modeTwo
        where quantity != registers.count {
            #expect(framedLength(registerCount: registers.count)
                != requiredLength(declaredQuantity: quantity))
        }
    }

    /// Stage times are whole seconds: the firmware multiplies stage `+0` and
    /// `+3` by 1000 into milliseconds at shot start. The curve-encoding decode left this open.
    @Test("The resolved uncertainties are out of the list shown to users")
    func resolvedUncertaintiesAreRetired() {
        #expect(!CurveUncertainty.all.contains(.stageTimeUnit))
        #expect(!CurveUncertainty.all.contains(.freeFlowBlockAddress))
        #expect(
            !CurveUncertainty.all.contains(.mode2Shortfall),
            "mode 2 is uploadable through the corrected encoding")
        // Still reachable as declarations — the record of what was doubted
        // should not vanish just because it was answered.
        #expect(CurveUncertainty.stageTimeUnit.summary.hasPrefix("RESOLVED"))
        #expect(CurveUncertainty.freeFlowBlockAddress.summary.hasPrefix("RESOLVED"))
        #expect(CurveUncertainty.mode2Shortfall.summary.hasPrefix("RESOLVED"))
    }

    @Test("A recipe still surfaces the mode-2 warning before anyone authors one")
    func modeTwoStillWarns() {
        let recipe = SlotRecipe(slot: .key2, mode: .variablePressure, water: 30, stages: [
            BrewStage(time: 5, flow: 3.5)
        ])
        #expect(CurveMode.variablePressure.requiresCorrectedEncoding)
        #expect(CurveUncertainty.affecting(.slot(recipe)).contains(.modeTwoPressureSource))
    }

    // MARK: - Mode 2, corrected

    @Test("The corrected mode-2 stage is six registers with the selector at +1")
    func correctedModeTwoIsSixWide() throws {
        // The frame the machine accepts and runs. Verified on the firmware
        // the emulation (`ModeTwoStages`), not inferred from
        // mode 1's symmetry: a 6-wide mode-2 record honours +3 as the wait and
        // +4 as the end marker exactly as mode 1 does.
        let recipe = SlotRecipe(
            slot: .key2, mode: .variablePressure, variableSpeed: false, water: 30, flow: 2.0,
            stages: [
                BrewStage(time: 5, awaitTime: 3, pumpSet: .brewPump),
                BrewStage(time: 20, pumpSet: .brewAndPressureRegulated),
            ])
        let ops = try BrewCurveEncoder.encode(recipe, modeTwo: .corrected)
        var stages: [[UInt16]] = []
        for op in ops {
            guard case .writeRegisters(_, let quantity, let registers) = op, quantity == 6
            else { continue }
            stages.append(registers)
        }
        #expect(stages.count == 2)
        // [time, selector, flow x10, await, end, 0]
        #expect(stages.first == [5, 1, 20, 3, 0, 0])
        #expect(stages.last == [20, 2, 20, 0, 1, 0])
    }

    @Test("Every corrected mode-2 frame is self-consistent; every vendor one is not")
    func correctedModeTwoFramesAreWellFormed() throws {
        // The whole point. `isSelfConsistent` is byteCount-vs-quantity, which is
        // exactly the gate the machine applies (`LitaLimits.answersFrame`), so
        // this is the assertion that mode 2 can now be sent at all.
        let corrected = try BrewCurveEncoder.encode(Vector.modeTwo, modeTwo: .corrected)
        let badlyFramed = corrected.filter { !$0.isSelfConsistent }
        #expect(badlyFramed.isEmpty, "every corrected frame must pass the machine's length gate")

        let vendor = try BrewCurveEncoder.encode(Vector.modeTwo, modeTwo: .vendor)
        let vendorBad = vendor.filter { !$0.isSelfConsistent }
        #expect(!vendorBad.isEmpty, "the mirror still mirrors")
    }

    @Test("The default is still the vendor's frame — correcting it is a decision")
    func theDefaultIsUnchanged() throws {
        // said "do not silently fix the frame in our encoder". Settling
        // the question does not change that: a caller that switches to the
        // corrected encoding should be findable by grep.
        let byDefault = try BrewCurveEncoder.encode(Vector.modeTwo)
        let explicit = try BrewCurveEncoder.encode(Vector.modeTwo, modeTwo: .vendor)
        #expect(byDefault == explicit)
    }

    @Test("Mode 1 encodes identically whichever mode-2 setting is passed")
    func theSwitchDoesNotReachModeOne() throws {
        // The correction touches one register in one mode. If it ever leaks
        // into mode 1 it would overwrite the pressure setpoint with a selector,
        // which is a shot at the wrong pressure rather than a shot that does
        // not run — a worse failure and a quieter one.
        for vector in [Vector.twoStage, Vector.flowPriority] {
            let asVendor = try BrewCurveEncoder.encode(vector, modeTwo: .vendor)
            let asCorrected = try BrewCurveEncoder.encode(vector, modeTwo: .corrected)
            #expect(asVendor == asCorrected)
        }
    }

    @Test("A pump set survives a document round trip, and an old document still loads")
    func pumpSetRoundTrips() throws {
        let recipe = SlotRecipe(
            slot: .key2, mode: .variablePressure, water: 30,
            stages: [BrewStage(time: 5, pumpSet: .brewAndPressureRegulated)])
        let data = try BrewCurveIO.json(.slot(recipe))
        guard case .slot(let back) = try BrewCurveIO.decodeJSON(data) else {
            Issue.record("expected a slot recipe back")
            return
        }
        #expect(back.stages[0].pumpSet == .brewAndPressureRegulated)

        // And the compatibility half. Written out by hand with **no** `pump_set`
        // key rather than by deleting one from the encoder's output: every
        // document saved before mode 2 was authorable looks like this, those are
        // real files on real disks, and a test that starts from today's encoder
        // cannot prove they still load.
        let beforeThisChange = """
            {"schema_version":1,"mode":2,"name":"Old","key_num":2,"display_mode":0,
             "brew_by_weight":false,"water":30,"weight":0,"auto_link_open":0,
             "variable_speed":true,"direct_extraction":false,"flow":3.0,
             "stages":[{"time":5,"bar":0.0,"flow":3.5,"await_time":3,"priority":0}]}
            """
        guard case .slot(let old) = try BrewCurveIO.decodeJSON(Data(beforeThisChange.utf8))
        else {
            Issue.record("a document with no pump set should still load")
            return
        }
        #expect(old.stages[0].pumpSet == .brewPump, "absent means the plain single pump")
        #expect(old.stages[0].time == 5, "and the rest of it survives too")
    }
}

// MARK: - The open-ended ceiling

/// A zero brew target is refused, so an "open-ended" shot still has to name a
/// number. These assert the number is **derived** rather than picked, which was
/// the whole of the zero-target header question's remaining item.
@Suite("Open-ended shot ceiling")
struct OpenEndedCeilingTests {

    /// The highest pump flow anyone has measured: register 18 peaking at 9 mL/s
    /// on a shot averaging ~8.4 mL/s (Run 02).
    private let measuredPeakPumpFlow = 9.0

    /// What reaches the cup on an espresso, which is a different quantity and
    /// several times smaller.
    private let typicalCupFlow = 2.0

    @Test("The volume ceiling is the largest backstop the rail can carry")
    func volumeCeilingIsTheRailMaximum() {
        // The machine could pump 450 x 9 = 4050 mL before its own cap fires,
        // which is above the rail. So the rail maximum is the largest backstop
        // that can be authored, and anything smaller is a tighter stop than the
        // machine itself would impose.
        let mostTheMachineCouldPump = Double(CurveLimits.shotSeconds) * measuredPeakPumpFlow
        #expect(mostTheMachineCouldPump > Double(CurveLimits.water.upperBound))
        #expect(CurveLimits.openEndedVolumeCeiling == CurveLimits.water.upperBound)
    }

    @Test("It is a real terminus, not a formality — and far outside a real shot")
    func theVolumeCeilingCanStillFire() {
        // Honesty about the thing it does not do. At peak pump flow it fires at
        // ~222 s: half the machine's cap, and ~6x the longest espresso anyone
        // pulls. Worth stating, because calling it "unreachable" would be wrong.
        let secondsToReach = Double(CurveLimits.openEndedVolumeCeiling) / measuredPeakPumpFlow
        #expect(secondsToReach < Double(CurveLimits.shotSeconds), "it can fire first")
        #expect(secondsToReach > 120, "but never inside a real extraction")

        // And the number it replaces. 200 mL fires at ~22 s, which is *inside*
        // a normal shot — an operative stop wearing a backstop's name.
        #expect(200.0 / measuredPeakPumpFlow < 30)
    }

    @Test("On the weight axis the machine's own cap always fires first")
    func theWeightCeilingIsProvablyNonOperative() {
        // The asymmetry is real: one axis counts water through the pump, the
        // other counts coffee in the cup, and they accumulate at very different
        // rates. Averaging the two into one number would lose this.
        let secondsToReach = Double(CurveLimits.openEndedWeightCeiling) / typicalCupFlow
        #expect(
            secondsToReach > Double(CurveLimits.shotSeconds),
            "the weight ceiling must be unreachable before the 450 s cap")
    }

    @Test("A curve authored with either ceiling encodes")
    func theCeilingsAreActuallyUsable() throws {
        for (byWeight, water, weight) in [
            (false, CurveLimits.openEndedVolumeCeiling, 0),
            (true, 0, CurveLimits.openEndedWeightCeiling),
        ] {
            let recipe = SlotRecipe(
                slot: .key2, brewByWeight: byWeight, water: water, weight: weight,
                stages: [BrewStage(time: 25, bar: 9, flow: 2)])
            #expect(throws: Never.self) { try BrewCurveEncoder.encode(recipe) }
        }
    }
}
