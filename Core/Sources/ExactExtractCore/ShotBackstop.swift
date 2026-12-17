/// When the app stops a weight shot the machine will not stop.
///
/// For the constant-pressure curves we and the vendor send, **stage time never
/// ends a shot**: when the last stage runs out, `brew_state_machine` enters its
/// hold state and keeps the pump on until the weight target is met, or until
/// its 450 s tick limit (never observed). A weight shot with nothing on the
/// scale therefore runs away: 42+ s and 415+ ml on 2026-09-26 (iPad journal
/// `215147Z`), and the vendor app does the same with no backstop of its own. The
/// machine's top button does not stop it either.
///
/// So the app sets its own deadline: the curve's total stage time, waits
/// included, plus ``defaultMargin``. Volume shots get none. They stop on the
/// pumped-volume counter, which does not depend on a cup being there.
///
/// Measured on the machine's shot clock (telemetry register 1), not on an app
/// timer: it is the clock the stages run on, and it freezes when the machine
/// stops, so a deadline can't fire on a shot that has already ended.
public struct ShotBackstop: Sendable, Equatable {

    /// Seconds past the curve's own length before the app stops the shot.
    ///
    /// Stage time is not a limit on the machine, and real shots overrun it:
    /// the 36 g shot on 2026-09-26 (journal `214414Z`) had a 45 s stage and
    /// finished on weight at 62.3 s, 17 s past it. So the margin clears that
    /// with room to spare. The cost is the runaway it allows: at ~10 ml/s with
    /// no puck and no cup, about 300 ml into a drip tray that took 415 ml that
    /// day without overflowing.
    public static let defaultMargin: Double = 30

    /// Shot-clock seconds at which the app stops the shot.
    public let deadline: Double

    /// Why it fired, for the done screen: what the machine should have done
    /// and did not.
    public let reason: String

    /// Whether the run it guards ends on weight, so losing the scale leaves
    /// nothing to end it. A free run's does not: the scale going
    /// away changes nothing about it.
    public let endsOnWeight: Bool

    /// A free-mode run. The machine ends one at 60.0 s on the shot
    /// clock, with no client connected and with our app connected
    /// (`LITA-FREE-MODE-ENDS-AT-60S`, `-CONNECTED`). This is insurance against
    /// a machine that does not, and has never fired on hardware.
    public static let freeRun = ShotBackstop(
        deadline: 60 + freeRunMargin, reason: "the machine's own 60 s end did not arrive",
        endsOnWeight: false)

    /// Seconds past the machine's 60 s before the app stops a free run: past
    /// one or two polls of the clock holding at 60.0.
    public static let freeRunMargin: Double = 5

    private init(deadline: Double, reason: String, endsOnWeight: Bool) {
        self.deadline = deadline
        self.reason = reason
        self.endsOnWeight = endsOnWeight
    }

    /// A backstop for `recipe`, or `nil` for a volume shot unless
    /// `guardsVolume`.
    ///
    /// Adds up what the machine will actually run, which is what
    /// ``BrewCurveEncoder`` sends: each stage lasts `time + awaitTime` (the
    /// firmware behaviour confirms the wait is additive, `TheShotStateMachine`), except
    /// that the **last** stage's wait is dropped on the wire. Counting an
    /// authored wait there once pushed the backstop 2 s past the curve on
    /// hardware, and could push it out by up to 65 s.
    ///
    /// `guardsVolume` is for a replayed free run: its stages were
    /// fitted to a hand-steered run and may hold 0, and whether the pump moves
    /// water in a 0 stage is (unverified), so its volume may never arrive.
    public init?(
        recipe: SlotRecipe, margin: Double = ShotBackstop.defaultMargin, guardsVolume: Bool = false
    ) {
        guard recipe.brewByWeight || guardsVolume else { return nil }
        let last = recipe.stages.count - 1
        let curve = recipe.stages.enumerated().reduce(0) { sum, entry in
            sum + entry.element.time + (entry.offset == last ? 0 : entry.element.awaitTime)
        }
        deadline = Double(curve) + margin
        reason = recipe.brewByWeight
            ? "the weight target was not reached" : "the volume target was not reached"
        endsOnWeight = recipe.brewByWeight
    }

    /// Whether the shot should be stopped at this shot-clock reading.
    public func isDue(shotClock: Double) -> Bool {
        shotClock >= deadline
    }
}
