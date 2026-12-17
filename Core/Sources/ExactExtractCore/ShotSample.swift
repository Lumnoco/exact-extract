import Foundation

/// One point in a shot's time series.
///
/// `time` is the elapsed value the **machine** reported, not a stopwatch we
/// ran. That matters for the thing this series is ultimately for: aligning the
/// machine's data against a scale's, which is Decent's "normalise every time
/// series to espresso start to the millisecond" lesson. Two devices agreeing on
/// our wall clock is not the same as agreeing on the shot.
///
/// ### Two clocks, both named
///
/// A sample carries ``time`` *and* ``pumpActiveTime`` because they are
/// different measurements and the difference between them is meaningful: the
/// first is wall-clock since brew start, the second excludes inter-stage dwell,
/// so on a curve with `awaitTime` the gap between them is exactly the wait. The
/// third clock a shot has — time since first drop — is not here, because it
/// belongs to the scale's series and to the shot as a whole rather than to any
/// one machine sample. See ``FirstDrop``.
///
/// - Note: This is a pure value type with no transport dependency, so it lives
///   in `ExactExtractCore`. It used to sit in `ExactExtractTransport`
///   beside ``ShotRecorder``, which is what forced `ExactExtractStore` to depend
///   on the whole transport just to name the type it persists.
public struct ShotSample: Sendable, Equatable {

    /// Wall-clock seconds since the **extraction** began (register 1405, with
    /// segment offsets added — the paused-extraction work).
    ///
    /// Includes inter-stage dwell and the whole of pre-infusion. This is the
    /// series' own axis — the one the other fields are indexed by — which is
    /// why it keeps the bare name.
    ///
    /// ### Why this is no longer the bare register value
    ///
    /// The machine has no resume: a second press starts a new shot and resets
    /// register 1 to a low value. An operator who stops to check something and
    /// starts again considers that one extraction, so the recorder carries a
    /// per-segment offset and this axis runs continuously across the pause.
    /// Without it a two-segment shot plots `0…12` then `0…18` and the chart
    /// draws backwards through itself, and every derived duration reports only
    /// the last segment.
    ///
    /// **Nothing is lost by deriving it here.** The machine's own register 1 is
    /// in ``registers`` verbatim on every sample, so the raw axis is
    /// recoverable — the same argument ``registers`` and ``ScaleSample/raw``
    /// already make. The pause's wall-clock *duration* is not on this axis: it
    /// is the sum of the segments, not the time from first press to last. That
    /// gap is recorded beside the series instead, in ``ShotSegment``,
    /// because the machine reports nothing at all while it is stopped and no
    /// amount of re-reading these samples can produce a number nobody observed.
    ///
    /// For a shot that was never paused — every shot archived before the paused-extraction work,
    /// and the overwhelming majority after it — this is identical to the
    /// register, which is why no migration was needed.
    public let time: Double

    public let pressure: Double
    public let flow: Double
    public let weight: Double
    public let brewTemperature: Double

    /// Seconds the pump has actually run (register 1417).
    ///
    /// `nil` only for samples read back from an archive written before this was
    /// stored (schema < 4). It is never `nil` for a sample the recorder made:
    /// the register is inside the 22-register block we already poll, so the
    /// value is always there to take. The raw block is in ``registers`` either
    /// way, so an old sample is re-derivable rather than lost — this field just
    /// does not pretend to a number it was not given.
    public let pumpActiveTime: Double?

    /// Accumulated volume the pump has moved, in millilitres (register 1411,
    /// ).
    ///
    /// ⚠️ **This is not yield, and must never be shown or used as one.** The
    /// grounds absorb roughly 1.5–2× the dose before any liquid reaches the
    /// cup, so this runs 80–120 mL ahead of a drink weighing 36 g. It is water
    /// *through the pump*, not coffee *in the cup*. `StopAtWeightController`
    /// carries the same warning against falling back on it when no scale is
    /// connected — with no scale there is no yield signal, and saying so is
    /// the correct behaviour.
    ///
    /// `nil` only for samples read back from an archive written before this was
    /// stored (schema < 6); never `nil` for a sample the recorder made, since
    /// the register is inside the block we already poll.
    public let pumpedVolumeMl: Double?

    /// The `0x057C` registers this sample was decoded from, verbatim.
    ///
    /// Carried so the *store* can keep them. Three of the four
    /// scaling flags come from the vendor's cloud record rather than from BLE
    /// and are still unverified, so a decoded-only archive can bake in a clean
    /// 10× error that later has to be migrated. Keeping the raw vector, next to
    /// the ``TelemetryFlags`` it was decoded with, means a corrected flag can
    /// re-derive every historical shot instead of invalidating it.
    ///
    /// Half the block is also still unmapped — a stored capture that shows one
    /// of the `unread` registers moving is the evidence that resolves the hardware capture sessions.
    public let registers: [UInt16]

