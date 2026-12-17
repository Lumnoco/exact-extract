/// Register-level encode/decode for ``BrewCurve``.
///
/// The Swift half of a pair. `tools/curve_codec.py` is the reference
/// implementation, `tests/vectors/curve-encoding.json` is the authoritative
/// layout, and `BrewCurveTests` transcribes the same worked examples as literals
/// so the two cannot drift. Anywhere the two could plausibly disagree — rounding
/// mode, the mode-2 quantity, the free-block address discontinuity — there is a
/// test whose name says which failure it pins.
///
/// ### This stops at the register level, deliberately
///
/// No slave id, no byte count, no CRC, no ASCII-hex. ``ModbusEncoder`` owns
/// framing and there is exactly one framer in this codebase. The Python
/// reference makes the same cut for the same reason.
///
/// ### And it does not send anything
///
/// ``CurveWriteOperation`` is not ``LitaOperation``. Converting between them is
/// not implemented, and that is the point: `SafetyPolicy` blocks every FC10 to a
/// slot base pending the mode-2 frame investigation, so a bridge from this type to the command queue
/// would be a bridge to a refusal at best and a way around the gate at worst.
/// Encoding exists so a curve can be *inspected* — which is exactly what a
/// protocol-exploration app should let you do with something it will not
/// send.

import Foundation

// MARK: - Operations

/// One register-level write, before framing.
///
/// - Important: ``declaredQuantity`` is stored separately from
///   `registers.count` on purpose. For ``CurveMode/variablePressure`` the vendor
///   declares six registers and supplies five, and a type that derived
///   the quantity from the array could not represent that at all — it would
///   silently "fix" the very thing we are not allowed to fix.
public enum CurveWriteOperation: Sendable, Equatable {

    /// FC10.
    case writeRegisters(address: UInt16, declaredQuantity: Int, registers: [UInt16])

    /// FC06.
    case writeRegister(address: UInt16, value: UInt16)

    /// FC05. The vendor pulses: one operation on, one operation off.
    case writeCoil(address: UInt16, on: Bool)

    public var address: UInt16 {
        switch self {
        case .writeRegisters(let address, _, _): address
        case .writeRegister(let address, _): address
        case .writeCoil(let address, _): address
        }
    }

    /// Whether the frame this becomes will be self-consistent.
    ///
    /// `false` only for a mode-2 stage record. Surfaced rather than asserted:
    /// the whole point is that we reproduce the vendor's malformed frame and
    /// *say so*, rather than emitting a corrected one the machine may reject.
    public var isSelfConsistent: Bool {
        switch self {
        case .writeRegisters(_, let quantity, let registers): quantity == registers.count
        case .writeRegister, .writeCoil: true
        }
    }
}

/// Why a curve could not be encoded or decoded.
public enum CurveCodecError: Error, Sendable, Equatable {

    /// Mode 3 handed to the slot encoder, or 1/2 to the free encoder.
    case wrongEncoderForMode(CurveMode)

    /// A value outside ``CurveLimits``.
    case valueOutOfRange(field: String, value: Double, allowed: ClosedRange<Double>)

    /// A value that is not a finite number at all.
    ///
    /// Its own case because the Python reference lets NaN slip past its range
    /// check (`NaN < low` and `NaN > high` are both false) and only fails later,
    /// inside the conversion. Swift would not fail there — `Int(Double.nan)`
    /// traps — so this is checked up front. A deliberate, documented divergence
    /// in *where* the error is raised, not in which inputs are rejected.
    case valueNotFinite(field: String)

    /// More stages than ``BrewCurveLayout/maxStages``.
    case tooManyStages(supplied: Int, limit: Int)

    /// A free curve with no points, or more than 128.
    case pointCountOutOfRange(supplied: Int, limit: Int)

    /// A register value that will not fit 16 bits.
    case registerOutOfRange(field: String, value: Int)

    /// The active brew target is zero.
    ///
    /// Its own case rather than a tightened range, because the consequence is
    /// unlike every other validation failure here: the machine **accepts** a
    /// profile with a zero target — every register write echoes a normal Modbus
    /// response — and then coil 150 does nothing. The pumps never trigger, no
    /// exception comes back, and nothing on the wire says why. It is
    /// indistinguishable from a client that failed to send the start command.
    ///
    /// `field` is whichever axis was live: `weight` for brew-by-weight, `water`
    /// otherwise.
    case brewTargetIsZero(field: String)

    /// The op list handed to the decoder is not a curve.
    case notDecodable(String)

