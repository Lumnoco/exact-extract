/// The typed brew-curve ("craft") model.
///
/// ### The issue title says "4 segments". It is wrong, and this file does not repeat it.
///
/// was written before the curve-encoding decode decoded the encoding, and inherited the
/// framing in `docs/04-protocol.md`: *"4 fixed segments × 334 registers"*. Both
/// halves of that turned out to be wrong, and
/// a research note that is not in the public release settles it from the official app's own
/// unminified JavaScript:
///
/// * The four bases are four **stored-recipe slots**, one per physical shortcut
///   key on the machine — *not* four segments of one curve. Exactly one slot is
///   written per upload, selected by ``BrewSlot``.
/// * A slot holds **167** registers, not 334 (the 334 is a smi-tagging artefact
///   — see the warning on ``LitaRegister/curveSegmentBases``), and within it a
///   recipe is a 7-register header followed by up to **18** stage records on a
///   9-register stride. ⚠️ The 18 is a *Modbus slot* limit, not a firmware one:
///   `brew_state_machine` walks **20** stages. The exact
///   `8 + 9·17 + 6 == 167` fit is still good corroboration for the geometry, but
///   it says nothing about the machine's own buffer.
///
/// So the model here is DE1-shaped, which is what a research note that is not in the public release
/// recommends anyway: *"Profile = list of frames with explicit exit conditions"*.
/// A ``BrewStage`` is a frame. The rest of this file is the Lita's particular,
/// lossy spelling of that idea.
///
/// ### Pinned to the Python reference
///
/// `tools/curve_codec.py` is the reference implementation and
/// `tests/vectors/curve-encoding.json` is the authoritative layout. This model
/// and ``BrewCurveEncoder`` reproduce that codec's output register-for-register,
/// and `BrewCurveTests` transcribes the same worked examples as Swift literals
/// so the two implementations cannot drift apart silently. Where the vendor's
/// encoding is lossy or unexplained, this file says so rather than papering
/// over it.
///
/// ### Nothing here uploads
///
/// There is deliberately no path from this model to the machine: `SafetyPolicy`
/// refuses every FC10 into a curve slot. This model exists so a curve can be
/// authored, exported, imported and *inspected* — encoding to register ops is
/// what makes that inspection possible, and is as far as it goes.
///
/// The *reason* for the refusal changed with the mode-2 frame investigation. It used to be "mode 2
/// declares six registers and ships five and nobody knows what the machine does
/// with that". We now know, from the firmware: the machine **silently discards**
/// the short frame. So the encoding is no longer the open question —
/// ``CurveMode/constantPressure`` is understood well enough to upload, and what
/// is missing is a verified upload path with an overwrite guard.
/// ``CurveMode/variablePressure`` stays refused on its own merits.

import Foundation

// MARK: - Modes

/// `craft.mode` — which encoder path a recipe takes.
///
/// Distinct from ``CurveDisplayMode``, which is what actually lands in the
/// machine's register `87 + k`. The vendor app carries both and they are not
/// derivable from each other, so both are modelled.
public enum CurveMode: Int, Sendable, Equatable, Hashable, CaseIterable, Codable {

    /// 恒压 — constant pressure. Stage records carry a `bar` register.
    case constantPressure = 1

    /// 变压 — variable pressure. Stage records **omit** the `bar` register
    /// while the frame still declares six — the mode-2 frame investigation.
    ///
    /// - Warning: do not upload this mode. The firmware checks
    ///   `byteCount + 9 == frame length` and silently discards the vendor's
    ///   short frame, and stage offset `+1` — where the vendor writes flow×10 —
    ///   is read as a **selector taking 1 or 2** in this mode. What those values
    ///   mean is not known, so a correct mode-2 curve cannot yet be authored.
    case variablePressure = 2

    /// 自由变压 — free / hand-drawn. A 128-point series in a different slot
    /// entirely; see ``FreeCurve``.
    case free = 3

    /// Whether stage records in this mode carry a pressure target.
    ///
    /// `nil` for ``free``, which has no stage records at all — `false` would
    /// read as "free-mode stages omit bar", and free mode has no stages.
    public var stageCarriesPressure: Bool? {
        switch self {
        case .constantPressure: true
        case .variablePressure: false
        case .free: nil
        }
    }

    /// Whether this mode can only be uploaded through
    /// ``BrewCurveEncoder/ModeTwoEncoding/corrected``.
    ///
    /// Mode 2 can. It was `hasUnresolvedEncoding` while the question
    /// was open; it is not open any more, and leaving the old name would have
    /// the editor warning users about a doubt that has been settled.
    ///
    /// What is true now is narrower and more useful: the **vendor's** mode-2
    /// frame is discarded by the machine, so a recipe in this mode sent under
    /// the default encoding goes nowhere at all — silently, with an echo that
    /// never arrives. The corrected encoding lands and runs. This is the
    /// per-mode fact rather than a blanket gate, and it is what the editor uses
    /// to warn *before* the user has authored a whole recipe.
    public var requiresCorrectedEncoding: Bool { self == .variablePressure }
}

