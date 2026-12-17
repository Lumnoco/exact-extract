import ExactExtractCore
import Testing

@testable import ExactExtract

/// select a profile → watch the shot → read it against the target.
@Suite("Shot phase")
struct BrewFlowTests {

    @Test("Idle with nothing on screen is profile selection")
    func idleIsSelect() {
        #expect(ShotPhase.current(isRunning: false, shotOnScreen: false) == .select)
    }

    @Test("A running shot is running, even with its own trace on screen")
    func runningWins() {
        #expect(ShotPhase.current(isRunning: true, shotOnScreen: true) == .running)
        #expect(ShotPhase.current(isRunning: true, shotOnScreen: false) == .running)
    }

    @Test("A finished or stopped shot on screen is done, until it is filed")
    func finishedShotIsDone() {
        #expect(ShotPhase.current(isRunning: false, shotOnScreen: true) == .done)
    }

    /// The 7-coil block from `0x00B6`, with one bit set.
    private static func coils(_ on: UInt16?) -> [Bool] {
        (0..<LitaCoil.statusBlockACount).map { UInt16($0) + LitaCoil.statusBlockA == on }
    }

    @Test("Each run-status coil names how the run started")
    func runOriginFromCoils() {
        #expect(RunOrigin.from(statusCoils: Self.coils(LitaCoil.curveRunStatus)) == .app)
        #expect(RunOrigin.from(statusCoils: Self.coils(LitaCoil.profiledRunStatus)) == .machineButton)
        #expect(RunOrigin.from(statusCoils: Self.coils(LitaCoil.manualRunStatus)) == .manual)
    }

    @Test("0x00C1 bit 0 is a free run, which follows no profile")
    func freeRunOrigin() {
        // Both blocks as the state merges them: 0x00C1 at index 11.
        let gap = Int(LitaCoil.statusBlockB - LitaCoil.statusBlockA) - LitaCoil.statusBlockACount
        let merged =
            Self.coils(nil) + Array(repeating: false, count: gap)
            + [true] + Array(repeating: false, count: LitaCoil.statusBlockBCount - 1)
        #expect(RunOrigin.from(statusCoils: merged) == .freeRun)
        #expect(!RunOrigin.freeRun.followsProfile)
        #expect(!RunOrigin.manual.followsProfile)
        #expect(RunOrigin.app.followsProfile && RunOrigin.machineButton.followsProfile)
    }

    @Test("No run bit, or no report yet, is no origin")
    func noOrigin() {
        #expect(RunOrigin.from(statusCoils: Self.coils(nil)) == nil)
        #expect(RunOrigin.from(statusCoils: nil) == nil)
        #expect(RunOrigin.from(statusCoils: []) == nil)
    }
}
