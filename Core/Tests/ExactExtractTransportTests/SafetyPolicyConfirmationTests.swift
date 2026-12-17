import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

@Suite("Safety gate — the permitted set")
struct SafetyPolicyPermittedSetTests {

    @Test("Destructive commands are refused at every policy setting")
    func destructiveNeverPermitted() throws {
        let destructive: [(UInt16, String)] = [
            (LitaRegister.factoryRecovery, "factory recovery"),
            (LitaRegister.saveFactorySettings, "save factory"),
            (LitaRegister.eraseFactorySettings, "erase factory"),
            // Not "destructive" in the wipe-your-settings sense — it reboots the
            // machine into its bootloader. Mid-shot that stops the shot by
            // killing the machine.
            (LitaRegister.otaEntryReboot, "OTA entry reboot"),
        ]

        // Confirmed, checklist complete, control on — the most permissive
        // configuration that exists. These still fail. There is deliberately no
        // flag that turns them on: an "advanced mode" toggle is a thing people
        // flip.
        for (address, label) in destructive {
            let policy = permissive(confirming: [address])
            let error = #expect(throws: SafetyDenial.self) {
                try policy.authorize(.writeRegister(address: address, value: 1))
            }
            guard case .permanentlyBlocked = try #require(error) else {
                Issue.record("\(label) was not permanently blocked")
                return
            }
        }
    }

    @Test("Scale tare needs no confirmation; it zeroes a scale, not the machine")
    func scaleTareIsNotActuating() {
        // Everything else in the 0x96/0x9A/0x9B/0x9C/0x9D action block moves
        // water. This one does not, so making someone confirm it would be
        // confirmation fatigue with no safety return.
        #expect(throws: Never.self) {
            try permissive().authorize(.writeCoil(address: LitaCoil.scaleTare, on: true))
        }
    }

    // MARK: One confirmation, one start

    @Test("The authorisation that relies on a confirmation spends it")
    func confirmationIsSpent() throws {
        var policy = permissive(confirming: [LitaCoil.make])

        #expect(throws: Never.self) {
            try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        }
        #expect(!policy.confirmedActions.contains(LitaCoil.make))

        // The second start is a fresh consequential action and needs its own
        // confirmation. Before the one-shot-confirmation fix this was silently permitted for the rest
        // of the connection.
        #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
            try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("A register confirmation is spent the same way")
    func registerConfirmationIsSpent() throws {
        var policy = permissive(confirming: [LitaRegister.hotWaterToggle])
        let run = LitaOperation.writeRegister(address: LitaRegister.hotWaterToggle, value: 1)

        #expect(throws: Never.self) { try policy.authorizeConsumingConfirmation(run) }
        #expect(throws: SafetyDenial.confirmationRequired("run hot water")) {
            try policy.authorizeConsumingConfirmation(run)
        }
    }

    @Test("Stopping spends nothing — it was never gated to begin with")
    func stoppingSpendsNoConfirmation() throws {
        var policy = permissive(confirming: [LitaCoil.make, LitaRegister.hotWaterToggle])

        #expect(throws: Never.self) {
            try policy.authorizeConsumingConfirmation(.writeCoil(address: LitaCoil.make, on: false))
            try policy.authorizeConsumingConfirmation(
                .writeRegister(address: LitaRegister.hotWaterToggle, value: 0))
        }

        // Both confirmations survive, so a stop cannot leave the operator unable
        // to start without re-confirming something they already confirmed.
        #expect(policy.confirmedActions == [LitaCoil.make, LitaRegister.hotWaterToggle])
    }

    @Test("Tare spends nothing — it never needed a confirmation")
    func nonActuatingCoilSpendsNoConfirmation() throws {
        var policy = permissive(confirming: [LitaCoil.scaleTare])
        #expect(throws: Never.self) {
            try policy.authorizeConsumingConfirmation(
                .writeCoil(address: LitaCoil.scaleTare, on: true))
        }
        #expect(policy.confirmedActions == [LitaCoil.scaleTare])
    }

    @Test("Asking whether a write would be permitted spends nothing")
    func askingSpendsNothing() throws {
        let policy = permissive(confirming: [LitaCoil.make])
        #expect(throws: Never.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
        // `authorize` is the hypothetical the curve editor asks. Asking it twice
        // must not change the answer.
        #expect(policy.confirmedActions == [LitaCoil.make])
    }

    @Test("Hot water is permitted in range, but only with confirmation")
    func hotWaterGated() {
        let unconfirmed = permissive()
        #expect(throws: SafetyDenial.confirmationRequired("run hot water")) {
            try unconfirmed.authorize(
                .writeRegister(address: LitaRegister.hotWaterToggle, value: 1))
        }

        let confirmed = permissive(confirming: [LitaRegister.hotWaterToggle])
        #expect(throws: Never.self) {
            try confirmed.authorize(
                .writeRegister(address: LitaRegister.hotWaterToggle, value: 1))
        }
        // Range still enforced even once confirmed.
        #expect(
            throws: SafetyDenial.valueOutOfRange(
                address: LitaRegister.hotWaterToggle, value: 9, allowed: 0...1)
        ) {
            try confirmed.authorize(
                .writeRegister(address: LitaRegister.hotWaterToggle, value: 9))
        }
    }

    @Test("Free-mode priority accepts both verified values and nothing else")
    func freeModePriorityRange() {
        let policy = permissive(confirming: [LitaRegister.freeModePriority])

        // Both frames are captured literals, so both values are known good.
        for value in UInt16(0)...1 {
            #expect(throws: Never.self) {
                try policy.authorize(
                    .writeRegister(address: LitaRegister.freeModePriority, value: value))
            }
        }
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(
                .writeRegister(address: LitaRegister.freeModePriority, value: 2))
        }
    }

    @Test("0 is not a free pass on 0x05B3 or 0x000F: neither value there means off")
    func zeroIsNotOffOnModeRegisters() {
        // Every gate open except the per-action confirmation. 0x05B3 <- 0 is
        // pressure priority (LITA-05B3-PRIORITY) and 0x000F <- 0 is curve mode
        // 0; writing either stops nothing, so neither may skip
        // confirmation the way a real stop does.
        let policy = permissive()
        for address in [LitaRegister.freeModePriority, LitaRegister.freeModeParam] {
            #expect(throws: SafetyDenial.self, "0x\(String(address, radix: 16)) <- 0") {
                try policy.authorize(.writeRegister(address: address, value: 0))
            }
        }
        // Hot water is the one register where 0 is a verified stop, and it
        // stays ungated.
        #expect(throws: Never.self) {
            try policy.authorize(.writeRegister(address: LitaRegister.hotWaterToggle, value: 0))
        }
    }

    @Test("Curve mode select covers the four modes plus free, and stops there")
    func curveModeRange() {
        let policy = permissive(confirming: [LitaRegister.freeModeParam])
        for value in UInt16(0)...4 {
            #expect(throws: Never.self) {
                try policy.authorize(
                    .writeRegister(address: LitaRegister.freeModeParam, value: value))
            }
        }
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(
                .writeRegister(address: LitaRegister.freeModeParam, value: 5))
        }
    }

    @Test("The OTA entry address is named as a reboot, not left to default-deny")
    func otaEntrySaysWhatItDoes() {
        // 0xFF00 would be refused anyway, as an undocumented address. Naming it
        // matters for two reasons: the refusal can say *why*, and a future map
        // that documented 0xFF00 as "OTA" would otherwise quietly make it
        // writable.
        //
        // What it does, confirmed by running the firmware: the
        // write echoes like any other FC06, then the machine resets into its
        // bootloader. The firmware accepts and acts on exactly the frame
        // `01 06 FF00 00FF F99E`. LitaAddresses.swift has the mechanism.
        let reason = SafetyPolicy.permanentlyBlocked[LitaRegister.otaEntryReboot]
        #expect(reason?.contains("reboots") == true)
    }

    @Test("Widening the permitted set stays deliberate: every entry is small and bounded")
    func permittedSetIsSmall() {
        // A guard against drift. If someone adds an address here, this fails
        // and they have to justify it in a diff rather than slipping it in.
        #expect(SafetyPolicy.knownCoils.count == 5)
        #expect(SafetyPolicy.knownRegisterRanges.count == 3)
        #expect(SafetyPolicy.permanentlyBlocked.count == 4)

        // 's allowance, outside the tables above: slot 1 only, and
        // 0x0057 to exactly 2. Widening either is a decision for a diff.
        #expect(SafetyPolicy.uploadSlotBase == 0x0800)
        #expect(SafetyPolicy.uploadDisplayMode.address == 0x0057)
        #expect(SafetyPolicy.uploadDisplayMode.value == 2)

        // No permitted register range is open-ended.
        let widest = SafetyPolicy.knownRegisterRanges.values
            .map { Int($0.upperBound) - Int($0.lowerBound) }
            .max()
        #expect((widest ?? 0) <= 4)

        // 's settings are wide by nature, so they are pinned exactly:
        // the vendor app's bounds, and no address beyond the five placed.
        #expect(
            SafetyPolicy.mainBlockSettingRanges == [
                LitaRegister.cleanTime: 10...600,
                LitaRegister.cleanStandingTime: 10...600,
                LitaRegister.cleanCount: 1...5,
                LitaRegister.steamSetpoint: 0...140,
                LitaRegister.brewSetpoint: 0...110,
            ])
    }
}

