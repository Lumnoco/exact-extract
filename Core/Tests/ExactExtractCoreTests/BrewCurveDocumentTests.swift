import Foundation
import Testing

@testable import ExactExtractCore

/// A recipe that exercises every field the document format carries, including
/// the ones with no documented meaning.
private let recipe = SlotRecipe(
    name: "Turbo bloom",
    slot: .key3,
    mode: .variablePressure,
    displayMode: .weightVariablePressure,
    brewByWeight: true,
    variableSpeed: false,
    directExtraction: false,
    water: 0,
    weight: 40,
    flow: 2.5,
    autoLinkOpen: 3,
    stages: [
        BrewStage(time: 6, bar: 3.0, flow: 4.5, awaitTime: 4, priority: .flow),
        BrewStage(
            time: 24, bar: 9.0, flow: 2.0, awaitTime: 0,
            priority: StageTargetPriority(rawValue: 2)),
    ])

private let freeCurve = FreeCurve(
    name: "Hand drawn",
    slot: .key1,
    displayMode: .freeVariablePressure,
    brewByWeight: false,
    water: 36,
    weight: 0,
    flowPriority: .flow,
    autoLinkOpen: 1,
    points: [
        CurvePoint(bar: 2.0, flow: 4.0, rflow: 0, weight: 0, time: 0),
        CurvePoint(bar: 9.0, flow: 2.5, rflow: 1, weight: 18, time: 10),
    ])

