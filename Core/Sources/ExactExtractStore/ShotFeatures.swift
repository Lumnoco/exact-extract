import ExactExtractCore
import Foundation

/// A fixed-length numeric view of one shot.
///
/// Deliberately **not** machine learning. No model, no weights, no framework —
/// a deterministic, stdlib-only function from a ``RecordedShot`` to numbers,
/// pinned to golden vectors like every codec in this repo. Two payoffs: kNN
/// similarity search works the day it lands with no training at all, and this
/// is the input layer that the grind-resistance fit and the profile tuner's preference
/// loop consume instead of raw samples.
///
/// ### Every feature names its clock
///
/// A shot has three elapsed times and they disagree. Anything that reaches for
/// "how long was the shot" without saying which one it means inherits whichever
/// the store happened to expose — the defect the shot-clock naming work fixed, and the reason
/// was blocked on it. So each property below states its clock, and
/// ``timeBase`` records the window the scale channel was resampled over.
///
/// ### Alignment is by progress, not by a reconciled clock
///
/// The machine's series and the scale's are two independent measurements on two
/// links at two rates, and the scale-wiring work is explicit that they are never reconciled.
/// So this type does **not** interpolate them onto one shared absolute axis.
/// Each channel is resampled across *its own* series' window, and the resulting
/// vectors line up by *fraction of the shot elapsed*, not by agreeing on a
/// millisecond. Point `i` of ``pressure`` and point `i` of ``weight`` are "the
/// same way through", which is a real relationship; claiming they are "the same
/// instant" would not be.
///
/// Normalising to progress is also what makes shots of different lengths
/// comparable at all: a 25-second and a 35-second pull with the same shape are
/// neighbours, and the difference in length is carried by
/// ``machineDuration`` / ``scaleWindowDuration`` as scalars rather than
/// smeared through every point of the curve.
///
/// ### Absent channels are `nil`, never zero-filled
///
/// A shot pulled with no scale has no ``weight`` curve; one recorded before the
/// Lita was reachable has no ``pressure``. Filling those with zeros would enter
/// a fabricated measurement into the corpus — a 0-bar shot that never happened —
/// and kNN would happily return it as a neighbour. ``ShotSimilarity`` compares
/// only the channels two shots actually share, and refuses to answer when they
/// share none.
public struct ShotFeatures: Sendable, Equatable {

    /// Which window the **scale** channel was resampled over.
    ///
    /// Only the scale channel, because first drop is an instant on the scale's
    /// timer and windowing the machine series by it would mean reconciling the
    /// two clocks. The machine channels are always over the machine series' own
    /// full wall-clock span.
    public enum TimeBase: String, Sendable, Equatable {

        /// The scale series' full span, on the scale's own timer.
        case scaleTimer

        /// First drop to the last scale reading — the *recipe* clock.
        ///
        /// This is the window "30 g in 30 s" is a claim about. Pre-infusion is
        /// excluded, because the cup is empty and the flow is unobservable
        /// throughout it.
        case extraction
    }

    /// Which of a shot's channels a feature vector can carry.
    ///
    /// Named so ``ShotSimilarity`` can report *what* it compared rather than
    /// just how far apart two shots were.
    public enum Channel: String, Sendable, Equatable, CaseIterable {
        case pressure
        case flow
        case weight
    }

    public let timeBase: TimeBase

    /// Points per curve channel. Recorded because two vectors resampled at
    /// different resolutions are not comparable.
    public let resolution: Int

    // MARK: Curve channels

    /// Bar, resampled across the machine series' wall-clock span.
    /// `nil` when there is no machine series.
    public let pressure: [Double]?

    /// The machine's reported flow, resampled across the same span as
    /// ``pressure``. `nil` when there is no machine series.
    public let flow: [Double]?

    /// Grams from the **scale**, resampled across the window ``timeBase``
    /// names. `nil` when there is no scale series — or when ``timeBase`` is
    /// ``TimeBase/extraction`` and the puck never yielded, which is an absent
    /// measurement rather than a zero-length one.
    public let weight: [Double]?

    // MARK: Scalars

    /// Wall-clock seconds the machine series spans (register 1405).
    public let machineDuration: Double?

    /// Pump-active seconds at the last machine sample, excluding inter-stage
    /// dwell (register 1417).
    ///
    /// Carried beside ``machineDuration`` rather than instead of it: the
    /// difference between the two is exactly the dwell, and a fit that cannot
    /// see the dwell cannot tell a paused stage from a slow one. `nil` for
    /// shots archived before schema 4, which never recorded it.
    public let pumpActiveDuration: Double?

    /// Seconds the scale channel's window spans, on the scale's timer. With
    /// ``TimeBase/extraction`` this is the extraction duration.
    public let scaleWindowDuration: Double?

