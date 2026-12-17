import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// A scale reading on the Bookoo's own timer.
private func s(_ time: Double, _ weight: Double) -> ScaleSample {
    ScaleSample(time: time, weight: weight, flowRate: 0)
}

@Suite("First drop")
struct FirstDropTests {

    @Test("The reported instant is the first reading of the run, not the last")
    func reportsRunStart() {
        // Three readings confirm it; the answer is when it started, because the
        // confirmation decides *whether* it happened, not *when*.
        let samples = [s(0, 0), s(1, 0), s(2, 0.5), s(3, 0.9), s(4, 1.6)]

        #expect(FirstDrop.time(in: samples) == 2)
    }

    @Test("A single reading over the line is not first drop")
    func oneSpikeIsNoise() {
        // A knock against the drip tray: one high reading, then back to zero.
        let samples = [s(0, 0), s(1, 4.0), s(2, 0), s(3, 0), s(4, 0)]

        #expect(FirstDrop.time(in: samples) == nil)
    }

    @Test("A run that breaks before confirming restarts the count")
    func brokenRunRestarts() {
        // Two over, one under, then a real run. The answer is the real one at
        // 5 s — not 1 s, where the count had reached two and been abandoned.
        let samples = [
            s(0, 0), s(1, 0.5), s(2, 0.6), s(3, 0.0),
            s(4, 0.1), s(5, 0.4), s(6, 0.8), s(7, 1.2),
        ]

        #expect(FirstDrop.time(in: samples) == 5)
    }

    @Test("Weight below the threshold never counts, however long it persists")
    func belowThresholdIsNotYield() {
        // A scale resting slightly off zero for the whole shot. This is the
        // case a bare `weight > 0` test would call first drop at t=0.
        let samples = (0..<40).map { s(Double($0), 0.12) }

        #expect(FirstDrop.time(in: samples) == nil)
    }

    @Test("No scale series means no first drop, which is an answer not a failure")
    func emptySeries() {
        #expect(FirstDrop.time(in: []) == nil)
    }

    @Test("A shot that never yields reports nil rather than the last reading")
    func neverYields() {
        #expect(FirstDrop.time(in: [s(0, 0), s(1, 0), s(2, 0)]) == nil)
    }

    @Test("A run shorter than the confirmation count does not count")
    func runTooShort() {
        // Two readings over the line at the very end of the series, with three
        // required. The series ends before the event is confirmed.
        let samples = [s(0, 0), s(1, 0), s(2, 0.9), s(3, 1.4)]

        #expect(FirstDrop.time(in: samples) == nil)
    }

    @Test("The threshold is a parameter, so a recalibration re-derives history")
    func thresholdIsTunable() {
        let samples = [s(0, 0.15), s(1, 0.18), s(2, 0.2), s(3, 0.5), s(4, 0.9), s(5, 1.4)]

        // At the shipped 0.3 g the early drift is not yield.
        #expect(FirstDrop.time(in: samples) == 3)
        // At a lower threshold the same stored series answers differently —
        // which is the whole reason the instant is derived from the series
        // rather than the series being re-based onto the instant.
        #expect(FirstDrop.time(in: samples, threshold: 0.1) == 0)
    }

    @Test("Confirmations are a parameter too, and zero means take the first reading")
    func confirmationsAreTunable() {
        let samples = [s(0, 0), s(1, 4.0), s(2, 0), s(3, 0)]

        // With one confirmation the spike is accepted — this is the behaviour
        // the default of three exists to reject.
        #expect(FirstDrop.time(in: samples, confirmations: 1) == 1)
    }

    @Test("Detection uses the scale's own timer, whatever it starts at")
    func usesScaleAxis() {
        // A timer that was already running: `tareAndStartTimer` re-zeros it, but
        // the detector must not assume a zero origin — it reports the axis it
        // was given.
        let samples = [s(10, 0), s(11, 0.4), s(12, 0.8), s(13, 1.5)]

        #expect(FirstDrop.time(in: samples) == 11)
    }
}
