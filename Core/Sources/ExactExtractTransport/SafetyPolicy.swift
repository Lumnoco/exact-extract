import ExactExtractCore
import Foundation

/// Why a write was refused.
/// Why a write is blocked pending an open question, so a caller can tell one
/// refusal from another without matching on text.
public enum BlockReason: String, Sendable, Equatable, Hashable {
    /// The 0x0183 settings block and the 0x0000 qty-37 block: offsets and
    /// scaling are unresolved. The settings-block decode.
    case settingsBlock
    /// Machine settings go out as a one-register FC10, the only shape the
    /// vendor app was seen to use. The temperature-settings work.
    case settingLimits
    /// Curve uploads: variable-pressure curves, slots 2-4, and uploads during
    /// a shot are refused. The curve-upload work.
    case curveSlotWrite
    /// Free mode: no setup during a shot, one half of the setpoint is 0, and
    /// the setpoint only goes to a run in progress. The free-mode work.
    case freeModeRun
    /// A stop went out moments ago, so a second press would restart the shot.
    case stopInFlight
}

public enum SafetyDenial: Error, Sendable, Equatable, Hashable {
    /// Control writes are switched off. This is the default.
    case controlDisabled
    /// The address is not in the confirmed map, so we do not know what it does.
    case addressUndocumented(UInt16)
    /// The address is known but its safe range is not.
    case safeRangeUnknown(UInt16)
    /// Known address, known range, value outside it.
    case valueOutOfRange(address: UInt16, value: UInt16, allowed: ClosedRange<UInt16>)
    /// Blocked pending a specific open question.
    case blockedPending(reason: BlockReason, detail: String)
    /// The command is known, and known to be destructive or irreversible.
    /// Never permitted by this client at any policy setting.
    case permanentlyBlocked(reason: String)
    /// The operation drives heat, pressure or water and needs explicit per-action
    /// confirmation that has not been given.
    case confirmationRequired(String)
    /// A bare `ON` to a coil that only takes a press: send ``LitaOperation/pressCoil(address:)``
    /// instead. The same answer at every policy setting.
    case pressRequired(address: UInt16, action: String)
    /// The machine's firmware release has not been read on this link, so
    /// nobody can say whether our writes were tested against it.
    case firmwareUnread
    /// The machine runs a release no write of ours was tested against
    ///.
    case firmwareUntested(FirmwareBuild)
}

/// How dangerous an operation is.
public enum WriteRisk: Sendable, Equatable, Hashable {
    /// Reads. Always permitted — you cannot scald anyone by asking a question.
    case readOnly
    /// Changes state but is trivially undone and drives nothing physical.
    case reversible
    /// Drives the pump, a heater, or a valve. Requires explicit confirmation.
    case consequential
}

/// What the app is permitted to write, and what it must refuse.
///
/// ### Default-deny, and why
///
/// The Lita has one or two heated boilers under pressure and mains water
/// (`docs/07`). We have never seen one run. Most of what we know about its
/// registers comes from static analysis of the vendor app, and the settings
/// block is explicitly unresolved — `tests/vectors/settings-0183.json` says of
/// the one offset it did pin down: *"polarity NOT confirmed — do not write from
/// this."*
///
/// So this type refuses by default and permits by exception. An address is
/// writable only if its meaning **and** its safe range are both confirmed. That
/// list is currently very short, and it should be: shipping control built on a
/// guessed range is how someone gets scalded.
///
/// This is a client-side gate, not a substitute for firmware interlocks. It
/// cannot stop the machine doing something unsafe; it can only stop *us*
/// asking.
public struct SafetyPolicy: Sendable, Equatable {

    /// Master switch. Off by default — M1 is a read-only companion, and control
    /// must be turned on deliberately.
    public var allowsControl: Bool

    /// Actions the operator has explicitly confirmed, by address.
    ///
    /// Consequential writes need one of these, and it really is **consumed**:
    /// ``authorizeConsumingConfirmation(_:)`` — the call
    /// ``LitaSession/sendControl(_:vital:coalescingKey:)`` makes — removes the
    /// address as it lets the write through, so one confirmation buys exactly
    /// one start. It was documented that way from the beginning and only became
    /// true at the one-shot-confirmation fix; before that it was a standing permission for the life of
    /// the connection.
    public var confirmedActions: Set<UInt16>

    /// How many times each address's confirmation has been **revoked**.
    ///
    /// A count rather than a flag, because what the re-check needs to know is
    /// not "is there a revocation" but "has one happened *since this command
    /// was submitted*". A flag could be set and cleared inside the window and
    /// the in-flight write would never learn of it.
    ///
    /// Only ever increases within a connection; reset with everything else on
    /// disconnect.
    public private(set) var revocations: [UInt16: Int] = [:]

    /// Withdraw a confirmation the operator granted and has not spent.
    ///
    /// This was missing, an omission rather than a position. Without it, arming an action and walking away strands a live
    /// tick, and a stranded tick authorises a **later, unconfirmed** press —
    /// which is why the hold-to-confirm accessibility fix's assistive path grants and spends in one act
    /// instead of arming.
    ///
    /// ⚠️ Revoking after the confirmation has been spent is **not** a no-op. It
    /// bumps ``revocations``, and an in-flight command that spent that
    /// confirmation is refused at the re-check rather than being let through on
    /// a tick the operator has since withdrawn. Asking for something to not
    /// happen should not depend on beating the queue.
    public mutating func revokeAction(address: UInt16) {
        confirmedActions.remove(address)
        revocations[address, default: 0] += 1
    }

    /// A copy of this policy for the pre-write re-check, with the
    /// confirmation the command already spent handed back — unless it has been
    /// revoked since it was spent.
    ///
    /// Reinstating is the normal case and is not generosity: one confirmation
    /// buys one start, the operator gave it *for this action*, and
    /// demanding it twice would be incoherent. What the re-check is for is the
    /// **standing** evidence — control still on, address still permitted.
    ///
    /// ⚠️ Withholding it is how a revoke reaches a command that is already
    /// queued. `authorize` then finds no confirmation and denies, which is the
    /// same path any unconfirmed action takes — there is no second refusal
    /// rule to keep in step with the first.
    ///
    /// A pure function on purpose: the alternative is testing it through a
    /// queued command surviving a reconnect, and it cannot, because a link
    /// transition resets the gates anyway.
    public func reinstating(_ authorization: CommandAuthorization) -> SafetyPolicy {
        guard let address = authorization.spentConfirmation else { return self }
        guard (revocations[address] ?? 0) == authorization.revocationsAtSubmit else {
            return self
        }
        var copy = self
        copy.confirmedActions.insert(address)
        return copy
    }

