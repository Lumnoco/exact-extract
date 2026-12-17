import ExactExtractCore
import Foundation

// The time-series value types this recorder produces — ``ShotSample``,
// ``ScaleSample`` and ``ShotSegment`` — and ``FirstDrop`` now live in
// `ExactExtractCore`. They are pure values with no transport
// dependency, and keeping them here was the only reason `ExactExtractStore`
// had to depend on the whole transport just to name the type it persists.

/// Accumulates the current shot's time series from the event stream.
///
/// ``MachineReducer`` keeps only the latest report, which is right — it models
/// the machine's *state*, and a state machine that grew an array would be
/// modelling two things. But a graph needs the series, and so will the local
/// store. This is that one extra job, kept beside the reducer rather
/// than inside a view model, so it can be tested without a UI.
///
/// It is a value type with no clock and no I/O: feed it the same events the
/// reducer saw, along with the state the reducer produced, and it is entirely
/// determined by them.
public struct ShotRecorder: Sendable, Equatable {

    /// The current shot's samples, oldest first.
    public private(set) var samples: [ShotSample] = []

    /// Where the current segment's clock starts on the extraction's axis
    ///. Zero for the first segment of every extraction.
    private var segmentBase: Double = 0

    /// This extraction's segments, oldest first.
    ///
    /// One per press: the first is the extraction itself, and every later one is
    /// a resume. Their boundaries are the only record of *when* an extraction
    /// was interrupted and for how long, because the offset axis is deliberately
    /// continuous and the machine reports nothing at all while it is stopped.
    /// See ``ShotSegment``.
    ///
    /// Not bounded by ``sampleLimit``. That cap exists because a machine
    /// reporting a stuck non-zero shot time would grow ``samples`` without bound
    /// for as long as the app is open; segments cannot grow that way, since one
    /// is added only when the shot's identity changes — which takes a physical
    /// press of the button.
    ///
    /// This is also *which* segment ``samples`` is currently appending to: the
    /// last element's ``ShotSegment/startedAt`` is the shot identity the
    /// recorder is tracking, taken from ``ShotState/observedStart``, which is
    /// what makes it independent of event *ordering* — see
    /// ``observe(_:state:)``. It was a separate `currentShot` field until
    /// , and keeping the identity in the segment list is what makes it
    /// impossible for a sample to be appended to a segment that does not exist.
    public private(set) var segments: [ShotSegment] = []

    /// How many segments this extraction has run. `0` before the first press,
    /// `1` for an ordinary uninterrupted shot, more once it has been paused and
    /// resumed — which is the only thing that makes a pause visible after the
    /// fact, since the offset axis is deliberately continuous.
    ///
    /// Derived from ``segments`` rather than counted alongside it. It
    /// was its own stored counter when a count was all the recorder knew; two
    /// fields maintained by the same branch is exactly how a count and the thing
    /// it counts end up disagreeing.
    public var segmentCount: Int { segments.count }

    /// The scale's series for the current shot, oldest first.
    ///
    /// Independent of ``samples``: a shot can be recorded with either, both, or
    /// neither. Bounded by the same ``sampleLimit``, and a Bookoo streams at
    /// ~10 Hz, the same order as the machine's poll.
    public private(set) var scaleSamples: [ScaleSample] = []

    /// Cap on retained samples, oldest dropped first.
    ///
    /// A 30-second shot at 10 Hz is 300 samples; the default leaves headroom
    /// for a long manual pull. The cap exists because a machine that reports a
    /// stuck non-zero shot time would otherwise grow this without bound for as
    /// long as the app is open.
    public var sampleLimit: Int

    public init(sampleLimit: Int = 600) {
        self.sampleLimit = sampleLimit
    }

