/// Versioned JSON import/export for ``BrewCurve``.
///
/// Shaped after `ExactExtractStore/ShotExport.swift`: snake_case keys to match
/// the vector files in `tests/vectors/`, an explicit `schema_version`, a
/// document type kept separate from the model so the file format is a decision
/// rather than a side effect of how the model happens to be spelled today, and
/// a round trip that is actually tested.
///
/// a research note that is not in the public release lists profile-format churn as one of
/// Decent's scars — *"multiple schema versions, semanticVersion, migration
/// TODOs"* — and its lesson verbatim: **version the profile file format
/// explicitly; import/export JSON**. Hence ``BrewCurveDocument/currentVersion``
/// on every export and a hard refusal on anything newer.
///
/// ### Why this lives in `ExactExtractCore` and not `ExactExtractStore`
///
/// `ShotExport` is in the store because a `RecordedShot` is a store/transport
/// type. A curve is a pure Core type with no storage behind it, and the editor
/// needs import/export without pulling in SQLite. Keeping it here is what lets
/// an app that only edits curves not pay for a database.
///
/// ### What the format does *not* claim
///
/// Key names carry no unit suffixes for ``BrewStage/time``,
/// ``BrewStage/awaitTime`` or the flow fields, unlike `ShotExport`'s `time_s`
/// and `flow_per_s`. Those units are unresolved (``CurveUncertainty/stageTimeUnit``,
/// ``CurveUncertainty/flowUnit``), and a key called `time_s` in a file someone
/// re-reads in a year would be us asserting something we do not know. `bar` and
/// `water`/`weight` keep their names because the ×10 scaling on pressure is
/// certain and the volume/weight pair is at worst mislabelled, not misscaled.

import Foundation

/// A curve as it appears on disk.
public struct BrewCurveDocument: Codable, Sendable, Equatable {

    /// Bumped whenever the meaning of an existing key changes. Adding an
    /// optional key does not need a bump; removing or reinterpreting one does.
    public static let currentVersion = 1

    public var schema_version: Int

    /// `"1"`, `"2"` or `"3"` — ``CurveMode``'s raw value, as an integer.
    public var mode: Int

    public var name: String
    public var key_num: Int
    public var display_mode: Int
    public var brew_by_weight: Bool
    public var water: Int
    public var weight: Int
    public var auto_link_open: Int

    // MARK: Slot recipes (modes 1 and 2)

    public var variable_speed: Bool?
    public var direct_extraction: Bool?
    public var flow: Double?
    public var stages: [Stage]?

    // MARK: Free curves (mode 3)

    public var flow_priority: Int?
    public var points: [Point]?

    public struct Stage: Codable, Sendable, Equatable {
        public var time: Int
        public var bar: Double
        public var flow: Double
        public var await_time: Int
        /// Raw `pressureFlowPriority`, 0…3. Kept as an integer rather than a
        /// name so values 2 and 3 survive a round trip without us inventing a
        /// meaning for them.
        public var priority: Int

        /// Which pumps a mode-2 stage runs — ``ModeTwoPumpSet``.
        ///
        /// **Optional**, and it stays optional: every document written before
        /// mode 2 was authorable has no such key, and those are real files on
        /// real disks. A missing value decodes as ``ModeTwoPumpSet/brewPump``,
        /// which is what a mode-1 document means and what a mode-2 document
        /// written under the old encoder would have run if the machine had
        /// accepted it at all.
        ///
        /// An **unrecognised** value decodes the same way rather than failing,
        /// unlike ``priority``, whose out-of-range values are preserved. The
        /// difference is deliberate: an unknown priority is carried because the
        /// machine does something with 2 and 3 that we have not identified, and
        /// discarding it would lose a user's setting. An unknown pump set does
        /// nothing at all on the machine — it is the silent no-op hole — so
        /// carrying it would preserve a value whose only effect is a shot that
        /// never pumps.
        public var pump_set: Int?
    }

    public struct Point: Codable, Sendable, Equatable {
        public var bar: Double
        public var flow: Double
        public var rflow: Int
        public var weight: Int
        /// Round-trips through this file, but never reaches the machine — see
        /// ``CurvePoint/time``.
        public var time: Int
    }
}

/// Why a document could not be read.
public enum CurveDocumentError: Error, Sendable, Equatable {

    /// Written by a newer build. Refused rather than best-effort parsed: a
    /// version bump means an existing key changed meaning, so a partial read
    /// would produce a curve that is confidently wrong.
    case unsupportedVersion(found: Int, supported: Int)

    /// `mode` is not 1, 2 or 3.
    case unknownMode(Int)

    /// `key_num` is not 1…4, or `display_mode` is not 0…4.
    case fieldOutOfRange(field: String, value: Int)

    /// A mode-1/2 document with no `stages` array, or a mode-3 one with no
    /// `points`. An empty array is fine — an *absent* one means the document is
    /// not what its `mode` says it is.
    case missingSection(String)
}

// MARK: - Conversion

public enum BrewCurveIO {

