/// Predictive stop-at-weight / stop-at-volume.
///
/// From the Decent shot-cycle lessons in a research note that is not in the public release:
/// stopping when the scale *reaches* the target always overshoots, because
/// coffee is still in flight between the basket and the cup, and because the
/// machine takes time to actually stop. So the decision is predictive —
/// `target − (lag × current flow)` — with a hold-off, the first few seconds
/// ignored, and an optional median filter for vibration.
///
/// Deliberately a pure value type with no clock, no BLE and no I/O: every
/// input is passed in. That is what makes the interesting cases — a bumped
/// scale, a flow spike, a late first drop — testable without a machine or a
/// stopwatch.
///
/// - Important: the whole thing hinges on ``Configuration/systemLag``, and we
///   have **never measured it**. The default is a plausible starting figure,
///   not a calibrated one; it must be tuned against real hardware before this
///   is trusted with a real shot. Too large and it stops early, too
///   small and it overshoots — the failure is a bad cup, not a hazard.
///
/// - Warning: the weight fed in here must come from a **scale**. The machine
///   reports its own number — ``LitaTelemetry/pumpedVolumeMl``, register 7 —
///   and it is tempting to fall back on it when no scale is connected. Do not.
///   That register is pre-puck pump throughput: roughly 1.5–2× the dose is
///   absorbed by the grounds before anything reaches the cup, so it reads of
///   the order of 80–120 mL by the time a cup holds 36 g. A stop
///   condition driven from it fires at a small fraction of the intended yield.
///   With no scale there is no yield signal, and saying so is the correct
///   behaviour.

public struct StopAtWeightController: Sendable, Equatable {

    // MARK: Configuration

    public struct Configuration: Sendable, Equatable {

        /// Target mass in the cup, grams.
        public var target: Double

        /// Total system lag: scale reporting latency plus the machine's own
        /// stop time plus coffee already in flight.
        ///
        /// **Unmeasured.** 0.5 s is the order of magnitude other projects use;
        /// it is a placeholder until a capture gives us a real number.
        ///
        /// ⭐ **The machine has its own version of this, and it is readable**
        ///. `brew_state_machine` stops on
        /// `register 448 + register 4331 >= target × 10`, and the firmware
        /// maintains 4331 as `max(0, reg1412 − previous reg1412)` — the tared
        /// weight **gained since its last pass**, in 0.1 g.
        ///
        /// So the vendor's lead is a *weight*, measured, where ours is a *time*
        /// that multiplies flow to get one. Same idea, opposite parameterisation,
        /// and the conversion is direct:
        ///
        ///     systemLag ≈ reg4331 / flow          // 0.1 g ÷ 0.1 g·s⁻¹
        ///
        /// One reading of register 4331 during a shot at steady flow calibrates
        /// this constant. Checked against the firmware: each 0.1 g of lead moves the
        /// stop exactly 0.1 g earlier, linearly
        /// (`TheStopAtWeightLeadTerm`).
        /// a research note that is not in the public release §3b takes the reading.
        ///
        /// ⚠️ Not defaulted to anything derived from that. The relationship is
        /// established; the machine's actual value is not, and a number fitted
        /// from an emulator that holds 4331 at zero would be a guess wearing a
        /// firmware citation.
        public var systemLag: Double

        /// Readings before this elapsed time are ignored entirely.
        ///
        /// The first seconds of a shot are the noisiest part of the whole
        /// curve: the portafilter drips, the cup settles, and flow is
        /// meaningless. Decent ignores roughly the first five seconds and so do
        /// we.
        public var ignoreBefore: Double

        /// Number of recent samples the median filter spans. `1` disables it.
        ///
        /// A median rather than a mean, because the noise here is *impulsive* —
        /// someone knocking the drip tray produces one wild sample, and a mean
        /// carries a spike into the decision while a median discards it.
        public var medianWindow: Int

        /// Below this flow the prediction is not applied.
        ///
        /// Extrapolating from near-zero flow multiplies noise. **Measured**: an
        /// idle Bookoo Themis Ultra with nothing happening reports flow
        /// jittering between `-0.01` and `+0.04` g/s, sign flipping sample to
        /// sample (probe runs). The 0.2 default sits an order of
        /// magnitude above that observed noise floor, so it is a real figure
        /// rather than a guess — unlike ``systemLag``, which is not.
        public var minimumFlowForPrediction: Double