/// `craft.real_mode` — the row of the vendor's `getCraftRegister` display table,
/// and the value written to register `87 + (keyNum − 1)`.
///
/// Rows 0–3 are register-identical; only the label and the `type` field differ,
/// so this selects what the machine's own UI shows, not where anything is
/// written.
///
/// - Note: **no longer written for slot recipes.** The JavaScript
///   writes `real_mode` to 87+k; the shipped Dart writes a literal 2 for modes
///   1/2 and 4 for free. On hardware the vendor app wrote 2 for weight and
///   volume targets, constant and variable pressure alike
///   (`LITA-87K-IGNORES-TARGET-AXIS`), and the STM32 never reads the register
///  . So the slot encoder sends
///   ``BrewCurveLayout/slotDisplayModeValue`` whatever this says. The type
///   survives to decode what a vendor upload wrote and to carry old documents.
public enum CurveDisplayMode: Int, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case flowConstantPressure = 0
    case weightConstantPressure = 1
    case flowVariablePressure = 2
    case weightVariablePressure = 3
    case freeVariablePressure = 4

    /// The vendor's own label, so a screen can show what the machine will show.
    public var label: String {
        switch self {
        case .flowConstantPressure: "Flow · constant pressure"
        case .weightConstantPressure: "Weight · constant pressure"
        case .flowVariablePressure: "Flow · variable pressure"
        case .weightVariablePressure: "Weight · variable pressure"
        case .freeVariablePressure: "Free variable pressure"
        }
    }
}

/// Which shortcut key's slot a recipe is stored in.
///
/// The machine has four physical shortcut keys and one 167-register slot behind
/// each. This is the *only* thing the four curve bases select.
public enum BrewSlot: Int, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case key1 = 1
    case key2 = 2
    case key3 = 3
    case key4 = 4

    /// `k` — the zero-based index the vendor's trailer writes add to their base
    /// addresses (`87 + k`, `358 + k`, …).
    public var offset: Int { rawValue - 1 }

    /// The slot's base register.
    public var baseAddress: UInt16 { BrewCurveLayout.slotBases[offset] }
}

// MARK: - Stage target priority

/// `stage.pressureFlowPriority` — which target the machine honours.
///
/// A struct rather than an enum on purpose. The vendor validates this to `0...3`
/// and one of the layout vectors uses `2`, but only `0` and `1` have observed
/// behaviour in the encoder. An enum would force us to either drop 2 and 3 on
/// round-trip or invent names for them; this keeps the raw value and admits we
/// do not know.
///
/// What *is* known, verbatim from the official app's traffic:
///
/// * `0` writes the pressure target and **zeroes the flow register**.
/// * `1` writes the flow target and **zeroes the pressure register**.
/// * `2` and `3` zero neither, so both targets reach the machine. Whether the
///   firmware treats that as "both are limits", as an unrelated third mode, or
///   as nothing at all is **unknown**.
public struct StageTargetPriority: RawRepresentable, Sendable, Equatable, Hashable, Codable {

    public var rawValue: Int

    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Target the stage's pressure; the flow register is zeroed on the wire.
    public static let pressure = StageTargetPriority(rawValue: 0)

    /// Target the stage's flow; the pressure register is zeroed on the wire.
    public static let flow = StageTargetPriority(rawValue: 1)

    /// The values whose effect we have actually read out of the vendor source.
    public static let documented = [pressure, flow]

    /// Whether encoding this stage will discard its authored pressure target.
    public var suppressesPressureTarget: Bool { rawValue == 1 }

    /// Whether encoding this stage will discard its authored flow target.
    public var suppressesFlowTarget: Bool { rawValue == 0 }

    /// Whether we know what this value does. `false` for 2 and 3.
    public var isDocumented: Bool { Self.documented.contains(self) }
}

// MARK: - Stage