    /// What the machine is observed to be doing, and when we last saw its shot
    /// clock move.
    ///
    /// forced this in. The action coils toggle on an edge, so a *press*
    /// is the only command there is: the same frames start a shot and stop one,
    /// and which it means depends entirely on what the machine is already doing.
    /// The gate therefore cannot decide from the operation alone — it has to
    /// know the state.
    ///
    /// Fed from ``MachineReducer``'s shot state, which is report-driven: what
    /// the machine says it is doing, never what we told it to do.
    public var brew = BrewObservation()

    /// The machine's observed brewing state, with a freshness stamp.
    public struct BrewObservation: Sendable, Equatable {
        /// Whether the reducer currently reports a shot running, or a clean,
        /// which it files as no shot but which a press stops like one.
        public var isRunning: Bool = false
        /// When the reported shot clock last *advanced*. Staleness here is what
        /// separates "brewing" from "we think it might still be brewing".
        public var lastAdvancedAt: Date?
        /// The action coils whose run the machine's status coils report as on
        /// (``SafetyPolicy/runningActionCoils(statusCoils:)``), or `nil` before
        /// the first status report. The STOP-on-manual-run fix: the shot clock advances for a
        /// manual run as well as a profiled one, so it cannot say which coil
        /// stops what is running; these can.
        public var runningCoils: Set<UInt16>?

        public init(
            isRunning: Bool = false, lastAdvancedAt: Date? = nil,
            runningCoils: Set<UInt16>? = nil
        ) {
            self.isRunning = isRunning
            self.lastAdvancedAt = lastAdvancedAt
            self.runningCoils = runningCoils
        }
    }

    /// The action coil that stops each run the status block reports as on:
    /// ``LitaCoil/curveRunStatus`` or ``LitaCoil/profiledRunStatus`` →
    /// ``LitaCoil/make``, ``LitaCoil/manualRunStatus`` → ``LitaCoil/manualRun``
    ///, ``LitaCoil/cleanRunStatus`` → ``LitaCoil/cleanB``
    /// (a second press stopped a clean on 2026-09-30),
    /// ``LitaCoil/freeRunStatus`` → ``LitaCoil/freeMode`` (the free-mode work: bit 0 clears
    /// once the run has ended, so a press while it is on is a stop).
    ///
    /// `statusCoils` is indexed from ``LitaCoil/statusBlockA``, both blocks
    /// merged (``MachineState/currentStatusCoils``).
    public static func runningActionCoils(statusCoils: [Bool]) -> Set<UInt16> {
        func isOn(_ status: UInt16) -> Bool {
            let index = Int(status - LitaCoil.statusBlockA)
            return statusCoils.indices.contains(index) && statusCoils[index]
        }
        var running: Set<UInt16> = []
        // Two ways to start a profiled run, two status bits, one stop.
        if isOn(LitaCoil.curveRunStatus) || isOn(LitaCoil.profiledRunStatus) {
            running.insert(LitaCoil.make)
        }
        if isOn(LitaCoil.manualRunStatus) { running.insert(LitaCoil.manualRun) }
        if isOn(LitaCoil.cleanRunStatus) { running.insert(LitaCoil.cleanB) }
        if isOn(LitaCoil.freeRunStatus) { running.insert(LitaCoil.freeMode) }
        return running
    }

    /// Which coil a STOP should press, or `nil` when that cannot be told.
    ///
    /// Before any status report, ``LitaCoil/make``: the pre-the STOP-on-manual-run fix answer, and
    /// the run the app itself starts. After one, exactly one run must be
    /// reported on; none or both means we do not know what is running, and a
    /// guess can press the wrong coil (the STOP-on-manual-run fix: `make` during a manual run
    /// left the pump holding 9 bar), so the caller must say so instead.
    public static func stopCoil(statusCoils: [Bool]?) -> UInt16? {
        guard let statusCoils else { return LitaCoil.make }
        let running = runningActionCoils(statusCoils: statusCoils)
        return running.count == 1 ? running.first : nil
    }

    /// How stale the shot clock may be and still let a press through as a STOP.
    ///
    /// Deliberately short. Letting a press through ungated is safe **only**
    /// while it really is a stop; on an idle machine the identical frames start
    /// a shot. So the ungated path is granted on recent evidence of motion, not
    /// on a `.running` flag that could be minutes stale after the link dropped
    /// mid-shot. Five seconds is several reports at the 2–5 Hz observed rate,
    /// and well inside a shot.
    public static let stopWindow: TimeInterval = 5

    /// Whether the shot clock is *observably advancing* right now.
    ///
    /// The evidence half of the STOP bypass, and nothing more: it says the
    /// machine is moving, not *what* is moving. Keyed on recent motion rather
    /// than on the `.running` flag, because after a link drop mid-shot that flag
    /// can be minutes stale.
    ///
    /// Not a permission on its own — see ``isStoppingPress(_:at:)``. It was one,
    /// once, and that was the emergency-stop fix: a single global "the machine is moving" check
    /// authorised an ungated press at *any* address, so an emergency stop that
    /// pressed four coils in a row stopped the shot with the first press and
    /// then started a backflush, a clean cycle and free mode with the other
    /// three — all still inside this window, all `vital` so they replayed on
    /// reconnect.
    public func isShotAdvancing(at now: Date = Date()) -> Bool {
        guard brew.isRunning, let advanced = brew.lastAdvancedAt else { return false }
        return now.timeIntervalSince(advanced) <= Self.stopWindow
    }

