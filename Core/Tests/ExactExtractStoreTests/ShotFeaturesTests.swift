import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private let registers: [UInt16] = [
    0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
    0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
]

private func machineSample(
    _ time: Double, pressure: Double, flow: Double = 2, weight: Double = 0
) -> ShotSample {
    ShotSample(
        time: time, pressure: pressure, flow: flow, weight: weight,
        brewTemperature: 93, pumpActiveTime: time, registers: registers)
}

private func scaleSample(_ time: Double, weight: Double, flow: Double = 1.8) -> ScaleSample {
    ScaleSample(time: time, weight: weight, flowRate: flow, raw: [0x03, 0x0B])
}

/// Pressure ramping 0 → 10 bar over 10 s, so resampled values are predictable
/// by hand.
private let rampSamples = (0...10).map { machineSample(Double($0), pressure: Double($0)) }

/// A scale series that yields at 5 s and runs to 25 s.
private let yieldingScale =
    [scaleSample(0, weight: 0), scaleSample(2, weight: 0.05)]
    + [scaleSample(5, weight: 0.4), scaleSample(6, weight: 0.9), scaleSample(7, weight: 1.5)]
    + [scaleSample(25, weight: 36)]

private func shot(
    samples: [ShotSample] = rampSamples,
    scaleSamples: [ScaleSample] = [],
    dose: Double? = nil
) -> RecordedShot {
    RecordedShot(
        startedAt: t0, endedAt: t0.addingTimeInterval(30), flags: .litaLA,
        dose: dose, samples: samples, scaleSamples: scaleSamples
    ).resolved()
}

@Suite("Shot features")
struct ShotFeaturesTests {

    // MARK: Resampling

    @Test("A linear ramp resamples to exactly the values you can work out by hand")
    func goldenRamp() throws {
        let features = ShotFeatures.extract(from: shot(), resolution: 3)

        // 0 → 10 bar over 10 s, sampled at 0 s, 5 s, 10 s.
        #expect(try #require(features.pressure) == [0, 5, 10])
    }

    @Test("Resolution is honoured and recorded")
    func resolutionIsRecorded() throws {
        let features = ShotFeatures.extract(from: shot(), resolution: 11)

        #expect(features.resolution == 11)
        #expect(try #require(features.pressure).count == 11)
        // Eleven points across a 10 s ramp lands on the integers.
        #expect(try #require(features.pressure) == (0...10).map(Double.init))
    }

    @Test("Interpolation lands between samples rather than snapping to one")
    func interpolatesBetweenSamples() throws {
        // Two samples 10 s apart; the midpoint has to be interpolated because
        // no sample was taken there.
        let sparse = [machineSample(0, pressure: 0), machineSample(10, pressure: 9)]
        let features = ShotFeatures.extract(from: shot(samples: sparse), resolution: 3)

        #expect(try #require(features.pressure) == [0, 4.5, 9])
    }

    @Test("A single sample is a point, not a curve")
    func oneSampleIsNotACurve() {
        // Stretching one reading into 32 identical points would invent 31
        // measurements nobody took.
        let features = ShotFeatures.extract(from: shot(samples: [machineSample(1, pressure: 9)]))

        #expect(features.pressure == nil)
        #expect(features.flow == nil)
    }

    @Test("A stalled clock yields no curve rather than a divide by zero")
    func zeroSpanIsNotACurve() {
        let stalled = [machineSample(5, pressure: 3), machineSample(5, pressure: 9)]
        let features = ShotFeatures.extract(from: shot(samples: stalled))

        #expect(features.pressure == nil)
    }

    // MARK: Absence

    @Test("No scale series means no weight channel, not a zero-filled one")
    func absentScaleIsNil() {
        let features = ShotFeatures.extract(from: shot())

        #expect(features.weight == nil)
        #expect(features.scaleWindowDuration == nil)
        #expect(features.channels == [.pressure, .flow])
    }

    @Test("No machine series means no pressure or flow channel")
    func absentMachineIsNil() {
        let features = ShotFeatures.extract(
            from: shot(samples: [], scaleSamples: yieldingScale))

        #expect(features.pressure == nil)
        #expect(features.flow == nil)
        #expect(features.weight != nil)
        #expect(features.channels == [.weight])
    }

