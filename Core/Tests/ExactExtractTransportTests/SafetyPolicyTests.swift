import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// A policy with every gate open, so a test can isolate one refusal at a time.
func permissive(confirming addresses: Set<UInt16> = []) -> SafetyPolicy {
    return SafetyPolicy(
        allowsControl: true, confirmedActions: addresses, firmware: .measuredOnOurMachine)
}

@Suite("Safety gate")
struct SafetyPolicyTests {

    // MARK: The press, and telling a START from a STOP

    /// A policy that believes the machine is brewing, with the clock last seen
    /// moving `ago` seconds back.
    private func brewing(ago: TimeInterval, confirming: Set<UInt16> = []) -> SafetyPolicy {
        var policy = permissive(confirming: confirming)
        policy.brew = SafetyPolicy.BrewObservation(
            isRunning: true, lastAdvancedAt: Date().addingTimeInterval(-ago))
        return policy
    }

    @Test("A press while the machine is observably brewing is a STOP — never gated")
    func stoppingPressIsUngated() throws {
        // A STOP that can be refused is not a STOP. The machine gives us no
        // separate stop command — the same press starts and stops — so the gate
        // can only tell them apart from what the machine is doing.
        let policy = brewing(ago: 0.5)
        #expect(policy.isStoppingPress(LitaCoil.make))
        _ = try policy.authorize(.pressCoil(address: LitaCoil.make))
    }