    /// Whether a press *at this address* right now would be stopping something
    /// rather than starting it.
    ///
    /// Address-scoped, and default-deny like the rest of this type.
    /// Only ``LitaCoil/make`` can be answered `true`, because the shot clock is
    /// the only running signal ``MachineState`` gives us and it belongs to the
    /// shot. For every other actuating coil we have no evidence of motion at
    /// all, so a press there is indistinguishable from a START — and the honest
    /// answer to "would this press be a stop?" is no.
    ///
    /// - Note: What would generalise this is a **per-actuator running signal** —
    ///   a report field saying that *this* coil's mode is currently active, the
    ///   way the shot clock does for the shot. Until the machine gives us one
    ///   (or a capture shows one already in the reports), inventing a proxy for
    ///   it would mean guessing which of two opposite physical effects a press
    ///   is about to have, which is precisely the guess this gate exists to
    ///   refuse.
    ///
    /// supplied that signal for two coils: the status block reports a
    /// profiled run (stopped by ``LitaCoil/make``) and a manual run (stopped by
    /// ``LitaCoil/manualRun``) separately. The cleaning-cycle work added a third, a clean
    /// (stopped by ``LitaCoil/cleanB``), whose clock runs like a shot's. Once a status report has arrived, a
    /// press is a stop only when exactly one run is on and it is this coil's.
    /// Before one, only ``LitaCoil/make``, as before.
    public func isStoppingPress(_ address: UInt16, at now: Date = Date()) -> Bool {
        guard isShotAdvancing(at: now) else { return false }
        // . After a stop press has gone out, "the clock moved under 5 s
        // ago" is no longer evidence the shot is still on: that press has
        // probably already stopped it, and a second press would start a new
        // one. What counts now is the clock moving well after the press, which
        // only happens if the press was lost.
        if let sent = stopPressSentAt {
            guard let advanced = brew.lastAdvancedAt,
                advanced.timeIntervalSince(sent) >= Self.stopLanding
            else { return false }
        }
        guard let running = brew.runningCoils else { return address == LitaCoil.make }
        return running.count == 1 && running.contains(address)
    }

    // MARK: One stop, one press

    /// When a stopping press last went out on the wire.
    ///
    /// Set by ``noteStopPressSent(at:)`` from the session's pre-write re-check,
    /// not at submit: recorded any earlier, the re-check of that same press
    /// would find it and refuse the stop it belongs to.
    public private(set) var stopPressSentAt: Date?

    /// How long after a stop press the clock must still be seen moving before
    /// another press counts as a stop. Every stop on 2026-09-26 froze the clock
    /// within about 0.5 s, and the status cleared within about 1.4 s.
    public static let stopLanding: TimeInterval = 1.5

    /// How long after a stop press any further ``LitaCoil/make`` press is
    /// refused outright, stop or start, unless the clock is seen moving past
    /// ``stopLanding``.
    public static let stopSettle: TimeInterval = 2

    /// Coils whose press starts a shot, so a second press inside
    /// ``stopSettle`` would restart the shot a stop just ended (the double-stop guard,
    /// ).
    static let shotCoils: Set<UInt16> = [LitaCoil.make, LitaCoil.freeMode]

    /// Record that a stopping press is going out now.
    public mutating func noteStopPressSent(at now: Date = Date()) {
        stopPressSentAt = now
        freeRunStartedAt = nil
    }

    /// Whether a stop press went out under ``stopSettle`` ago.
    func isStopSettling(at now: Date = Date()) -> Bool {
        guard let sent = stopPressSentAt else { return false }
        return now.timeIntervalSince(sent) < Self.stopSettle
    }

    /// The firmware release the machine reported on this link, or `nil` until
    /// it has.
    ///
    /// Set by ``LitaSession`` when the read lands, and cleared when a new link
    /// comes up. A write is refused unless this is one of
    /// ``FirmwareBuild/testedForControl``, or is a verified stop.
    ///
    /// Firmware alone, not model: the vendor app takes the model from a
    /// product code on its cloud device record and never reads it from the
    /// machine, and no capture shows a register that carries it. So
    /// another Lita on release 215 would pass this gate.
    public var firmware: FirmwareBuild?

    public init(
        allowsControl: Bool = false,
        confirmedActions: Set<UInt16> = [],
        firmware: FirmwareBuild? = nil
    ) {
        self.allowsControl = allowsControl
        self.confirmedActions = confirmedActions
        self.firmware = firmware
    }

    /// A policy that permits nothing but reads. The M1 default.
    public static let readOnly = SafetyPolicy()

    // MARK: The permitted set

    /// Coils whose meaning is confirmed in `docs/04-protocol.md`.
    ///
    /// All four drive something physical, so all four are ``WriteRisk/consequential``
    /// and need per-action confirmation. A coil's "range" is trivially on/off,
    /// which is why these are permissible at all while register writes are not.
    /// All five are `high` confidence in a research note that is not in the public release.
    /// A coil's "range" is trivially on/off, which is why these are permissible
    /// at all while most register writes are not.
    static let knownCoils: [UInt16: String] = [
        LitaCoil.make: "start/stop a shot",
        // Run 04: the app's *manual brew* control drives this coil too.
        // Same physical action, two names in the UI. Named for both so a
        // confirmation prompt cannot tell a user they are about to clean when
        // they are about to brew.
        LitaCoil.manualRun: "manual brew / manual clean (backflush)",
        LitaCoil.cleanB: "automatic clean cycle",
        LitaCoil.scaleTare: "tare the scale",
        LitaCoil.freeMode: "free/manual mode run",
    ]

    /// Coils that do not drive heat, pressure or water on the machine, and so
    /// need no per-action confirmation.
    ///
    /// Only the scale tare qualifies: it zeroes a *scale*. Everything else in
    /// the `0x96, 0x9A, 0x9B, 0x9C, 0x9D` action block moves water.
    static let nonActuatingCoils: Set<UInt16> = [LitaCoil.scaleTare]

    /// Coils refused a bare `ON`. They are only ever driven as a press pair.
    ///
    /// . The rule is "we have only ever seen a press pair here", not
    /// "we have seen a bare `ON` cause harm". Every vendor write to `0x0096` in
    /// the Run 04/04b and 2026-09-22 C2 captures was an `ON`/`OFF` pair,
    /// for starts and stops alike (`LITA-0096-STOP-INFERRED`, hardware/OBSERVED,
    /// `edc73ec`). What a lone `ON` does to this coil is still (unverified): the
    /// doc comment on the old level builders called it a button left held down.
    ///
    /// `0x009A` joined in the backflush stop fix: the vendor app writes it as a press pair to
    /// start a manual run and again to stop one (`ios shot pulled.pklg`,
    /// `LITA-MANUAL-FLOW-FIXED`), and our own pair stopped an M-button run on
    /// hardware (journal `T182854Z`). The Backflush button used to send
    /// it a bare `ON`, a shape nobody has seen the vendor use on this coil.
    ///
    /// `0x009B` joined in the cleaning-cycle work. The vendor app has started a clean with a
    /// bare `ON` (`LITA-009B-CLEAN-START-BARE`, 2026-09-22) and with a pair
    /// (2026-09-30), and stopped one with a pair; only the pair has been seen
    /// both to start and to stop a clean, so it is the one shape we send.
    ///
    /// `0x009D` joined in the free-mode work: the vendor app starts and stops free mode
    /// with press pairs (`LITA-FREE-MODE-SEQUENCE`).
    ///
    /// A bare `OFF` stays permitted. It drives nothing (Run 04), and it is the
    /// release that frees a coil some other client left held.
    static let pressOnlyCoils: Set<UInt16> = [
        LitaCoil.make, LitaCoil.manualRun, LitaCoil.cleanB, LitaCoil.freeMode,
    ]