/// One stage of a recipe — a DE1 "frame" in the sense `docs/10` recommends
/// borrowing: a target, held for a while, with an explicit exit.
///
/// The Lita's exit condition is weaker than the DE1's. A DE1 frame exits on
/// time *or* volume *or* weight, per frame. A Lita stage exits on ``time``
/// only; volume and weight exits are **recipe-wide**, on ``SlotRecipe/water``
/// and ``SlotRecipe/weight``, and there is exactly one of them (the vendor's
/// `callswitch` picks which). That asymmetry is real and the editor surfaces
/// it rather than pretending to per-stage exits we cannot encode.
/// Which pumps a ``CurveMode/variablePressure`` stage runs.
///
/// Mode 2's stage field `+1` is a **selector**, not a scaled value — the one
/// thing about mode 2 that differs from mode 1, and the reason the vendor's own
/// mode-2 curves would not run even if the machine accepted their frames
///.
///
/// Read out of `brew_state_machine` and then **executed** against the firmware
/// (`ModeTwoStages`), by watching which
/// actuators each value turns on:
///
/// *(firmware excerpt omitted from the public release)*
///
/// ⚠️ There is no `else`. **Any other value runs nothing at all** — no actuator
/// is turned on, while the stage timer runs normally, so the machine looks busy
/// for the whole profile and no water moves. The vendor writes flow × 10 here,
/// which for a flow of 2.0 mL is `20` and lands in exactly that hole. That is
/// why this is a closed enum rather than an `Int`: an out-of-range value is not
/// a degraded shot, it is a silent no-op, and there is no reason to let one be
/// authored.
public enum ModeTwoPumpSet: Int, Sendable, Equatable, Hashable, Codable, CaseIterable {

    /// The brew pump alone — `actuator_on(2)`.
    case brewPump = 1

    /// The brew pump **and** the pressure-regulated actuator — `actuator_on(2)`
    /// plus `actuator_on(1)` through the request-counted controller.
    ///
    /// ⚠️ What pressure it regulates *to* is not known. The controller is
    /// called with `mode == 0`, which **ignores the value it is passed** and
    /// simply turns the actuator on, so mode 2 carries no per-stage pressure
    /// target anywhere. See ``CurveUncertainty/modeTwoPressureSource``.
    case brewAndPressureRegulated = 2
}

public struct BrewStage: Sendable, Equatable, Hashable, Codable {

    /// 一段水时间 — how long the stage runs.
    ///
    /// Stored as the raw register value because **the unit is unresolved**
    /// (whole seconds vs tenths). Everything in this codebase that
    /// displays it must say so; see ``CurveUncertainty/stageTimeUnit``.
    public var time: Int

    /// 一段水压力 — the pressure target, bar. Encoded ×10.
    ///
    /// Written only in ``CurveMode/constantPressure``, and only when
    /// ``priority`` does not suppress it. Authoring a value that gets suppressed
    /// is not an error — the vendor app allows it — but it *is* silently lost,
    /// which is why ``BrewCurveDecoder`` reports it as a lost field.
    public var bar: Double

    /// The flow target. Encoded ×10.
    ///
    /// Unit unresolved (mL·s⁻¹ vs mL·min⁻¹). Written per stage only
    /// when ``SlotRecipe/variableSpeed`` is set; otherwise every stage record
    /// carries the recipe-level ``SlotRecipe/flow`` instead and this value never
    /// reaches the machine.
    public var flow: Double

    /// 等待时间 — the pre-infusion / bloom wait *after* this stage.
    ///
    /// Same unresolved unit as ``time``. Forced to `0` on the last stage by the
    /// vendor encoder, so a wait authored on the final stage is discarded.
    public var awaitTime: Int

    /// 压力/流速优先 — which of ``bar`` / ``flow`` the machine honours.
    ///
    /// Not persisted at all in ``CurveMode/variablePressure``: the vendor
    /// hard-zeroes the register there, so a decoder cannot tell a suppressed
    /// flow from a real zero.
    public var priority: StageTargetPriority

    /// Which pumps this stage runs, in ``CurveMode/variablePressure`` only.
    ///
    /// Ignored in mode 1, where field `+1` carries ``bar`` instead. Defaults to
    /// ``ModeTwoPumpSet/brewPump``, the plain single-pump stage, because that is
    /// the behaviour a caller who has not thought about it means — and because
    /// the alternative default would silently engage a second actuator.
    public var pumpSet: ModeTwoPumpSet

    public init(
        time: Int,
        bar: Double = 0,
        flow: Double = 0,
        awaitTime: Int = 0,
        priority: StageTargetPriority = .pressure,
        pumpSet: ModeTwoPumpSet = .brewPump
    ) {
        self.pumpSet = pumpSet
        self.time = time
        self.bar = bar
        self.flow = flow
        self.awaitTime = awaitTime
        self.priority = priority
    }
}

// MARK: - Slot recipe

/// A stored recipe for one shortcut key — modes 1 and 2.
///
/// Property names are ours; the vendor's key is named in each doc comment so
/// this stays greppable against `tools/curve_codec.py`.
public struct SlotRecipe: Sendable, Equatable, Codable {

    /// A label for the user. Never encoded — the machine has no name field.
    public var name: String

    /// Which shortcut key's slot this is stored in. `craft.keyNum`.
    public var slot: BrewSlot

    /// `craft.mode`. Only ``CurveMode/constantPressure`` and
    /// ``CurveMode/variablePressure`` are valid here; ``FreeCurve`` covers mode 3.
    public var mode: CurveMode

