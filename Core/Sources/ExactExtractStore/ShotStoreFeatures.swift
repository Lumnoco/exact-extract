import ExactExtractCore
import Foundation

/// The store's entry point into ``ShotFeatures`` and ``ShotSimilarity``.
///
/// Without this, the feature extractor is a pure function the app cannot reach:
/// it takes a ``RecordedShot``, and only the store knows how to produce one from
/// an id. These two methods are the whole bridge — they load, they delegate, and
/// ``similar(to:k:timeBase:resolution:limit:)`` attaches back the two things a
/// similarity result is useless without.
extension ShotStore {

    /// The feature vector for one stored shot, or `nil` if there is no such id.
    ///
    /// A thin wrapper over ``ShotFeatures/extract(from:timeBase:resolution:)`` —
    /// the only thing it adds is the load. `timeBase` and `resolution` pass
    /// straight through, including the rule that ``ShotFeatures/TimeBase/extraction``
    /// on a shot that never yielded produces no scale channel rather than
    /// silently widening to the full span.
    public func features(
        forShot id: Int64,
        timeBase: ShotFeatures.TimeBase = .extraction,
        resolution: Int = ShotFeatures.defaultResolution
    ) throws -> ShotFeatures? {
        guard let shot = try shot(id: id) else { return nil }
        return ShotFeatures.extract(from: shot, timeBase: timeBase, resolution: resolution)
    }

    /// One neighbour from ``similar(to:k:timeBase:resolution:limit:)`` — a stored
    /// shot, how close it is, and the two facts that make the answer worth
    /// having.
    ///
    /// exists to answer "which past shot does this look like, **and what
    /// did I rate it?**". A bare list of ids and distances answers only the
    /// first half. So ``rating`` and ``beanName`` ride along, resolved from the
    /// same rows the corpus was built from.
    public struct SimilarShot: Sendable, Equatable, Identifiable {

        /// The neighbour's shot id.
        public let id: Int64

        /// How far it sits from the query, and on which channels — a distance
        /// from one shared channel is a weaker claim than one from three, and
        /// ``ShotSimilarity/Distance/comparedChannels`` says which it was.
        public let distance: ShotSimilarity.Distance

        /// What the shot was rated. Empty (``ShotRating/isEmpty``) is the
        /// common case today: nothing populates ratings until the bean and rating UI ships the
        /// UI, so on a real archive this mostly comes back blank. That is a
        /// missing input to the payoff, not a fault in the search.
        public let rating: ShotRating

        /// The bean it was pulled from, denormalised here so the caller need
        /// not chase ``RecordedShot/beanID``. `nil` when no bean was recorded
        /// or the bean has since been deleted — the same conflation the history
        /// list makes, and for the same reason.
        public let beanName: String?

        /// When the shot was pulled, by our wall clock. Carried so a UI can
        /// label the neighbour without a second load.
        public let startedAt: Date
    }

    /// The `k` stored shots whose feature vectors are nearest the given shot's,
    /// nearest first, each carrying its rating and bean name.
    ///
    /// The query shot is never its own neighbour. Candidates that share no
    /// comparable channel with it are omitted rather than ranked last, per
    /// ``ShotSimilarity/nearest(to:in:k:)`` — a shot recorded with only a scale
    /// is not "the least similar" to one recorded with only the machine, it is
    /// *incomparable*, and a ranked list that ends in such shots reads as the
    /// former.
    ///
    /// Returns `[]` — not an error — when the id is unknown, when `k` or `limit`
    /// is not positive, or when the query shot has no comparable channel on the
    /// chosen `timeBase` (asking for ``ShotFeatures/TimeBase/extraction`` on a
    /// shot that never yielded is the usual way that happens; pass
    /// ``ShotFeatures/TimeBase/scaleTimer`` if the whole-series window is what
    /// you want).
    ///
    /// ### Why `limit`, and why it defaults where it does
    ///
    /// The distance itself is cheap: a resample and an RMS over a few dozen
    /// points, so a linear scan of thousands of candidates is nothing. The cost
    /// is *building* the corpus — every candidate's full machine and scale
    /// series has to be loaded (three queries and a few hundred rows each) and
    /// run through the extractor. On demand, for the few hundred most recent
    /// shots, that is fine. Over an archive that has grown for years it is not,
    /// and there is no cached vector to fall back on yet — a `shot_features`
    /// table would be that fix, and is deliberately left for when the corpus is
    /// actually large. Until then `limit` caps the scan at the most recent
    /// shots by start time, which is also where a "does this look like something
    /// I've pulled before" question is usually looking.
    public func similar(
        to id: Int64,
        k: Int = 5,
        timeBase: ShotFeatures.TimeBase = .extraction,
        resolution: Int = ShotFeatures.defaultResolution,
        limit: Int = 500
    ) throws -> [SimilarShot] {
        guard k > 0, limit > 0, let queryShot = try shot(id: id) else { return [] }
        let query = ShotFeatures.extract(
            from: queryShot, timeBase: timeBase, resolution: resolution)
        guard !query.isEmpty else { return [] }

        // Most recent first, capped — see the note above. `limit + 1` then drop
        // the query shot: the query is almost always among the most recent rows
        // (it was just pulled), and taking `limit` rows *before* removing it
        // would silently leave only `limit - 1` candidates. `limit` means "this
        // many shots compared", not "this many rows fetched".
        let corpus = try summaries(limit: limit + 1)
            .filter { $0.id != id }
            .prefix(limit)

        // Keep the *rating*, not the shot. A `RecordedShot` carries its whole
        // sample series, and retaining `limit` of them to read five optional
        // integers off each holds the entire scanned archive in memory for the
        // duration of the call. The shot goes out of scope each iteration.
        var ratings: [Int64: ShotRating] = [:]
        var candidates: [(id: Int64, features: ShotFeatures)] = []
        for summary in corpus {
            guard let shot = try shot(id: summary.id) else { continue }
            ratings[summary.id] = shot.rating
            let features = ShotFeatures.extract(
                from: shot, timeBase: timeBase, resolution: resolution)
            // Skip empties before they reach `nearest`, which would omit them
            // anyway — doing it here keeps the corpus honest and cheap.
            guard !features.isEmpty else { continue }
            candidates.append((id: summary.id, features: features))
        }

        let neighbours = ShotSimilarity.nearest(to: query, in: candidates, k: k)

        // `beanName` and `startedAt` come off the summary row, which is already
        // in hand — no need to reach back into the loaded shot for them. Every
        // `neighbour.id` is a `candidates` entry and every candidate came from
        // `corpus`, so the lookup always hits; the `?? .distantPast` is a
        // formality the compiler wants, not a reachable path.
        let summaryByID = Dictionary(
            corpus.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        return neighbours.map { neighbour in
            SimilarShot(
                id: neighbour.id,
                distance: neighbour.distance,
                rating: ratings[neighbour.id] ?? ShotRating(),
                beanName: summaryByID[neighbour.id]?.beanName ?? nil,
                startedAt: summaryByID[neighbour.id]?.startedAt ?? .distantPast)
        }
    }
}