    /// Registers with a confirmed meaning *and* a confirmed safe range.
    ///
    /// Deliberately almost empty. Each entry is justified by a verified literal
    /// frame or a `high`-confidence call site in
    /// a research note that is not in the public release. Anything less than that
    /// does not belong here.
    ///
    /// `0x057C` is deliberately absent. It is the telemetry block for
    /// reads, but a write of 1 is the engineering page's detection latch: it
    /// drives actuators 0–7 to match coils 100–107, then clears itself
    /// (`LITA-057C-DETECTION-LATCH`, `LITA-057C-LATCH-CLEARS`). The
    /// machine answers polls without it (`LITA-TELEMETRY-WITHOUT-057C`), so
    /// nothing here needs it, and with coils 100–109 outside ``knownCoils``
    /// there is no value of it we can call safe.
    static let knownRegisterRanges: [UInt16: ClosedRange<UInt16>] = [
        // Free-mode priority, 0 pressure / 1 flow. Literals
        // `010605B30001B921` / `010605B3000078E1` — both frames verified, so
        // both values are known good.
        LitaRegister.freeModePriority: 0...1,
        // Curve/profile mode select. Literal `0106000F0004B80A` confirms value
        // 4 (free); 0...3 are the four curve modes in §1d.
        LitaRegister.freeModeParam: 0...4,
        // Hot water on/off: both values seen from the vendor app and echoed
        // (LITA-HOT-WATER-065F).
        LitaRegister.hotWaterToggle: 0...1,
    ]

    /// Settings inside ``LitaRegister/mainBlock``, each permitted only as a
    /// one-register FC10: the one shape the vendor app was seen to use for
    /// them (a research note that is not in the public release).
    ///
    /// Each range is the vendor app's own bound, read from its stepper
    /// (`VENDOR-TEMP-SETPOINT-LIMITS`, `VENDOR-CLEAN-PARAMS-LIMITS`).
    /// That is static evidence and the only bound we have: neither end has been
    /// set on hardware. Public so the app's steppers use these bounds and no
    /// copy of them. The rest of the block is the machine's build descriptor
    /// and a wrong write there fails silently, so it stays refused.
    public static let mainBlockSettingRanges: [UInt16: ClosedRange<UInt16>] = [
        // 1–60 s in the vendor's stepper, stored in 0.1 s.
        LitaRegister.cleanTime: 10...600,
        LitaRegister.cleanStandingTime: 10...600,
        LitaRegister.cleanCount: 1...5,
        // Whole °C. The floor is the stepper's 0 °C; a low setpoint only
        // leaves the boiler cold.
        LitaRegister.steamSetpoint: 0...140,
        LitaRegister.brewSetpoint: 0...110,
    ]

    /// Registers that move water or heat, or change how a shot runs, and so
    /// need per-action confirmation even though their range is known.
    ///
    /// The setpoints drive the heaters. The clean settings do not: they only
    /// shape a clean that its own press has to start.
    static let actuatingRegisters: Set<UInt16> = [
        LitaRegister.freeModePriority,
        LitaRegister.freeModeParam,
        LitaRegister.hotWaterToggle,
        LitaRegister.steamSetpoint,
        LitaRegister.brewSetpoint,
    ]

    /// Actuating registers where writing 0 is a verified *stop*, and so, like
    /// a stop anywhere, is never gated.
    ///
    /// this used to be assumed for every actuating register, and it
    /// was false for two of the three. `0x05B3 ← 0` is pressure priority and
    /// `0x000F ← 0` is curve mode 0; neither stops anything. A STOP built on
    /// either would silently not stop, the failure the edge-triggered STOP fix was about. Only hot
    /// water has a call site showing 0 is off (`data = isWatering ? 0 : 1`),
    /// and the vendor app was seen stopping a cycle with it.
    static let zeroIsOffRegisters: Set<UInt16> = [LitaRegister.hotWaterToggle]

    /// Commands this client will never send, whatever the policy says.
    ///
    /// These are not gaps in our knowledge — we know exactly what they do, and
    /// that is why they are here. `docs/07` rule 6: document destructive
    /// sequences and do not ship them. There is no flag to turn these on,
    /// deliberately: an "advanced" toggle is a thing people flip.
    static let permanentlyBlocked: [UInt16: String] = [
        LitaRegister.factoryRecovery:
            "factory recovery — irreversible reset of the machine's configuration",
        LitaRegister.eraseFactorySettings:
            "erase factory settings — irreversible",
        LitaRegister.saveFactorySettings:
            "save factory settings — overwrites the machine's factory baseline, irreversible",
        LitaRegister.otaEntryReboot:
            "OTA entry — reboots the machine into its bootloader. The write echoes "
                + "like any other FC06 and the machine goes away a moment later; "
                + "mid-shot it would stop the shot by killing the machine",
    ]

    /// Addresses blocked on a specific unresolved question, with the reason.
    ///
    /// Distinguished from "unknown" so the refusal can say *why* and carry a
    /// reason, rather than looking like a gap someone should fill in by guessing.
    static let blocked: [UInt16: (reason: BlockReason, detail: String)] = [
        LitaRegister.settingsBlock: (
            .settingsBlock,
            "0x0183 offsets are unresolved and boolean polarity is unverified; "
                + "tests/vectors/settings-0183.json says do not write from this map"
        ),
        LitaRegister.mainBlock: (
            .settingsBlock,
            "the 0x0000 qty-37 sibling block holds most named parameters but its "
                + "per-field offsets and scaling are unconfirmed"
        ),
    ]

    // MARK: Evaluation