    /// A slot read back off the machine holds no recipe — every register zero.
    ///
    /// Its own case because "this shortcut key has never been written" is a
    /// normal thing to find, not malformed input: Run 09 read all four slots on
    /// a machine in daily use and found three of them empty (keys 1, 3, 4). A
    /// caller walking the slots wants to skip these, not treat them as errors.
    ///
    /// It also matters that this is *refused* rather than decoded. An all-zero
    /// header is not neutral — offset 0 reads as "scale present", offset 2 as
    /// "direct extraction", offset 5 as a 0 g target — so decoding it would
    /// hand back a plausible brew-by-weight recipe with a zero target, which is
    /// exactly the profile ``brewTargetIsZero`` exists to refuse. Empty must not
    /// be able to masquerade as authored.
    case slotIsEmpty(BrewSlot)
}

// MARK: - Encoder

public enum BrewCurveEncoder {

    /// Which of the two mode-2 stage encodings to emit.
    ///
    /// There are two, they differ, and **only one of them reaches the machine**.
    /// Both are kept because they answer different questions.
    public enum ModeTwoEncoding: Sendable, Equatable, Hashable, CaseIterable {

        /// What the vendor app emits: **five** registers under a declared
        /// quantity of six, with flow × 10 at field `+1`.
        ///
        /// The machine **drops this frame**. `byteCount + 9 != frameLength` —
        /// byteCount 12, length 19, required 21 — a silent discard with no
        /// exception response (`LitaLimits.answersFrame`, executed on the
        /// firmware). And were it ever accepted, `+1` is a selector that flow ×
        /// 10 does not match, so no actuator would start and every field after
        /// it would sit one slot low: the end marker lands where the machine
        /// reads the wait, so the shot never terminates and sticks at state 21.
        ///
        /// Kept, and still the **default**, because it is the tested record of
        /// what the vendor does — `examples[2]` in
        /// `tests/vectors/curve-encoding.json` is this frame. A mirror that
        /// quietly improved on its subject would stop being a mirror.
        case vendor

        /// **Six** registers, with ``ModeTwoPumpSet`` at field `+1` — the frame
        /// the machine accepts and runs.
        ///
        /// Verified by execution, not by symmetry with mode 1: a 6-wide mode-2
        /// record honours `+3` as the wait and `+4` as the end marker exactly as
        /// mode 1 does, and selector 1 and 2 start the actuators they should
        /// (`ModeTwoStages`).
        ///
        /// Opt-in rather than default so that switching to it is a decision
        /// some caller made and can be found, which is what the mode-2 frame investigation meant by
        /// "do not silently fix the frame in our encoder".
        case corrected
    }

    /// Encode any curve, dispatching on mode. Mirror of `curve_codec.encode`.
    public static func encode(
        _ curve: BrewCurve, modeTwo: ModeTwoEncoding = .vendor
    ) throws -> [CurveWriteOperation] {
        switch curve {
        case .slot(let recipe): try encode(recipe, modeTwo: modeTwo)
        case .free(let free): try encode(free)
        }
    }

    // MARK: Slot recipe

    /// Mirror of `curve_codec.encode_slot_recipe`.
    public static func encode(
        _ recipe: SlotRecipe, modeTwo: ModeTwoEncoding = .vendor
    ) throws -> [CurveWriteOperation] {
        guard recipe.mode != .free else { throw CurveCodecError.wrongEncoderForMode(.free) }
        try validate(recipe)

        let base = recipe.slot.baseAddress
        var ops: [CurveWriteOperation] = []

        // Header — 7 registers at the slot base.
        //
        // Registers 0 and 2 are *inverted* relative to how they read in English
        // (`scale_present` is 0 when a scale is present). That is not a
        // transcription slip; the vendor's own comments gloss them as 有称/无称
        // and 直萃/多段水, and the polarity is deliberate. Reproduced exactly.
        let header: [Int] = [
            recipe.brewByWeight ? 0 : 1,
            recipe.mode == .constantPressure ? 1 : 0,
            recipe.directExtraction ? 0 : 1,
            recipe.variableSpeed ? 1 : 0,
            recipe.brewByWeight ? 0 : recipe.water,
            recipe.brewByWeight ? recipe.weight : 0,
            recipe.autoLinkOpen,
        ]
        ops.append(
            .writeRegisters(
                address: base,
                declaredQuantity: header.count,
                registers: try registers(header, field: "header")))

        let bodyAddress = base + UInt16(BrewCurveLayout.stageOffset)

        if recipe.directExtraction {
            // 直萃 — a single 5-register record that replaces every stage.
            let body: [Int] = [0, 0, scaled(recipe.flow, by: 10), 0, 1]
            ops.append(
                .writeRegisters(
                    address: bodyAddress,
                    declaredQuantity: body.count,
                    registers: try registers(body, field: "direct body")))
        } else if recipe.stages.isEmpty {
            // The vendor's placeholder. Distinct from "one zeroed stage": it is
            // 6 registers with the end marker set and nothing else, and it
            // leaves the rest of the slot at whatever the firmware last held.
            ops.append(
                .writeRegisters(
                    address: bodyAddress,
                    declaredQuantity: BrewCurveLayout.emptyBodyRegisters.count,
                    registers: BrewCurveLayout.emptyBodyRegisters))
        } else {
            var address = bodyAddress
            for (index, stage) in recipe.stages.enumerated() {
                let values = stageRegisters(
                    recipe, stage, isLast: index == recipe.stages.count - 1,
                    modeTwo: modeTwo)
                // `declaredQuantity` is the vendor's hardcoded `onePassageNum`,
                // which is 6 in both modes. Under `.vendor` in mode 2 that
                // leaves `values` holding only 5, which is the mode-2 frame investigation verbatim and
                // the reason the machine discards the frame. Under `.corrected`
                // the two agree and the frame lands.
                ops.append(
                    .writeRegisters(
                        address: address,
                        declaredQuantity: BrewCurveLayout.stageDeclaredCount,
                        registers: try registers(values, field: "stage[\(index)]")))
                address += UInt16(BrewCurveLayout.stageStride)
            }
        }

        // Trailer — one write. The 79 / 358 / 362 / 366 / 158 writes belong to
        // free mode only; an earlier draft of the protocol doc had them here.
        ops.append(
            .writeRegister(
                address: BrewCurveLayout.displayModeRegisterBase + UInt16(recipe.slot.offset),
                value: BrewCurveLayout.slotDisplayModeValue))
        return ops
    }

