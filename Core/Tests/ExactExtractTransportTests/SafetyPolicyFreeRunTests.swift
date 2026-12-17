import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// Free mode through the gate: its stop, its one-hold start, and the
/// live setpoint that may only go to a run in progress.
@Suite("Safety gate — free mode")
struct SafetyPolicyFreeRunTests {

    /// Both status blocks merged, `0x00C1` bit 0 as given.
    private static func statusCoils(freeRun: Bool) -> [Bool] {
        MachineState.merged(
            Array(repeating: false, count: LitaCoil.statusBlockACount),
            [freeRun] + Array(repeating: false, count: LitaCoil.statusBlockBCount - 1))
    }

    /// A policy watching a free run whose clock last moved `ago` seconds back.
    private func freeRunning(
        ago: TimeInterval = 0.5, control: Bool = true, confirming: Set<UInt16> = []
    ) -> SafetyPolicy {
        var policy = SafetyPolicy(
            allowsControl: control, confirmedActions: confirming, firmware: .measuredOnOurMachine)
        policy.brew = SafetyPolicy.BrewObservation(
            isRunning: true, lastAdvancedAt: Date().addingTimeInterval(-ago),
            runningCoils: SafetyPolicy.runningActionCoils(
                statusCoils: Self.statusCoils(freeRun: true)))
        return policy
    }

    private static func setpoint(_ values: [UInt16]) -> LitaOperation {
        .writeRegisters(address: LitaRegister.freeModeSetpoint, values: values)
    }

    // MARK: The stop

