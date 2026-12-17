import Foundation

/// kNN over ``ShotFeatures`` — "which past shot does this one look like?"
///.
///
/// No training, no model, no weights to fit. A distance and a sort, which is
/// why this works the day it lands rather than after twenty shots.
///
/// ### It compares curves, not scalars
///
/// The distance below uses only the resampled curve channels. That is what
/// asks for, and it is also the honest limit of what can be justified
/// today: mixing scalars in means choosing weights between "half a bar of
/// pressure" and "one second of pre-infusion", and there is no data yet to tune
/// those against. The scalars are on ``ShotFeatures`` for the grind-resistance fit and the profile tuner
/// to consume; a weighted distance is a knob to add when there is a corpus to
/// justify it, not before.
///
/// ### It refuses rather than guesses
///
/// Two shots that share no curve channel — one recorded with only a scale, one
/// with only the machine — have no defined distance, and ``distance(_:_:)``
/// returns `nil` rather than a number. Zero would rank them as identical;
/// infinity would rank them as merely distant. Both are answers to a question
/// nobody can answer from the data.
public enum ShotSimilarity {

    /// Per-channel divisors used to put channels on a common footing before
    /// they are averaged.
    ///
    /// Fixed constants, deliberately, rather than statistics of the corpus.
    /// Corpus-derived scaling (z-scoring) would make a shot's neighbours change
    /// when *unrelated* shots are added to the archive, which is surprising
    /// behaviour and impossible to pin to a golden vector. These are the
    /// physical ranges the values live in: the machine clamps pressure and flow
    /// at 12 (`LitaTelemetry`), and 50 g covers any espresso yield.
    static func scale(of channel: ShotFeatures.Channel) -> Double {
        switch channel {
        case .pressure: return 12
        case .flow: return 12
        case .weight: return 50
        }
    }

    /// How far apart two shots are, and on what evidence.
    public struct Distance: Sendable, Equatable {

        /// Root-mean-square difference across the shared channels, after each
        /// is divided by its nominal scale. Roughly 0 for identical shots and
        /// approaching 1 for opposite extremes.
        public let value: Double

        /// The channels both vectors carried. A distance computed from one
        /// channel is a weaker claim than one computed from three, and the
        /// caller can see which it got.
        public let comparedChannels: [ShotFeatures.Channel]
    }

    /// Distance between two feature vectors, or `nil` when they share no curve
    /// channel or were resampled differently.
    ///
    /// Mismatched ``ShotFeatures/resolution`` or ``ShotFeatures/timeBase`` is
    /// `nil` too: those vectors describe different things, and comparing them
    /// pointwise would silently compare a recipe-clock curve against a
    /// full-span one.
    public static func distance(_ a: ShotFeatures, _ b: ShotFeatures) -> Distance? {
        guard a.resolution == b.resolution, a.timeBase == b.timeBase else { return nil }

        var perChannel: [Double] = []
        var compared: [ShotFeatures.Channel] = []

        for channel in ShotFeatures.Channel.allCases {
            guard let left = curve(channel, of: a), let right = curve(channel, of: b) else {
                // Absent on one side or both. Skipped, not zero-filled — the
                // whole point of keeping absence as `nil` upstream.
                continue
            }
            let divisor = scale(of: channel)
            let squared = zip(left, right).reduce(into: 0.0) { total, pair in
                let delta = (pair.0 - pair.1) / divisor
                total += delta * delta
            }
            perChannel.append(squared / Double(left.count))
            compared.append(channel)
        }

        guard !perChannel.isEmpty else { return nil }
        let mean = perChannel.reduce(0, +) / Double(perChannel.count)
        return Distance(value: mean.squareRoot(), comparedChannels: compared)
    }

    private static func curve(
        _ channel: ShotFeatures.Channel, of features: ShotFeatures
    ) -> [Double]? {
        switch channel {
        case .pressure: return features.pressure
        case .flow: return features.flow
        case .weight: return features.weight
        }
    }

    /// One result of a similarity search.
    public struct Neighbour<ID: Sendable & Equatable>: Sendable, Equatable {
        public let id: ID
        public let distance: Distance
    }

    /// The `k` nearest shots to `query`, nearest first.
    ///
    /// Candidates with no comparable channel are **omitted**, not ranked last.
    /// A list that ends in shots we could not compare invites reading them as
    /// "the least similar", which is a different claim from "unknown".
    ///
    /// Ties break on the candidate's position in `candidates`, so the result is
    /// deterministic for a given input order — a property the golden vectors
    /// depend on.
    public static func nearest<ID: Sendable & Equatable>(
        to query: ShotFeatures,
        in candidates: [(id: ID, features: ShotFeatures)],
        k: Int = 5
    ) -> [Neighbour<ID>] {
        guard k > 0 else { return [] }
        let scored = candidates.compactMap { candidate -> Neighbour<ID>? in
            guard let distance = distance(query, candidate.features) else { return nil }
            return Neighbour(id: candidate.id, distance: distance)
        }
        // `enumerated` + a stable comparison rather than `sorted(by:)` alone,
        // because Swift's sort is not guaranteed stable and the golden vectors
        // pin an exact order.
        return
            scored
            .enumerated()
            .sorted { left, right in
                if left.element.distance.value != right.element.distance.value {
                    return left.element.distance.value < right.element.distance.value
                }
                return left.offset < right.offset
            }
            .prefix(k)
            .map(\.element)
    }
}