    /// One stage record. Mirror of `curve_codec._stage_registers`.
    ///
    /// Six registers in mode 1, and in mode 2 either five (``ModeTwoEncoding``
    /// `.vendor`, the vendor's shortfall) or six (`.corrected`). The caller
    /// supplies the declared quantity, which is 6 in every case.
    private static func stageRegisters(
        _ recipe: SlotRecipe, _ stage: BrewStage, isLast: Bool,
        modeTwo: ModeTwoEncoding
    ) -> [Int] {
        var values = [stage.time]

        if recipe.mode == .constantPressure {
            // Suppressed to 0 rather than omitted, so the authored bar is lost
            // on the wire. ``BrewCurveDecoder`` reports that as a lost field.
            values.append(stage.priority.suppressesPressureTarget ? 0 : scaled(stage.bar, by: 10))
        } else if modeTwo == .corrected {
            // The register mode 1 spends on a pressure setpoint, mode 2 spends
            // on a pump selector. Writing it is the whole of the correction:
            // the five registers after it are identical either way, and it is
            // only their *position* that the vendor's omission destroys.
            values.append(stage.pumpSet.rawValue)
        }

        if recipe.variableSpeed {
            values.append(stage.priority.suppressesFlowTarget ? 0 : scaled(stage.flow, by: 10))
        } else {
            // 恒定变速 — every stage carries the recipe-level flow instead, and
            // the per-stage value never reaches the machine at all.
            values.append(scaled(recipe.flow, by: 10))
        }

        // The final stage's wait is forced to zero. A bloom authored on the last
        // stage is silently dropped by the vendor app; we drop it identically.
        values.append(contentsOf: isLast ? [0, 1] : [stage.awaitTime, 0])

        values.append(recipe.mode == .constantPressure ? stage.priority.rawValue : 0)
        return values
    }

    // MARK: Free curve

