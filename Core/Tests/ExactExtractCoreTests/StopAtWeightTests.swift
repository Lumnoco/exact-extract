import Testing

@testable import ExactExtractCore

private func controller(
    target: Double = 36,
    lag: Double = 0.5,
    ignoreBefore: Double = 5,
    medianWindow: Int = 3,
    minimumFlow: Double = 0.2,
    maximumFlow: Double = 12
) -> StopAtWeightController {
    StopAtWeightController(
        configuration: .init(
            target: target, systemLag: lag, ignoreBefore: ignoreBefore,
            medianWindow: medianWindow, minimumFlowForPrediction: minimumFlow,
            maximumPlausibleFlow: maximumFlow))
}

private func isStop(_ decision: StopAtWeightController.Decision) -> Bool {
    if case .stop = decision { return true }
    return false
}

@Suite("Predictive stop-at-weight")
struct StopAtWeightTests {

    @Test("It stops before the target, by the flow travelling during the lag")
    func stopsEarlyByLagTimesFlow() {
        var sut = controller(target: 36, lag: 0.5)

        // 34.0 g at 2.0 g/s projects to 35.0 — not there yet.
        #expect(!isStop(sut.observe(weight: 34, flow: 2, elapsed: 20)))
        // 35.2 g at 2.0 g/s projects to 36.2 — stop now, because the coffee
        // already in flight will carry it past the target.
        let decision = sut.observe(weight: 35.2, flow: 2, elapsed: 21)

        #expect(decision == .stop(.predicted(projected: 36.2)))
        // Stopping *at* 36 g is how you end up with 37 in the cup.
        #expect(sut.hasStopped)
    }

    @Test("Faster flow stops earlier, because more is in flight")
    func fasterFlowStopsSooner() {
        var slow = controller(target: 36, lag: 0.5)
        var fast = controller(target: 36, lag: 0.5)

        #expect(!isStop(slow.observe(weight: 35.0, flow: 1.0, elapsed: 20)))  // → 35.5
        #expect(isStop(fast.observe(weight: 35.0, flow: 3.0, elapsed: 20)))  // → 36.5
    }

    @Test("A longer lag stops earlier")
    func longerLagStopsSooner() {
        var short = controller(target: 36, lag: 0.2)
        var long = controller(target: 36, lag: 1.0)

        #expect(!isStop(short.observe(weight: 35.0, flow: 2, elapsed: 20)))  // → 35.4
        #expect(isStop(long.observe(weight: 35.0, flow: 2, elapsed: 20)))  // → 37.0
    }

    // MARK: Guards

    @Test("The first seconds are ignored, however the scale reads")
    func holdOffIgnoresEarlyNoise() {
        var sut = controller(target: 36, ignoreBefore: 5)

        // A portafilter dripping onto the cup, or the cup settling, can read
        // anything at all in the first seconds. None of it should stop a shot.
        #expect(!isStop(sut.observe(weight: 99, flow: 8, elapsed: 0.5)))
        #expect(!isStop(sut.observe(weight: 99, flow: 8, elapsed: 4.9)))
        #expect(!sut.hasStopped)

        #expect(isStop(sut.observe(weight: 99, flow: 8, elapsed: 5.0)))
    }

    @Test("A single knocked-scale spike does not stop the shot")
    func medianFilterRejectsAnImpulse() {
        var sut = controller(target: 36, medianWindow: 3)

        _ = sut.observe(weight: 20, flow: 2, elapsed: 10)
        _ = sut.observe(weight: 21, flow: 2, elapsed: 11)
        // Someone bumps the drip tray: one wild sample.
        let decision = sut.observe(weight: 400, flow: 2, elapsed: 12)

        // A mean would carry the spike into the decision; a median discards it,
        // because the noise here is impulsive rather than gaussian.
        #expect(!isStop(decision))
        #expect(!sut.hasStopped)
    }

    @Test("A sustained rise passes through the filter intact")
    func medianFilterDoesNotBlockRealRises() {
        var sut = controller(target: 36, medianWindow: 3)

        // The filter must not be so aggressive that it delays a genuine
        // approach to the target.
        _ = sut.observe(weight: 34.8, flow: 2, elapsed: 20)
        _ = sut.observe(weight: 35.1, flow: 2, elapsed: 21)
        #expect(isStop(sut.observe(weight: 35.4, flow: 2, elapsed: 22)))
    }