    @Test("A shot with neither series reports empty rather than throwing")
    func noSeriesAtAll() {
        let features = ShotFeatures.extract(from: shot(samples: []))

        #expect(features.isEmpty)
        #expect(features.channels.isEmpty)
    }

    // MARK: The time base

    @Test("The extraction base windows the scale channel from first drop")
    func extractionBaseStartsAtFirstDrop() throws {
        let features = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .extraction, resolution: 3)

        // First drop is at 5 s and the series ends at 25 s: a 20 s window whose
        // first point is the weight at first drop, not the weight at t=0.
        #expect(features.scaleWindowDuration == 20)
        #expect(try #require(features.weight).first == 0.4)
    }

    @Test("The scale-timer base uses the whole series, including pre-infusion")
    func scaleTimerBaseUsesEverything() throws {
        let features = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .scaleTimer, resolution: 3)

        // The full 0 → 25 s span, starting from the empty cup.
        #expect(features.scaleWindowDuration == 25)
        #expect(try #require(features.weight).first == 0)
    }

    @Test("The two bases genuinely disagree, which is why the choice is recorded")
    func basesDisagree() {
        let recipe = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .extraction)
        let full = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .scaleTimer)

        #expect(recipe.weight != full.weight)
        #expect(recipe.timeBase == .extraction)
        #expect(full.timeBase == .scaleTimer)
    }

    @Test("Asking for the recipe clock on a shot that never yielded gives no channel")
    func extractionWithoutFirstDropIsAbsent() {
        // The failure mode this guards: quietly falling back to the full span
        // would put a pre-infusion-inclusive curve into the corpus labelled as
        // an extraction curve.
        let neverYielded = [scaleSample(0, weight: 0), scaleSample(5, weight: 0.05)]
        let features = ShotFeatures.extract(
            from: shot(scaleSamples: neverYielded), timeBase: .extraction)

        #expect(features.weight == nil)
        #expect(features.scaleWindowDuration == nil)
        // The same shot on the scale-timer base does have a channel.
        #expect(
            ShotFeatures.extract(from: shot(scaleSamples: neverYielded), timeBase: .scaleTimer)
                .weight != nil)
    }

    // MARK: Scalars

    @Test("Each scalar reports the quantity it names")
    func scalars() {
        let features = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale, dose: 18))

        #expect(features.machineDuration == 10)  // wall-clock, register 1405
        #expect(features.peakPressure == 10)
        #expect(features.timeToFirstDrop == 5)  // scale timer, the shot-clock naming work
        #expect(features.finalYield == 36)  // scale preferred over tweight
        #expect(features.brewRatio == 2)  // 36 g from 18 g
    }

    @Test("Late flow averages the last third of the scale window")
    func lateFlow() throws {
        // A window 0 → 30 s, so the last third is 20 s onward: two samples at
        // 4 and 6 g/s, averaging 5.
        let series = [
            scaleSample(0, weight: 0, flow: 1),
            scaleSample(10, weight: 10, flow: 1),
            scaleSample(20, weight: 20, flow: 4),
            scaleSample(30, weight: 30, flow: 6),
        ]
        let features = ShotFeatures.extract(
            from: shot(scaleSamples: series), timeBase: .scaleTimer)

        #expect(try #require(features.lateFlowAverage) == 5)
    }

    @Test("Flow variation is near zero for a steady shot and large for a wild one")
    func flowVariationDiscriminates() throws {
        let steady = (0...10).map { scaleSample(Double($0), weight: Double($0), flow: 2) }
        let wild = (0...10).map {
            scaleSample(Double($0), weight: Double($0), flow: $0.isMultiple(of: 2) ? 0.5 : 4)
        }

        let steadyCoV = try #require(
            ShotFeatures.extract(from: shot(scaleSamples: steady), timeBase: .scaleTimer)
                .flowVariation)
        let wildCoV = try #require(
            ShotFeatures.extract(from: shot(scaleSamples: wild), timeBase: .scaleTimer)
                .flowVariation)

        #expect(steadyCoV == 0)
        // 's clean gate sits at 0.25; this shot is nowhere near it.
        #expect(wildCoV > 0.25)
    }

    @Test("Pressure reversals count direction changes, ignoring held values")
    func pressureReversals() {
        // Up, up, down, up — two reversals. The repeated 5 must not read as one.
        let series = [
            machineSample(0, pressure: 1), machineSample(1, pressure: 3),
            machineSample(2, pressure: 5), machineSample(3, pressure: 5),
            machineSample(4, pressure: 2), machineSample(5, pressure: 8),
        ]
        let features = ShotFeatures.extract(from: shot(samples: series))

        #expect(features.pressureReversals == 2)
    }

    @Test("A monotonic ramp never reverses")
    func rampHasNoReversals() {
        #expect(ShotFeatures.extract(from: shot()).pressureReversals == 0)
    }

    // MARK: Determinism

    @Test("The same shot always produces the same vector")
    func deterministic() {
        let subject = shot(scaleSamples: yieldingScale, dose: 18)

        #expect(ShotFeatures.extract(from: subject) == ShotFeatures.extract(from: subject))
    }
}