    /// `craft.real_mode`, as decoded or loaded. **Not what gets written:** the
    /// encoder always sends ``BrewCurveLayout/slotDisplayModeValue``.
    public var displayMode: CurveDisplayMode

    /// `craft.callswitch` — brew to a **weight** target rather than a volume one.
    ///
    /// - Warning: the header register encodes this **inverted** (`0` on the wire
    ///   when this is `true`); the vendor's own comment glosses the register as
    ///   有称/无称, "with scale / without scale". Setting this makes ``weight``
    ///   the exit condition and sends `0` for ``water``; clearing it does the
    ///   reverse. There is no way to encode both, and no way to encode neither.
    public var brewByWeight: Bool

    /// `craft.changeswitch` — 是否变速, whether each stage carries its own flow.
    ///
    /// When clear, every stage record is written with the recipe-level ``flow``
    /// and the per-stage ``BrewStage/flow`` values are discarded.
    public var variableSpeed: Bool

    /// `craft.direct` — 直萃, direct extraction.
    ///
    /// Replaces the whole stage list with a single 5-register record carrying
    /// only ``flow``. Authored stages are not encoded at all while this is set.
    public var directExtraction: Bool

    /// 总流量 — the volume exit condition. Only sent when ``brewByWeight`` is clear.
    ///
    /// Unit believed mL, `medium` confidence.
    public var water: Int

    /// 总重量 — the weight exit condition. Only sent when ``brewByWeight`` is set.
    ///
    /// Unit believed g, `medium` confidence.
    public var weight: Int

    /// The recipe-level flow, used for every stage when ``variableSpeed`` is
    /// clear, and as the sole parameter of a ``directExtraction`` recipe.
    public var flow: Double

    /// 是否联动 — linked accessory. Semantics unmapped; carried verbatim so a
    /// round-trip does not drop it.
    public var autoLinkOpen: Int

    /// The stages, in order. At most ``BrewCurveLayout/maxStages``.
    ///
    /// An empty list is legal and encodes to the vendor's placeholder record
    /// (`[0, 0, 0, 0, 1, 0]`), which is a distinct thing from a recipe with one
    /// zeroed stage.
    public var stages: [BrewStage]

    public init(
        name: String = "",
        slot: BrewSlot = .key1,
        mode: CurveMode = .constantPressure,
        displayMode: CurveDisplayMode = .flowVariablePressure,
        brewByWeight: Bool = false,
        variableSpeed: Bool = true,
        directExtraction: Bool = false,
        water: Int = 36,
        weight: Int = 0,
        flow: Double = 4.0,
        autoLinkOpen: Int = 0,
        stages: [BrewStage] = []
    ) {
        self.name = name
        self.slot = slot
        self.mode = mode
        self.displayMode = displayMode
        self.brewByWeight = brewByWeight
        self.variableSpeed = variableSpeed
        self.directExtraction = directExtraction
        self.water = water
        self.weight = weight
        self.flow = flow
        self.autoLinkOpen = autoLinkOpen
        self.stages = stages
    }

    /// The single exit condition this recipe actually has, as a sentence.
    ///
    /// Deliberately one string and not two fields: the encoding permits exactly
    /// one, and a UI that showed both would be describing a machine we do not
    /// have.
    public var exitConditionSummary: String {
        if directExtraction { return "runs until stopped — direct extraction has no exit" }
        return brewByWeight ? "stops at \(weight) g (scale)" : "stops at \(water) mL"
    }
}

// MARK: - Free curve

/// One sample of a hand-drawn curve.
public struct CurvePoint: Sendable, Equatable, Hashable, Codable {

    /// Pressure, bar. Encoded ×10.
    public var bar: Double

    /// Flow. Encoded ×10. Same unresolved unit as ``BrewStage/flow``.
    public var flow: Double

    /// `rflow` — a second flow-ish column, encoded ×1 (no scaling at all).
    ///
    /// The vendor never scales it and never comments it. It is *probably* the
    /// "real"/measured flow to the pressure column's target, by analogy with
    /// ``LitaTelemetry/rawFlow``, but that is a guess and so it stays a raw
    /// integer with no derived meaning attached.
    public var rflow: Int

    /// Weight, encoded ×1.
    public var weight: Int

    /// Time. **Never written to any register.**
    ///
    /// The vendor's padding routine zeroes it, which is the only place it is
    /// read at all. Kept so an authored curve survives a round-trip through our
    /// own JSON; it will not survive a round-trip through the machine.
    public var time: Int

    public init(bar: Double = 0, flow: Double = 0, rflow: Int = 0, weight: Int = 0, time: Int = 0) {
        self.bar = bar
        self.flow = flow
        self.rflow = rflow
        self.weight = weight
        self.time = time
    }
}

