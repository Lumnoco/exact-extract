import Foundation

/// Reads a scenario from JSON, and refuses one that does not say where it came
/// from.
///
/// The refusal is the feature. `Codable` would already fail on a missing
/// `provenance` key, but with a message about key paths; these errors name the
/// rule instead, because the person who hits one is usually mid-authoring and
/// needs to be told what the file is for, not which decoder threw.
///
/// Timelines must also be sorted and non-degenerate. An out-of-order keyframe
/// list does not fail loudly when sampled — ``Timeline/sample(at:)`` walks
/// forward and simply returns something wrong — so it is rejected here, where it
/// can be pointed at.
public enum ScenarioLoader {

    public enum Error: Swift.Error, Equatable, CustomStringConvertible {
        /// No `provenance` field.
        case missingProvenance(scenario: String?)
        /// `basis` was absent or only whitespace.
        case emptyBasis(scenario: String)
        /// A timeline's keyframes are not in increasing time order.
        case unsortedTimeline(scenario: String, timeline: String, at: Int)
        /// A timeline's first keyframe is at a negative time.
        case timelineStartsBeforeZero(scenario: String, timeline: String, first: Double)
        /// The JSON did not parse, or a required field was absent.
        case malformed(String)

        public var description: String {
            switch self {
            case .missingProvenance(let name):
                return """
                    scenario \(name ?? "<unnamed>") declares no `provenance`. Every scenario \
                    must say whether its numbers are `fabricated` or `captured-from-hardware`; \
                    an unlabelled curve gets quoted back as evidence sooner or later.
                    """
            case .emptyBasis(let name):
                return """
                    scenario \(name) has an empty `basis`. Say what was invented and on what \
                    reasoning, or cite the capture — a reader in six months must not have to \
                    guess.
                    """
            case .unsortedTimeline(let name, let timeline, let index):
                return """
                    scenario \(name): keyframe \(index) of the `\(timeline)` timeline is not \
                    after the one before it. Sampling walks forward and would silently return \
                    the wrong frame.
                    """
            case .timelineStartsBeforeZero(let name, let timeline, let first):
                return """
                    scenario \(name): the `\(timeline)` timeline starts at t=\(first), which is \
                    before zero. Both timelines are indexed from their own zero — idle from \
                    emulator start, brew from shot start — so a negative time has no meaning.
                    """
            case .malformed(let detail):
                return "scenario JSON could not be read: \(detail)"
            }
        }
    }

    public static func load(data: Data) throws -> Scenario {
        // Peek at the raw object first so a missing `provenance` reports as the
        // rule it breaks rather than as a `keyNotFound`.
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let object else { throw Error.malformed("not a JSON object") }
        let declaredName = object["name"] as? String
        guard object["provenance"] != nil else {
            throw Error.missingProvenance(scenario: declaredName)
        }

        let scenario: Scenario
        do {
            scenario = try JSONDecoder().decode(Scenario.self, from: data)
        } catch {
            throw Error.malformed(String(describing: error))
        }

        guard !scenario.basis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Error.emptyBasis(scenario: scenario.name)
        }
        try validate(scenario.idle, named: "idle", in: scenario.name)
        try validate(scenario.brew, named: "brew", in: scenario.name)
        return scenario
    }

    public static func load(contentsOf url: URL) throws -> Scenario {
        try load(data: try Data(contentsOf: url))
    }

    private static func validate(_ timeline: Timeline, named: String, in scenario: String) throws {
        guard let first = timeline.keyframes.first else { return }
        // Must not be negative, but need NOT be exactly zero.
        //
        // This rule used to demand t == 0, which was written for hand-authored
        // scenarios and is wrong for measured ones: a capture starts at its
        // first sample, and the first telemetry report of the real profiled shot
        // in `captured-profiled-shot.json` lands at t=0.5 because that is when
        // the machine first answered. Forcing a t=0 keyframe into a file marked
        // `captured-from-hardware` would mean inventing a sample and labelling
        // it measured — the exact failure the provenance field exists to
        // prevent. `Timeline.sample(at:)` holds the first keyframe's values for
        // any earlier time, so nothing is ambiguous.
        guard first.t >= 0 else {
            throw Error.timelineStartsBeforeZero(
                scenario: scenario, timeline: named, first: first.t)
        }
        for index in 1..<max(timeline.keyframes.count, 1)
        where timeline.keyframes[index].t <= timeline.keyframes[index - 1].t {
            throw Error.unsortedTimeline(scenario: scenario, timeline: named, at: index)
        }
    }
}