    /// Mirror of `curve_codec.encode_free_curve`.
    public static func encode(_ curve: FreeCurve) throws -> [CurveWriteOperation] {
        try validate(curve)

        let points = padded(curve.points)
        let k = UInt16(curve.slot.offset)
        var ops: [CurveWriteOperation] = []

        // Eight column-major blocks: {bar, rflow, weight, flow} × {0…63, 64…127}.
        // The column order is a literal array in the vendor source, not an
        // inference, and blocks 7/8 land at 1500/1564 rather than continuing the
        // run — see ``BrewCurveLayout/freeBlockAddresses``.
        let columns: [(field: String, scale: Int, extract: (CurvePoint) -> Double)] = [
            ("bar", 10, { $0.bar }),
            ("rflow", 1, { Double($0.rflow) }),
            ("weight", 1, { Double($0.weight) }),
            ("flow", 10, { $0.flow }),
        ]
        var block = 0
        for column in columns {
            for half in 0..<2 {
                let low = half * BrewCurveLayout.freeBlockWidth
                let values = (low..<(low + BrewCurveLayout.freeBlockWidth)).map {
                    scaled(column.extract(points[$0]), by: column.scale)
                }
                ops.append(
                    .writeRegisters(
                        address: BrewCurveLayout.freeBlockAddresses[block],
                        declaredQuantity: BrewCurveLayout.freeBlockWidth,
                        registers: try registers(values, field: "\(column.field) block \(block + 1)")))
                block += 1
            }
        }

        // Trailer, in the vendor's order. Two of the six carry no `+ k`, which
        // is consistent: only key 1 has a free slot.
        let target = curve.brewByWeight ? curve.weight : curve.water
        ops.append(
            .writeRegisters(
                address: BrewCurveLayout.freeScalePresentRegister,
                declaredQuantity: 1,
                registers: [curve.brewByWeight ? 0 : 1]))
        ops.append(
            .writeRegisters(
                address: BrewCurveLayout.displayModeRegisterBase,
                declaredQuantity: 1,
                registers: [UInt16(curve.displayMode.rawValue)]))
        ops.append(
            .writeRegister(
                address: BrewCurveLayout.freeFlowPriorityRegisterBase + k,
                value: UInt16(curve.flowPriority.rawValue)))
        ops.append(
            .writeRegister(
                address: BrewCurveLayout.freeTargetRegisterBase + k,
                value: try register(target, field: "free target")))
        ops.append(
            .writeRegister(
                address: BrewCurveLayout.freeAutoLinkRegisterBase + k,
                value: try register(curve.autoLinkOpen, field: "auto_link_open")))
        // 保存快捷键 — a pulse, so two operations rather than one.
        ops.append(.writeCoil(address: BrewCurveLayout.saveShortcutCoilBase + k, on: true))
        ops.append(.writeCoil(address: BrewCurveLayout.saveShortcutCoilBase + k, on: false))
        return ops
    }

    /// Mirror of `BleMakeService.ensureDataLength` / `curve_codec.pad_points`.
    ///
    /// Repeats the last point to exactly 128, zeroing `time` and `rflow` on each
    /// copy. Only the Dart build does this; the JavaScript assumes the caller
    /// already supplied 128. We follow the Dart because it is what actually
    /// ships to phones, and because the JavaScript's assumption is not one an
    /// editor can make.
    public static func padded(_ points: [CurvePoint]) -> [CurvePoint] {
        guard let last = points.last, points.count < BrewCurveLayout.freePointCount else {
            return points
        }
        var template = last
        template.time = 0
        template.rflow = 0
        return points + Array(
            repeating: template, count: BrewCurveLayout.freePointCount - points.count)
    }

    // MARK: Validation

    private static func validate(_ recipe: SlotRecipe) throws {
        try check(Double(recipe.water), "water", CurveLimits.water)
        try check(Double(recipe.weight), "weight", CurveLimits.weight)
        try check(recipe.flow, "flow", CurveLimits.flow)
        try checkBrewTarget(brewByWeight: recipe.brewByWeight, water: recipe.water,
                            weight: recipe.weight)
        guard recipe.stages.count <= BrewCurveLayout.maxStages else {
            throw CurveCodecError.tooManyStages(
                supplied: recipe.stages.count, limit: BrewCurveLayout.maxStages)
        }
        for (index, stage) in recipe.stages.enumerated() {
            try check(Double(stage.time), "stages[\(index)].time", CurveLimits.time)
            try check(Double(stage.awaitTime), "stages[\(index)].awaitTime", CurveLimits.awaitTime)
            try check(stage.flow, "stages[\(index)].flow", CurveLimits.flow)
            try check(
                Double(stage.priority.rawValue), "stages[\(index)].priority", CurveLimits.priority)
            // `bar` is only range-checked in the mode that writes it, matching
            // the reference: a mode-2 recipe carrying a nonsense bar is not an
            // error, because that value never reaches the wire.
            if recipe.mode == .constantPressure {
                try check(stage.bar, "stages[\(index)].bar", CurveLimits.bar)
            }
        }
    }

    private static func validate(_ curve: FreeCurve) throws {
        guard (1...BrewCurveLayout.freePointCount).contains(curve.points.count) else {
            throw CurveCodecError.pointCountOutOfRange(
                supplied: curve.points.count, limit: BrewCurveLayout.freePointCount)
        }
        for (index, point) in curve.points.enumerated() {
            try check(point.bar, "points[\(index)].bar", CurveLimits.bar)
            try check(point.flow, "points[\(index)].flow", CurveLimits.flow)
        }
        let target = curve.brewByWeight ? curve.weight : curve.water
        try check(Double(target), "free target", CurveLimits.weight)
        try checkBrewTarget(brewByWeight: curve.brewByWeight, water: curve.water,
                            weight: curve.weight)
    }

