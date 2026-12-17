import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

/// The store entry point for the shot-feature extractor — `features(forShot:)` and `similar(to:)`.
///
/// The pure extractor and the kNN sort are covered in `ShotFeaturesTests`. What
/// is new here is the bridge: loading a shot by id, building a corpus from the
/// archive, and attaching each neighbour's rating and bean name — the half of
/// "which shot does this look like, and what did I rate it?" that a bare
/// distance cannot answer.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private let registers: [UInt16] = [
    0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
    0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
]

private func machineSample(_ time: Double, pressure: Double, flow: Double = 2) -> ShotSample {
    ShotSample(
        time: time, pressure: pressure, flow: flow, weight: 0,
        brewTemperature: 93, pumpActiveTime: time, registers: registers)
}

private func scaleSample(_ time: Double, weight: Double, flow: Double = 1.8) -> ScaleSample {
    ScaleSample(time: time, weight: weight, flowRate: flow, raw: [0x03, 0x0B])
}

/// A pressure ramp from `from` to `to` bar over `seconds`, 11 points.
private func ramp(from: Double, to: Double, over seconds: Double) -> [ShotSample] {
    (0...10).map { step in
        let fraction = Double(step) / 10
        return machineSample(fraction * seconds, pressure: from + (to - from) * fraction)
    }
}

/// A scale series that first drops at 5 s and runs to 25 s.
private let yieldingScale =
    [scaleSample(0, weight: 0), scaleSample(2, weight: 0.05)]
    + [scaleSample(5, weight: 0.4), scaleSample(6, weight: 0.9), scaleSample(7, weight: 1.5)]
    + [scaleSample(25, weight: 36)]

private func shot(
    startedAt: Date = t0,
    beanID: Int64? = nil,
    dose: Double? = nil,
    rating: ShotRating = ShotRating(),
    samples: [ShotSample] = ramp(from: 0, to: 9, over: 25),
    scaleSamples: [ScaleSample] = []
) -> RecordedShot {
    RecordedShot(
        startedAt: startedAt, endedAt: startedAt.addingTimeInterval(30), flags: .litaLA,
        beanID: beanID, dose: dose, rating: rating,
        samples: samples, scaleSamples: scaleSamples)
}

@Suite("Shot feature store entry point")
struct ShotStoreFeaturesTests {

    // MARK: features(forShot:)

    @Test("An unknown id is nil, not an error")
    func unknownIdIsNil() async throws {
        let store = try ShotStore(.memory)

        #expect(try await store.features(forShot: 999) == nil)
    }

    @Test("The store entry point returns exactly what extracting from the loaded shot would")
    func matchesDirectExtraction() async throws {
        // The bridge must add nothing but the load — same shot in, same vector
        // out, so that anything pinned against `ShotFeatures.extract` stays
        // pinned when it goes through the store.
        let store = try ShotStore(.memory)
        let id = try await store.save(shot(dose: 18, scaleSamples: yieldingScale))

        let viaStore = try #require(try await store.features(forShot: id))
        let loaded = try #require(try await store.shot(id: id))
        #expect(viaStore == ShotFeatures.extract(from: loaded))
    }