@Suite("Per-feature clocks")
struct ShotFeaturesClockTests {

    @Test("Every feature declares the clock it is actually measured on")
    func everyFeatureHasAClock() {
        // Asserting the *mapping*, not merely that a call returns. Compiler
        // exhaustiveness already guarantees a new `FeatureKey` cannot be added
        // without a clock; what it cannot check is that the clock is the right
        // one. A table can.
        let features = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale, dose: 18), timeBase: .extraction)

        let expected: [ShotFeatures.FeatureKey: ShotFeatures.FeatureClock] = [
            .pressure: .wallClock,
            .flow: .wallClock,
            .machineDuration: .wallClock,
            .pumpActiveDuration: .pumpActive,
            // Scale-windowed, and `timeBase` here is `.extraction`.
            .weight: .firstDrop,
            .scaleWindowDuration: .firstDrop,
            .lateFlowAverage: .firstDrop,
            // *When* first drop happened, off the scale's zeroed timer — not a
            // duration measured from it. That this differs from
            // `machineDuration`'s wall clock is the disagreement the shot-clock naming work exists
            // to keep visible.
            .timeToFirstDrop: .scaleTimer,
            .peakPressure: .dimensionless,
            .finalYield: .dimensionless,
            .brewRatio: .dimensionless,
            // A volume accumulated over a shot is still a volume.
            .totalWaterMl: .dimensionless,
            .flowVariation: .dimensionless,
            .pressureReversals: .dimensionless,
        ]

        // Every key is named in the table, so adding one without extending it
        // fails here rather than passing silently.
        #expect(expected.count == ShotFeatures.FeatureKey.allCases.count)
        for key in ShotFeatures.FeatureKey.allCases {
            #expect(features.clock(for: key) == expected[key], "wrong clock for \(key)")
        }
    }

    @Test("The machine duration and the time to first drop are on different clocks")
    func durationAndFirstDropDisagree() {
        // This is the whole reason the shot-clock naming work exists: `machineDuration` is
        // register 1405 (wall-clock, pre-infusion included) and
        // `timeToFirstDrop` is read off the scale's timer. A consumer that
        // subtracts one from the other is making a category error, and the
        // type now says so out loud.
        let features = ShotFeatures.extract(from: shot(scaleSamples: yieldingScale))

        #expect(features.clock(for: .machineDuration) == .wallClock)
        #expect(features.clock(for: .timeToFirstDrop) == .scaleTimer)
        #expect(features.clock(for: .machineDuration) != features.clock(for: .timeToFirstDrop))
    }

    @Test("The weight channel's clock follows the time base, because its window does")
    func weightClockFollowsTimeBase() {
        // `weight` is the one feature whose clock is not fixed by its
        // derivation: it is resampled over whichever window `timeBase` names,
        // and those two windows sit on two different timers.
        let recipe = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .extraction)
        let full = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .scaleTimer)

        #expect(recipe.clock(for: .weight) == .firstDrop)
        #expect(full.clock(for: .weight) == .scaleTimer)
    }

    @Test("The other scale-windowed features track the time base the same way weight does")
    func scaleWindowedFeaturesTrackTimeBase() {
        // `scaleWindowDuration` and `lateFlowAverage` are also drawn from the
        // scale window, so they inherit its clock for the same reason and must
        // not be left on a static answer that silently contradicts `weight`.
        let recipe = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .extraction)
        let full = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .scaleTimer)

        #expect(recipe.clock(for: .scaleWindowDuration) == .firstDrop)
        #expect(full.clock(for: .scaleWindowDuration) == .scaleTimer)
        #expect(recipe.clock(for: .lateFlowAverage) == .firstDrop)
        #expect(full.clock(for: .lateFlowAverage) == .scaleTimer)
    }

    @Test("A dimensionless feature reports dimensionless whatever the time base is")
    func dimensionlessIsTimeBaseInvariant() {
        // `brewRatio` is a pure ratio: putting it on a clock at all would be a
        // lie, and that stays true no matter which window the scale channel
        // was resampled over.
        let recipe = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale, dose: 18), timeBase: .extraction)
        let full = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale, dose: 18), timeBase: .scaleTimer)

        #expect(recipe.clock(for: .brewRatio) == .dimensionless)
        #expect(full.clock(for: .brewRatio) == .dimensionless)
        // The rest of the no-axis group, so a future edit that puts one on a
        // clock trips here.
        for key in [ShotFeatures.FeatureKey.peakPressure, .finalYield, .flowVariation, .pressureReversals] {
            #expect(full.clock(for: key) == .dimensionless)
        }
    }

    @Test("The resampled curves name the wall-clock grid they sit on, not their values")
    func curvesReportTheGridClock() {
        // `pressure` and `flow` are curves of values, so `dimensionless` is
        // defensible — but the resampling grid is the machine series'
        // wall-clock span, and that grid is what a consumer aligns. Naming the
        // grid is the choice that prevents a silent misalignment.
        let features = ShotFeatures.extract(from: shot(scaleSamples: yieldingScale))

        #expect(features.clock(for: .pressure) == .wallClock)
        #expect(features.clock(for: .flow) == .wallClock)
    }
}