    /// Peak bar over the machine series.
    public let peakPressure: Double?

    /// Seconds from shot start to first drop, on the scale's timer.
    ///
    /// `tareAndStartTimer` at shot start is what puts the scale's zero at the
    /// same event as the machine's, so this reads directly as "how long the
    /// puck took to yield". `nil` without a scale.
    public let timeToFirstDrop: Double?

    /// Final yield in grams, preferring the scale over the machine's `tweight`
    /// exactly as ``RecordedShot/brewRatio`` does.
    public let finalYield: Double?

    /// The `N` in `1:N`. `nil` without both a dose and an output weight.
    public let brewRatio: Double?

    /// Total water the pump moved, in millilitres (register 1411).
    ///
    /// ⚠️ **Not yield** — it runs 80–120 mL ahead of the drink because the
    /// grounds absorb ~1.5–2× the dose first. It sits next to
    /// ``finalYield`` in this vector, which is exactly why the name says water
    /// and the units say millilitres. A fit that swaps the two is fitting
    /// against the wrong variable and nothing downstream would catch it.
    ///
    /// `nil` for shots archived before schema 6.
    public let totalWaterMl: Double?

    /// Mean flow over the last third of the scale's window, in g/s, computed
    /// from the scale's own reported rate.
    ///
    /// The last third is where a shot goes wrong quietly: a puck that has let
    /// go runs away here, and a loose one coasting at near-zero pressure adds
    /// weight without extracting.
    public let lateFlowAverage: Double?

    /// Coefficient of variation of the scale's flow over its window — a cheap
    /// oscillation indicator.
    ///
    /// Not in the shot-feature extractor's original scalar list; added because the DecentEbar control-loop study established
    /// that a channelled or limit-cycling shot has to be *excluded* from
    /// 's training set, and this is the measure that finds it. A shot
    /// that oscillates is not a shot whose resistance means anything.
    public let flowVariation: Double?

    /// Direction changes in the machine's reported pressure — the other half of
    /// the same oscillation test.
    public let pressureReversals: Int?

    /// Which curve channels this vector actually carries.
    public var channels: [Channel] {
        var present: [Channel] = []
        if pressure != nil { present.append(.pressure) }
        if flow != nil { present.append(.flow) }
        if weight != nil { present.append(.weight) }
        return present
    }

    /// `true` when no curve channel is present — a shot there is nothing to
    /// compare. An empty recording is still a stored shot, so this is a state
    /// to report, not an error.
    public var isEmpty: Bool { channels.isEmpty }
}

// MARK: - Per-feature clocks

extension ShotFeatures {

    /// The time axis one feature of this vector is measured on.
    ///
    /// ``timeBase`` governs only the scale channel; the machine channels are
    /// implicitly wall-clock; and every scalar above names its clock only in a
    /// prose doc-comment. Prose does not stop the grind-resistance fit or
    /// 's preference loop aligning ``timeToFirstDrop`` against
    /// ``machineDuration`` as though they shared an axis — they do not, by a
    /// margin of the whole pre-infusion. ``clock(for:)`` turns "which clock"
    /// into a typed fact those consumers can read per feature instead of
    /// inheriting whichever the store happened to expose.
    public enum FeatureClock: String, Sendable, Equatable, CaseIterable {

        /// Machine register 1405: wall-clock seconds since brew start. Includes
        /// pre-infusion and every inter-stage dwell.
        case wallClock

        /// Machine register 1417: pump-active seconds. Excludes inter-stage
        /// dwell, so it runs slower than ``wallClock`` on a paused stage.
        case pumpActive

        /// The scale's own free-running timer, zeroed at shot start.
        case scaleTimer

        /// Measured from the first-drop instant, on the scale timer — the
        /// *recipe* clock. This is the window "30 g in 30 s" is a
        /// claim about; pre-infusion is excluded.
        case firstDrop

        /// Carries no time axis at all: peak pressure, brew ratio, flow
        /// variation, pressure reversals, and the resampled curve *values*
        /// themselves (as opposed to the grid they sit on).
        case dimensionless
    }

    /// One case per numeric feature of a ``ShotFeatures``.
    ///
    /// An enum rather than a set of key paths so ``clock(for:)`` is a `switch`
    /// with no `default`: a feature added without a clock then fails to
    /// compile, which is the enforcement the shot-clock naming work asked for and a prose comment
    /// could never give.
    public enum FeatureKey: String, Sendable, Equatable, CaseIterable {
        case pressure
        case flow
        case weight
        case machineDuration
        case pumpActiveDuration
        case scaleWindowDuration
        case peakPressure
        case timeToFirstDrop
        case finalYield
        case brewRatio
        case totalWaterMl
        case lateFlowAverage
        case flowVariation
        case pressureReversals
    }

