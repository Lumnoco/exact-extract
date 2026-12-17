import ExactExtractCore
import Foundation

/// A running total for one cumulative machine register, across an entire
/// extraction.
///
/// ### The problem this solves
///
/// The machine has no "resume". Pressing ``LitaCoil/make`` while brewing stops
/// the shot; pressing it again starts a *new* one, and the machine resets its
/// per-shot counters when it does — register 1 is documented resetting to a low
/// value at brew start, and register 7 was observed "ramping 0 → 46 across a
/// shot". An operator who stops to check something and starts again
/// considers that one extraction and wants one set of totals, so the summing
/// across segments has to happen here.
///
/// ### Why deltas rather than summing segment finals
///
/// Because **we do not know whether these registers reset between shots**, and
/// the two obvious implementations fail in opposite directions.
///
/// The one hardware observation we have (the telemetry-semantics work, third-party, owner-confirmed
/// against the machine's display) says register 7 *holds* its value after a
/// shot ends rather than zeroing. Whether it then resets when the next shot
/// begins, or simply carries on counting, has never been measured —
/// a research note that is not in the public release still lists the read that would
/// settle it. Adding up each segment's final value is right if the register
/// resets and double-counts everything if it does not; reading the raw register
/// as the total is right if it carries on and loses the first segment if it
/// resets.
///
/// Accumulating *increases* is correct under both. A decrease is the register
/// resetting — nothing physical makes pumped volume or pump-on time go
/// backwards — so a decrease contributes nothing and re-baselines. If the
/// register resets, the new segment counts up from its own zero and every
/// increase is new work. If it carries on, the increases are the same new work
/// measured from a higher floor. Either way the total is the sum of the
/// increases, which is the quantity actually being asked for.
///
/// ### What it costs
///
/// The first report of an extraction establishes a baseline and contributes
/// nothing, because one sample cannot be a delta — the same rule
/// ``MachineReducer`` applies to the shot clock, for the same reason. So a
/// total can under-report by up to one report interval's worth of work at each
/// reset, which at the observed 2–5 Hz is a fraction of a percent. Under-
/// reporting by a sample is a far better failure than double-counting a whole
/// segment, which is the failure the obvious implementation has.
///
/// - Warning: this treats a decrease as a reset, which is sound for a *counter*
///   — pumped volume and pump-on seconds only ever go up while the machine
///   works. ``LitaTelemetry/weight`` is not a counter but a **level**, and a cup
///   lifted off mid-extraction and put back would be counted twice. The scale is
///   the authority on yield; this tile is the machine's own reading
///   and is labelled as such. Worth checking against hardware alongside the
///   register-7 read above.
public struct AccumulatingRegister: Sendable, Equatable {

    /// Everything this register has counted since the extraction began.
    public private(set) var total: Double = 0

    /// The last value seen, whatever the machine was doing at the time.
    ///
    /// Deliberately kept across a pause rather than cleared with the segment:
    /// on hardware the register holds its value while idle, so the idle reading
    /// is the floor the next segment either counts up from or resets below, and
    /// forgetting it would make the next report look like a fresh baseline and
    /// lose a segment's opening.
    public private(set) var lastSeen: Double?

    public init() {}

    /// Feed one reported value.
    ///
    /// Safe to call on every report, running or idle. An idle machine reports a
    /// register that is not moving, and a delta of zero adds nothing.
    public mutating func observe(_ value: Double) {
        defer { lastSeen = value }
        guard let lastSeen else { return }
        let delta = value - lastSeen
        guard delta > 0 else { return }
        total += delta
    }

    /// Forget everything. The extraction is over.
    public mutating func reset() {
        total = 0
        lastSeen = nil
    }
}

/// The whole-extraction totals the dashboard's cumulative tiles show.
///
/// One place rather than three properties on the view model, so the three
/// cannot drift apart in how they handle a pause — which is exactly how the
/// attempt at this went wrong, with the rule written out three times at
/// three call sites and dead in all of them.
public struct ExtractionTotals: Sendable, Equatable {

    /// Volume the pump has moved this extraction, mL.
    ///
    /// **Not yield.** See ``ShotSample/pumpedVolumeMl`` — measured before the
    /// puck, and 80–120 mL ahead of a 36 g drink.
    public private(set) var pumpedVolumeMl = AccumulatingRegister()

    /// Seconds the pump has actually run this extraction, excluding the dwell
    /// between stages and the whole of any pause.
    public private(set) var pumpActiveTime = AccumulatingRegister()

    /// The machine's own brew-by-weight reading, accumulated across segments.
    ///
    /// See the warning on ``AccumulatingRegister``: this one is a level rather
    /// than a counter.
    public private(set) var weight = AccumulatingRegister()

    public init() {}

    /// Feed one report. Safe on every report, running or idle.
    public mutating func observe(
        pumpedVolumeMl: Double, pumpActiveTime: Double, weight: Double
    ) {
        self.pumpedVolumeMl.observe(pumpedVolumeMl)
        self.pumpActiveTime.observe(pumpActiveTime)
        self.weight.observe(weight)
    }

    /// Whether anything has been counted yet.
    ///
    /// Used to decide whether there is an extraction worth showing totals for
    /// at all — before the first one, the tiles should show the machine's live
    /// reading rather than a confident zero of our own.
    public var isEmpty: Bool {
        pumpedVolumeMl.lastSeen == nil && pumpActiveTime.lastSeen == nil
            && weight.lastSeen == nil
    }

    /// End the extraction.
    public mutating func reset() {
        pumpedVolumeMl.reset()
        pumpActiveTime.reset()
        weight.reset()
    }
}