    public init(
        time: Double,
        pressure: Double,
        flow: Double,
        weight: Double,
        brewTemperature: Double,
        pumpActiveTime: Double? = nil,
        pumpedVolumeMl: Double? = nil,
        registers: [UInt16] = []
    ) {
        self.time = time
        self.pressure = pressure
        self.flow = flow
        self.weight = weight
        self.brewTemperature = brewTemperature
        self.pumpActiveTime = pumpActiveTime
        self.pumpedVolumeMl = pumpedVolumeMl
        self.registers = registers
    }
}

/// One reading from the scale, as its own series.
///
/// Deliberately *not* folded into ``ShotSample``. The machine's `tweight` and a
/// Bookoo's load cell are two independent measurements of the same espresso,
/// arriving on two links at two rates, and either can be absent: the owner has
/// a scale and no machine today, and a machine with no scale paired is the
/// vendor's default. Merging them would force one to be invented whenever the
/// other is missing, which is exactly the kind of quiet fabrication the rest of
/// this project refuses.
public struct ScaleSample: Sendable, Equatable {

    /// Seconds on **the scale's own timer**, as reported.
    ///
    /// Not our clock and not the machine's shot time. The scale ships a timer,
    /// it is the number on the scale's display, and using it means the recorder
    /// stays clock-free and the series is reproducible from the frames alone.
    /// `BookooCommand.tareAndStartTimer` at the start of a shot is what lines
    /// this axis up with the machine's.
    public let time: Double

    /// Grams, sign included. A Bookoo reports sign as ASCII `+`/`-`, which a
    /// boolean reading turns into "always positive" — see ``BookooDecoder``.
    public let weight: Double

    /// Grams per second, as reported by the scale rather than differentiated
    /// here.
    public let flowRate: Double

    /// The frame this was decoded from, verbatim.
    ///
    /// Same reason as ``ShotSample/registers``: the decode is only as good as
    /// today's understanding of the protocol, and a stored archive that keeps
    /// the bytes can be re-derived rather than invalidated. Unlike the Lita's
    /// registers this decode *is* hardware-validated — the bytes
    /// are kept anyway, because the argument was never about confidence.
    public let raw: [UInt8]

    public init(time: Double, weight: Double, flowRate: Double, raw: [UInt8] = []) {
        self.time = time
        self.weight = weight
        self.flowRate = flowRate
        self.raw = raw
    }
}

/// One press-to-stop stretch of an extraction, on **our** clock.
///
/// ### Why this exists at all
///
/// ``ShotSample/time`` is the extraction's axis, and each segment is offset by
/// where the last one finished. That axis is therefore the *sum* of the
/// segments, not the time from the first press to the last: a three-minute
/// pause and a three-second one produce byte-identical series. The machine
/// reports nothing at all while it is stopped, so the gap is the one thing
/// about a paused extraction that cannot be recovered from anything we already
/// keep — unlike the boundaries themselves, which are visible in
/// ``ShotSample/registers`` as register 1 falling back to a low value at each
/// brew start.
///
/// So this records the boundaries and nothing else. Everything derivable from
/// them — how many segments, how long each ran, where the pauses fell — stays
/// derived, per the archive's rule that the raw observation is what gets kept.
///
/// ### Why these are our timestamps rather than the machine's
///
/// The machine has no wall clock to ask. It reports elapsed seconds since its
/// own brew start and stops reporting between segments, so a pause is only
/// measurable against the clock the app is holding. These are the same
/// observations ``ShotState/observedStart`` and ``ShotState/lastElapsedAt``
/// already carry, taken from the state the reducer produced rather than from a
/// clock this type reads itself — which is what keeps ``ShotRecorder``
/// determined entirely by the events and states it is fed.
public struct ShotSegment: Sendable, Equatable {

    /// When we first saw this segment running, by our clock — the reducer's
    /// ``ShotState/observedStart``.
    ///
    /// Not the moment the operator pressed the button: it is the first report
    /// in which the machine's elapsed time had *changed*, which is the earliest
    /// evidence a shot is running rather than a stale register being re-read
    ///. Within one poll interval of the press, and never a guess.
    public let startedAt: Date

    /// When we last saw this segment's clock move, by our clock — the reducer's
    /// ``ShotState/lastElapsedAt`` as of the segment's final sample.
    ///
    /// Deliberately the last *changed* reading rather than the last report of
    /// any kind. The machine goes on serving the finished shot's duration for
    /// as long as it likes — a stop froze register 1 at `51` for the next eighty
    /// seconds — and counting those repeats as part of the segment
    /// would charge the pause's opening seconds to the pour.
    ///
    /// `nil` only for a segment with no samples yet, which is a transient live
    /// state and never something that reaches the archive.
    public var endedAt: Date?

    /// Where this segment's samples start on the extraction's axis, in seconds
    /// — ``ShotRecorder``'s `segmentBase` at the moment the segment opened.
    ///
    /// Zero for the first segment of every extraction. Stored rather than
    /// recomputed from the series because it is what the offset *was* when the
    /// samples were written: it is the join between this table and
    /// ``ShotSample/time``, and re-deriving it later from a trimmed or
    /// re-decoded series would let the two drift apart silently.
    public let axisOffset: Double

    public init(startedAt: Date, endedAt: Date? = nil, axisOffset: Double = 0) {
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.axisOffset = axisOffset
    }
}