    /// The clock a given feature of *this* vector is measured on.
    ///
    /// An **instance** method, not `static`, for one reason: the three
    /// scale-windowed features — ``FeatureKey/weight``,
    /// ``FeatureKey/scaleWindowDuration`` and ``FeatureKey/lateFlowAverage`` —
    /// are resampled or averaged over the window ``timeBase`` names, and that
    /// window sits on a different clock in each case (``TimeBase/extraction``
    /// is the first-drop recipe clock; ``TimeBase/scaleTimer`` is the scale's
    /// free-running timer). Every other feature's clock is fixed by the
    /// register or derivation it comes from and is the same for every shot, so
    /// only these read `timeBase`.
    public func clock(for key: FeatureKey) -> FeatureClock {
        // The clock the scale window sits on for this vector. The three
        // scale-windowed features all inherit it, because "the last third of
        // the window" and "the span of the window" are only meaningful once
        // you have said which timer the window is drawn on.
        let scaleWindowClock: FeatureClock
        switch timeBase {
        case .extraction:
            scaleWindowClock = .firstDrop
        case .scaleTimer:
            scaleWindowClock = .scaleTimer
        }

        switch key {
        // The resampled curves are strictly *values*, so `dimensionless` is
        // arguable. Choose `wallClock` anyway: the resampling grid is the
        // machine series' wall-clock span, and that grid — not the readings —
        // is what a consumer must not misalign against another vector's.
        case .pressure, .flow:
            return .wallClock

        // Resampled over the scale window; clock follows `timeBase`.
        case .weight:
            return scaleWindowClock

        // Register 1405, straight through.
        case .machineDuration:
            return .wallClock

        // Register 1417, straight through. The one feature on this clock, and
        // the reason `FeatureClock.pumpActive` exists rather than being a case
        // nothing can produce.
        case .pumpActiveDuration:
            return .pumpActive

        // The span of the scale window — same clock as the window itself, and
        // so the same `timeBase` dependency as `weight`.
        case .scaleWindowDuration:
            return scaleWindowClock

        // A bar reading. No time axis.
        case .peakPressure:
            return .dimensionless

        // Read straight off the scale's timer. This is *when* first drop
        // happened, not a duration measured from it, so the clock is
        // `scaleTimer` and pointedly not `firstDrop`. That this lands on a
        // different clock from `machineDuration` — register 1405, `wallClock` —
        // is precisely the disagreement the shot-clock naming work exists to keep visible.
        case .timeToFirstDrop:
            return .scaleTimer

        // Grams. No time axis.
        case .finalYield:
            return .dimensionless

        // The N in 1:N — a ratio. No time axis.
        case .brewRatio:
            return .dimensionless

        // Millilitres accumulated over the whole shot. A volume, not a rate:
        // no time axis, even though a clock produced it.
        case .totalWaterMl:
            return .dimensionless

        // Mean g/s over the last third of the scale window: a rate averaged
        // within that window, so it inherits the window's clock exactly as
        // `weight` does.
        case .lateFlowAverage:
            return scaleWindowClock

        // A coefficient of variation — a shape statistic. No time axis.
        case .flowVariation:
            return .dimensionless

        // A count of direction changes. No time axis.
        case .pressureReversals:
            return .dimensionless
        }
    }
}

// MARK: - Extraction

extension ShotFeatures {

    /// Default points per curve. Enough to keep the shape of a pre-infusion
    /// ramp and a declining tail; small enough that a corpus of a few thousand
    /// shots is a trivial linear scan.
    public static let defaultResolution = 32