    /// Authorise `operation` and spend the per-action confirmation that let it
    /// through.
    ///
    /// One confirmation, one start. The alternative — a confirmation that stands
    /// for the life of the connection — means the second call to a coil the
    /// operator confirmed once, from any code path that forgot to ask again, is
    /// silently permitted. For a coil that starts a shot that is not a gate.
    ///
    /// Nothing is spent by a *stop*: ``authorize(_:)`` returns before the
    /// confirmation check for a coil written `off` or a register written `0`,
    /// so stopping never needed a confirmation and cannot burn one. That is
    /// what makes one-shot affordable here — the operator is never asked to
    /// re-confirm in order to stop something.
    public mutating func authorizeConsumingConfirmation(
        _ operation: LitaOperation
    ) throws -> LitaOperation {
        let authorized = try authorize(operation)
        // A press that went through as a STOP relied on no confirmation, so it
        // must not burn one — otherwise stopping a shot would silently consume
        // the tick the operator gave for starting the next, and they would be
        // asked again for a reason they cannot see.
        //
        // Scoped to the address for the same reason the bypass is.
        // Unscoped, it would refund *any* press made while a shot was
        // advancing: a confirmed START of the clean cycle during a shot would
        // spend nothing, and the tick would stay on the books to authorise a
        // second clean cycle nobody asked for.
        if case .pressCoil(let address) = authorized, isStoppingPress(address) {
            return authorized
        }
        if let address = Self.confirmationSpent(by: authorized) {
            confirmedActions.remove(address)
        }
        return authorized
    }

    /// The address whose confirmation `operation` spends, if any.
    ///
    /// Only a write in the *starting* direction spends one. An `off`/zero write
    /// is never gated, and a non-actuating coil (the scale tare) never needed a
    /// confirmation, so neither has anything to spend.
    private static func confirmationSpent(by operation: LitaOperation) -> UInt16? {
        switch operation {
        case .writeCoil(let address, let on):
            guard on, !nonActuatingCoils.contains(address) else { return nil }
            return address
        case .pressCoil(let address):
            // A START press spends the confirmation. The STOP case never reaches
            // here — `authorizeConsumingConfirmation` returns early for it,
            // because this function is static and cannot see the machine state
            // that distinguishes the two.
            guard !nonActuatingCoils.contains(address) else { return nil }
            return address
        case .writeRegister(let address, let value):
            // Only a verified stop is free; any other 0 was confirmed like any
            // other value.
            guard !isStop(address: address, value: value),
                actuatingRegisters.contains(address)
            else { return nil }
            return address
        case .writeRegisters(let address, let values):
            // A setting written the vendor's way, one register per FC10. Curve
            // uploads are longer and spend nothing: their press does.
            guard values.count == 1, actuatingRegisters.contains(address) else { return nil }
            return address
        default:
            return nil
        }
    }

    /// Decide whether `operation` may be sent, **without** spending anything.
    ///
    /// This is the hypothetical: "would the gate refuse this?" The curve editor
    /// asks it to show the user why upload is locked. Actually sending goes
    /// through ``authorizeConsumingConfirmation(_:)``, which spends the
    /// confirmation it just relied on.
    ///
    /// The checks above the control switch run first and in order: each is
    /// either always safe or refused the same way in every state. Below the
    /// switch, each kind of write has its own helper.
    ///
    /// - Returns: the value to write (clamped where a range applies), or throws
    ///   a ``SafetyDenial`` explaining the refusal.
    public func authorize(_ operation: LitaOperation) throws -> LitaOperation {
        // Reads are always fine, control or not. Refusing to let someone read
        // the boiler temperature because they have not ticked a box would make
        // the gate actively unsafe.
        guard operation.isWrite else { return operation }

        // the vendor's accessory-list query, byte for byte, and nothing
        // else on the FF55 channel. The owner approved exactly this frame
        // (2026-09-26). It asks the module which accessories are linked and
        // drives nothing, so it sits above the control switch: a read-only
        // session needs to know whether the Bookoo is there.
        if Self.isAccessoryListQuery(operation) { return operation }

        // Blocked FF55 provisioning sub-codes are refused here, above the
        // control switch, so the refusal is the *same* in
        // every state. Below the guards a locked policy would report
        // "control is switched off" — a correct refusal for the wrong reason,
        // and one that only reveals the real answer once someone unlocks
        // control. "No override" has to mean the answer never changes.
        if case .ff55(let frame) = operation,
            let reason = Self.blockedFF55Commands[frame.command]
        {
            throw SafetyDenial.permanentlyBlocked(reason: reason)
        }

        // A bare `ON` to a press-only coil is refused here too, above the
        // control switch, for the reason the FF55 safety model gives: the answer must not change
        // with the policy state. Below the guards a locked policy would say
        // "control is switched off", and unlocking it would turn the refusal
        // into a confirmation prompt for a write that should never go out
        //.
        if case .writeCoil(let address, true) = operation,
            Self.pressOnlyCoils.contains(address)
        {
            throw SafetyDenial.pressRequired(
                address: address, action: Self.knownCoils[address] ?? "press the coil")
        }

        // ── The STOP bypass ──────────────────────────────────────────────────
        //
        // A press while the machine is *observably* brewing is a STOP, and a
        // STOP that can be refused is not a STOP. Ungated.
        //
        // This is the whole reason the gate needs machine state. The
        // action coils are edge-triggered: `0000` alone does nothing at all, and
        // the real stop is the same press that starts a shot. Only the machine's
        // state tells the two apart.
        //
        // Granted on *recent evidence of motion*, not on the `.running` flag:
        // after a link drop mid-shot that flag can be minutes stale, and sending
        // an ungated press to a machine that has since finished would start a
        // shot in the name of stopping one.
        //
        // **Above the control switch, deliberately**. Below it, the
        // bypass is unreachable in the exact situation it exists for: a shot
        // started at the machine's own button and joined by a fresh app session
        // got a STOP that was refused and did nothing. Nothing about an
        // unconfirmed start makes it safer to leave a shot running.
        //
        // Hoisting is safe for one reason only, and it is the same reason the
        // bypass exists: the condition is an observably advancing shot clock, so
        // it can only ever be true when a press *stops* something. It cannot
        // start anything, which is what makes it sound to grant ahead of every
        // other check. ``isStoppingPress(_:)`` is address-scoped and
        // answers `true` for `LitaCoil.make` alone — refusal is the default for
        // every other address, at any machine state.
        if case .pressCoil(let address) = operation, isStoppingPress(address) {
            return operation
        }

        // . A `make` press just after a stop went out, with no sign the
        // stop was lost, is the second of two presses: on hardware it restarted
        // the machine the first had just stopped. A free-mode press is the same
        // edge on a coil that starts a shot too, so it is held back
        // the same way. Refused as a stop in flight,
        // above the control switch for the reason the FF55 safety model gives (the answer must not
        // change with the policy state), and before the confirmation check so a
        // live START tick cannot turn it into a start either.
        //
        // Only while the shot is still called running: that is when a second
        // press would be taken for a stop. Once the reducer has ended the shot
        // (2 s after its clock stops) a press is plainly a START, gated by its
        // own confirmation below. Refusing that too held back a confirmed
        // start, intermittently, in `ShotEndPathTests`.
        if case .pressCoil(let address) = operation, Self.shotCoils.contains(address),
            brew.isRunning, isStopSettling()
        {
            throw SafetyDenial.blockedPending(
                reason: .stopInFlight,
                detail: "a stop went out under 2 s ago; pressing again would restart the machine")
        }

        // No per-connection checklist (owner): ticks on every
        // connection train a tap-through, and what they guarded is held
        // elsewhere — the hold-to-confirm per action, this control switch, the
        // allowlist, the Bookoo gate for weight shots, and the
        // link-epoch re-check in `LitaSession.reauthorize`.
        guard allowsControl else { throw SafetyDenial.controlDisabled }

        // . Every write below was tested on one machine, release 215,
        // so on any other release, or before the release is read, nothing is
        // written. Stops are exempt, the owner's call: the STOP bypass above
        // only fires on a shot clock seen advancing, and a verified stop
        // only turns something off, so neither can start anything.
        // No override, also the owner's call. Below the control switch
        // because the app runs with control on; with it off,
        // "control is switched off" is still true, and opening it reveals
        // this refusal, never a grant.
        if !Self.isVerifiedStop(operation) {
            guard let firmware else { throw SafetyDenial.firmwareUnread }
            guard firmware.isTestedForControl else {
                throw SafetyDenial.firmwareUntested(firmware)
            }
        }

        switch operation {
        case .pressCoil(let address):
            return try authorizePress(operation, address: address)

        case .writeCoil(let address, let on):
            return try authorizeCoilWrite(operation, address: address, on: on)

        case .writeRegister(let address, let value):
            return try authorizeRegisterWrite(operation, address: address, value: value)

        case .writeRegisters(let address, let values):
            return try authorizeRegistersWrite(operation, address: address, values: values)

        case .ff55(let frame):
            return try authorizeFF55(frame)

        case .readRegisters, .readCoils:
            return operation
        }
    }

