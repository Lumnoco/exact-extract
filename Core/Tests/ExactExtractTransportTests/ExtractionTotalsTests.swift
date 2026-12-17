import Foundation
import Testing

@testable import ExactExtractTransport

/// Whole-extraction totals across a pause and resume.
///
/// The load-bearing case is the last one: the machine's reset behaviour between
/// segments has never been measured, so the accumulator is only worth anything
/// if it gives the *same* answer whichever way that read comes out.
@Suite("Extraction totals")
struct ExtractionTotalsTests {

    /// One report cannot be a delta, so the first establishes a baseline. The
    /// same rule `MachineReducer` applies to the shot clock.
    @Test("The first report only establishes a baseline")
    func firstReportIsABaseline() {
        var register = AccumulatingRegister()
        register.observe(46)
        #expect(register.total == 0)
        register.observe(50)
        #expect(register.total == 4)
    }

    @Test("Increases accumulate")
    func increasesAccumulate() {
        var register = AccumulatingRegister()
        for value in [0.0, 5, 12, 20, 31] { register.observe(value) }
        #expect(register.total == 31)
    }

    /// A counter going backwards is the machine resetting it, not negative
    /// work. It must not subtract, and it must not treat the drop as a fresh
    /// baseline that swallows the next segment either.
    @Test("A decrease contributes nothing and re-baselines")
    func decreaseIsAReset() {
        var register = AccumulatingRegister()
        register.observe(0)
        register.observe(46)
        #expect(register.total == 46)

        register.observe(0)  // the machine reset it
        #expect(register.total == 46, "a reset must not subtract")

        register.observe(7)
        #expect(register.total == 53, "the new segment counts on top")
    }

    /// **The case the design exists for.**
    ///
    /// Two shots of 46 mL and 20 mL either side of a pause. One machine zeroes
    /// the register between them; the other carries on counting from 46. Both
    /// moved 66 mL, and the operator asked one question, so both must answer
    /// 66 — summing segment finals gets the second wrong, and reading the raw
    /// register gets the first wrong.
    @Test("The total is the same whether or not the register resets between segments")
    func agreesAcrossBothMachineBehaviours() {
        var resetting = AccumulatingRegister()
        // Segment one, then idle holding 46, then a segment that starts over.
        for value in [0.0, 20, 46] { resetting.observe(value) }
        for _ in 0..<5 { resetting.observe(46) }  // paused, holding
        for value in [0.0, 9, 20] { resetting.observe(value) }

        var continuing = AccumulatingRegister()
        for value in [0.0, 20, 46] { continuing.observe(value) }
        for _ in 0..<5 { continuing.observe(46) }  // paused, holding
        for value in [46.0, 55, 66] { continuing.observe(value) }

        #expect(resetting.total == 66)
        #expect(continuing.total == 66)
        #expect(resetting.total == continuing.total)
    }

    /// The demo simulator zeroes its registers the moment the machine goes
    /// idle, which real hardware is not believed to do. The
    /// accumulator has to be right on that shape too, or the only machine we
    /// can drive today would disagree with the only one that matters.
    @Test("A register that zeroes while idle still totals correctly")
    func zeroingWhileIdleIsHandled() {
        var register = AccumulatingRegister()
        for value in [0.0, 20, 46] { register.observe(value) }
        for _ in 0..<5 { register.observe(0) }  // idle, zeroed
        for value in [0.0, 9, 20] { register.observe(value) }
        #expect(register.total == 66)
    }

    @Test("A pause of any length adds nothing")
    func pauseAddsNothing() {
        var register = AccumulatingRegister()
        register.observe(0)
        register.observe(46)
        for _ in 0..<500 { register.observe(46) }
        #expect(register.total == 46)
    }

    @Test("Reset clears the total and the baseline")
    func resetClears() {
        var totals = ExtractionTotals()
        totals.observe(pumpedVolumeMl: 0, pumpActiveTime: 0, weight: 0)
        totals.observe(pumpedVolumeMl: 46, pumpActiveTime: 27, weight: 36)
        #expect(totals.pumpedVolumeMl.total == 46)
        #expect(!totals.isEmpty)

        totals.reset()
        #expect(totals.pumpedVolumeMl.total == 0)
        #expect(totals.pumpActiveTime.total == 0)
        #expect(totals.weight.total == 0)
        #expect(totals.isEmpty)

        // And the next report after a reset is a baseline again, not a delta
        // against the extraction we just ended.
        totals.observe(pumpedVolumeMl: 46, pumpActiveTime: 27, weight: 36)
        #expect(totals.pumpedVolumeMl.total == 0)
    }

    @Test("The three registers accumulate independently")
    func registersAreIndependent() {
        var totals = ExtractionTotals()
        totals.observe(pumpedVolumeMl: 0, pumpActiveTime: 0, weight: 0)
        totals.observe(pumpedVolumeMl: 10, pumpActiveTime: 4, weight: 2)
        // Volume resets, the other two carry on — the registers are not
        // required to agree about when a segment began.
        totals.observe(pumpedVolumeMl: 0, pumpActiveTime: 6, weight: 5)
        totals.observe(pumpedVolumeMl: 3, pumpActiveTime: 8, weight: 9)

        #expect(totals.pumpedVolumeMl.total == 13)
        #expect(totals.pumpActiveTime.total == 8)
        #expect(totals.weight.total == 9)
    }
}