    @Test("timeBase and resolution pass straight through")
    func passesThroughParameters() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot(scaleSamples: yieldingScale))

        let recipe = try #require(
            try await store.features(forShot: id, timeBase: .extraction, resolution: 8))
        #expect(recipe.timeBase == .extraction)
        #expect(recipe.resolution == 8)
        // First drop at 5 s, series to 25 s: the recipe window is 20 s.
        #expect(recipe.scaleWindowDuration == 20)

        let full = try #require(
            try await store.features(forShot: id, timeBase: .scaleTimer, resolution: 8))
        #expect(full.scaleWindowDuration == 25)
    }

    @Test("The recipe clock does not silently widen on a shot that never yielded")
    func extractionDoesNotFallBack() async throws {
        // The failure mode: a pre-infusion-inclusive curve entering the corpus
        // labelled as an extraction curve. The shot-clock naming work's rule has to survive the
        // trip through the store.
        let store = try ShotStore(.memory)
        let neverYielded = [scaleSample(0, weight: 0), scaleSample(5, weight: 0.05)]
        let id = try await store.save(shot(scaleSamples: neverYielded))

        let recipe = try #require(try await store.features(forShot: id, timeBase: .extraction))
        #expect(recipe.weight == nil)
        #expect(try #require(try await store.features(forShot: id, timeBase: .scaleTimer)).weight != nil)
    }

    // MARK: similar(to:)

    @Test("Neighbours come back nearest first")
    func ordersByDistance() async throws {
        let store = try ShotStore(.memory)
        let query = try await store.save(shot(samples: ramp(from: 0, to: 9, over: 25)))
        let close = try await store.save(shot(samples: ramp(from: 0, to: 8.5, over: 25)))
        let mid = try await store.save(shot(samples: ramp(from: 0, to: 5, over: 25)))
        let reversed = try await store.save(shot(samples: ramp(from: 9, to: 0, over: 25)))

        let neighbours = try await store.similar(to: query, k: 3)

        #expect(neighbours.map(\.id) == [close, mid, reversed])
        #expect(neighbours[0].distance.value < neighbours[1].distance.value)
    }

    @Test("A shot is never its own neighbour")
    func excludesQueryShot() async throws {
        // Left in, it would take slot one at distance zero every time and push a
        // real neighbour off the end of k.
        let store = try ShotStore(.memory)
        let query = try await store.save(shot())
        _ = try await store.save(shot(samples: ramp(from: 0, to: 8, over: 25)))

        let neighbours = try await store.similar(to: query, k: 5)

        #expect(!neighbours.map(\.id).contains(query))
        #expect(neighbours.count == 1)
    }

    @Test("Each neighbour carries the rating and bean name recorded for it")
    func attachesRatingAndBean() async throws {
        // This is the payoff the shot-feature extractor exists for: not just "shot 12 is closest"
        // but "shot 12 is closest, it was the Ethiopia Guji, and you gave it a 4".
        let store = try ShotStore(.memory)
        let beanID = try await store.save(
            BeanRecord(name: "Ethiopia Guji", createdAt: t0))
        let neighbourRating = ShotRating(overall: 4, acidity: 1, bitterness: -1)
        let neighbour = try await store.save(
            shot(beanID: beanID, rating: neighbourRating,
                samples: ramp(from: 0, to: 8.5, over: 25)))
        let query = try await store.save(shot(samples: ramp(from: 0, to: 9, over: 25)))

        let results = try await store.similar(to: query, k: 1)

        let top = try #require(results.first)
        #expect(top.id == neighbour)
        #expect(top.rating == neighbourRating)
        #expect(top.beanName == "Ethiopia Guji")
    }

    @Test("A neighbour with no bean or rating comes back with those fields empty, not missing")
    func unratedNeighbourIsBlankNotDropped() async throws {
        // The common case until the bean and rating UI ships: the search still returns the
        // shot, it just has nothing to say about how it tasted.
        let store = try ShotStore(.memory)
        let neighbour = try await store.save(shot(samples: ramp(from: 0, to: 8.5, over: 25)))
        let query = try await store.save(shot(samples: ramp(from: 0, to: 9, over: 25)))

        let top = try #require(try await store.similar(to: query, k: 1).first)
        #expect(top.id == neighbour)
        #expect(top.rating.isEmpty)
        #expect(top.beanName == nil)
    }

    @Test("A deleted bean leaves the neighbour's name nil, same as the history list")
    func deletedBeanIsNilName() async throws {
        let store = try ShotStore(.memory)
        let beanID = try await store.save(BeanRecord(name: "Gone", createdAt: t0))
        let neighbour = try await store.save(
            shot(beanID: beanID, samples: ramp(from: 0, to: 8.5, over: 25)))
        let query = try await store.save(shot(samples: ramp(from: 0, to: 9, over: 25)))
        try await store.deleteBean(id: beanID)

        let top = try #require(try await store.similar(to: query, k: 1).first)
        #expect(top.id == neighbour)
        #expect(top.beanName == nil)
    }

    @Test("An incomparable candidate is omitted from the corpus, not ranked last")
    func incomparableCandidatesOmitted() async throws {
        // A scale-only shot shares no channel with a machine-only query. It is
        // unknown, not distant, and a list that ends in it would read as the
        // latter.
        let store = try ShotStore(.memory)
        let scaleOnly = try await store.save(
            shot(samples: [], scaleSamples: yieldingScale))
        let comparable = try await store.save(shot(samples: ramp(from: 0, to: 8, over: 25)))
        let query = try await store.save(shot(samples: ramp(from: 0, to: 9, over: 25)))

        let ids = try await store.similar(to: query, k: 5).map(\.id)

        #expect(ids == [comparable])
        #expect(!ids.contains(scaleOnly))
    }

    @Test("limit caps the corpus at the most recent shots by start time")
    func limitBoundsTheScan() async throws {
        // An old shot that would otherwise be the nearest neighbour is not
        // considered once it falls outside the window — the cap is by recency,
        // which is the documented behaviour a caller relies on.
        let store = try ShotStore(.memory)
        let oldTwin = try await store.save(
            shot(startedAt: t0, samples: ramp(from: 0, to: 9, over: 25)))
        // Newer, and a worse match than the old twin.
        let newerLooseMatch = try await store.save(
            shot(startedAt: t0.addingTimeInterval(3600),
                samples: ramp(from: 0, to: 6, over: 25)))
        let query = try await store.save(
            shot(startedAt: t0.addingTimeInterval(7200),
                samples: ramp(from: 0, to: 9, over: 25)))

        // limit 1: only the single most recent non-query shot is in scope.
        let capped = try await store.similar(to: query, k: 5, limit: 1)
        #expect(capped.map(\.id) == [newerLooseMatch])

        // Widen it and the better, older match reappears at the top.
        let full = try await store.similar(to: query, k: 5, limit: 50)
        #expect(full.first?.id == oldTwin)
    }

    @Test("An empty archive is an empty answer")
    func emptyArchive() async throws {
        let store = try ShotStore(.memory)
        let query = try await store.save(shot())

        #expect(try await store.similar(to: query).isEmpty)
    }

    @Test("An unknown query id is an empty answer, not an error")
    func unknownQueryIsEmpty() async throws {
        let store = try ShotStore(.memory)
        _ = try await store.save(shot())

        #expect(try await store.similar(to: 999).isEmpty)
    }

    @Test("A query shot with no comparable channel on the chosen base returns nothing")
    func emptyQueryFeaturesReturnEmpty() async throws {
        // Recipe clock on a shot that never yielded and has no machine series:
        // there is nothing to compare, so there is no honest neighbour list.
        let store = try ShotStore(.memory)
        let neverYielded = [scaleSample(0, weight: 0), scaleSample(5, weight: 0.05)]
        let query = try await store.save(shot(samples: [], scaleSamples: neverYielded))
        _ = try await store.save(shot(scaleSamples: yieldingScale))

        #expect(try await store.similar(to: query, timeBase: .extraction).isEmpty)
    }

    @Test("k of zero asks for nothing")
    func zeroK() async throws {
        let store = try ShotStore(.memory)
        let query = try await store.save(shot())
        _ = try await store.save(shot(samples: ramp(from: 0, to: 8, over: 25)))

        #expect(try await store.similar(to: query, k: 0).isEmpty)
    }

    @Test("A non-positive limit asks for nothing, rather than trapping on prefix")
    func nonPositiveLimit() async throws {
        // `limit` reaches SQLite's LIMIT and then `Array.prefix`; a negative
        // value would make SQLite return every row and `prefix` trap. Guarded
        // the same way `k` is.
        let store = try ShotStore(.memory)
        let query = try await store.save(shot())
        _ = try await store.save(shot(samples: ramp(from: 0, to: 8, over: 25)))

        #expect(try await store.similar(to: query, limit: 0).isEmpty)
        #expect(try await store.similar(to: query, limit: -5).isEmpty)
    }

    @Test("Each neighbour reports when its shot was pulled")
    func carriesStartedAt() async throws {
        // A UI labels a neighbour by date without a second load, so the field
        // has to be the shot's real start time, not a placeholder.
        let store = try ShotStore(.memory)
        let when = t0.addingTimeInterval(12_345)
        let neighbour = try await store.save(
            shot(startedAt: when, samples: ramp(from: 0, to: 8.5, over: 25)))
        let query = try await store.save(shot(samples: ramp(from: 0, to: 9, over: 25)))

        let top = try #require(try await store.similar(to: query, k: 1).first)
        #expect(top.id == neighbour)
        #expect(top.startedAt == when)
    }
}