    /// Build a feature vector from a stored shot.
    ///
    /// Pure and deterministic: the same shot always produces the same vector,
    /// which is what lets this be pinned to golden vectors and what stops a
    /// shot's neighbours changing because unrelated shots were added.
    ///
    /// - Parameters:
    ///   - shot: the shot to describe. Either series may be empty.
    ///   - timeBase: the window for the scale channel. Defaults to
    ///     ``TimeBase/extraction`` — the recipe clock. When the puck
    ///     never yielded there is no extraction window, and the scale channel
    ///     is absent rather than quietly falling back to the full span.
    ///   - resolution: points per curve channel.
    public static func extract(
        from shot: RecordedShot,
        timeBase: TimeBase = .extraction,
        resolution: Int = defaultResolution
    ) -> ShotFeatures {
        precondition(resolution >= 2, "a curve needs at least two points")

        let machine = shot.samples
        let scale = shot.scaleSamples

        // The scale's window. `.extraction` starts at the stored first-drop
        // instant; `.scaleTimer` uses the whole series.
        let scaleStart: Double?
        switch timeBase {
        case .scaleTimer:
            scaleStart = scale.first?.time
        case .extraction:
            scaleStart = shot.firstDropScaleTime
        }
        let scaleEnd = scale.last?.time
        let scaleWindow = scale.filter { sample in
            guard let scaleStart else { return false }
            return sample.time >= scaleStart
        }

        let pressure = resample(machine, resolution: resolution, value: \.pressure)
        let flow = resample(machine, resolution: resolution, value: \.flow)
        let weight = resample(scaleWindow, resolution: resolution, value: \.weight)

        // Only claim a window duration when the channel it describes exists.
        let scaleWindowDuration: Double? =
            (weight == nil) ? nil : scaleStart.flatMap { start in scaleEnd.map { $0 - start } }

        return ShotFeatures(
            timeBase: timeBase,
            resolution: resolution,
            pressure: pressure,
            flow: flow,
            weight: weight,
            machineDuration: shot.wallClockDuration,
            pumpActiveDuration: shot.pumpActiveDuration,
            scaleWindowDuration: scaleWindowDuration,
            peakPressure: shot.peakPressure,
            timeToFirstDrop: shot.firstDropScaleTime,
            finalYield: shot.finalScaleWeight ?? shot.finalWeight,
            brewRatio: shot.brewRatio,
            totalWaterMl: shot.totalWaterMl,
            lateFlowAverage: lateFlowAverage(of: scaleWindow),
            flowVariation: flowVariation(of: scaleWindow),
            pressureReversals: machine.isEmpty ? nil : reversals(in: machine.map(\.pressure)))
    }

    /// Linear interpolation onto `resolution` evenly spaced points across the
    /// series' own span.
    ///
    /// `nil` for fewer than two samples: one reading is a point, not a curve,
    /// and stretching it into a flat line would invent `resolution - 1`
    /// measurements nobody took.
    ///
    /// A zero-length span (every sample at the same time — a stalled clock)
    /// also yields `nil` for the same reason.
    private static func resample<S: TimeIndexedSample>(
        _ samples: [S], resolution: Int, value: (S) -> Double
    ) -> [Double]? {
        guard samples.count >= 2 else { return nil }
        let times = samples.map(\.time)
        guard let first = times.first, let last = times.last, last > first else { return nil }

        let span = last - first
        return (0..<resolution).map { index in
            let target = first + span * Double(index) / Double(resolution - 1)
            return interpolate(times: times, values: samples.map(value), at: target)
        }
    }

    private static func interpolate(times: [Double], values: [Double], at target: Double) -> Double {
        // Past either end, hold the end value rather than extrapolating — the
        // series says nothing about what happened outside it.
        if target <= times[0] { return values[0] }
        if target >= times[times.count - 1] { return values[values.count - 1] }

        var low = 0
        var high = times.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if times[mid] <= target { low = mid } else { high = mid }
        }
        let span = times[high] - times[low]
        guard span > 0 else { return values[low] }
        let t = (target - times[low]) / span
        return values[low] + (values[high] - values[low]) * t
    }

    private static func lateFlowAverage(of samples: [ScaleSample]) -> Double? {
        guard let first = samples.first?.time, let last = samples.last?.time, last > first
        else { return nil }
        let cutoff = first + (last - first) * 2.0 / 3.0
        let late = samples.filter { $0.time >= cutoff }
        guard !late.isEmpty else { return nil }
        return late.map(\.flowRate).reduce(0, +) / Double(late.count)
    }

    private static func flowVariation(of samples: [ScaleSample]) -> Double? {
        let flows = samples.map(\.flowRate)
        guard flows.count >= 2 else { return nil }
        let mean = flows.reduce(0, +) / Double(flows.count)
        guard mean > 0 else { return nil }
        let variance = flows.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(flows.count)
        return variance.squareRoot() / mean
    }

    /// Direction changes in a sequence, ignoring repeated values.
    ///
    /// Repeats are dropped first so that a controller holding a pressure steady
    /// does not read as a reversal when it finally moves.
    private static func reversals(in values: [Double]) -> Int {
        var moves: [Double] = []
        var previous: Double?
        for value in values {
            if let previous, value != previous { moves.append(value - previous) }
            previous = value
        }
        return zip(moves, moves.dropFirst()).reduce(into: 0) { total, pair in
            if (pair.0 > 0) != (pair.1 > 0) { total += 1 }
        }
    }
}

/// The one thing the resampler needs of a sample: where it sits on its own
/// series' axis.
///
/// A protocol rather than a runtime cast, so adding a third series is a
/// conformance and a wrong type is a compile error. Which axis `time` is on is
/// deliberately not part of this — the two conformances answer on two different
/// clocks, and the scale-wiring work forbids reconciling them.
protocol TimeIndexedSample: Sendable {
    var time: Double { get }
}

extension ShotSample: TimeIndexedSample {}
extension ScaleSample: TimeIndexedSample {}