    /// Refuse a zero on whichever axis is the live brew target.
    ///
    /// `brewByWeight` picks the axis: header offset 5 (`weight`, grams) carries
    /// the target and offset 4 is hard-zeroed, or the two swap. Only the live
    /// one is checked — the other is *supposed* to be zero.
    ///
    /// Reported by a third-party client that hit it on real hardware while
    /// trying to run an open-ended shot by leaving the target unset.
    /// Their evidence does not distinguish "only the active axis matters" from
    /// something stranger, and it does not need to: an encoder whose valid range
    /// includes a value that kills the brew is wrong either way.
    ///
    /// For a genuinely open-ended shot, use
    /// ``CurveLimits/openEndedVolumeCeiling`` or
    /// ``CurveLimits/openEndedWeightCeiling`` and stop the shot some other way —
    /// the scale, or the user. Those two are **derived** from the
    /// machine's own 450 s cap and the highest pump flow anyone has measured,
    /// rather than picked; their doc comments show the arithmetic and say which
    /// of the two axes can still fire.
    private static func checkBrewTarget(
        brewByWeight: Bool, water: Int, weight: Int
    ) throws {
        let (field, value) = brewByWeight ? ("weight", weight) : ("water", water)
        guard value > 0 else { throw CurveCodecError.brewTargetIsZero(field: field) }
    }

    private static func check(
        _ value: Double, _ field: String, _ allowed: ClosedRange<Double>
    ) throws {
        guard value.isFinite else { throw CurveCodecError.valueNotFinite(field: field) }
        guard allowed.contains(value) else {
            throw CurveCodecError.valueOutOfRange(field: field, value: value, allowed: allowed)
        }
    }

    private static func check(
        _ value: Double, _ field: String, _ allowed: ClosedRange<Int>
    ) throws {
        try check(value, field, Double(allowed.lowerBound)...Double(allowed.upperBound))
    }

    // MARK: Scalars

    /// `int(round(value * scale))`, with Python's rounding.
    ///
    /// - Important: `.toNearestOrEven` is not a stylistic choice. Python's
    ///   `round()` is banker's rounding and Swift's `.rounded()` is
    ///   half-away-from-zero, so `0.25 bar` encodes to 2 in the reference and
    ///   would encode to 3 here with the default. That is precisely the kind of
    ///   one-register drift the two-implementation convention exists to catch,
    ///   and `BrewCurveTests` pins it.
    static func scaled(_ value: Double, by scale: Int) -> Int {
        Int((value * Double(scale)).rounded(.toNearestOrEven))
    }

    private static func register(_ value: Int, field: String) throws -> UInt16 {
        guard CurveLimits.register.contains(value) else {
            throw CurveCodecError.registerOutOfRange(field: field, value: value)
        }
        return UInt16(value)
    }

    private static func registers(_ values: [Int], field: String) throws -> [UInt16] {
        try values.enumerated().map { try register($1, field: "\(field)[\($0)]") }
    }
}

// MARK: - Decoder

/// What survived a round trip, and what did not.
///
/// The encoding is lossy in ways that are easy to miss and expensive to
/// discover later, so the decoder reports them rather than handing back a curve
/// that merely *looks* like the one that went in.
public struct DecodedCurve: Sendable, Equatable {

    public let curve: BrewCurve

    /// Fields the wire format destroyed on the way out.
    public let lostFields: [LostCurveField]

    public init(curve: BrewCurve, lostFields: [LostCurveField]) {
        self.curve = curve
        self.lostFields = lostFields
    }
}

/// A field whose authored value the encoding does not preserve.
public enum LostCurveField: Sendable, Equatable, Hashable {

    /// Mode 2 hard-zeroes the priority register, so a decoder cannot tell a
    /// suppressed flow target from a genuine zero. The single most misleading
    /// thing about this format.
    case stagePriority(stageIndex: Int)

    /// `priority == 1` zeroed this stage's pressure target on the wire.
    case pressureTarget(stageIndex: Int)

    /// `priority == 0` zeroed this stage's flow target on the wire.
    case flowTarget(stageIndex: Int)

    /// `variableSpeed` was clear, so every stage carried the recipe-level flow
    /// and the per-stage values were never sent.
    case perStageFlow

    /// The last stage's wait time, which the encoder forces to zero.
    case finalStageWait

    /// Free-curve point times, which are never written to any register.
    case pointTimes