@Suite("Shot similarity")
struct ShotSimilarityTests {

    private func features(
        pressureFrom: Double, to: Double, over seconds: Double
    ) -> ShotFeatures {
        let steps = 10
        let samples = (0...steps).map { index -> ShotSample in
            let fraction = Double(index) / Double(steps)
            return machineSample(
                fraction * seconds, pressure: pressureFrom + (to - pressureFrom) * fraction)
        }
        return ShotFeatures.extract(from: shot(samples: samples), resolution: 8)
    }

    @Test("A shot is at zero distance from itself")
    func identity() throws {
        let a = features(pressureFrom: 0, to: 9, over: 25)

        let distance = try #require(ShotSimilarity.distance(a, a))
        #expect(distance.value == 0)
        #expect(distance.comparedChannels == [.pressure, .flow])
    }

    @Test("Same shape over a different duration is a near neighbour")
    func shapeBeatsDuration() throws {
        // The design claim being tested: normalising to progress means a 25 s
        // and a 35 s pull with the same shape are neighbours, and the length
        // difference is carried by the scalars instead.
        let quick = features(pressureFrom: 0, to: 9, over: 25)
        let slow = features(pressureFrom: 0, to: 9, over: 35)

        let sameShape = try #require(ShotSimilarity.distance(quick, slow))
        // Not exactly 0: the two series carry the same shape at different
        // absolute timestamps, so the interpolation arithmetic rounds
        // differently. Measured at ~2e-17 — float noise, not a difference in
        // shape. Asserting exact equality here would be asserting something
        // about IEEE754, not about espresso.
        #expect(sameShape.value < 1e-12)
        // …and the durations still differ, so nothing was lost.
        #expect(quick.machineDuration != slow.machineDuration)
        // The claim only means anything against a real difference: a reversed
        // ramp must be orders of magnitude further away than this.
        let reversed = features(pressureFrom: 9, to: 0, over: 35)
        #expect(try #require(ShotSimilarity.distance(quick, reversed)).value > 0.1)
    }

    @Test("A different shape is further away than a similar one")
    func ordersByShape() throws {
        let reference = features(pressureFrom: 0, to: 9, over: 25)
        let similar = features(pressureFrom: 0, to: 8, over: 25)
        let different = features(pressureFrom: 9, to: 0, over: 25)

        let near = try #require(ShotSimilarity.distance(reference, similar)).value
        let far = try #require(ShotSimilarity.distance(reference, different)).value
        #expect(near < far)
    }

