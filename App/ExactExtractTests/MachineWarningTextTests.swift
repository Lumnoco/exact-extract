import Testing

@testable import ExactExtract
@testable import ExactExtractTransport

/// The warning banner names only the warning seen on hardware.
@Suite("Machine warning text")
struct MachineWarningTextTests {

    @Test("Warning 1 tells you to fill the tank")
    func waterShortageSaysFillTheTank() {
        var state = MachineState()
        state.warningNumber = 1
        #expect(state.warningText == "Fill the water tank")
    }

    /// Codes 2–9 are mapped from the firmware only, and 8 has no writer at
    /// all: none of them may borrow the water text or vanish.
    @Test("Any other warning keeps its number", arguments: [2, 4, 8, 42])
    func otherWarningsKeepTheirNumber(code: Int) {
        var state = MachineState()
        state.warningNumber = code
        #expect(state.hasWarningToShow)
        #expect(state.warningText == "Machine warning \(code)")
    }
}