    /// `real_mode` was not in the input, because it is not in the slot.
    ///
    /// Only ever reported by ``BrewCurveDecoder/decode(block:from:)``. The
    /// display mode lives in register `87 + k`, outside the slot's 167
    /// registers, so a block read simply cannot carry it — the decoded recipe
    /// holds the model's default and says so here rather than presenting a
    /// guess as read-back fact.
    case displayModeOutsideBlock
}

public enum BrewCurveDecoder {

    /// Decode a list of write ops back into a curve.
    ///
    /// Mirror of `curve_codec.decode`, including its dispatch rule: if any FC10
    /// lands on a free-curve block address it is a free curve, otherwise it is a
    /// slot recipe.
    public static func decode(_ ops: [CurveWriteOperation]) throws -> DecodedCurve {
        let freeAddresses = Set(BrewCurveLayout.freeBlockAddresses)
        let isFree = ops.contains { op in
            if case .writeRegisters(let address, _, _) = op { return freeAddresses.contains(address) }
            return false
        }
        return isFree ? try decodeFree(ops) : try decodeSlot(ops)
    }

    // MARK: Reading a slot back off the machine

    /// Decode a recipe from a contiguous FC03 block read at a slot base.
    ///
    /// ``decode(_:)`` consumes the app's own *write plan* — one operation per
    /// stage, each already sliced to width. A slot read back off the machine is
    /// not that shape: it is one flat run of registers with the stage records
    /// sitting inside it non-contiguously, six written registers in every nine
    /// and three reserved ones between them that nothing ever writes.
    ///
    /// - Important: slicing such a block contiguously *almost* works, which is
    ///   what makes it dangerous. Stage 0 lands correctly, so the times stay
    ///   plausible while `bar` and `flow` shift one column per stage — the
    ///   resident slot-2 profile decodes to `1.0, 0.0, 0.0` bar instead of
    ///   `1.0, 8.0, 6.0`. That is the failure this method exists to prevent,
    ///   and `BrewCurveTests` pins it.
    ///
    /// The stage walk is terminated by the **end marker**, never by running out
    /// of registers: a slot is 167 registers wide however few stages it holds,
    /// so the tail is padding and the marker is the only thing that says where
    /// the recipe stops.
    ///
    /// Ground truth: the curve resident on the owner's shortcut key 2, read in
    /// Run 09 and then confirmed by watching the machine run it — the decoded
    /// 1.0 / 8.0 / 6.0 bar plateaus are the ones the pressure telemetry traced
    /// during a blind-basket shot. See
    /// a research note that is not in the public release §3 and §3c.
    ///
    /// - Throws: ``CurveCodecError/slotIsEmpty(_:)`` if the slot has never been
    ///   written, ``CurveCodecError/notDecodable(_:)`` if the block is too short
    ///   or holds no end marker.
    public static func decode(block registers: [UInt16], from slot: BrewSlot) throws
        -> DecodedCurve
    {
        let decoded = try decodeSlot(try operations(block: registers, from: slot))
        // Not a loss the wire format inflicted — it is simply not in this input.
        // Reported anyway, because a caller holding a decoded recipe should not
        // have to know which decoder produced it to know what it can trust.
        return DecodedCurve(
            curve: decoded.curve,
            lostFields: decoded.lostFields + [.displayModeOutsideBlock])
    }

    /// Re-window a read-back block into the operation shape ``decode(_:)`` takes.
    ///
    /// Separated from the decode so the windowing can be tested on its own: it
    /// is the part that is specific to reading, and the part that was wrong.
    public static func operations(block registers: [UInt16], from slot: BrewSlot) throws
        -> [CurveWriteOperation]
    {
        let base = slot.baseAddress
        let offset = BrewCurveLayout.stageOffset
        let minimum = offset + BrewCurveLayout.stageCountMode2
        guard registers.count >= minimum else {
            throw CurveCodecError.notDecodable(
                "block has \(registers.count) registers; need at least \(minimum) to hold "
                    + "a header and one stage record")
        }
        guard registers.contains(where: { $0 != 0 }) else {
            throw CurveCodecError.slotIsEmpty(slot)
        }

        let header = Array(registers[0..<BrewCurveLayout.headerCount])
        var ops: [CurveWriteOperation] = [
            .writeRegisters(
                address: base, declaredQuantity: header.count, registers: header)
        ]

        // 直萃 replaces the whole stage list with one five-register record, so
        // there is no end marker to walk to and no stride to follow.
        if header[2] == 0 {
            let body = Array(registers[offset..<(offset + 5)])
            ops.append(
                .writeRegisters(
                    address: base + UInt16(offset), declaredQuantity: 5, registers: body))
            return ops
        }

        let count =
            header[1] == 1 ? BrewCurveLayout.stageDeclaredCount : BrewCurveLayout.stageCountMode2
        // The marker sits third from the last written register in both modes —
        // offset 4 of mode 1's six, offset 3 of mode 2's five.
        let endIndex = count - 2

        for index in 0..<BrewCurveLayout.maxStages {
            let low = offset + BrewCurveLayout.stageStride * index
            guard low + count <= registers.count else {
                throw CurveCodecError.notDecodable(
                    "stage \(index) runs past the end of the block "
                        + "(\(registers.count) registers); the recipe's end marker was "
                        + "never reached")
            }
            let window = Array(registers[low..<(low + count)])
            ops.append(
                .writeRegisters(
                    address: base + UInt16(low),
                    declaredQuantity: BrewCurveLayout.stageDeclaredCount,
                    registers: window))
            if window[endIndex] == 1 { return ops }
        }

        throw CurveCodecError.notDecodable(
            "no end marker in any of the \(BrewCurveLayout.maxStages) stage records — "
                + "this block is not a recipe, or its layout is not the one we decoded")
    }