    /// Feed one event and the state the reducer derived from it.
    ///
    /// - Parameters:
    ///   - event: the same event the reducer was given.
    ///   - state: the state *after* the reducer ran, so `shot.isRunning` already
    ///     reflects this event.
    ///
    /// - Note: a new shot is detected by ``ShotState/observedStart`` changing,
    ///   **not** by the ``MachineEvent/shotStarted`` event. That is deliberate.
    ///   The reducer publishes the cause before the effect, so the very first
    ///   report of a shot arrives *before* the `.shotStarted` it derives — and a
    ///   recorder that cleared on `.shotStarted` would throw away that shot's
    ///   own first sample, every time. Keying to the shot's identity makes this
    ///   independent of the order events are fed in, and of whether derived
    ///   events are fed in at all.
    public mutating func observe(_ event: MachineEvent, state: MachineState) {
        switch event {
        case .telemetryReported(let telemetry):
            // Only while the machine says a shot is running, and only when the
            // report carries a time. Charting idle readings would draw a flat
            // line across every gap and make a shot look longer than it was.
            //
            // `observedStart` is required as well, and it costs
            // nothing: the reducer sets it in the same breath as `.running` and
            // clears it in the same breath as `.idle`, so a running shot always
            // has one. Requiring it here means a sample can never be recorded
            // that no segment accounts for, which is what keeps ``segments`` and
            // ``samples`` two descriptions of the same thing rather than two
            // things that usually agree.
            guard state.shot.isRunning, let time = telemetry.elapsedTime,
                let observedStart = state.shot.observedStart
            else { return }
            if observedStart != segments.last?.startedAt {
                // A new *segment* of the same extraction, not a new recording
                //. This used to clear both series here, on the
                // reasoning that a new shot on the machine is a new shot for
                // us. That is true of the machine and false of the operator:
                // they stop mid-shot to check something, start again, and
                // consider the whole thing one extraction with one set of
                // totals. Clearing here threw away everything before the pause.
                //
                // The extraction ends when the operator ends it — see
                // `clearSeries()` — or when the link drops and we stop being
                // able to see it at all.
                //
                // The machine resets register 1 when a shot begins, so the new
                // segment's samples would land back at zero on top of the old
                // ones. Offsetting by where the last segment finished keeps the
                // axis monotonic; see `ShotSample.time`.
                segmentBase = samples.last?.time ?? 0
                // Appending the segment *is* how the recorder remembers which
                // shot it is tracking — the comparison above reads
                // this back. Recording the identity in the same place as the
                // boundary means the next line can index the list without
                // wondering whether it is empty. `endedAt` is filled in below,
                // and re-filled by every later sample of this segment, so it
                // always names the last report we saw the clock move on.
                segments.append(
                    ShotSegment(startedAt: observedStart, axisOffset: segmentBase))
            }
            samples.append(
                ShotSample(
                    time: segmentBase + time,
                    pressure: telemetry.pressure,
                    flow: telemetry.flow,
                    weight: telemetry.weight,
                    brewTemperature: telemetry.brewTemperature,
                    pumpActiveTime: telemetry.pumpActiveTime,
                    pumpedVolumeMl: telemetry.pumpedVolumeMl,
                    registers: telemetry.registers))
            // The segment ends, for now, at the last reading whose value moved
            //. `lastElapsedAt` is exactly that — the reducer leaves it
            // alone while the machine repeats a finished shot's duration — so a
            // segment never annexes the dead air after the operator stopped.
            segments[segments.count - 1].endedAt = state.shot.lastElapsedAt
            if samples.count > sampleLimit {
                samples.removeFirst(samples.count - sampleLimit)
            }

        case .linkStateChanged(let link) where link != .ready:
            // The series is only meaningful while we were watching. Keeping
            // samples across a dropout would silently splice two disjoint
            // stretches of a shot into one continuous-looking curve.
            //
            // This ends the *extraction*, not just the segment. A
            // pause is something the operator did and can be accounted for; a
            // blackout is not, and a whole-extraction total spanning a period
            // we could not see would be a number we are not entitled to.
            samples.removeAll()
            segments.removeAll()
            segmentBase = 0

        default:
            break
        }
    }

    // MARK: The scale series

    /// Feed one weight report from the scale.
    ///
    /// Recorded only while the scale's own timer is running. That is the
    /// device's answer to "is this a shot?", and taking it means the recorder
    /// needs no clock, no machine and no guess: a scale sitting idle on the
    /// counter reports weight continuously, and charting that would draw a flat
    /// line through every gap between shots.
    ///
    /// A report whose timer has gone *backwards* starts a new series. A restart
    /// is the only way that happens — the timer is monotonic while it runs —
    /// and it is what `tareAndStartTimer` does at the top of every shot.
    public mutating func observe(scale report: BookooWeightReport) {
        guard report.isTimerRunning else { return }
        append(
            time: report.elapsedSeconds,
            weight: report.weight,
            flowRate: report.flowRate,
            raw: report.raw)
    }

