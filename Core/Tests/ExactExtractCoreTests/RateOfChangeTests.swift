import Testing

@testable import ExactExtractCore

@Suite("Rate of change")
struct RateOfChangeTests {

    /// Polled at 2 Hz, like the machine.
    private func polled(_ value: (Double) -> Double, until end: Double) -> [(time: Double, value: Double)] {
        stride(from: 0.0, through: end, by: 0.5).map { (time: $0, value: value($0)) }
    }

    @Test("A steady rise reads as its rate")
    func steadyRise() {
        let rates = RateOfChange.rates(polled({ 2 * $0 }, until: 6))
        #expect(rates.allSatisfy { abs($0.rate - 2) < 1e-9 })
    }

    @Test("A whole-mL counter at 1.5 mL/s reads 1.5, not a flicker between 1 and 2")
    func wholeMillilitres() {
        // What register 7 does: the true volume, floored to whole mL.
        let rates = RateOfChange.rates(polled({ ($0 * 1.5).rounded(.down) }, until: 10))
        let settled = rates.filter { $0.time >= 4 }
        #expect(!settled.isEmpty)
        #expect(settled.allSatisfy { abs($0.rate - 1.5) < 1e-9 })
    }

    @Test("A counter that stops stepping reads zero after a window")
    func stopReadsZero() {
        let rates = RateOfChange.rates(polled({ min($0, 4) * 2 }, until: 8))
        #expect(rates.filter { $0.time > 6.5 }.allSatisfy { $0.rate == 0 })
    }

    @Test("No rate until the window holds enough time")
    func needsHistory() {
        let rates = RateOfChange.rates(polled({ $0 }, until: 3))
        #expect(rates.first?.time == 1, "0.5 s of history is one poll's noise")
    }

    @Test("A counter that resets restarts the window instead of reading negative")
    func resetRestarts() {
        // Segment one pumps to 20 mL by 5 s; segment two starts again from 0.
        let points = polled({ $0 <= 5 ? 4 * $0 : 3 * ($0 - 5.5) }, until: 9)
        let rates = RateOfChange.rates(points)
        #expect(rates.allSatisfy { $0.rate >= 0 })
        #expect(!rates.contains { $0.time > 5 && $0.time < 6.5 }, "no rate straddles the reset")
        #expect(rates.filter { $0.time >= 7 }.allSatisfy { abs($0.rate - 3) < 1e-9 })
    }

    @Test("Falling weight is not negative flow")
    func neverNegative() {
        let rates = RateOfChange.rates([(0, 10), (1, 10), (2, 9.9), (3, 9.9)])
        #expect(rates.allSatisfy { $0.rate >= 0 })
    }
}