/// A free / hand-drawn curve — mode 3.
///
/// Written to a different slot from ``SlotRecipe`` (base 760, not 2048…3560) as
/// eight column-major blocks of 64 registers. Only shortcut key 1 has a free
/// slot defined, which is why ``slot`` defaults to it and why the vendor's own
/// trailer writes omit `+ k` on two of their addresses.
public struct FreeCurve: Sendable, Equatable, Codable {

    public var name: String

    /// Always ``BrewSlot/key1`` in the vendor app. Modelled rather than
    /// hard-coded because the trailer writes do add `k` to three addresses, so
    /// the firmware may well support more than the app exposes.
    public var slot: BrewSlot

    public var displayMode: CurveDisplayMode

    /// `callswitch` — see ``SlotRecipe/brewByWeight``. Selects which of
    /// ``water`` / ``weight`` becomes the single target value written to `358 + k`.
    public var brewByWeight: Bool

    public var water: Int
    public var weight: Int

    /// `craft.flow_priority` — 设置自由变压的压力/流速优先, written to `362 + k`.
    ///
    /// Recipe-wide here, unlike ``BrewStage/priority`` which is per stage. Same
    /// `0...3` range, same two documented values.
    public var flowPriority: StageTargetPriority

    public var autoLinkOpen: Int

    /// The authored points, 1…128. Padded to exactly 128 at encode time.
    public var points: [CurvePoint]

    public init(
        name: String = "",
        slot: BrewSlot = .key1,
        displayMode: CurveDisplayMode = .freeVariablePressure,
        brewByWeight: Bool = false,
        water: Int = 36,
        weight: Int = 0,
        flowPriority: StageTargetPriority = .pressure,
        autoLinkOpen: Int = 0,
        points: [CurvePoint] = []
    ) {
        self.name = name
        self.slot = slot
        self.displayMode = displayMode
        self.brewByWeight = brewByWeight
        self.water = water
        self.weight = weight
        self.flowPriority = flowPriority
        self.autoLinkOpen = autoLinkOpen
        self.points = points
    }
}

// MARK: - The curve

/// Either kind of curve.
///
/// The two are not variations on one shape — they use different slots,
/// different geometry and different trailers — so they are separate types with
/// an enum over them rather than one struct with half its fields unused.
public enum BrewCurve: Sendable, Equatable {
    case slot(SlotRecipe)
    case free(FreeCurve)

    public var mode: CurveMode {
        switch self {
        case .slot(let recipe): recipe.mode
        case .free: .free
        }
    }

    public var name: String {
        switch self {
        case .slot(let recipe): recipe.name
        case .free(let curve): curve.name
        }
    }
}

// MARK: - Layout constants

/// The register geometry, mirroring `tests/vectors/curve-encoding.json`.
///
/// Every value here is pinned by a test against both the layout vector and
/// ``LitaRegister``, so the three cannot drift. That matters more than usual
/// because half of these numbers appear **doubled** in the analysis tooling output that
/// `docs/04-protocol.md` was originally written from — see the smi warning on
/// ``LitaRegister/curveSegmentBases``.
public enum BrewCurveLayout {

    /// Slot bases, indexed by ``BrewSlot/offset``. `0x0800 / 0x0A00 / 0x0BE8 / 0x0DE8`.
    public static let slotBases: [UInt16] = LitaRegister.curveSegmentBases

    /// Reserved registers per slot. A *capacity*: no frame ever carries this many.
    public static let slotCapacity = LitaRegister.curveSegmentRegisterCount

    /// Header block: 7 registers at the slot base.
    public static let headerCount = 7

    /// Stage records start at `base + 8`; `base + 7` is a pad.
    public static let stageOffset = 8

    /// One stage record every 9 registers — 6 written, 3 reserved.
    public static let stageStride = 9

    /// The quantity a stage frame **declares**. Always 6, even in mode 2 where
    /// only 5 registers follow. See ``BrewCurveLayout/mode2RegisterShortfall``.
    public static let stageDeclaredCount = 6

    /// Registers a mode-2 stage frame actually supplies.
    public static let stageCountMode2 = 5

    /// How many stage records fit in a slot.
    ///
    /// `8 + 9·17 + 6 == 167` exactly — the last record ends on the final
    /// register with nothing left over. That exact fit is the strongest
    /// corroboration we have that the header width, stride and record width are
    /// all right, so it is derived here rather than hard-coded, and pinned by a
    /// test.
    public static let maxStages = (slotCapacity - stageOffset - stageDeclaredCount) / stageStride + 1

    /// Free-curve slot base (`0x02F8`) and block width.
    public static let freeBase: UInt16 = LitaRegister.freeModeBlock
    public static let freeBlockWidth = LitaRegister.freeModeBlockRegisterCount
    public static let freePointCount = 128