    /// A press that reached the control switch: a START, since the STOP
    /// bypass in ``authorize(_:)`` declined it.
    private func authorizePress(
        _ operation: LitaOperation, address: UInt16
    ) throws -> LitaOperation {
        guard let description = Self.knownCoils[address] else {
            throw SafetyDenial.addressUndocumented(address)
        }
        guard !Self.nonActuatingCoils.contains(address) else { return operation }
        // The bypass declined this press: either the machine is not observably
        // brewing, or the address is not `LitaCoil.make`. Both are STARTs as far
        // as we can tell, and a START needs a confirmation.
        guard !confirmedActions.contains(address) else { return operation }
        throw SafetyDenial.confirmationRequired(description)
    }

    /// A held coil write that reached the control switch.
    private func authorizeCoilWrite(
        _ operation: LitaOperation, address: UInt16, on: Bool
    ) throws -> LitaOperation {
        guard let description = Self.knownCoils[address] else {
            throw SafetyDenial.addressUndocumented(address)
        }
        // Turning a known actuating coil *off* is always permitted. The
        // gate exists to stop things being started by accident; making
        // someone confirm a STOP while the pump is running would be exactly
        // backwards, and an always-visible STOP that could refuse is not a
        // STOP. `off` is the safe direction by construction.
        guard on else { return operation }
        guard !Self.nonActuatingCoils.contains(address),
            !confirmedActions.contains(address)
        else { return operation }
        throw SafetyDenial.confirmationRequired(description)
    }

    /// A single-register write that reached the control switch: the upload
    /// display-mode step, or a known register within its verified range.
    private func authorizeRegisterWrite(
        _ operation: LitaOperation, address: UInt16, value: UInt16
    ) throws -> LitaOperation {
        if let reason = Self.permanentlyBlocked[address] {
            throw SafetyDenial.permanentlyBlocked(reason: reason)
        }
        if address == Self.uploadDisplayMode.address {
            guard value == Self.uploadDisplayMode.value else {
                throw SafetyDenial.valueOutOfRange(
                    address: address, value: value,
                    allowed: Self.uploadDisplayMode.value...Self.uploadDisplayMode.value)
            }
            return try authorizeUploadStep(operation)
        }
        if Self.mainBlockSettingRanges[address] != nil {
            throw SafetyDenial.blockedPending(
                reason: .settingLimits,
                detail: "machine settings go out as a one-register FC10, the only shape "
                    + "the vendor app was seen to use for them")
        }
        if let block = Self.blocked[address] {
            throw SafetyDenial.blockedPending(reason: block.reason, detail: block.detail)
        }
        guard let allowed = Self.knownRegisterRanges[address] else {
            // Two different refusals on purpose: an address we have never
            // seen is a different problem from one we have seen but whose
            // safe values we cannot bound.
            throw Self.isDocumented(address)
                ? SafetyDenial.safeRangeUnknown(address)
                : SafetyDenial.addressUndocumented(address)
        }
        return try authorizeValue(operation, address: address, value: value, allowed: allowed)
    }

    /// A value for a register whose range is known: in range, and confirmed
    /// if the register actuates.
    private func authorizeValue(
        _ operation: LitaOperation, address: UInt16, value: UInt16,
        allowed: ClosedRange<UInt16>
    ) throws -> LitaOperation {
        guard allowed.contains(value) else {
            throw SafetyDenial.valueOutOfRange(
                address: address, value: value, allowed: allowed)
        }
        // . A free-mode START's set-up writes ride on its press's
        // confirmation, as a curve upload rides on `make`'s, and do not spend
        // it: one hold, one run.
        if Self.freeRunStartSteps[address]?.contains(value) == true,
            confirmedActions.contains(LitaCoil.freeMode),
            !confirmedActions.contains(address)
        {
            if isShotAdvancing() {
                throw SafetyDenial.blockedPending(
                    reason: .freeModeRun,
                    detail: "a shot is running; free mode is set up before a start, never during one")
            }
            return operation
        }
        // Same rule as coils: stopping is never gated.
        let needsConfirmation =
            !Self.isStop(address: address, value: value)
            && Self.actuatingRegisters.contains(address)
            && !confirmedActions.contains(address)
        guard !needsConfirmation else {
            throw SafetyDenial.confirmationRequired(Self.actuatingDescription(address))
        }
        return operation
    }