/// Revoking a confirmation, and reaching a command that already spent it
///.
@Suite("Safety gate — revoking a confirmation")
struct SafetyPolicyRevocationTests {

    private func armed() -> SafetyPolicy { permissive(confirming: [LitaCoil.make]) }

    @Test("A revoked confirmation stops authorising")
    func revokeWithdrawsTheTick() {
        var policy = armed()
        policy.revokeAction(address: LitaCoil.make)
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("Revoking something never confirmed is harmless")
    func revokingNothingIsSafe() {
        var policy = permissive()
        policy.revokeAction(address: LitaCoil.make)
        #expect(policy.confirmedActions.isEmpty)
    }

    // MARK: The in-flight case — the one the issue was actually about

    /// Spend the confirmation the way `sendControl` does, and build the token
    /// the queue will hand back at the re-check.
    private func spend(_ policy: inout SafetyPolicy) throws -> CommandAuthorization {
        let before = policy.confirmedActions
        _ = try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        let spent = before.subtracting(policy.confirmedActions).first
        return CommandAuthorization(
            spentConfirmation: spent,
            revocationsAtSubmit: spent.map { policy.revocations[$0] ?? 0 } ?? 0)
    }

    @Test("The re-check reinstates a spent confirmation, so it is not demanded twice")
    func spentConfirmationIsReinstated() throws {
        // The control. One confirmation buys one start and the operator gave it
        // for this action; re-demanding it at the write would refuse every
        // command that ever queued. If this stops passing, the test below is
        // not proving anything.
        var policy = armed()
        let authorization = try spend(&policy)
        #expect(!policy.confirmedActions.contains(LitaCoil.make), "it really was spent")

        let atWrite = policy.reinstating(authorization)
        #expect(throws: Never.self) {
            try atWrite.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("A revoke after the spend withholds it, and the queued command is refused")
    func revokeAfterSpendRefusesTheQueuedCommand() throws {
        var policy = armed()
        let authorization = try spend(&policy)

        // The operator takes it back while the command sits in the queue.
        policy.revokeAction(address: LitaCoil.make)

        let atWrite = policy.reinstating(authorization)
        #expect(throws: SafetyDenial.self) {
            try atWrite.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("Confirming again after a revoke arms the NEXT command, not the queued one")
    func reconfirmingDoesNotRescueTheQueuedCommand() throws {
        // The subtle one, and why the count is a count rather than a flag: a
        // flag set and cleared inside the window would let the in-flight
        // command through on a confirmation the operator granted for a
        // different press.
        var policy = armed()
        let authorization = try spend(&policy)
        policy.revokeAction(address: LitaCoil.make)
        policy.confirmedActions.insert(LitaCoil.make)   // a fresh, later confirmation

        let atWrite = policy.reinstating(authorization)
        // The fresh tick is present, so `authorize` succeeds — but it succeeds
        // on the NEW confirmation, and spends it.
        var spending = atWrite
        #expect(throws: Never.self) {
            _ = try spending.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        }
        #expect(!spending.confirmedActions.contains(LitaCoil.make),
                "the new tick was consumed, so it cannot also arm the next press")
    }

    @Test("A revoke for a different address leaves this command alone")
    func revokingElsewhereIsNotContagious() throws {
        var policy = armed()
        policy.confirmedActions.insert(LitaCoil.manualRun)
        let authorization = try spend(&policy)

        policy.revokeAction(address: LitaCoil.manualRun)

        let atWrite = policy.reinstating(authorization)
        #expect(throws: Never.self) {
            try atWrite.authorize(.pressCoil(address: LitaCoil.make))
        }
    }
}

// MARK: - A bare ON to the shot coil