    /// Feed one weight reading the **machine** relayed from a scale bound to it
    ///.
    ///
    /// ### Why a second entry point exists
    ///
    /// A Bookoo bound to the Lita as an accessory does not advertise, so the app
    /// cannot open its own link to it — a BLE peripheral will not advertise
    /// while it is connected to something else. Run 09 confirmed this on the
    /// owner's machine: `--profile bookoo` found nothing, twice, with the scale
    /// powered on and sitting right there. But the reading is not lost, because
    /// the machine relays it: **registers 8 and 11 carry scale mass at 0.1 g**,
    /// live even at idle. 204.3 g on the pan read back as `2043` on both.
    ///
    /// So in the bound configuration this, not ``observe(scale:)``, is where the
    /// weight series comes from.
    ///
    /// ### The running-shot gate is the caller's, and it must not be `elapsedTime`
    ///
    /// ``observe(scale:)`` can trust the scale's own timer. This path cannot
    /// trust the machine's: ⚠️ **the telemetry block holds the previous shot's
    /// frozen values until a new shot starts** (Run 09 §3c — a capture opened
    /// still reading 12.3 s and 36.3 g from the shot before it). A non-zero
    /// `elapsedTime` therefore means "a shot happened", not "a shot is
    /// happening", and keying off it would append a stale plateau to the front
    /// of every series.
    ///
    /// `shotIsRunning` is the reducer's movement-based answer (a shot runs while
    /// the clock *moves*, not while it is non-zero — the phantom-shot fix), which is the only
    /// one that survives the frozen-telemetry behaviour.
    ///
    /// - Note: `flowRate` is ``LitaTelemetry/scaleFlow`` (register 19), which is
    ///   `nil` during a clean because the vendor app stops updating it — a stale
    ///   value rather than a current one. Recorded as `0` in that case rather
    ///   than carrying the last reading forward.
    /// - Note: no `raw` bytes. The frame this came from is the telemetry frame,
    ///   which is already kept verbatim on the machine series'
    ///   ``ShotSample/registers`` — copying it onto the scale samples as well
    ///   would duplicate the evidence, and synthesising a Bookoo-shaped frame
    ///   that no scale ever sent would be worse than leaving it empty.
    public mutating func observe(relayedWeight telemetry: LitaTelemetry, shotIsRunning: Bool) {
        guard shotIsRunning, let elapsed = telemetry.elapsedTime else { return }
        append(
            time: elapsed,
            weight: telemetry.weight,
            flowRate: telemetry.scaleFlow ?? 0,
            raw: [])
    }

    /// Append one sample to the scale series, restarting it if the clock went
    /// backwards. Shared by both sources so they cannot disagree about the
    /// restart rule or the sample cap.
    private mutating func append(
        time: Double, weight: Double, flowRate: Double, raw: [UInt8]
    ) {
        if let last = scaleSamples.last?.time, time < last {
            scaleSamples.removeAll()
        }
        scaleSamples.append(
            ScaleSample(time: time, weight: weight, flowRate: flowRate, raw: raw))
        if scaleSamples.count > sampleLimit {
            scaleSamples.removeFirst(scaleSamples.count - sampleLimit)
        }
    }

    /// Drop the scale series.
    ///
    /// For the scale link going down, which ``observe(_:state:)`` cannot see —
    /// it watches the *machine's* link. Same rule as the machine series:
    /// keeping samples across a dropout splices two disjoint stretches into one
    /// continuous-looking curve.
    public mutating func clearScaleSeries() {
        scaleSamples.removeAll()
    }

    /// Drop both series and forget which shot they belonged to.
    ///
    /// For the end of a shot, once it has been persisted. The recorder
    /// otherwise holds a finished trace until the *next* shot displaces it,
    /// which is a reasonable default for a chart you want to read afterwards —
    /// but it leaves the live dashboard showing a shot that is over, with no
    /// way back to a resting state short of pulling another one.
    ///
    /// Clearing here is safe because it is not the archive: `RecordedShot` has
    /// already been written to the store by then, and the trace is readable in
    /// shot detail. This drops the *live* view of it only.
    ///
    /// The segments go too, so the next shot's first sample is not mistaken for
    /// a continuation of this one — they carry the shot identity the recorder
    /// compares against, and an extraction that has been filed is not one any
    /// later press resumes.
    public mutating func clearSeries() {
        samples.removeAll()
        scaleSamples.removeAll()
        segments.removeAll()
        segmentBase = 0
    }

    /// Final weight the scale reported this series.
    public var finalScaleWeight: Double? { scaleSamples.last?.weight }

    /// Wall-clock seconds since brew start at the last sample, or `nil` if
    /// empty (register 1405).
    ///
    /// Named for the clock it is, not `duration`. A shot has three,
    /// and the bare name silently picked the most inclusive of them.
    public var wallClockDuration: Double? { samples.last?.time }

    /// Pump-active seconds at the last sample, excluding inter-stage dwell
    /// (register 1417).
    public var pumpActiveDuration: Double? { samples.last?.pumpActiveTime }

    /// The scale-timer instant at which the puck first yielded, or `nil` with
    /// no scale series. See ``FirstDrop``.
    public var firstDropTime: Double? { FirstDrop.time(in: scaleSamples) }

    /// Seconds of actual extraction: scale-timer time from first drop to the
    /// last scale reading. `nil` without a scale, or before the puck yields.
    ///
    /// **This is the recipe clock** — the one "30 g in 30 s" is written
    /// against. Pre-infusion is not charged against it, which is what makes a
    /// yield/time target reachable rather than a deficit chased from the start.
    public var extractionDuration: Double? {
        guard let first = firstDropTime, let last = scaleSamples.last?.time else { return nil }
        return last - first
    }

    /// Peak pressure seen this shot.
    public var peakPressure: Double? { samples.map(\.pressure).max() }
}