    // MARK: Slot

    private static func decodeSlot(_ ops: [CurveWriteOperation]) throws -> DecodedCurve {
        let slotsByBase = Dictionary(
            uniqueKeysWithValues: BrewSlot.allCases.map { ($0.baseAddress, $0) })

        var header: [UInt16]?
        var slot: BrewSlot?
        for case .writeRegisters(let address, _, let values) in ops {
            if let match = slotsByBase[address] {
                header = values
                slot = match
                break
            }
        }
        guard let header, let slot else {
            throw CurveCodecError.notDecodable("no FC10 write at a slot base address")
        }
        guard header.count == BrewCurveLayout.headerCount else {
            throw CurveCodecError.notDecodable(
                "header has \(header.count) registers, expected \(BrewCurveLayout.headerCount)")
        }

        // Both inverted fields, undone. See the encoder's header comment.
        let brewByWeight = header[0] == 0
        let mode: CurveMode = header[1] == 1 ? .constantPressure : .variablePressure
        let directExtraction = header[2] == 0
        let variableSpeed = header[3] == 1

        var recipe = SlotRecipe(
            slot: slot,
            mode: mode,
            brewByWeight: brewByWeight,
            variableSpeed: variableSpeed,
            directExtraction: directExtraction,
            water: Int(header[4]),
            weight: Int(header[5]),
            flow: 0,
            autoLinkOpen: Int(header[6]),
            stages: [])

        let displayAddress = BrewCurveLayout.displayModeRegisterBase + UInt16(slot.offset)
        for case .writeRegister(let address, let value) in ops where address == displayAddress {
            recipe.displayMode = CurveDisplayMode(rawValue: Int(value)) ?? recipe.displayMode
        }

        let bodyStart = slot.baseAddress + UInt16(BrewCurveLayout.stageOffset)
        let bodyEnd = slot.baseAddress + UInt16(BrewCurveLayout.slotCapacity)
        var body: [(address: UInt16, registers: [UInt16])] = []
        for case .writeRegisters(let address, _, let values) in ops
        where address >= bodyStart && address < bodyEnd {
            body.append((address, values))
        }
        body.sort { $0.address < $1.address }

        var lost: [LostCurveField] = []

        if directExtraction {
            // A direct body carries only flow, at index 2. Everything else in it
            // is structurally zero, so there is nothing else to recover.
            if let first = body.first, first.registers.count > 2 {
                recipe.flow = Double(first.registers[2]) / 10
            }
            return DecodedCurve(curve: .slot(recipe), lostFields: lost)
        }

        if body.count == 1 && body[0].registers == BrewCurveLayout.emptyBodyRegisters {
            return DecodedCurve(curve: .slot(recipe), lostFields: lost)
        }

        let expected =
            mode == .constantPressure
            ? BrewCurveLayout.stageDeclaredCount : BrewCurveLayout.stageCountMode2
        var recipeFlow: Double?

        for (index, entry) in body.enumerated() {
            let values = entry.registers
            guard values.count == expected else {
                throw CurveCodecError.notDecodable(
                    "stage at \(entry.address) has \(values.count) registers, "
                        + "expected \(expected) for mode \(mode.rawValue)")
            }
            let isLast = index == body.count - 1
            var stage = BrewStage(time: Int(values[0]))
            let flowRegister: UInt16

            if mode == .constantPressure {
                let priority = StageTargetPriority(rawValue: Int(values[5]))
                stage.priority = priority
                stage.bar = priority.suppressesPressureTarget ? 0 : Double(values[1]) / 10
                if priority.suppressesPressureTarget { lost.append(.pressureTarget(stageIndex: index)) }
                flowRegister = values[2]
            } else {
                // Nothing to recover: mode 2 writes a hard zero into the
                // priority slot, so the decoded stage's priority is our default
                // and not the author's. Flagged rather than guessed.
                lost.append(.stagePriority(stageIndex: index))
                flowRegister = values[1]
            }

            if variableSpeed {
                // . The encoder applies `suppressesFlowTarget` in **every**
                // mode; this check used to require `mode == .constantPressure`,
                // and that asymmetry lost an authored flow target silently in
                // variable-pressure mode — decoded as `0` with nothing in
                // `lostFields` to say so, which is the one outcome this codec
                // exists to prevent.
                //
                // Mode 2 needs its own answer rather than the mode-1 one. There
                // the priority slot is written as a hard zero, so the decoded
                // priority is our default and not the author's — which means we
                // cannot tell whether a `0` in the flow register is an authored
                // zero or a target the encoder suppressed. Unknowable, so it is
                // reported as lost. A false positive here costs a line in "what
                // we are not sure about"; a false negative costs a flow target
                // that quietly never reached the machine.
                let suppressed: Bool
                switch mode {
                case .constantPressure:
                    suppressed = stage.priority.suppressesFlowTarget
                default:
                    suppressed = flowRegister == 0
                }
                stage.flow = suppressed ? 0 : Double(flowRegister) / 10
                if suppressed { lost.append(.flowTarget(stageIndex: index)) }
            } else {
                recipeFlow = Double(flowRegister) / 10
                stage.flow = 0
            }

            // The last record's wait register is the forced zero, not an
            // authored value, so it is reported lost rather than read back.
            stage.awaitTime = isLast ? 0 : Int(values[values.count - 3])
            recipe.stages.append(stage)
        }

        if !variableSpeed {
            lost.append(.perStageFlow)
            recipe.flow = recipeFlow ?? 0
        }
        if !recipe.stages.isEmpty { lost.append(.finalStageWait) }

        return DecodedCurve(curve: .slot(recipe), lostFields: lost)
    }