        /// Flow above this is treated as a spike and ignored for prediction.
        ///
        /// A scale being bumped can report an enormous instantaneous flow. Left
        /// unbounded, one such sample stops the shot immediately.
        public var maximumPlausibleFlow: Double

        public init(
            target: Double,
            systemLag: Double = 0.5,
            ignoreBefore: Double = 5,
            medianWindow: Int = 3,
            minimumFlowForPrediction: Double = 0.2,
            maximumPlausibleFlow: Double = 12
        ) {
            self.target = target
            self.systemLag = systemLag
            self.ignoreBefore = ignoreBefore
            self.medianWindow = max(1, medianWindow)
            self.minimumFlowForPrediction = minimumFlowForPrediction
            self.maximumPlausibleFlow = maximumPlausibleFlow
        }
    }

    /// Why the controller decided to stop.
    public enum StopReason: Sendable, Equatable {
        /// Projected mass at the end of the lag window reaches the target.
        case predicted(projected: Double)
        /// The measured weight already reached the target — the safety net for
        /// when flow was too low or too erratic to predict from.
        case reached(weight: Double)
    }

    public enum Decision: Sendable, Equatable {
        case keepPouring
        case stop(StopReason)
    }

    // MARK: State

    public private(set) var configuration: Configuration
    public private(set) var hasStopped = false
    /// Recent filtered weights, newest last.
    private var window: [Double] = []
    /// The last decision's projected weight, for display.
    public private(set) var lastProjection: Double?

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    // MARK: Decision

    /// Feed one scale reading.
    ///
    /// - Parameters:
    ///   - weight: grams, as reported.
    ///   - flow: g/s, as reported.
    ///   - elapsed: seconds since the shot started.
    /// - Returns: whether to stop. Once it has said stop it keeps saying stop —
    ///   **first trigger wins**. A controller that could un-stop would let a
    ///   settling scale restart a finished shot.
    public mutating func observe(
        weight: Double, flow: Double, elapsed: Double
    ) -> Decision {
        guard !hasStopped else {
            return .stop(lastReason ?? .reached(weight: weight))
        }

        // The median filter is fed even during the hold-off, so that when the
        // window opens it is already primed with real samples rather than
        // deciding off a single reading.
        let filtered = push(weight)

        guard elapsed >= configuration.ignoreBefore else {
            lastProjection = nil
            return .keepPouring
        }

        // Safety net first: if we are already at or past the target, stop,
        // whatever the flow is doing. This is what catches a shot where flow
        // was too erratic to predict from.
        if filtered >= configuration.target {
            return recordStop(.reached(weight: filtered))
        }

        // Only extrapolate from flow that is plausible. Below the floor the
        // sign flips on measured noise (±0.04 g/s on a real idle scale); above
        // the ceiling something was knocked.
        guard flow >= configuration.minimumFlowForPrediction,
            flow <= configuration.maximumPlausibleFlow
        else {
            lastProjection = nil
            return .keepPouring
        }

        let projected = filtered + flow * configuration.systemLag
        lastProjection = projected
        if projected >= configuration.target {
            return recordStop(.predicted(projected: projected))
        }
        return .keepPouring
    }

    /// Begin a new shot. Clears the latch and the filter.
    public mutating func reset() {
        hasStopped = false
        lastReason = nil
        window.removeAll()
        lastProjection = nil
    }

    /// Change the target mid-shot without losing filter history.
    public mutating func setTarget(_ grams: Double) {
        configuration.target = grams
    }

    private var lastReason: StopReason?

    private mutating func recordStop(_ reason: StopReason) -> Decision {
        hasStopped = true
        lastReason = reason
        return .stop(reason)
    }

    /// Add a sample and return the filtered value.
    private mutating func push(_ weight: Double) -> Double {
        window.append(weight)
        if window.count > configuration.medianWindow {
            window.removeFirst(window.count - configuration.medianWindow)
        }
        // A full window is not required: at the start of a shot a median of one
        // or two samples is still better than refusing to decide.
        let sorted = window.sorted()
        return sorted[sorted.count / 2]
    }
}