    @Test("A press on an idle machine is a START and needs confirmation")
    func startingPressIsGated() throws {
        let policy = permissive()
        #expect(!policy.isStoppingPress(LitaCoil.make))
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("A stale running flag does NOT buy an ungated press")
    func stalenessClosesTheStopWindow() throws {
        // The dangerous case, and the reason this is keyed on the clock's last
        // *movement* rather than on `.running`. After a link drop mid-shot the
        // flag can be minutes stale; the machine has long since finished, and an
        // ungated press would START a shot in the name of stopping one.
        let policy = brewing(ago: SafetyPolicy.stopWindow + 1)
        #expect(!policy.isStoppingPress(LitaCoil.make))
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    // MARK: The STOP bypass runs above the gates

    /// A shot observably running, seen by a policy with *nothing* unlocked:
    /// control off. This is the real situation — a shot started at the
    /// machine's physical button, joined by an app that has just connected.
    private func lockedButBrewing(ago: TimeInterval = 0.5) -> SafetyPolicy {
        var policy = SafetyPolicy()
        #expect(!policy.allowsControl)
        policy.brew = SafetyPolicy.BrewObservation(
            isRunning: true, lastAdvancedAt: Date().addingTimeInterval(-ago))
        return policy
    }

    @Test("STOP is authorised with control switched off")
    func stoppingPressBeatsTheControlSwitch() throws {
        let policy = lockedButBrewing()
        // Before the inert-STOP fix the bypass sat *below* this guard and threw
        // `controlDisabled` here — and `DashboardModel` swallowed the throw with
        // `try?`, so the user tapped STOP and nothing whatsoever happened.
        _ = try policy.authorize(.pressCoil(address: LitaCoil.make))
    }

    @Test("Hoisting the bypass does not unlock a press on an idle machine")
    func hoistedBypassStillNeedsAnAdvancingClock() throws {
        // The hoist is only sound because the condition cannot be true unless
        // the press stops something. With no clock, or a stale one, a locked
        // policy must still refuse — otherwise the bypass would have become a
        // way to START a shot with control switched off.
        for policy in [
            SafetyPolicy(),  // never started: isRunning false, no timestamp
            lockedButBrewing(ago: SafetyPolicy.stopWindow + 1),  // stale
        ] {
            #expect(!policy.isStoppingPress(LitaCoil.make))
            #expect(throws: SafetyDenial.controlDisabled) {
                try policy.authorize(.pressCoil(address: LitaCoil.make))
            }
        }
    }

    @Test("A running flag with no timestamp at all is not a STOP")
    func runningWithoutAClockIsNotAStop() throws {
        var policy = permissive()
        policy.brew = SafetyPolicy.BrewObservation(isRunning: true, lastAdvancedAt: nil)
        #expect(!policy.isStoppingPress(LitaCoil.make))
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    // MARK: The bypass is scoped to the shot coil

    /// Every actuating coil the bypass must **not** answer for. `make` is the
    /// one address excluded, and `scaleTare` is left out because it is
    /// non-actuating and ungated for unrelated reasons.
    private static let coilsTheBypassMustRefuse: [UInt16] = [
        LitaCoil.manualRun, LitaCoil.cleanB, LitaCoil.freeMode,
    ]

    @Test("The bypass never answers for a coil other than `make`")
    func bypassIsScopedToMake() throws {
        // . The check used to take no address: one global "the machine is
        // observably moving" test authorised an ungated press *anywhere*. An
        // emergency stop that pressed four coils in a row therefore stopped the
        // shot with the first press and then, the machine now idle and the
        // window still open, STARTED a backflush, a clean cycle and free mode
        // with the other three.
        for ago in [0.0, 0.5, SafetyPolicy.stopWindow, SafetyPolicy.stopWindow + 1] {
            let brewingPolicy = brewing(ago: ago)
            for address in Self.coilsTheBypassMustRefuse {
                #expect(
                    !brewingPolicy.isStoppingPress(address),
                    "0x\(String(address, radix: 16)) must never be a STOP at ago=\(ago)")
            }
        }
    }

    @Test("The stopping press follows the run-status coils")
    func stoppingPressFollowsRunStatus() {
        // On hardware a `make` press during an M-button run cut the water and
        // left the pump holding 9 bar; the vendor stops that run with `manualRun`.
        var policy = brewing(ago: 0)
        policy.brew.runningCoils = [LitaCoil.manualRun]  // manual run on
        #expect(!policy.isStoppingPress(LitaCoil.make))
        #expect(policy.isStoppingPress(LitaCoil.manualRun))
        policy.brew.runningCoils = [LitaCoil.make]  // profiled run on
        #expect(policy.isStoppingPress(LitaCoil.make))
        #expect(!policy.isStoppingPress(LitaCoil.manualRun))
        // Neither or both: we cannot tell what is running, so nothing is a stop.
        for unknown: Set<UInt16> in [[], [LitaCoil.make, LitaCoil.manualRun]] {
            policy.brew.runningCoils = unknown
            #expect(!policy.isStoppingPress(LitaCoil.make), "\(unknown)")
            #expect(!policy.isStoppingPress(LitaCoil.manualRun), "\(unknown)")
        }
    }

    @Test("STOP picks its coil from the status block, and admits when it cannot")
    func stopCoilFromStatusBlock() {
        func bits(_ on: UInt16...) -> [Bool] {
            (0..<LitaCoil.statusBlockACount).map { on.contains(LitaCoil.statusBlockA + UInt16($0)) }
        }
        #expect(SafetyPolicy.stopCoil(statusCoils: nil) == LitaCoil.make)
        #expect(SafetyPolicy.stopCoil(statusCoils: bits(LitaCoil.profiledRunStatus)) == LitaCoil.make)
        #expect(SafetyPolicy.stopCoil(statusCoils: bits(LitaCoil.manualRunStatus)) == LitaCoil.manualRun)
        #expect(SafetyPolicy.stopCoil(statusCoils: bits()) == nil)
        #expect(
            SafetyPolicy.stopCoil(
                statusCoils: bits(LitaCoil.profiledRunStatus, LitaCoil.manualRunStatus)) == nil)
    }

