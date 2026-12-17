import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

private func telemetry(elapsed: Double) -> LitaTelemetry {
    LitaTelemetry(
        elapsedTime: elapsed, warningNumber: 0, steamTemperature: 120.5,
        brewTemperature: 95.4, pressure: 0, targetPressure: 0, pumpedVolumeMl: 20,
        pumpActiveTime: 0, scaleWeightWholeGrams: 0, weight: 0, targetVolumeMl: 0,
        targetWeightGrams: 0, flow: 0, scaleFlow: 0, waterLevel: 0, waterTemperature: 0,
        registers: [])
}

private let t0 = Date(timeIntervalSince1970: 2_000_000)

private let idleA = Array(repeating: false, count: LitaCoil.statusBlockACount)

private func blockB(freeRun: Bool) -> [Bool] {
    [freeRun] + Array(repeating: false, count: LitaCoil.statusBlockBCount - 1)
}

/// The `0x00C1` block in the machine's state: merged beside
/// `0x00B6` at its own offset, and a free run filed as the shot it is.
@Suite("Machine state — free mode")
struct MachineStateFreeRunTests {

    var state = MachineState()
    var events: [MachineEvent] = []

    private mutating func at(_ seconds: Double, _ event: MachineEvent) {
        events += MachineReducer.reduce(&state, event, at: t0.addingTimeInterval(seconds))
    }

    @Test("0x00C1 lands at index 11 of the merged status, after four unread coils")
    func mergedIndexing() {
        let merged = MachineState.merged(idleA, blockB(freeRun: true))
        #expect(merged.count == 19)
        #expect(merged[11])
        #expect(merged.indices.filter { merged[$0] } == [11])
        #expect(MachineState.isOn(LitaCoil.freeRunStatus, in: merged))
        // No 0x00C1 report yet: block A alone, as before.
        #expect(MachineState.merged(idleA, nil) == idleA)
    }

    @Test("A free run is a shot: started by its clock, ended when the machine stops it at 60 s")
    mutating func freeRunIsFiledAsAShot() {
        at(0, .linkStateChanged(.ready))
        at(0, .telemetryReported(telemetry(elapsed: 4.0)))
        at(0.05, .statusCoilsReported(idleA))
        at(0.06, .freeRunStatusReported(blockB(freeRun: false)))
        events = []

        at(1.0, .telemetryReported(telemetry(elapsed: 0.8)))
        at(1.05, .statusCoilsReported(idleA))
        at(1.06, .freeRunStatusReported(blockB(freeRun: true)))
        #expect(state.shot.isRunning)
        #expect(state.isFreeRunInProgress)
        #expect(state.currentStatusCoils.map(SafetyPolicy.runningActionCoils) == [LitaCoil.freeMode])
        for tenth in stride(from: 10, through: 600, by: 10) {
            at(0.2 + Double(tenth) / 10, .telemetryReported(telemetry(elapsed: Double(tenth) / 10)))
            #expect(state.shot.isRunning)
        }
        at(60.5, .freeRunStatusReported(blockB(freeRun: false)))
        for later in [61.0, 62.0, 63.0, 64.0] {
            at(later, .telemetryReported(telemetry(elapsed: 60.0)))
        }
        #expect(!state.shot.isRunning)
        #expect(events.filter { $0 == .shotStarted }.count == 1)
        #expect(events.contains { if case .shotEnded = $0 { true } else { false } })
        #expect(!events.contains(.shotRetracted))
    }

    @Test("A 0x00C1 report from before the shot began says nothing about it")
    mutating func staleBlockBIsDropped() {
        at(0, .linkStateChanged(.ready))
        at(0, .telemetryReported(telemetry(elapsed: 9.0)))
        at(0.1, .freeRunStatusReported(blockB(freeRun: true)))  // a run that has since ended
        at(1.0, .telemetryReported(telemetry(elapsed: 0.5)))  // a new shot
        at(1.1, .statusCoilsReported(idleA))
        #expect(state.shot.isRunning)
        // Block A is fresh, block B predates the shot: its bit is not trusted.
        #expect(state.currentStatusCoils.map(SafetyPolicy.runningActionCoils) == [])
        at(1.2, .freeRunStatusReported(blockB(freeRun: true)))
        #expect(state.currentStatusCoils.map(SafetyPolicy.runningActionCoils) == [LitaCoil.freeMode])
    }
}