private func object(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite("Brew curve JSON document")
struct BrewCurveDocumentTests {

    // MARK: Round trips

    @Test("A slot recipe survives a JSON round trip field for field")
    func slotRecipeRoundTrips() throws {
        // An export format that cannot be read back is a one-way door, and the
        // whole point of import/export is that a recipe stays the user's.
        let data = try BrewCurveIO.json(.slot(recipe))
        guard case .slot(let back) = try BrewCurveIO.decodeJSON(data) else {
            Issue.record("decoded as the wrong kind of curve")
            return
        }
        #expect(back == recipe)
    }

    @Test("A free curve survives a JSON round trip, point times included")
    func freeCurveRoundTrips() throws {
        // Point times never reach the machine, but they *do* survive our own
        // file — otherwise re-importing a curve you exported would quietly flatten
        // the time axis you drew it on.
        let data = try BrewCurveIO.json(.free(freeCurve))
        guard case .free(let back) = try BrewCurveIO.decodeJSON(data) else {
            Issue.record("decoded as the wrong kind of curve")
            return
        }
        #expect(back == freeCurve)
        #expect(back.points[1].time == 10)
    }

    @Test("An undocumented priority value survives the round trip unchanged")
    func undocumentedPrioritySurvives() throws {
        // Priority 2 is one of the two values whose effect nobody has
        // established. Normalising it to 0 or 1 on import would be us deciding
        // what the user meant.
        let data = try BrewCurveIO.json(.slot(recipe))
        guard case .slot(let back) = try BrewCurveIO.decodeJSON(data) else { return }
        #expect(back.stages[1].priority.rawValue == 2)
        #expect(!back.stages[1].priority.isDocumented)
    }

    // MARK: Shape

    @Test("Keys are snake_case and carry an explicit schema version")
    func keysAreSnakeCase() throws {
        // Matches the vector files in tests/vectors/ so an export can be diffed
        // against one without a translation step, and versioned because
        // docs/10's Decent lesson is verbatim "version the profile file format
        // explicitly".
        let json = try object(BrewCurveIO.json(.slot(recipe)))
        #expect(json["schema_version"] as? Int == 1)
        for key in [
            "mode", "name", "key_num", "display_mode", "brew_by_weight", "water", "weight",
            "auto_link_open", "variable_speed", "direct_extraction", "flow", "stages",
        ] {
            #expect(json[key] != nil, "missing key \(key)")
        }
        let stages = try #require(json["stages"] as? [[String: Any]])
        #expect(stages.count == 2)
        for key in ["time", "bar", "flow", "await_time", "priority"] {
            #expect(stages[0][key] != nil, "missing stage key \(key)")
        }
    }

    @Test("Time and flow keys carry no unit suffix, because the unit is unresolved")
    func unresolvedUnitsAreNotAssertedInKeyNames() throws {
        // ShotExport writes `time_s` and `flow_per_s` because those units are
        // established. Here they are not, so a key called `time_s`
        // in a file someone re-reads in a year would be us asserting something
        // we do not know.
        let stages = try #require(try object(BrewCurveIO.json(.slot(recipe)))["stages"]
            as? [[String: Any]])
        #expect(stages[0]["time_s"] == nil)
        #expect(stages[0]["flow_per_s"] == nil)
    }

    @Test("A slot document omits the free-curve keys, and vice versa")
    func sectionsAreExclusive() throws {
        let slotJSON = try object(BrewCurveIO.json(.slot(recipe)))
        #expect(slotJSON["points"] == nil)
        #expect(slotJSON["flow_priority"] == nil)

        let freeJSON = try object(BrewCurveIO.json(.free(freeCurve)))
        #expect(freeJSON["stages"] == nil)
        #expect(freeJSON["variable_speed"] == nil)
        #expect(freeJSON["points"] != nil)
    }

    // MARK: Refusals

    @Test("A document from a newer schema version is refused, not best-effort parsed")
    func newerVersionIsRefused() throws {
        // A version bump means an existing key changed meaning. Reading it
        // anyway would produce a curve that is confidently wrong, which is worse
        // than one the app admits it cannot open.
        var document = BrewCurveIO.document(.slot(recipe))
        document.schema_version = 2
        #expect(throws: CurveDocumentError.unsupportedVersion(found: 2, supported: 1)) {
            try BrewCurveIO.curve(from: document)
        }
    }

    @Test("A key_num outside 1…4 is refused rather than clamped to a real shortcut key")
    func badKeyNumIsRefused() throws {
        // Clamping would move someone's recipe onto a physical button they did
        // not choose — on a machine with four of them, and no read-back to
        // notice with.
        var document = BrewCurveIO.document(.slot(recipe))
        document.key_num = 7
        #expect(throws: CurveDocumentError.fieldOutOfRange(field: "key_num", value: 7)) {
            try BrewCurveIO.curve(from: document)
        }
    }

    @Test("An unknown mode is refused")
    func unknownModeIsRefused() throws {
        var document = BrewCurveIO.document(.slot(recipe))
        document.mode = 9
        #expect(throws: CurveDocumentError.unknownMode(9)) {
            try BrewCurveIO.curve(from: document)
        }
    }

    @Test("A slot document with no stages array is refused, though an empty one is fine")
    func missingSectionIsRefused() throws {
        // Absent and empty mean different things: empty is a legal recipe that
        // encodes to the vendor's placeholder, absent means the document is not
        // what its `mode` claims.
        var document = BrewCurveIO.document(.slot(recipe))
        document.stages = nil
        #expect(throws: CurveDocumentError.missingSection("stages")) {
            try BrewCurveIO.curve(from: document)
        }

        document.stages = []
        guard case .slot(let back) = try BrewCurveIO.curve(from: document) else { return }
        #expect(back.stages.isEmpty)
    }

    // MARK: Import means the same thing as authoring

    @Test("A recipe imported from JSON encodes to the same registers as the original")
    func importedRecipeEncodesIdentically() throws {
        // The round trip is only worth anything if it preserves what actually
        // reaches the wire. Comparing the encoded ops rather than the structs
        // catches a field that round-trips but is read differently by the
        // encoder.
        let data = try BrewCurveIO.json(.slot(recipe))
        let imported = try BrewCurveIO.decodeJSON(data)
        #expect(try BrewCurveEncoder.encode(imported) == BrewCurveEncoder.encode(.slot(recipe)))
    }

    @Test("A free curve imported from JSON encodes to the same registers as the original")
    func importedFreeCurveEncodesIdentically() throws {
        let imported = try BrewCurveIO.decodeJSON(BrewCurveIO.json(.free(freeCurve)))
        #expect(try BrewCurveEncoder.encode(imported) == BrewCurveEncoder.encode(.free(freeCurve)))
    }
}