    @Test("During a clean, a clean press is the STOP and needs nothing")
    func cleanStopIsUngated() throws {
        let clean = (0..<LitaCoil.statusBlockACount).map {
            LitaCoil.statusBlockA + UInt16($0) == LitaCoil.cleanRunStatus
        }
        #expect(SafetyPolicy.stopCoil(statusCoils: clean) == LitaCoil.cleanB)

        // Locked, too: the bypass sits above the control switch.
        var policy = lockedButBrewing(ago: 0)
        policy.brew.runningCoils = SafetyPolicy.runningActionCoils(statusCoils: clean)
        let press = LitaOperation.pressCoil(address: LitaCoil.cleanB)
        #expect(try policy.authorize(press) == press)
        #expect(!policy.isStoppingPress(LitaCoil.make))

        // Idle, the same press starts a clean and needs its own confirmation.
        #expect(throws: SafetyDenial.confirmationRequired("automatic clean cycle")) {
            try permissive().authorize(press)
        }
        // And it is only ever a pair: a bare ON is refused at every state.
        #expect(
            throws: SafetyDenial.pressRequired(
                address: LitaCoil.cleanB, action: "automatic clean cycle")
        ) {
            try permissive(confirming: [LitaCoil.cleanB])
                .authorize(.writeCoil(address: LitaCoil.cleanB, on: true))
        }
    }

    @Test("A run started the vendor's way reports 0x00B6, and STOP presses make for it")
    func uploadedRunStopsWithMake() {
        // `01 01 01 01 90 48`, the status reply on every poll of the run whose
        // STOP pressed nothing (iPad journal 2026-09-26T215147Z): byte 0x01,
        // so coil 0x00B6 alone. Every vendor-app profiled run in today's
        // captures reports the same, and the 2026-09-22 vendor captures stop
        // such a run with a `make` press three times (A1, A3 twice).
        let byte: UInt8 = 0x01
        let coils = (0..<LitaCoil.statusBlockACount).map { byte & (1 << $0) != 0 }
        #expect(SafetyPolicy.stopCoil(statusCoils: coils) == LitaCoil.make)
        #expect(SafetyPolicy.runningActionCoils(statusCoils: coils) == [LitaCoil.make])
    }

    // MARK: One stop, one press

    /// A policy mid-shot whose last stop press went out `sentAgo` seconds ago
    /// and whose clock last moved `advancedAgo` seconds ago.
    private func afterAStop(sentAgo: TimeInterval, advancedAgo: TimeInterval) -> SafetyPolicy {
        var policy = permissive(confirming: [LitaCoil.make])
        let now = Date()
        policy.brew = SafetyPolicy.BrewObservation(
            isRunning: true, lastAdvancedAt: now.addingTimeInterval(-advancedAgo))
        policy.noteStopPressSent(at: now.addingTimeInterval(-sentAgo))
        return policy
    }

    @Test("A press right after a stop is refused, even with a live START tick")
    func secondPressInsideTheSettleWindow() throws {
        // Journal 224539Z: the clock had moved 0.4 s before; the stop left 0.1 s ago.
        let policy = afterAStop(sentAgo: 0.1, advancedAgo: 0.4)
        let error = #expect(throws: SafetyDenial.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
        guard case .blockedPending(let reason, _) = try #require(error) else {
            Issue.record("expected blockedPending, got \(String(describing: error))")
            return
        }
        #expect(reason == .stopInFlight)
    }

    @Test("If the clock is still moving well after the press, it was lost, and STOP works")
    func lostPressAllowsAnotherStop() {
        let policy = afterAStop(sentAgo: 3, advancedAgo: 0.2)
        #expect(policy.isStoppingPress(LitaCoil.make))
    }

    @Test("Once the stop has landed, the next press is a START and needs its confirmation")
    func afterALandedStopAPressIsAStart() {
        var policy = afterAStop(sentAgo: 3, advancedAgo: 2.9)
        policy.confirmedActions = []
        #expect(!policy.isStoppingPress(LitaCoil.make))
        #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("Once the shot has been called over, a confirmed START goes through even inside 2 s")
    func startAfterTheShotEndedIsNotHeldBack() {
        // ShotEndPathTests.brewStartResetsTheHeldClock: the reducer ends a shot
        // 2 s after its clock stops, and the test starts the next one at once,
        // so the START lands about 1.9 s after the stop press. It is not a
        // second stop (nothing is running), so the double-stop guard must not refuse it.
        var policy = afterAStop(sentAgo: 1.9, advancedAgo: 1.9)
        policy.brew.isRunning = false
        #expect(throws: Never.self) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("Status coils read before the shot began say nothing about it")
    func staleStatusCoilsAreUnknown() {
        // Telemetry and coils arrive on separate polls: a shot can read as
        // running while the last coil report still describes the idle machine.
        var state = MachineState()
        let t0 = Date()
        state.statusCoils = Array(repeating: false, count: LitaCoil.statusBlockACount)
        state.statusCoilsAt = t0
        state.shot.observedStart = t0.addingTimeInterval(0.1)
        #expect(state.currentStatusCoils == nil)
        #expect(SafetyPolicy.stopCoil(statusCoils: state.currentStatusCoils) == LitaCoil.make)
        state.statusCoilsAt = t0.addingTimeInterval(0.6)
        #expect(state.currentStatusCoils != nil)
    }

    @Test("A non-`make` press is refused at every machine state, gates open")
    func nonMakePressIsAlwaysGatedEvenWhileBrewing() throws {
        // With the whole checklist ticked and control on, the *only* thing that
        // could let these through is the bypass. It must not.
        for isRunning in [true, false] {
            for ago in [0.0, 0.5, SafetyPolicy.stopWindow + 1] {
                var policy = permissive()
                policy.brew = SafetyPolicy.BrewObservation(
                    isRunning: isRunning, lastAdvancedAt: Date().addingTimeInterval(-ago))
                for address in Self.coilsTheBypassMustRefuse {
                    #expect(throws: SafetyDenial.self) {
                        try policy.authorize(.pressCoil(address: address))
                    }
                }
            }
        }
    }

    @Test("A non-`make` press is refused hardest when nothing is unlocked")
    func nonMakePressIsRefusedOnALockedPolicy() throws {
        let policy = lockedButBrewing()
        for address in Self.coilsTheBypassMustRefuse {
            #expect(throws: SafetyDenial.controlDisabled) {
                try policy.authorize(.pressCoil(address: address))
            }
        }
    }

    @Test("A confirmed START during a shot still spends its tick")
    func startingANonMakeCoilDuringAShotSpendsConfirmation() throws {
        // The refund in `authorizeConsumingConfirmation` is address-scoped for
        // the same reason the bypass is. Unscoped, this press — a genuine START
        // of the clean cycle that merely happened while a shot was advancing —
        // was refunded, leaving the tick on the books to authorise a second
        // clean cycle nobody asked for.
        var policy = brewing(ago: 0.5, confirming: [LitaCoil.cleanB])
        _ = try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.cleanB))
        #expect(!policy.confirmedActions.contains(LitaCoil.cleanB))
    }

    @Test("A confirmed press on an idle machine is allowed, and spends the tick")
    func startingPressSpendsConfirmation() throws {
        var policy = permissive(confirming: [LitaCoil.make])
        _ = try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        #expect(!policy.confirmedActions.contains(LitaCoil.make))
    }

    @Test("A STOP press spends nothing")
    func stoppingPressSpendsNothing() throws {
        // Otherwise stopping a shot would silently consume the tick the operator
        // gave for starting the next one, and they would be asked again for a
        // reason they cannot see.
        var policy = brewing(ago: 0.5, confirming: [LitaCoil.make])
        _ = try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        #expect(policy.confirmedActions.contains(LitaCoil.make))
    }

    @Test("An undocumented address cannot be pressed")
    func pressRespectsTheAddressAllowList() throws {
        let policy = brewing(ago: 0.5)
        #expect(throws: SafetyDenial.self) {
            try policy.authorize(.pressCoil(address: 0x1234))
        }
    }

    // MARK: Default-deny

    @Test("The default policy permits nothing but reads")
    func defaultIsReadOnly() throws {
        let policy = SafetyPolicy.readOnly

        // Reads pass unconditionally — refusing to let someone read the boiler
        // temperature because a box is unticked would make the gate itself
        // unsafe.
        #expect(throws: Never.self) {
            try policy.authorize(.readRegisters(address: LitaRegister.telemetryBlock, quantity: 22))
        }
        #expect(throws: Never.self) {
            try policy.authorize(.readCoils(address: LitaCoil.statusBlockA, quantity: 7))
        }

        #expect(throws: SafetyDenial.controlDisabled) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("Control on and a confirmation are enough: there is no pre-flight checklist")
    func noChecklist() throws {
        let policy = SafetyPolicy(
            allowsControl: true, confirmedActions: [LitaCoil.make], firmware: .measuredOnOurMachine)
        _ = try policy.authorize(.pressCoil(address: LitaCoil.make))
        #expect(throws: SafetyDenial.controlDisabled) {
            try SafetyPolicy(confirmedActions: [LitaCoil.make])
                .authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    // MARK: Coils

    @Test("A coil that drives the machine needs explicit per-action confirmation")
    func consequentialCoilsNeedConfirmation() {
        let policy = permissive()

        #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
            try policy.authorize(.pressCoil(address: LitaCoil.make))
        }

        let confirmed = permissive(confirming: [LitaCoil.make])
        #expect(throws: Never.self) {
            try confirmed.authorize(.pressCoil(address: LitaCoil.make))
        }
    }

    @Test("Confirming one action does not authorise a different one")
    func confirmationIsPerAddress() {
        let policy = permissive(confirming: [LitaCoil.make])

        // Confirming "start a shot" must not silently also authorise a
        // backflush.
        #expect(throws: SafetyDenial.confirmationRequired("automatic clean cycle")) {
            try policy.authorize(.pressCoil(address: LitaCoil.cleanB))
        }
    }

    @Test("An undocumented coil is refused outright")
    func undocumentedCoilRefused() {
        let policy = permissive(confirming: [0x1234])

        #expect(throws: SafetyDenial.addressUndocumented(0x1234)) {
            try policy.authorize(.writeCoil(address: 0x1234, on: true))
        }
    }

    /// `0x057C ← 1` is the engineering page's latch: it applies coils 100–107
    /// to the actuators. 106 and 107 are the boiler heaters (the engineering-toggles map,
    /// `LITA-057C-DETECTION-LATCH`), so nothing may set these coils.
    @Test("The engineering page's coils stay refused, even when confirmed")
    func detectionCoilsRefused() {
        let detectionCoils = Array(UInt16(100)...109)
        let policy = permissive(confirming: Set(detectionCoils))

        for address in detectionCoils {
            #expect(throws: SafetyDenial.addressUndocumented(address)) {
                try policy.authorize(.writeCoil(address: address, on: true))
            }
            #expect(throws: SafetyDenial.addressUndocumented(address)) {
                try policy.authorize(.pressCoil(address: address))
            }
        }
    }

    // MARK: Registers

    /// . The app used to send `0x057C ← 1` on every connect; it is the
    /// vendor engineering page's detection latch, which drives actuators 0–7 to
    /// match coils 100–107 and then clears itself, and the machine answers
    /// polls without it (`LITA-057C-LATCH-CLEARS`, `LITA-TELEMETRY-WITHOUT-057C`).
    /// No spelling of it may pass the gate: a read-only policy refuses it as a
    /// write, and a control-enabled one refuses it as a register whose safe
    /// range we cannot name.
    @Test("The detection latch write is refused, in every policy")
    func detectionLatchWriteRefused() {
        let latch = LitaOperation.writeRegister(address: LitaRegister.telemetryBlock, value: 1)

        #expect(throws: SafetyDenial.controlDisabled) {
            try SafetyPolicy.readOnly.authorize(latch)
        }
        #expect(throws: SafetyDenial.safeRangeUnknown(LitaRegister.telemetryBlock)) {
            try permissive().authorize(latch)
        }
        // A confirmation does not unlock it: there is no range to confirm within.
        #expect(throws: SafetyDenial.safeRangeUnknown(LitaRegister.telemetryBlock)) {
            try permissive(confirming: [LitaRegister.telemetryBlock]).authorize(latch)
        }
        // The telemetry block is still readable by anyone.
        #expect(throws: Never.self) {
            try SafetyPolicy.readOnly.authorize(
                .readRegisters(address: LitaRegister.telemetryBlock, quantity: 22))
        }
    }

    @Test("Even a permitted register refuses a value outside its confirmed range")
    func rangeIsEnforced() {
        let policy = permissive()

        // We know writing 1 to the free-mode priority is safe. We make no claim
        // about 7.
        #expect(
            throws: SafetyDenial.valueOutOfRange(
                address: LitaRegister.freeModePriority, value: 7, allowed: 0...1)
        ) {
            try policy.authorize(
                .writeRegister(address: LitaRegister.freeModePriority, value: 7))
        }
    }

    @Test("The settings block is blocked by name, with its reason")
    func settingsBlockIsBlocked() throws {
        let policy = permissive()

        // tests/vectors/settings-0183.json: "polarity NOT confirmed — do not
        // write from this." The refusal names the settings-block decode so it reads as a known
        // gap, not a gap someone should fill in by guessing.
        let error = #expect(throws: SafetyDenial.self) {
            try policy.authorize(
                .writeRegister(address: LitaRegister.settingsBlock, value: 930))
        }
        guard case .blockedPending(let reason, _) = try #require(error) else {
            Issue.record("expected blockedPending, got \(String(describing: error))")
            return
        }
        #expect(reason == .settingsBlock)
    }

    @Test("A documented register with no known range is refused as such")
    func knownAddressUnknownRange() {
        let policy = permissive()

        // modeFlag (0x05A1) is a confirmed address, but nothing tells us which
        // values are safe. That is a different failure from never having seen
        // the address, and says so.
        #expect(throws: SafetyDenial.safeRangeUnknown(LitaRegister.firmwareVersion)) {
            try policy.authorize(.writeRegister(address: LitaRegister.firmwareVersion, value: 1))
        }
    }

    @Test("An address we have never seen is refused as undocumented")
    func unknownAddressRefused() {
        #expect(throws: SafetyDenial.addressUndocumented(0x4242)) {
            try permissive().authorize(.writeRegister(address: 0x4242, value: 1))
        }
    }

    // MARK: Curves

    /// The 18 g / 9 bar upload from `beans-1`, as `LitaOperation`s.
    private static let slotOneUpload: [LitaOperation] = [
        .writeRegisters(address: 0x0800, values: [0, 1, 1, 1, 0, 18, 0]),
        .writeRegisters(address: 0x0808, values: [30, 90, 0, 0, 1, 0]),
        .writeRegister(address: 0x0057, value: 2),
    ]

    @Test("A slot-1 upload needs the START confirmation, like the press it precedes")
    func slotOneUploadNeedsStartConfirmation() {
        for op in Self.slotOneUpload {
            #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
                try permissive().authorize(op)
            }
            #expect(throws: SafetyDenial.controlDisabled) {
                try SafetyPolicy.readOnly.authorize(op)
            }
        }
    }

    @Test("A confirmed START lets the upload through and the press spends the confirmation")
    func confirmedUploadThenPressSpendsOnce() throws {
        var policy = permissive(confirming: [LitaCoil.make])
        for op in Self.slotOneUpload {
            #expect(try policy.authorizeConsumingConfirmation(op) == op)
        }
        // Nothing spent by the upload: the press is still confirmed…
        #expect(policy.confirmedActions.contains(LitaCoil.make))
        _ = try policy.authorizeConsumingConfirmation(.pressCoil(address: LitaCoil.make))
        // …and one confirmation bought one shot, upload included.
        #expect(!policy.confirmedActions.contains(LitaCoil.make))
        #expect(throws: SafetyDenial.confirmationRequired("start/stop a shot")) {
            try policy.authorize(Self.slotOneUpload[0])
        }
    }

    @Test("No upload while a shot is advancing: the press after it would be a STOP")
    func noUploadMidShot() throws {
        var policy = permissive(confirming: [LitaCoil.make])
        policy.brew = SafetyPolicy.BrewObservation(isRunning: true, lastAdvancedAt: Date())
        for op in Self.slotOneUpload {
            let error = #expect(throws: SafetyDenial.self) { try policy.authorize(op) }
            guard case .blockedPending(let reason, _) = try #require(error) else {
                Issue.record("expected blockedPending, got \(String(describing: error))")
                continue
            }
            #expect(reason == .curveSlotWrite)
        }
    }

    @Test("A mode-2 header is refused for want of a run on the machine, even confirmed")
    func modeTwoHeaderRefused() throws {
        let policy = permissive(confirming: [LitaCoil.make])
        let error = #expect(throws: SafetyDenial.self) {
            try policy.authorize(.writeRegisters(address: 0x0800, values: [1, 0, 1, 1, 36, 0, 0]))
        }
        guard case .blockedPending(let reason, let detail) = try #require(error) else {
            Issue.record("expected blockedPending, got \(String(describing: error))")
            return
        }
        // is closed; the gate is open until a capture shows a corrected
        // mode-2 stage running, which is upload work. The reason says
        // so, and does not blame the vendor's short frame we never send.
        #expect(reason == .curveSlotWrite)
        #expect(detail.contains("not been run on the machine"))
        #expect(!detail.contains("discarded"))
        // A stage record carries no mode, so it is not held to that check.
        #expect(throws: Never.self) {
            try policy.authorize(.writeRegisters(address: 0x0808, values: [8, 0, 45, 2, 0, 0]))
        }
    }

    @Test("0x0057 takes exactly 2, and its neighbours stay undocumented")
    func displayModeTakesOnlyTwo() {
        let policy = permissive(confirming: [LitaCoil.make])
        #expect(throws: SafetyDenial.valueOutOfRange(address: 0x0057, value: 1, allowed: 2...2)) {
            try policy.authorize(.writeRegister(address: 0x0057, value: 1))
        }
        #expect(throws: SafetyDenial.addressUndocumented(0x0058)) {
            try policy.authorize(.writeRegister(address: 0x0058, value: 2))
        }
    }

    @Test("A block write that runs past slot 1's end is not an upload")
    func uploadMustStayInsideSlotOne() throws {
        let policy = permissive(confirming: [LitaCoil.make])
        let last = LitaRegister.curveSegmentBases[0] + UInt16(LitaRegister.curveSegmentRegisterCount) - 1
        #expect(throws: Never.self) {
            try policy.authorize(.writeRegisters(address: last, values: [0]))
        }
        #expect(throws: SafetyDenial.blockedPending(
            reason: .curveSlotWrite, detail: "a curve write must lie wholly inside slot 1")) {
            try policy.authorize(.writeRegisters(address: last, values: [0, 0]))
        }
    }

    @Test("Every header and stage write the  encoder produces for slots 2–4 is refused")
    func encodedCurveIsRefusedOpByOp() throws {
        // Slots 2–4 are the user's stored shortcut-key recipes. The vendor never
        // writes them to start a shot, so neither do we: take a real encoded
        // recipe for key 2, convert each FC10, and check the gate refuses every
        // one naming the curve-upload work even with the START confirmed.
        let recipe = SlotRecipe(
            slot: .key2, mode: .constantPressure, water: 36, flow: 4,
            stages: [BrewStage(time: 8, bar: 3, flow: 4.5, awaitTime: 2)])
        let policy = permissive(confirming: [LitaCoil.make])

        var refusals = 0
        for case .writeRegisters(let address, _, let values) in try BrewCurveEncoder.encode(recipe) {
            let error = #expect(throws: SafetyDenial.self) {
                try policy.authorize(.writeRegisters(address: address, values: values))
            }
            guard case .blockedPending(let reason, _) = try #require(error) else {
                Issue.record("expected blockedPending at \(address)")
                continue
            }
            #expect(reason == .curveSlotWrite)
            refusals += 1
        }
        // Header plus one stage. If the encoder ever stops emitting FC10s this
        // test would pass vacuously, so the count is asserted too.
        #expect(refusals == 2)
    }

    @Test("A write inside a curve slot is refused by name, not as an unknown range")
    func curveSlotInteriorIsRecognised() throws {
        // Stage records live at base + 8 + 9·i, not at the base. Matching only
        // the four bases still refused them — via the default-deny fall-through
        // — but reported "no confirmed safe range", which reads like a gap
        // someone should fill in rather than a decision we made on purpose.
        let interior = LitaRegister.curveSegmentBases[3] + 8
        let error = #expect(throws: SafetyDenial.self) {
            try permissive().authorize(.writeRegisters(address: interior, values: [1, 2, 3]))
        }
        guard case .blockedPending(let reason, _) = try #require(error) else {
            Issue.record("expected blockedPending, got \(String(describing: error))")
            return
        }
        #expect(reason == .curveSlotWrite)

        // And the register just past the last slot is *not* swallowed by the
        // widened range — the span is exactly 167, not "everything above 0x0800".
        let past = LitaRegister.curveSegmentBases[3] + UInt16(LitaRegister.curveSegmentRegisterCount)
        #expect(!SafetyPolicy.isInsideCurveSlot(past))
        #expect(SafetyPolicy.isInsideCurveSlot(past - 1))
    }

    @Test("A block write to anywhere else is refused for want of a known range")
    func blockWritesRefused() {
        #expect(throws: SafetyDenial.safeRangeUnknown(0x0300)) {
            try permissive().authorize(.writeRegisters(address: 0x0300, values: [1, 2, 3]))
        }
    }

    // MARK: Shape

    @Test("Reads are never gated, whatever the policy")
    func readsAlwaysPass() {
        for policy in [SafetyPolicy.readOnly, permissive()] {
            #expect(throws: Never.self) {
                try policy.authorize(.readRegisters(address: 0xFFFF, quantity: 1))
            }
            #expect(throws: Never.self) {
                try policy.authorize(.readCoils(address: 0xFFFF, quantity: 1))
            }
        }
    }

    @Test("Every write operation is classified as a write")
    func writeClassification() {
        let writes: [LitaOperation] = [
            .writeCoil(address: 0, on: true),
            .writeRegister(address: 0, value: 0),
            .writeRegisters(address: 0, values: []),
        ]
        // A new case defaulting to "not a write" would slip past the gate
        // entirely, so this pins the classification.
        let allAreWrites = writes.allSatisfy(\.isWrite)
        #expect(allAreWrites)
        #expect(!LitaOperation.readCoils(address: 0, quantity: 1).isWrite)
        #expect(!LitaOperation.readRegisters(address: 0, quantity: 1).isWrite)
    }
}