    // MARK: Free

    private static func decodeFree(_ ops: [CurveWriteOperation]) throws -> DecodedCurve {
        var points = Array(repeating: CurvePoint(), count: BrewCurveLayout.freePointCount)
        let width = BrewCurveLayout.freeBlockWidth
        var seen = 0

        // Blocks come in pairs — `block / 2` picks the column, `block % 2` picks
        // which half of the point series it holds. Same order as the encoder.
        for (block, address) in BrewCurveLayout.freeBlockAddresses.enumerated() {
            var values: [UInt16]?
            for case .writeRegisters(let opAddress, _, let registers) in ops
            where opAddress == address && registers.count == width {
                values = registers
                break
            }
            guard let values else { continue }
            seen += 1
            let low = (block % 2) * width
            for (offset, value) in values.enumerated() {
                switch block / 2 {
                case 0: points[low + offset].bar = Double(value) / 10
                case 1: points[low + offset].rflow = Int(value)
                case 2: points[low + offset].weight = Int(value)
                default: points[low + offset].flow = Double(value) / 10
                }
            }
        }
        guard seen > 0 else {
            throw CurveCodecError.notDecodable("no free-curve column blocks found")
        }

        var curve = FreeCurve(points: points)
        for case .writeCoil(let address, _) in ops {
            curve.slot = BrewSlot(
                rawValue: Int(address) - Int(BrewCurveLayout.saveShortcutCoilBase) + 1)
                ?? curve.slot
            break
        }
        for case .writeRegisters(let address, _, let values) in ops where values.count == 1 {
            if address == BrewCurveLayout.freeScalePresentRegister {
                curve.brewByWeight = values[0] == 0
            } else if address == BrewCurveLayout.displayModeRegisterBase {
                curve.displayMode = CurveDisplayMode(rawValue: Int(values[0])) ?? curve.displayMode
            }
        }
        let k = UInt16(curve.slot.offset)
        for case .writeRegister(let address, let value) in ops {
            switch address {
            case BrewCurveLayout.freeFlowPriorityRegisterBase + k:
                curve.flowPriority = StageTargetPriority(rawValue: Int(value))
            case BrewCurveLayout.freeAutoLinkRegisterBase + k:
                curve.autoLinkOpen = Int(value)
            case BrewCurveLayout.freeTargetRegisterBase + k:
                if curve.brewByWeight { curve.weight = Int(value) } else { curve.water = Int(value) }
            default:
                break
            }
        }

        // Point times are never written, so every decoded point has time 0
        // regardless of what was authored. Always lost, never partially.
        return DecodedCurve(curve: .free(curve), lostFields: [.pointTimes])
    }
}