    /// The eight free-curve column blocks, in write order.
    ///
    /// Block 7 is **not** `1080 + 64`. The vendor resets the address to a literal
    /// `1500` before it, so the two flow columns live in a different region
    /// entirely. Unexplained but read verbatim from source, so it is
    /// reproduced rather than "corrected".
    public static let freeBlockAddresses: [UInt16] = [760, 824, 888, 952, 1016, 1080, 1500, 1564]

    /// `87 + k` — the mode select the slot trailer writes.
    public static let displayModeRegisterBase: UInt16 = 87

    /// What the slot trailer writes to `87 + k`, for every slot recipe. The
    /// vendor app wrote 2 on every slot upload we have captured, weight and
    /// volume targets alike (`LITA-87K-IGNORES-TARGET-AXIS`). The STM32 never
    /// reads it, so 0/1/3 would buy only a label, and they are
    /// values the machine has never received from the vendor app.
    public static let slotDisplayModeValue: UInt16 = 2

    /// Free-mode trailer registers.
    public static let freeScalePresentRegister: UInt16 = 79
    public static let freeFlowPriorityRegisterBase: UInt16 = 362
    public static let freeTargetRegisterBase: UInt16 = 358
    public static let freeAutoLinkRegisterBase: UInt16 = 366

    /// `158 + k` (`0x9E + k`) — 保存快捷键, "save shortcut key". Pulsed on then off.
    ///
    /// Distinct from ``LitaCoil/make`` (`0x0096`). The vendor's comment makes it
    /// a commit rather than an actuation, but that is a comment, not a capture —
    /// keeps it open.
    public static let saveShortcutCoilBase: UInt16 = 158

    /// The registers a mode-2 stage frame is short of its own declared quantity.
    ///
    /// One. This single number is the mode-2 frame investigation.
    public static let mode2RegisterShortfall = stageDeclaredCount - stageCountMode2

    /// The vendor's placeholder body, written when a recipe has no stages.
    public static let emptyBodyRegisters: [UInt16] = [0, 0, 0, 0, 1, 0]
}

// MARK: - Guard rails

/// Encoder-side value limits.
///
/// - Warning: most of these are **not** observed machine limits. They are the
///   guard rails the curve-encoding decode invented so nothing silently wraps through the
///   vendor's 16-bit `upplowByte` mask, and the layout vector marks their
///   confidence `low`. A UI built on them should present them as *our* limits,
///   not the machine's.
///
///   The two time limits are the exception: they are **the machine's**, and
///   found them by reading the firmware. See ``time``.
///
/// - Note: The safety-gate work also establishes what is *not* here. The STM32 validates
///   nothing a client writes — FC06 stores the value raw, checks no range and
///   checks no address, and `brew_state_machine` copies every stage field into
///   its working buffer unconditionally. So these rails are not a second line
///   of defence behind the machine's own. **They are the only one.**
public enum CurveLimits {
    public static let bar: ClosedRange<Double> = 0...20
    public static let flow: ClosedRange<Double> = 0...20

    /// Stage duration in whole seconds — **a real machine limit**.
    ///
    /// `brew_state_machine` copies the curve at shot start with
    /// `working[i * 9 + 8] = slot[i * 9 + 8] * 1000`, seconds into
    /// milliseconds, into a **16-bit** register-file slot. 65535 ms is the
    /// ceiling, so **65 s is the longest stage the machine can hold** and
    /// anything above it wraps modulo 65536 — silently, and to a *shorter*
    /// stage rather than an error. 600 s, which this rail used to permit,
    /// encodes as 600000 & 0xFFFF = 10176 ms: a ten-minute stage delivered as
    /// a ten-second one.
    public static let time: ClosedRange<Int> = 0...65

    /// Post-stage wait in whole seconds. Offset `+3` gets the same `* 1000`
    /// into the same 16-bit slot as ``time``, so it has the same ceiling.
    public static let awaitTime: ClosedRange<Int> = 0...65

    public static let water: ClosedRange<Int> = 0...2000
    public static let weight: ClosedRange<Int> = 0...2000
    public static let priority: ClosedRange<Int> = 0...3
    public static let register: ClosedRange<Int> = 0...65535