    @Test("Shots sharing no channel have no distance, rather than a distance of zero")
    func noSharedChannelIsNil() {
        // One scale-only shot, one machine-only shot. Zero would rank them
        // identical; infinity would rank them merely distant. Both are answers
        // to a question the data cannot support.
        let machineOnly = ShotFeatures.extract(from: shot())
        let scaleOnly = ShotFeatures.extract(
            from: shot(samples: [], scaleSamples: yieldingScale))

        #expect(ShotSimilarity.distance(machineOnly, scaleOnly) == nil)
    }

    @Test("Vectors at different resolutions are not comparable")
    func resolutionMismatchIsNil() {
        let a = ShotFeatures.extract(from: shot(), resolution: 8)
        let b = ShotFeatures.extract(from: shot(), resolution: 16)

        #expect(ShotSimilarity.distance(a, b) == nil)
    }

    @Test("Vectors on different time bases are not comparable")
    func timeBaseMismatchIsNil() {
        // A recipe-clock curve against a full-span one describes two different
        // windows; comparing them pointwise would be a silent category error.
        let recipe = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .extraction)
        let full = ShotFeatures.extract(
            from: shot(scaleSamples: yieldingScale), timeBase: .scaleTimer)

        #expect(ShotSimilarity.distance(recipe, full) == nil)
    }

    @Test("The distance reports which channels it was computed from")
    func reportsComparedChannels() throws {
        // One shot has a scale, the other does not: only the machine channels
        // are shared, and the caller can see that the weight curve played no
        // part in the answer.
        let withScale = ShotFeatures.extract(from: shot(scaleSamples: yieldingScale))
        let without = ShotFeatures.extract(from: shot())

        let distance = try #require(ShotSimilarity.distance(withScale, without))
        #expect(distance.comparedChannels == [.pressure, .flow])
    }

    // MARK: kNN

    @Test("Nearest returns k neighbours, closest first")
    func nearestOrders() {
        let query = features(pressureFrom: 0, to: 9, over: 25)
        let candidates = [
            (id: 1, features: features(pressureFrom: 9, to: 0, over: 25)),  // reversed
            (id: 2, features: features(pressureFrom: 0, to: 8.5, over: 25)),  // closest
            (id: 3, features: features(pressureFrom: 0, to: 5, over: 25)),  // middling
        ]

        let neighbours = ShotSimilarity.nearest(to: query, in: candidates, k: 2)

        #expect(neighbours.map(\.id) == [2, 3])
    }

    @Test("Incomparable candidates are omitted, not ranked last")
    func omitsIncomparable() {
        // Ranking them last invites reading them as "least similar", which is a
        // different claim from "unknown".
        let query = ShotFeatures.extract(from: shot())
        let candidates = [
            (id: 1, features: ShotFeatures.extract(from: shot(samples: [], scaleSamples: yieldingScale))),
            (id: 2, features: ShotFeatures.extract(from: shot())),
        ]

        let neighbours = ShotSimilarity.nearest(to: query, in: candidates, k: 5)

        #expect(neighbours.map(\.id) == [2])
    }

    @Test("Ties break on input order, so the result is reproducible")
    func tiesAreDeterministic() {
        let query = features(pressureFrom: 0, to: 9, over: 25)
        let identical = features(pressureFrom: 0, to: 9, over: 25)
        let candidates = [(id: 7, features: identical), (id: 8, features: identical)]

        #expect(ShotSimilarity.nearest(to: query, in: candidates, k: 2).map(\.id) == [7, 8])
    }

    @Test("A k of zero or fewer asks for nothing and gets nothing")
    func zeroK() {
        let query = features(pressureFrom: 0, to: 9, over: 25)

        #expect(ShotSimilarity.nearest(to: query, in: [(id: 1, features: query)], k: 0).isEmpty)
    }

    @Test("An empty corpus is an empty answer, not a crash")
    func emptyCorpus() {
        let query = features(pressureFrom: 0, to: 9, over: 25)
        let empty: [(id: Int, features: ShotFeatures)] = []

        #expect(ShotSimilarity.nearest(to: query, in: empty).isEmpty)
    }
}