    @Test("Near-zero flow is not extrapolated from")
    func lowFlowIsNotPredictedFrom() {
        var sut = controller(target: 36, minimumFlow: 0.2)

        // Measured on a real idle Bookoo: flow jitters between -0.01 and
        // +0.04 g/s with the sign flipping sample to sample. Multiplying that
        // by the lag is noise amplification, not prediction.
        for noise in [0.02, 0.04, -0.01, 0.0] {
            #expect(!isStop(sut.observe(weight: 35.9, flow: noise, elapsed: 20)))
        }
        #expect(sut.lastProjection == nil)
    }

    @Test("An implausible flow spike is ignored rather than acted on")
    func hugeFlowIsIgnored() {
        var sut = controller(target: 36, maximumFlow: 12)

        // A bumped scale can report an enormous instantaneous flow. Unbounded,
        // one such sample ends the shot immediately.
        #expect(!isStop(sut.observe(weight: 10, flow: 400, elapsed: 20)))
    }

    @Test("Reaching the target stops even when flow was never predictable")
    func measuredTargetIsTheSafetyNet() {
        var sut = controller(target: 36, minimumFlow: 0.2)

        // Flow stayed below the prediction floor the whole way — a slow,
        // channelling shot. The measured weight still has to end it.
        #expect(!isStop(sut.observe(weight: 30, flow: 0.05, elapsed: 20)))
        let decision = sut.observe(weight: 36.1, flow: 0.05, elapsed: 25)

        #expect(decision == .stop(.reached(weight: 36.1)))
    }

    // MARK: Latching

    @Test("First trigger wins; a settling scale cannot restart the shot")
    func stopLatches() {
        var sut = controller(target: 36)
        let first = sut.observe(weight: 36.5, flow: 2, elapsed: 20)
        #expect(isStop(first))

        // The scale settles back under the target as the cup stops moving.
        let after = sut.observe(weight: 34.0, flow: 0, elapsed: 21)

        // It must not un-stop. A controller that could would restart a shot
        // that has already finished.
        #expect(isStop(after))
        #expect(after == first)
        #expect(sut.hasStopped)
    }

    @Test("Reset begins a new shot")
    func resetClearsTheLatch() {
        var sut = controller(target: 36)
        _ = sut.observe(weight: 40, flow: 2, elapsed: 20)
        #expect(sut.hasStopped)

        sut.reset()

        #expect(!sut.hasStopped)
        #expect(sut.lastProjection == nil)
        #expect(!isStop(sut.observe(weight: 1, flow: 2, elapsed: 20)))
    }

    @Test("The target can be changed mid-shot")
    func targetIsAdjustable() {
        var sut = controller(target: 36)
        #expect(!isStop(sut.observe(weight: 30, flow: 1, elapsed: 20)))

        sut.setTarget(30)

        #expect(isStop(sut.observe(weight: 30, flow: 1, elapsed: 21)))
    }

    // MARK: Shape

    @Test("A whole shot runs to a plausible stopping point")
    func fullShotSimulation() {
        var sut = controller(target: 36, lag: 0.5, ignoreBefore: 5)
        var weight = 0.0
        var stoppedAt: Double?

        // 2 g/s from 6 s, sampled at 10 Hz — the cadence a real scale reports at.
        for step in 0...400 {
            let elapsed = Double(step) / 10
            let flow = elapsed < 6 ? 0.0 : 2.0
            weight += flow * 0.1
            if case .stop = sut.observe(weight: weight, flow: flow, elapsed: elapsed) {
                stoppedAt = weight
                break
            }
        }

        let stopWeight = try! #require(stoppedAt)
        // Stops about one lag-window of flow short of the target: 36 − 0.5×2 = 35.
        #expect(stopWeight > 34.5 && stopWeight < 35.5)
    }

    @Test("The median window is never zero, however it is configured")
    func windowIsClamped() {
        // A window of 0 would index an empty array.
        let sut = StopAtWeightController(
            configuration: .init(target: 36, medianWindow: 0))
        #expect(sut.configuration.medianWindow == 1)
    }

    @Test("With the filter disabled every sample is used verbatim")
    func filterCanBeDisabled() {
        var sut = controller(target: 36, medianWindow: 1)
        // No smoothing, so the spike lands.
        #expect(isStop(sut.observe(weight: 400, flow: 2, elapsed: 20)))
    }
}