    @Test("0x00C1 bit 0 maps to the free-mode coil, and only it")
    func bitZeroMapsToFreeMode() {
        #expect(
            SafetyPolicy.runningActionCoils(statusCoils: Self.statusCoils(freeRun: true))
                == [LitaCoil.freeMode])
        #expect(SafetyPolicy.stopCoil(statusCoils: Self.statusCoils(freeRun: true)) == LitaCoil.freeMode)
        #expect(SafetyPolicy.runningActionCoils(statusCoils: Self.statusCoils(freeRun: false)).isEmpty)
    }

    @Test("A free-mode press during a free run is a STOP: ungated, control off or not")
    func pressDuringAFreeRunIsAStop() {
        for control in [true, false] {
            let policy = freeRunning(control: control)
            #expect(policy.isStoppingPress(LitaCoil.freeMode))
            #expect(throws: Never.self) {
                try policy.authorize(.pressCoil(address: LitaCoil.freeMode))
            }
            // Scoped to the address: `make` is not what is running.
            #expect(!policy.isStoppingPress(LitaCoil.make))
        }
    }

    @Test("A free-mode press just after a stop went out is held back")
    func secondPressInsideTheSettleIsRefused() {
        var policy = freeRunning(ago: 0.2, confirming: [LitaCoil.freeMode])
        policy.noteStopPressSent()
        #expect(!policy.isStoppingPress(LitaCoil.freeMode))
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.freeMode))
        }
    }

    @Test("A bare ON to the free-mode coil is refused; only the press is sent")
    func bareOnIsRefused() {
        let refusal = SafetyDenial.pressRequired(
            address: LitaCoil.freeMode, action: "free/manual mode run")
        for policy in [SafetyPolicy.readOnly, permissive(confirming: [LitaCoil.freeMode])] {
            #expect(throws: refusal) {
                try policy.authorize(.writeCoil(address: LitaCoil.freeMode, on: true))
            }
        }
    }

    // MARK: The start

    @Test("One free-mode confirmation covers the set-up writes, and the press spends it")
    func oneHoldOneRun() throws {
        var policy = permissive(confirming: [LitaCoil.freeMode])
        _ = try policy.authorizeConsumingConfirmation(
            .writeRegister(address: LitaRegister.freeModeParam, value: 4))
        _ = try policy.authorizeConsumingConfirmation(
            .writeRegister(address: LitaRegister.freeModePriority, value: 1))
        #expect(policy.confirmedActions.contains(LitaCoil.freeMode))
        _ = try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.freeMode))
        #expect(!policy.confirmedActions.contains(LitaCoil.freeMode))
        // Spent: a second start needs a second hold.
        #expect(throws: SafetyDenial.confirmationRequired("free/manual mode run")) {
            try policy.authorize(.pressCoil(address: LitaCoil.freeMode))
        }
    }

    @Test("The free-mode tick covers only the start's own values")
    func tickCoversOnlyTheStartValues() {
        let unticked = permissive()
        #expect(throws: SafetyDenial.confirmationRequired("change the curve/profile mode")) {
            try unticked.authorize(.writeRegister(address: LitaRegister.freeModeParam, value: 4))
        }
        let ticked = permissive(confirming: [LitaCoil.freeMode])
        #expect(throws: SafetyDenial.confirmationRequired("change the curve/profile mode")) {
            try ticked.authorize(.writeRegister(address: LitaRegister.freeModeParam, value: 3))
        }
    }

    @Test("Free mode is never set up while a shot is advancing")
    func noSetUpDuringAShot() {
        var policy = permissive(confirming: [LitaCoil.freeMode])
        policy.brew = SafetyPolicy.BrewObservation(isRunning: true, lastAdvancedAt: Date())
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.writeRegister(address: LitaRegister.freeModeParam, value: 4))
        }
    }

    // MARK: The setpoint

    @Test("The setpoint goes to a free run in progress, and spends nothing")
    func setpointDuringARun() throws {
        var policy = freeRunning()
        #expect(policy.isFreeRunLive())
        _ = try policy.authorizeConsumingConfirmation(Self.setpoint([75, 0]))
        _ = try policy.authorizeConsumingConfirmation(Self.setpoint([0, 120]))
        _ = try policy.authorizeConsumingConfirmation(Self.setpoint([0, 0]))
    }

    @Test("No setpoint to an idle machine, or to a run whose clock has stopped")
    func noSetpointWithoutARun() {
        #expect(throws: SafetyDenial.self) { try permissive().authorize(Self.setpoint([0, 0])) }
        let stale = freeRunning(ago: SafetyPolicy.stopWindow + 1)
        #expect(!stale.isFreeRunLive())
        #expect(throws: SafetyDenial.self) { try stale.authorize(Self.setpoint([50, 0])) }
        // A shot that is not a free run.
        var shot = permissive()
        shot.brew = SafetyPolicy.BrewObservation(
            isRunning: true, lastAdvancedAt: Date(), runningCoils: [LitaCoil.make])
        #expect(throws: SafetyDenial.self) { try shot.authorize(Self.setpoint([50, 0])) }
    }

    @Test("Out-of-shape setpoints are refused even during a run")
    func setpointShape() {
        let policy = freeRunning()
        #expect(throws: SafetyDenial.self) { try policy.authorize(Self.setpoint([50, 50])) }
        #expect(
            throws: SafetyDenial.valueOutOfRange(
                address: LitaRegister.freeModeSetpoint + 1, value: 121,
                allowed: LitaRegister.freeModeSetpointRange)
        ) { try policy.authorize(Self.setpoint([0, 121])) }
        #expect(throws: SafetyDenial.safeRangeUnknown(LitaRegister.freeModeSetpoint)) {
            try policy.authorize(Self.setpoint([50]))
        }
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.writeRegister(address: LitaRegister.freeModeSetpoint, value: 50))
        }
        #expect(throws: SafetyDenial.controlDisabled) {
            try freeRunning(control: false).authorize(Self.setpoint([50, 0]))
        }
    }

    @Test("Our own start press opens a short window for the first setpoint")
    func startGrace() {
        let now = Date()
        var policy = permissive()
        policy.noteFreeRunStartSent(at: now)
        #expect(policy.isFreeRunLive(at: now.addingTimeInterval(1)))
        #expect(!policy.isFreeRunLive(at: now.addingTimeInterval(SafetyPolicy.freeRunStartGrace + 0.1)))
        #expect(throws: Never.self) { try policy.authorize(Self.setpoint([0, 0])) }
        // A stop press closes it: nothing more goes to a run being stopped.
        policy.noteStopPressSent(at: now)
        #expect(!policy.isFreeRunLive(at: now.addingTimeInterval(1)))
    }
}