    /// 0 is a stop only where that is verified (``zeroIsOffRegisters``).
    private static func isStop(address: UInt16, value: UInt16) -> Bool {
        value == 0 && zeroIsOffRegisters.contains(address)
    }

    private static func isVerifiedStop(_ operation: LitaOperation) -> Bool {
        guard case .writeRegister(let address, let value) = operation else { return false }
        return isStop(address: address, value: value)
    }

    /// A multi-register write that reached the control switch. The only one
    /// permitted is a curve upload lying wholly inside slot 1.
    private func authorizeRegistersWrite(
        _ operation: LitaOperation, address: UInt16, values: [UInt16]
    ) throws -> LitaOperation {
        if address == LitaRegister.freeModeSetpoint {
            return try authorizeFreeRunSetpoint(operation, values: values)
        }
        // Ahead of `blocked`, which refuses `0x0000` as a whole: clean time is
        // register 0 itself. Exact address and a count of one, so nothing
        // longer can ride in on a permitted start address.
        if values.count == 1, let allowed = Self.mainBlockSettingRanges[address] {
            return try authorizeValue(
                operation, address: address, value: values[0], allowed: allowed)
        }
        if let block = Self.blocked[address] {
            throw SafetyDenial.blockedPending(reason: block.reason, detail: block.detail)
        }
        if Self.isInsideUploadSlot(address: address, count: values.count) {
            // slot 1 is the vendor's scratch slot. It rewrites it
            // before every profiled shot (nine uploads on 2026-09-26, all
            // to 0x0800), so writing it is what starting a chosen shot IS,
            // not an overwrite of something the user stored.
            //
            // Mode 2 is refused here even though our frames cannot be
            // short: the six-register record that fixes the vendor's has run
            // only against the firmware emulation,
            // never on a machine, and every vendor profile captured on
            // 2026-09-22 is mode 1. Lift this when a capture shows a corrected
            // mode-2 stage running. The header is the one write this policy can
            // tell the mode from, and header offset 1 is 1 only for mode 1.
            let modeOffset = Int(Self.uploadSlotBase) + 1 - Int(address)
            if values.indices.contains(modeOffset), values[modeOffset] != 1 {
                throw SafetyDenial.blockedPending(
                    reason: .curveSlotWrite,
                    detail: "a variable-pressure curve has not been run on the machine yet; "
                        + "only constant-pressure curves are uploaded")
            }
            return try authorizeUploadStep(operation)
        }
        if Self.isInsideCurveSlot(address) {
            // Slots 2–4 are the shortcut-key recipes the user keeps on the
            // machine. The vendor never writes them to start a shot, and an
            // FC10 there overwrites one with no undo. A write that starts in
            // slot 1 and runs past its end would spill into the pad after it.
            let spillsOutOfSlotOne = Self.isInsideUploadSlot(address: address, count: 1)
            throw SafetyDenial.blockedPending(
                reason: .curveSlotWrite,
                detail: spillsOutOfSlotOne
                    ? "a curve write must lie wholly inside slot 1"
                    : "only slot 1 is uploaded before a shot; slots 2–4 hold the "
                        + "machine's stored recipes and writing one overwrites it")
        }
        throw SafetyDenial.safeRangeUnknown(address)
    }

    // MARK: Free mode

    /// The two writes that set up a free-mode START (`LITA-FREE-MODE-SEQUENCE`):
    /// `0x000F ← 4`, then `0x05B3 ← priority`. Permitted under the
    /// ``LitaCoil/freeMode`` confirmation alone; see ``authorizeValue``.
    static let freeRunStartSteps: [UInt16: ClosedRange<UInt16>] = [
        LitaRegister.freeModeParam: 4...4,
        LitaRegister.freeModePriority: 0...1,
    ]

    /// How long after our own free-mode start press a setpoint may go out
    /// before a poll has seen the run. The vendor app sends its first, `[0, 0]`,
    /// about 0.6 s after the press with no poll between (2026-09-22 trace), and
    /// the machine runs on whatever setpoint the last session left until one
    /// lands.
    public static let freeRunStartGrace: TimeInterval = 3

    /// When our last free-mode start press went out. Cleared by a stop press.
    public private(set) var freeRunStartedAt: Date?

    /// Record that a free-mode start press went out now.
    public mutating func noteFreeRunStartSent(at now: Date = Date()) {
        freeRunStartedAt = now
    }

    /// Whether a free-mode run is on now, as far as a setpoint is concerned:
    /// reported by ``LitaCoil/freeRunStatus`` with its clock moving, or begun
    /// by our own press under ``freeRunStartGrace`` ago.
    public func isFreeRunLive(at now: Date = Date()) -> Bool {
        if let started = freeRunStartedAt, now.timeIntervalSince(started) < Self.freeRunStartGrace {
            return true
        }
        return isShotAdvancing(at: now) && brew.runningCoils?.contains(LitaCoil.freeMode) == true
    }

    /// The live setpoint, FC10 `[pressure, flow]` to `0x058B`.
    ///
    /// Each half 0…120 (12 bar, 12 ml/s), at least one of them 0 — the vendor
    /// app never sends both, and which half moves is how the priority was
    /// read (`LITA-05B3-PRIORITY`). Only into a run in progress
    /// (``isFreeRunLive(at:)``): what the register does outside free mode is
    /// unknown, and it sits inside the telemetry block. The run's start press
    /// spent its confirmation; the stream rides on that run and asks for none,
    /// as the vendor's slider does.
    private func authorizeFreeRunSetpoint(
        _ operation: LitaOperation, values: [UInt16]
    ) throws -> LitaOperation {
        let address = LitaRegister.freeModeSetpoint
        let allowed = LitaRegister.freeModeSetpointRange
        guard values.count == 2 else { throw SafetyDenial.safeRangeUnknown(address) }
        for (offset, value) in values.enumerated() where !allowed.contains(value) {
            throw SafetyDenial.valueOutOfRange(
                address: address + UInt16(offset), value: value, allowed: allowed)
        }
        guard values.contains(0) else {
            throw SafetyDenial.blockedPending(
                reason: .freeModeRun,
                detail: "free mode drives pressure or flow, not both: one half of the setpoint must be 0")
        }
        guard isFreeRunLive() else {
            throw SafetyDenial.blockedPending(
                reason: .freeModeRun,
                detail: "the setpoint only goes to a free-mode run in progress")
        }
        return operation
    }