    /// The backstop target to author for a deliberately **open-ended** shot
    ///, on the volume axis.
    ///
    /// A zero target is refused — the machine accepts the curve and then ends
    /// the shot almost immediately (0.01 s in volume mode, 3.01 s in weight
    /// mode; executed in the zero-target header question). So an open-ended shot still has to name a
    /// number, and a third-party client picked **200 mL** arbitrarily. Ours is
    /// derived, and the derivation is the point:
    ///
    /// * The machine's own hard terminus is ``shotSeconds`` — **450 s**, the
    ///   tick counter passing 4500. Nothing a client sends extends it.
    /// * The highest pump flow anyone has **measured** is register 18 peaking
    ///   at **9 mL/s**, on a shot averaging ~8.4 mL/s (Run 02).
    /// * So the most the machine can pump before its own cap fires is
    ///   `450 × 9` = **4050 mL**, which is above ``water``'s ceiling of 2000.
    ///
    /// The rail maximum is therefore the largest backstop that can be authored,
    /// and that is what this is. ⚠️ **It is a real terminus, not a formality:**
    /// at a sustained 9 mL/s it would fire at ~222 s — half the machine's own
    /// cap, and roughly six times the longest espresso anyone pulls. It backs
    /// up a runaway; it does not stop a shot.
    ///
    /// For 200 mL, by contrast, the same arithmetic gives ~22 s — inside the
    /// range of a normal extraction, which makes it an operative stop condition
    /// wearing a backstop's name.
    public static let openEndedVolumeCeiling = water.upperBound

    /// The same, on the weight axis — and here it is **provably** non-operative.
    ///
    /// The weight target is compared against what reaches the cup, which climbs
    /// at roughly 2 g/s on an espresso rather than at pump flow. 2000 g at
    /// 2 g/s is **1000 s**, well past the machine's 450 s cap, so on this axis
    /// the time terminus always fires first and the ceiling can never be the
    /// thing that ends the shot.
    ///
    /// The asymmetry with ``openEndedVolumeCeiling`` is real and worth keeping
    /// rather than averaging away: the two axes accumulate at very different
    /// rates, because one counts water through the pump and the other counts
    /// coffee in the cup.
    public static let openEndedWeightCeiling = weight.upperBound

    /// The longest a shot can run, in seconds — **a real machine limit**.
    ///
    /// `brew_state_machine` has a third terminus behind the weight target and
    /// the end marker: the shot tick counter (register 1405, one tick per
    /// 100 ms) passing `0x1194` = 4500. Nothing a client sends extends it, so
    /// a profile whose stages sum past this is cut off mid-stage.
    public static let shotSeconds = 450
}

// MARK: - Uncertainty

/// The open questions that a curve editor has to be honest about.
///
/// Modelled as data rather than prose: prose in a
/// doc comment cannot be rendered next to the field it qualifies. Every entry
/// here corresponds to an unticked box in a research note that is not in the public release
/// §8, and each one should disappear from this list when — and only when — a
/// capture settles it.
public struct CurveUncertainty: Sendable, Equatable, Hashable, Identifiable {

    /// A stable key, so a UI can attach one to a specific control.
    public let id: String

    /// What is unresolved, in one line.
    public let summary: String

    public init(id: String, summary: String) {
        self.id = id
        self.summary = summary
    }

    /// Whether stage times are whole seconds or tenths.
    /// - Note: **RESOLVED.** `brew_state_machine` multiplies stage
    ///   offsets +0 and +3 by **1000** when it copies the curve at shot start —
    ///   seconds into milliseconds. So both are whole seconds. Kept as a
    ///   declaration rather than deleted so the resolution is visible where the
    ///   doubt used to be; it is no longer in ``all``.
    public static let stageTimeUnit = CurveUncertainty(
        id: "stage-time-unit",
        summary: "RESOLVED: stage and wait times are whole seconds — the firmware multiplies "
            + "both by 1000 into milliseconds at shot start.")

    public static let flowUnit = CurveUncertainty(
        id: "flow-unit",
        summary: "Flow may be mL/s or mL/min. The ×10 scaling is certain; the base unit is not.")

    public static let volumeUnit = CurveUncertainty(
        id: "volume-unit",
        summary: "The volume target is believed to be mL and the weight target grams, but "
            + "neither is confirmed.")

    /// - Note: **RESOLVED.** Both halves, by execution rather than
    ///   reading. The machine's handler checks `byteCount + 9 == frame length`
    ///   and **silently discards** the vendor's short frame. And stage offset
    ///   `+1` is a mode-2 *selector*: `1` runs the brew pump, `2` adds the
    ///   pressure-regulated actuator, and **anything else runs nothing** —
    ///   which is where the vendor's flow × 10 lands. So the vendor's mode 2 was
    ///   never going to work on this machine by either route.
    ///
    ///   What replaces it is a choice rather than a doubt:
    ///   ``BrewCurveEncoder/ModeTwoEncoding/corrected`` emits the six-register
    ///   frame the machine accepts and runs. No longer in ``all``; what *is*
    ///   still open about mode 2 is ``modeTwoPressureSource``.
    public static let mode2Shortfall = CurveUncertainty(
        id: "mode-2-shortfall",
        summary: "RESOLVED: the vendor's five-register frame is discarded by the firmware, "
            + "and stage field +1 is a pump selector rather than a flow value. Mode 2 is "
            + "authorable through the corrected encoding.")

