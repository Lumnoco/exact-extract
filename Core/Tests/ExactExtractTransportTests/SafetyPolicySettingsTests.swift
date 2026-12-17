import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// Machine settings written into the `0x0000` block, and the confirmations
/// register writes spend.
@Suite("Safety gate — machine settings")
struct SafetyPolicySettingsTests {

    /// 0 is a stop only for hot water. Everywhere else it is a value
    /// like any other, confirmed like any other, so it must spend like one.
    @Test("A confirmed write of 0 that is not a stop spends its confirmation")
    func zeroThatIsNotAStopSpends() throws {
        var policy = permissive(confirming: [LitaRegister.freeModePriority])
        _ = try policy.authorizeConsumingConfirmation(
            .writeRegister(address: LitaRegister.freeModePriority, value: 0))
        #expect(!policy.confirmedActions.contains(LitaRegister.freeModePriority))
    }

    @Test("A clean setting goes out as a one-register FC10, with no confirmation")
    func cleanSettingsAreNotActuating() throws {
        // The vendor's own frames: 4 s, 4 s, count 2.
        for (address, value) in [
            (LitaRegister.cleanTime, UInt16(40)),
            (LitaRegister.cleanStandingTime, 40),
            (LitaRegister.cleanCount, 2),
        ] {
            let op = LitaOperation.writeRegisters(address: address, values: [value])
            #expect(try permissive().authorize(op) == op)
        }
    }

    @Test("A setting outside the vendor app's bounds is refused with the bounds")
    func settingOutsideVendorBoundsRefused() {
        let cases: [(UInt16, UInt16, ClosedRange<UInt16>)] = [
            (LitaRegister.cleanTime, 9, 10...600),
            (LitaRegister.cleanStandingTime, 601, 10...600),
            (LitaRegister.cleanCount, 0, 1...5),
            (LitaRegister.cleanCount, 6, 1...5),
            (LitaRegister.steamSetpoint, 141, 0...140),
            (LitaRegister.brewSetpoint, 111, 0...110),
        ]
        let policy = permissive(
            confirming: [LitaRegister.steamSetpoint, LitaRegister.brewSetpoint])
        for (address, value, allowed) in cases {
            #expect(
                throws: SafetyDenial.valueOutOfRange(
                    address: address, value: value, allowed: allowed)
            ) {
                try policy.authorize(.writeRegisters(address: address, values: [value]))
            }
        }
    }

    @Test("A temperature change drives a heater: it needs its own confirmation and spends it")
    func temperatureNeedsAndSpendsConfirmation() throws {
        let brew = LitaOperation.writeRegisters(address: LitaRegister.brewSetpoint, values: [95])
        #expect(throws: SafetyDenial.confirmationRequired("change the brew temperature")) {
            try permissive().authorize(brew)
        }
        // A steam confirmation does not buy a brew change.
        #expect(throws: SafetyDenial.confirmationRequired("change the brew temperature")) {
            try permissive(confirming: [LitaRegister.steamSetpoint]).authorize(brew)
        }

        var policy = permissive(confirming: [LitaRegister.brewSetpoint])
        _ = try policy.authorizeConsumingConfirmation(brew)
        #expect(!policy.confirmedActions.contains(LitaRegister.brewSetpoint))
        #expect(throws: SafetyDenial.confirmationRequired("change the brew temperature")) {
            try policy.authorize(brew)
        }
    }

    @Test("Only one register at a time: anything longer from the block stays refused")
    func onlySingleRegisterWrites() {
        let policy = permissive(
            confirming: [LitaRegister.steamSetpoint, LitaRegister.brewSetpoint])
        // From 0x0000 the whole-block refusal still answers, naming the settings-block decode.
        let error = #expect(throws: SafetyDenial.self) {
            try policy.authorize(
                .writeRegisters(address: LitaRegister.cleanTime, values: [40, 40, 2]))
        }
        if case .blockedPending(let reason, _) = error {
            #expect(reason == .settingsBlock)
        } else {
            Issue.record("expected blockedPending, got \(String(describing: error))")
        }
        // Steam then brew in one frame is not how the vendor writes them.
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(
                .writeRegisters(address: LitaRegister.steamSetpoint, values: [120, 95]))
        }
        // Neighbours in the block that nobody has placed.
        for address: UInt16 in [0x0003, 0x0007, 0x000A, 0x0021] {
            #expect(throws: SafetyDenial.self) {
                try policy.authorize(.writeRegisters(address: address, values: [1]))
            }
        }
    }

    @Test("An FC06 to a setting is refused: the vendor only sends FC10")
    func fc06ToASettingRefused() throws {
        let error = #expect(throws: SafetyDenial.self) {
            try permissive(confirming: [LitaRegister.brewSetpoint])
                .authorize(.writeRegister(address: LitaRegister.brewSetpoint, value: 95))
        }
        guard case .blockedPending(let reason, _) = try #require(error) else {
            Issue.record("expected blockedPending, got \(String(describing: error))")
            return
        }
        #expect(reason == .settingLimits)
    }

    @Test("With control off, no setting goes out")
    func settingsNeedControl() {
        #expect(throws: SafetyDenial.controlDisabled) {
            try SafetyPolicy.readOnly.authorize(
                .writeRegisters(address: LitaRegister.cleanCount, values: [3]))
        }
    }
}
