import Foundation
import Testing

@testable import ExactExtractEmulator

/// . The loader's refusals are the subject here, not its successes.
///
/// A scenario is a fabricated pressure curve that comes out of this package
/// looking exactly like a measurement. The only thing standing between that and
/// someone quoting it back as evidence in six months is the provenance field
/// being mandatory — so the tests that matter most are the ones proving it
/// cannot be omitted.
@Suite("Scenarios")
struct ScenarioTests {

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private var wellFormed: [String: Any] {
        [
            "name": "t",
            "provenance": "fabricated",
            "basis": "invented for a test",
            "idle": [["t": 0]],
            "brew": [["t": 0], ["t": 5]],
        ]
    }

    // MARK: - Refusals

    @Test("A scenario with no provenance is refused")
    func refusesMissingProvenance() throws {
        var object = wellFormed
        object.removeValue(forKey: "provenance")
        #expect(throws: ScenarioLoader.Error.missingProvenance(scenario: "t")) {
            try ScenarioLoader.load(data: try json(object))
        }
    }

    @Test("The refusal explains the rule, not the decoder")
    func refusalIsLegible() throws {
        var object = wellFormed
        object.removeValue(forKey: "provenance")
        do {
            _ = try ScenarioLoader.load(data: try json(object))
            Issue.record("expected a refusal")
        } catch let error as ScenarioLoader.Error {
            // The person hitting this is mid-authoring and needs to be told what
            // the field is for; "keyNotFound(provenance)" would not do that.
            #expect(error.description.contains("fabricated"))
            #expect(error.description.contains("evidence"))
        }
    }

    @Test("An empty basis is refused")
    func refusesEmptyBasis() throws {
        var object = wellFormed
        object["basis"] = "   \n "
        #expect(throws: ScenarioLoader.Error.emptyBasis(scenario: "t")) {
            try ScenarioLoader.load(data: try json(object))
        }
    }

    @Test("Keyframes out of time order are refused")
    func refusesUnsortedTimeline() throws {
        var object = wellFormed
        object["brew"] = [["t": 0], ["t": 9], ["t": 4]]
        #expect(
            throws: ScenarioLoader.Error.unsortedTimeline(scenario: "t", timeline: "brew", at: 2)
        ) {
            try ScenarioLoader.load(data: try json(object))
        }
    }

    @Test("A timeline starting before zero is refused")
    func refusesNegativeStart() throws {
        var object = wellFormed
        object["brew"] = [["t": -1.5], ["t": 4]]
        #expect(
            throws: ScenarioLoader.Error.timelineStartsBeforeZero(
                scenario: "t", timeline: "brew", first: -1.5)
        ) {
            try ScenarioLoader.load(data: try json(object))
        }
    }

    @Test("A timeline may start after zero, because a capture does")
    func allowsLateStart() throws {
        // The rule used to demand exactly t=0, which is wrong for measured data:
        // the real profiled shot's first telemetry report lands at t=0.5 because
        // that is when the machine first answered. Forcing a t=0 keyframe into a
        // captured file would mean inventing a sample and labelling it measured.
        var object = wellFormed
        object["brew"] = [["t": 0.5], ["t": 4]]
        let scenario = try ScenarioLoader.load(data: try json(object))
        #expect(scenario.brew.keyframes.first?.t == 0.5)
        // Sampling before the first keyframe holds it, so nothing is ambiguous.
        #expect(scenario.brew.sample(at: 0).t == 0)
    }

    @Test("The captured scenario loads and declares itself measured")
    func capturedScenarioLoads() throws {
        let scenario = try ScenarioLoader.load(
            contentsOf: repositoryRoot.appending(path: "scenarios/captured-profiled-shot.json"))
        #expect(scenario.provenance == .capturedFromHardware)
        #expect(!scenario.provenance.requiresSimulatedLabel)
        #expect(scenario.brew.duration == 6.7)
        // The plateau the machine actually held.
        #expect(abs(scenario.brew.sample(at: 4.0).machine.pressure - 6.7) < 0.01)
        #expect(abs(scenario.brew.sample(at: 4.0).machine.flow - 9.0) < 0.01)
        // Pre-infusion: pressure up, flow still zero.
        #expect(abs(scenario.brew.sample(at: 1.2).machine.pressure - 0.5) < 0.01)
        #expect(scenario.brew.sample(at: 1.2).machine.flow == 0)
    }

    @Test("Garbage is refused as malformed, not crashed on")
    func refusesGarbage() throws {
        #expect(throws: (any Error).self) {
            try ScenarioLoader.load(data: Data("not json".utf8))
        }
    }

    // MARK: - The shipped scenario

    @Test("The repository's scenario loads and declares itself fabricated")
    func shippedScenarioIsLabelled() throws {
        let scenario = try shippedScenario()
        #expect(scenario.name == "single-shot")
        #expect(scenario.provenance == .fabricated)
        #expect(scenario.provenance.requiresSimulatedLabel)
        // The basis has to be a real sentence, not a placeholder — this is the
        // text a reader in six months relies on.
        #expect(scenario.basis.count > 100)
        #expect(scenario.brew.duration == 32)
    }

    // MARK: - Sampling

    @Test("Sampling before the first keyframe holds the first")
    func holdsBeforeStart() {
        let scenario = trivialScenario()
        #expect(scenario.brew.sample(at: -5).machine.pressure == 0)
    }

    @Test("Sampling past the last keyframe holds the last, never extrapolates")
    func holdsAfterEnd() {
        // A linear extrapolation of this ramp reaches 90 bar at t=100. Holding
        // is the whole point: the emulator sits still at the end of a script
        // rather than inventing an ending.
        let scenario = trivialScenario()
        #expect(scenario.brew.sample(at: 100).machine.pressure == 9)
    }

    @Test("Values interpolate linearly between keyframes")
    func interpolates() {
        let scenario = trivialScenario()
        let midpoint = scenario.brew.sample(at: 5).machine
        #expect(abs(midpoint.pressure - 4.5) < 1e-9)
        #expect(abs(midpoint.weight - 18) < 1e-9)
    }

    @Test("The warning number steps rather than interpolating")
    func warningNumberSteps() {
        // Blending warning 2 and warning 6 would report warning 4, which indexes
        // a different message entirely.
        var quiet = MachineSample()
        quiet.warningNumber = 2
        var loud = MachineSample()
        loud.warningNumber = 6
        let timeline = Timeline(keyframes: [
            Keyframe(t: 0, machine: quiet), Keyframe(t: 10, machine: loud),
        ])
        #expect(timeline.sample(at: 4.9).machine.warningNumber == 2)
        #expect(timeline.sample(at: 9.9).machine.warningNumber == 2)
        #expect(timeline.sample(at: 10).machine.warningNumber == 6)
    }

    @Test("A scenario survives an encode/decode round trip")
    func roundTrips() throws {
        let original = try shippedScenario()
        let data = try JSONEncoder().encode(original)
        #expect(try ScenarioLoader.load(data: data) == original)
    }
}
