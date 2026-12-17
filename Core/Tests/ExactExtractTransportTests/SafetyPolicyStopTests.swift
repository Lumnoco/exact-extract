import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// The `writeCoil(on:)` path, which is **not** how a shot is actually stopped.
///
/// These cover the level-held model: `off` as the safe direction. On the real
/// machine the action coils are edge-triggered, so `writeCoil(on: false)` is
/// inert and the true STOP is a press, gated by the bypass tested
/// above. Note the difference in reach, which is deliberate: the press bypass
/// runs *above* `allowsControl` and the checklist, while an `off` write does
/// not — see `stopStillNeedsTheOuterGates`. An off-write is not evidence that
/// anything is running, so it buys no urgency.
@Suite("Safety gate — stopping is never gated")
struct SafetyPolicyStopTests {

    @Test("Turning an actuating coil off needs no confirmation")
    func stoppingACoilIsAlwaysAllowed() {
        let policy = permissive()  // nothing confirmed

        // Starting a shot is gated…
        #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
        // …stopping one never is. An always-visible STOP that could refuse is
        // not a STOP, and making someone confirm while the pump runs is exactly
        // backwards.
        #expect(throws: Never.self) {
            try policy.authorize(.writeCoil(address: LitaCoil.make, on: false))
        }
        #expect(throws: Never.self) {
            try policy.authorize(.writeCoil(address: LitaCoil.cleanB, on: false))
        }
    }

    @Test("Writing 0 to an actuating register needs no confirmation")
    func stoppingARegisterIsAlwaysAllowed() {
        let policy = permissive()

        #expect(throws: SafetyDenial.confirmationRequired("run hot water")) {
            try policy.authorize(
                .writeRegister(address: LitaRegister.hotWaterToggle, value: 1))
        }
        #expect(throws: Never.self) {
            try policy.authorize(
                .writeRegister(address: LitaRegister.hotWaterToggle, value: 0))
        }
    }

    @Test("Stopping still requires control to be on")
    func stopStillNeedsTheOuterGates() {
        // Off is the safe *direction*, not a bypass of the whole gate: if
        // control was never enabled, this client never started anything, and a
        // stray write to a machine someone is not standing next to is still a
        // stray write.
        #expect(throws: SafetyDenial.controlDisabled) {
            try SafetyPolicy.readOnly.authorize(.writeCoil(address: LitaCoil.make, on: false))
        }
    }

    @Test("An undocumented coil cannot be 'stopped' either")
    func stopDoesNotWhitelistUnknownAddresses() {
        #expect(throws: SafetyDenial.addressUndocumented(0x1234)) {
            try permissive().authorize(.writeCoil(address: 0x1234, on: false))
        }
    }
}

// MARK: - FF55

/// `LitaCommand.startShot()` sent a lone `FF00` to `0x0096`, and only a doc
/// comment said not to. The refusal now lives in the gate, so it holds for a
/// hand-built `.writeCoil` operation too. Every vendor write to this coil in the captures is a
/// press pair (`LITA-0096-STOP-INFERRED`, `edc73ec`).
@Suite("Safety gate — the shot coil takes a press")
struct SafetyPolicyPressOnlyTests {

    private static let bareOn = LitaOperation.writeCoil(address: LitaCoil.make, on: true)
    private static let refusal = SafetyDenial.pressRequired(
        address: LitaCoil.make, action: "start/stop a shot")

    @Test("A bare ON is refused with the same answer at every policy setting")
    func refusedInEveryState() {
        // an answer that changes as the gates open would say "control
        // is off" to a locked policy, then turn into a confirmation prompt.
        let states: [SafetyPolicy] = [
            .readOnly,
            SafetyPolicy(allowsControl: true),
            permissive(),
            permissive(confirming: [LitaCoil.make]),
        ]
        for policy in states {
            #expect(throws: Self.refusal) { try policy.authorize(Self.bareOn) }
        }
    }

    @Test("Refusing a bare ON spends no confirmation")
    func refusalSpendsNothing() {
        var policy = permissive(confirming: [LitaCoil.make])
        #expect(throws: Self.refusal) { try policy.authorizeConsumingConfirmation(Self.bareOn) }
        // The confirmation is still there for the press the caller should send.
        #expect(policy.confirmedActions.contains(LitaCoil.make))
        #expect(throws: Never.self) {
            try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("A bare OFF and a press are still permitted")
    func offAndPressStillPermitted() {
        let policy = permissive(confirming: [LitaCoil.make])
        #expect(throws: Never.self) {
            try policy.authorize(.writeCoil(address: LitaCoil.make, on: false))
        }
        #expect(throws: Never.self) { try policy.authorize(.pressCoil(address: LitaCoil.make)) }
    }

    @Test("The manual-run coil takes a press too")
    func manualRunCoilIsPressOnly() {
        let bareOn = LitaOperation.writeCoil(address: LitaCoil.manualRun, on: true)
        let refusal = SafetyDenial.pressRequired(
            address: LitaCoil.manualRun, action: "manual brew / manual clean (backflush)")
        for policy in [SafetyPolicy.readOnly, permissive(confirming: [LitaCoil.manualRun])] {
            #expect(throws: refusal) { try policy.authorize(bareOn) }
        }
        #expect(throws: Never.self) {
            try permissive(confirming: [LitaCoil.manualRun]).authorize(.pressCoil(address: LitaCoil.manualRun))
        }
    }

    @Test("Every actuating coil in the action block is press-only now")
    func wholeActionBlockIsPressOnly() {
        // Free mode joined in the free-mode work (its own tests: SafetyPolicyFreeRunTests).
        // The scale tare drives nothing and is not in the set.
        #expect(
            SafetyPolicy.pressOnlyCoils
                == [LitaCoil.make, LitaCoil.manualRun, LitaCoil.cleanB, LitaCoil.freeMode])
    }
}

// MARK: - The accessory-list query