    /// Encode a curve as pretty-printed, key-sorted JSON.
    ///
    /// Sorted keys so two exports of the same curve diff cleanly, which is the
    /// whole reason to prefer JSON over a binary blob for something a user is
    /// meant to be able to share and inspect.
    public static func json(_ curve: BrewCurve) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(document(curve))
    }

    /// Read back a document produced by ``json(_:)``.
    public static func decodeJSON(_ data: Data) throws -> BrewCurve {
        try curve(from: JSONDecoder().decode(BrewCurveDocument.self, from: data))
    }

    /// The on-disk shape for a curve.
    public static func document(_ curve: BrewCurve) -> BrewCurveDocument {
        switch curve {
        case .slot(let recipe):
            BrewCurveDocument(
                schema_version: BrewCurveDocument.currentVersion,
                mode: recipe.mode.rawValue,
                name: recipe.name,
                key_num: recipe.slot.rawValue,
                display_mode: recipe.displayMode.rawValue,
                brew_by_weight: recipe.brewByWeight,
                water: recipe.water,
                weight: recipe.weight,
                auto_link_open: recipe.autoLinkOpen,
                variable_speed: recipe.variableSpeed,
                direct_extraction: recipe.directExtraction,
                flow: recipe.flow,
                stages: recipe.stages.map {
                    BrewCurveDocument.Stage(
                        time: $0.time, bar: $0.bar, flow: $0.flow,
                        await_time: $0.awaitTime, priority: $0.priority.rawValue,
                        pump_set: $0.pumpSet.rawValue)
                },
                flow_priority: nil,
                points: nil)

        case .free(let free):
            BrewCurveDocument(
                schema_version: BrewCurveDocument.currentVersion,
                mode: CurveMode.free.rawValue,
                name: free.name,
                key_num: free.slot.rawValue,
                display_mode: free.displayMode.rawValue,
                brew_by_weight: free.brewByWeight,
                water: free.water,
                weight: free.weight,
                auto_link_open: free.autoLinkOpen,
                variable_speed: nil,
                direct_extraction: nil,
                flow: nil,
                stages: nil,
                flow_priority: free.flowPriority.rawValue,
                points: free.points.map {
                    BrewCurveDocument.Point(
                        bar: $0.bar, flow: $0.flow, rflow: $0.rflow,
                        weight: $0.weight, time: $0.time)
                })
        }
    }

    /// The model for a document.
    ///
    /// Every enumerated field is validated rather than defaulted. A `key_num` of
    /// 7 in an imported file is a corrupt document, and silently rewriting it to
    /// 1 would move someone's recipe onto a shortcut key they did not choose —
    /// which, on a machine with four physical buttons, is exactly the kind of
    /// quiet substitution this project refuses to make.
    public static func curve(from document: BrewCurveDocument) throws -> BrewCurve {
        guard document.schema_version <= BrewCurveDocument.currentVersion else {
            throw CurveDocumentError.unsupportedVersion(
                found: document.schema_version, supported: BrewCurveDocument.currentVersion)
        }
        guard let mode = CurveMode(rawValue: document.mode) else {
            throw CurveDocumentError.unknownMode(document.mode)
        }
        guard let slot = BrewSlot(rawValue: document.key_num) else {
            throw CurveDocumentError.fieldOutOfRange(field: "key_num", value: document.key_num)
        }
        guard let displayMode = CurveDisplayMode(rawValue: document.display_mode) else {
            throw CurveDocumentError.fieldOutOfRange(
                field: "display_mode", value: document.display_mode)
        }

        switch mode {
        case .constantPressure, .variablePressure:
            guard let stages = document.stages else {
                throw CurveDocumentError.missingSection("stages")
            }
            return .slot(
                SlotRecipe(
                    name: document.name,
                    slot: slot,
                    mode: mode,
                    displayMode: displayMode,
                    brewByWeight: document.brew_by_weight,
                    variableSpeed: document.variable_speed ?? true,
                    directExtraction: document.direct_extraction ?? false,
                    water: document.water,
                    weight: document.weight,
                    flow: document.flow ?? 0,
                    autoLinkOpen: document.auto_link_open,
                    stages: stages.map {
                        BrewStage(
                            time: $0.time, bar: $0.bar, flow: $0.flow,
                            awaitTime: $0.await_time,
                            priority: StageTargetPriority(rawValue: $0.priority),
                            pumpSet: $0.pump_set.flatMap(ModeTwoPumpSet.init(rawValue:))
                                ?? .brewPump)
                    }))

        case .free:
            guard let points = document.points else {
                throw CurveDocumentError.missingSection("points")
            }
            return .free(
                FreeCurve(
                    name: document.name,
                    slot: slot,
                    displayMode: displayMode,
                    brewByWeight: document.brew_by_weight,
                    water: document.water,
                    weight: document.weight,
                    flowPriority: StageTargetPriority(rawValue: document.flow_priority ?? 0),
                    autoLinkOpen: document.auto_link_open,
                    points: points.map {
                        CurvePoint(
                            bar: $0.bar, flow: $0.flow, rflow: $0.rflow,
                            weight: $0.weight, time: $0.time)
                    }))
        }
    }
}