    // MARK: FF55

    /// Sub-codes that must never be sent, with no override.
    ///
    /// `FF55.swift` states the stakes plainly: "the provisioning space plausibly
    /// includes factory reset and enter-bootloader, and a wrong guess there is
    /// not recoverable over the air." A bricked BLE module is not a bad shot; it
    /// is the end of the project's only control path.
    ///
    /// Deliberately a blocklist *on top of* an allowlist, not instead of one.
    /// The allowlist is what actually protects us — everything unlisted is
    /// refused — but naming these makes the refusal say *why*, and stops a
    /// future edit from adding one to the allowlist without noticing.
    static let blockedFF55Commands: [UInt8: String] = [
        0x82: "pair/scan — provisioning, and the payload semantics are contested "
            + "between the grinder link-register map and a third-party reading",
        0x87: "disconnect/unpair — provisioning; the grinder link-register map and the third-party "
            + "reading disagree on what the payload even is",
        0x89: "forget/unpair a device — provisioning, unverified, not reversible "
            + "from here",
    ]

    /// FF55 is **default-deny with an empty allowlist**.
    ///
    /// Nothing is permitted yet, and that is the correct state: not one FF55
    /// write has been sent to a real machine, the sub-code table comes from
    /// static analysis plus one passive capture, and Run 00 already falsified
    /// two documented claims about this channel (`0x9A` fires on connect, not on
    /// Modbus activity; `0x83` is inbound, not a host request). A channel we
    /// have only ever listened to does not get a write path because it would be
    /// convenient.
    ///
    /// When grind size and RPM (`0x20`) are ready to be driven, add them here
    /// with their evidence, the same way ``knownRegisterRanges`` carries its.
    func authorizeFF55(_ frame: FF55.Frame) throws -> LitaOperation {
        // The blocked-sub-code check runs at the top of `authorize`, above the
        // control switch, so it is not repeated here.
        guard allowsControl else { throw SafetyDenial.controlDisabled }
        // . The Milo's Linked grind, exactly the shape the vendor sent
        // three times in the 2026-09-27 capture, both values in range. Owner-
        // approved that day. It moves the burrs, so it sits below the control
        // switch, not above it like the accessory-list query.
        if FF55.isMiloLinkedGrind(frame) { return .ff55(frame) }
        // Every other FF55 write lands here. Phrased as "undocumented" rather
        // than "blocked" because the two mean different things to a reader:
        // blocked is a decision, this is an absence of evidence.
        throw SafetyDenial.addressUndocumented(UInt16(frame.command))
    }

    private static func actuatingDescription(_ address: UInt16) -> String {
        switch address {
        case LitaRegister.hotWaterToggle: "run hot water"
        case LitaRegister.freeModePriority: "change free-mode pressure/flow priority"
        case LitaRegister.freeModeParam: "change the curve/profile mode"
        case LitaRegister.steamSetpoint: "change the steam temperature"
        case LitaRegister.brewSetpoint: "change the brew temperature"
        default: "write to register \(address)"
        }
    }

    /// The vendor's accessory-list query, byte for byte.
    static func isAccessoryListQuery(_ operation: LitaOperation) -> Bool {
        guard case .ff55(let frame) = operation else { return false }
        return frame == FF55.accessoryListQuery
    }

    /// Whether an address falls anywhere inside one of the four curve slots.
    ///
    /// The base addresses alone are not enough. A recipe's header goes to the
    /// base, but every stage record goes to `base + 8 + 9·i` — so a check
    /// against the four bases would refuse the header for the wrong reason and
    /// refuse each stage as merely "range unknown". Both are refusals, so this is not a
    /// hole; it is a *reason* that would be wrong, on the one gate whose whole
    /// job is to say why. So this covers the full 167-register span.
    static func isInsideCurveSlot(_ address: UInt16) -> Bool {
        LitaRegister.curveSegmentBases.contains { base in
            address >= base && address < base + UInt16(LitaRegister.curveSegmentRegisterCount)
        }
    }

    // MARK: Curve upload

    /// The one slot a curve may be uploaded to: slot 1, where every vendor
    /// upload on 2026-09-26 went.
    static let uploadSlotBase: UInt16 = LitaRegister.curveSegmentBases[0]

    /// `FC06 0x0057 ← 2`, sent between the upload and the press in every
    /// captured vendor start (`010600570002b9db`, nine times). Exactly this
    /// value: 2 is the only one ever seen on the wire.
    static let uploadDisplayMode = (
        address: BrewCurveLayout.displayModeRegisterBase,
        value: BrewCurveLayout.slotDisplayModeValue
    )

    /// Whether a block write lies wholly inside slot 1.
    static func isInsideUploadSlot(address: UInt16, count: Int) -> Bool {
        let end = Int(uploadSlotBase) + LitaRegister.curveSegmentRegisterCount
        return count > 0 && address >= uploadSlotBase && Int(address) + count <= end
    }

    /// The gate for every write that prepares a START: the slot-1 upload and
    /// `0x0057 ← 2`.
    ///
    /// Reached only below the control switch. It asks for the
    /// START's own confirmation and does **not** spend it (``confirmationSpent``
    /// returns nil for both writes), so the press that follows spends it: one
    /// confirmation still buys one shot, upload included.
    ///
    /// Refused while a shot is advancing. The press after an upload would then
    /// be taken as a STOP, and the curve would have gone out for nothing.
    private func authorizeUploadStep(_ operation: LitaOperation) throws -> LitaOperation {
        if isShotAdvancing() {
            throw SafetyDenial.blockedPending(
                reason: .curveSlotWrite,
                detail: "a shot is running; a curve is uploaded before a start, never during one")
        }
        guard confirmedActions.contains(LitaCoil.make) else {
            throw SafetyDenial.confirmationRequired(Self.knownCoils[LitaCoil.make] ?? "start a shot")
        }
        return operation
    }

    /// Whether an address appears anywhere in the confirmed map, regardless of
    /// whether we know its safe range.
    private static func isDocumented(_ address: UInt16) -> Bool {
        address == LitaRegister.telemetryBlock
            || address == LitaRegister.firmwareVersion
            || address == LitaRegister.freeModePriority
            || address == LitaRegister.freeModeParam
            || address == LitaRegister.freeModeBlock
            || address == LitaRegister.freeModeSetpoint
            || isInsideCurveSlot(address)
            || address == LitaRegister.hotWaterToggle
    }
}