    /// The genuinely open question mode 2 leaves behind.
    ///
    /// Mode 2 has **no per-stage pressure target anywhere**. Selector `2` calls
    /// the actuator-1 controller with `mode == 0`, and that branch *ignores the
    /// value it is passed* and simply turns the actuator on — so nothing in the
    /// stage record says what pressure the regulated pump regulates to.
    ///
    /// Where that setpoint comes from is unidentified: a recipe-level field, a
    /// machine setting, or a fixed constant in the firmware. Authoring a mode-2
    /// curve is therefore authoring a shape without a magnitude, and a user
    /// should be told that before they pull a shot with one.
    public static let modeTwoPressureSource = CurveUncertainty(
        id: "mode-2-pressure-source",
        summary: "A variable-pressure stage chooses which pumps run but carries no pressure "
            + "target of its own, and where the machine takes that target from is not known.")

    public static let undocumentedPriority = CurveUncertainty(
        id: "priority-2-3",
        summary: "Priority values 2 and 3 pass the vendor's own validation and suppress "
            + "neither target, but their effect is unknown.")

    /// - Note: **RESOLVED.** The vendor app writes 2 regardless of
    ///   target axis or pressure mode, and the STM32 never reads 87+k; the
    ///   encoder now writes 2 too. No longer in ``all``.
    public static let displayModeDivergence = CurveUncertainty(
        id: "display-mode-divergence",
        summary: "RESOLVED: the vendor app writes 2 to register 87+k for every slot recipe, "
            + "and so do we.")

    /// - Note: narrowed by Run 09. We have now read all four slots off
    ///   a machine in daily use: the three unused ones were **entirely zero**,
    ///   so an untouched key holds zeros rather than residue, and
    ///   ``BrewCurveDecoder/decode(block:from:)`` refuses such a block instead of
    ///   decoding it into a plausible zero-target recipe. What is still unknown
    ///   is the half that needs a *write*: whether triggering an unwritten slot
    ///   is safe. That is what this warning is still about.
    public static let unwrittenSlot = CurveUncertainty(
        id: "unwritten-slot",
        summary: "An untouched shortcut key reads back all zeros (confirmed on hardware), but "
            + "whether triggering one is safe is still untested.")

    public static let limitsUnverified = CurveUncertainty(
        id: "limits-unverified",
        summary: "The value limits enforced here are our own guard rails against 16-bit wrap, "
            + "not the machine's real minima and maxima.")

    /// - Note: **RESOLVED.** The firmware's FC10 handler special-cases
    ///   *two* free-curve ranges — 760…1143 and **1500…1627** — so the jump is
    ///   expected by the machine, not an app quirk. No longer in ``all``.
    public static let freeFlowBlockAddress = CurveUncertainty(
        id: "free-flow-block-address",
        summary: "RESOLVED: the firmware recognises 1500…1627 as free-curve registers "
            + "alongside 760…1143, so the address jump is by design.")

    /// Everything above, for a screen that lists the caveats in one place.
    /// Everything still genuinely open, for a screen that lists the caveats in
    /// one place.
    ///
    /// ``stageTimeUnit``, ``freeFlowBlockAddress`` and ``mode2Shortfall`` were
    /// removed when the mode-2 frame investigation settled them, ``displayModeDivergence`` when the weight-vs-volume target study did. The entries survive as declarations —
    /// deleting them would lose the record of what was doubted and why it no
    /// longer is — but showing a resolved caveat to a user is noise, and a list
    /// that never shrinks is one nobody reads.
    public static let all: [CurveUncertainty] = [
        modeTwoPressureSource, flowUnit, volumeUnit, undocumentedPriority,
        unwrittenSlot, limitsUnverified,
    ]

    /// The subset a given curve actually runs into.
    ///
    /// Filtered rather than always-all, so the warnings a user sees are the ones
    /// that apply to what they authored. A list that never changes gets ignored.
    public static func affecting(_ curve: BrewCurve) -> [CurveUncertainty] {
        var found: [CurveUncertainty] = [limitsUnverified, unwrittenSlot]
        switch curve {
        case .slot(let recipe):
            found.append(volumeUnit)
            if !recipe.stages.isEmpty && !recipe.directExtraction {
                found.append(stageTimeUnit)
                found.append(flowUnit)
            }
            if recipe.mode == .variablePressure { found.append(modeTwoPressureSource) }
            if recipe.stages.contains(where: { !$0.priority.isDocumented }) {
                found.append(undocumentedPriority)
            }
        case .free(let curve):
            found.append(contentsOf: [flowUnit, volumeUnit, freeFlowBlockAddress])
            if !curve.flowPriority.isDocumented { found.append(undocumentedPriority) }
        }
        // Stable, deduplicated, and in the declaration order of `all` so the
        // list does not reshuffle as the user edits.
        return all.filter { found.contains($0) }
    }
}
