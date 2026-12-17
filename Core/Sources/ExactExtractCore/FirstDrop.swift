import Foundation

/// When the puck first yielded, found in the scale's series.
///
/// ### Why this is an instant and not a time axis
///
/// A shot has three defensible clocks — wall-clock since brew start
/// (``ShotSample/time``), pump-active seconds (``ShotSample/pumpActiveTime``),
/// and time since first drop. The third is the one a *recipe* is written
/// against: "30 g in 30 s" means 30 seconds of extraction, not 30 seconds that
/// includes however long the puck took to saturate.
///
/// It is the one clock we have to derive rather than read, and the temptation
/// is to derive it once and re-base the stored series onto it. This type
/// exists so we do not. What gets stored is the *instant* — one number, on the
/// scale's own axis — and every clock is then computable from the series as
/// recorded. Two reasons that matters:
///
/// - **The scale is optional hardware.** Re-basing would leave every scale-less
///   shot with no primary axis at all, and a store whose spine is `nil` for a
///   normal configuration is not a store.
/// - **The threshold below is provisional.** Re-basing bakes today's guess into
///   the archive irreversibly; storing the instant means a better threshold
///   re-derives history instead of invalidating it. This is the same argument
///   ``ShotSample/registers`` and ``ScaleSample/raw`` already make about
///   decoded values.
///
/// ### Why it comes from the scale
///
/// Because nothing else can see it. The machine's `tweight` is a different
/// measurement of a different thing (the telemetry-semantics work: pumped volume runs 80–120 mL
/// ahead of the cup), and pressure and flow are both non-zero throughout
/// pre-infusion — the pump is working, the liquid is going into the puck. The
/// cup filling is the event, and only a scale under the cup observes it.
public enum FirstDrop {

    /// Grams at which the cup is considered to have started filling.
    ///
    /// ⚠️ **Provisional.** This wants calibrating against real pulls on the
    /// machine — it is deliberately a named constant with one call
    /// site rather than a literal, so that calibration is a one-line change.
    ///
    /// 0.3 g is chosen to sit above a tared Bookoo's resting noise while still
    /// being the first tenths of the first drips, not a stream. DecentEbar fall
    /// back to 0.1 g when their log has no explicit first-drop event; ours is
    /// higher on purpose, because we pair it with ``defaultConfirmations``
    /// rather than trusting a single reading, and a threshold low enough to
    /// catch a rounding wobble would fire during pre-infusion on a scale that
    /// was tared with a wet portafilter.
    public static let defaultThreshold: Double = 0.3

    /// How many consecutive readings must be at or above the threshold.
    ///
    /// A Bookoo streams at ~10 Hz, so three readings is ~300 ms — long enough
    /// that a knock against the drip tray does not read as extraction, short
    /// enough not to move the answer materially. The reported time is the
    /// **first** of the run, not the last: the confirmation exists to decide
    /// whether the event happened, not to redefine when it happened.
    public static let defaultConfirmations = 3

    /// The scale-timer time at which weight first rose and stayed above
    /// `threshold`, or `nil` if it never did.
    ///
    /// The returned value is on ``ScaleSample/time``'s axis — the scale's own
    /// timer — which is the axis the series is recorded against, so it stays
    /// meaningful without any clock of ours.
    ///
    /// `nil` is an ordinary answer, not a failure. It is what a shot with no
    /// scale connected looks like, and also what a shot that never yielded
    /// looks like, and the caller is not entitled to a number for either.
    public static func time(
        in samples: [ScaleSample],
        threshold: Double = defaultThreshold,
        confirmations: Int = defaultConfirmations
    ) -> Double? {
        guard confirmations > 0 else { return samples.first?.time }

        var runStart: Double?
        var run = 0
        for sample in samples {
            if sample.weight >= threshold {
                if runStart == nil { runStart = sample.time }
                run += 1
                if run >= confirmations { return runStart }
            } else {
                // Dropping back below the threshold ends the run. A single
                // reading over the line is noise until the next ones agree.
                runStart = nil
                run = 0
            }
        }
        return nil
    }
}
