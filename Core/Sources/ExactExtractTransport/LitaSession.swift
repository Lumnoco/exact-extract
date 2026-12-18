import ExactExtractCore
import Foundation
import OSLog

/// The whole M1 stack, assembled: a link, a Modbus client, a report-driven
/// state machine, a command queue and a write throttle, behind one event stream.
///
/// This is what app code holds. It never sees a frame, never sees a
/// `CBPeripheral`, and — because ``PeripheralLink`` is the seam underneath —
/// cannot tell a real machine from ``SimulatedLitaPeripheral``.
///
/// ### How a report gets in
///
/// Every inbound frame lands on the link's notification stream, including the
/// replies to our own polls: the machine has no separate read channel, it
/// answers by notifying. So there is exactly one telemetry path — the session
/// sniffs the notification stream — rather than one path for unsolicited
/// reports and another for poll results. A polled read and a self-initiated
/// report are literally the same bytes, and treating them the same way is both
/// simpler and more honest.
///
/// Frames that are valid Modbus but not telemetry are ignored here: they are
/// replies to queued commands, and ``CommandQueue`` delivers them to whoever
/// asked. Only bytes that decode as nothing at all become
/// ``MachineEvent/frameUndecodable(_:)``.
///
/// ### Reconnection
///
/// The session subscribes to `link.notifications()` exactly **once**, in
/// ``start()``. A link that ends its byte stream on a disconnect therefore
/// leaves the session permanently deaf after a reconnect, so anything that
/// intends to survive a drop must be wrapped in ``ReconnectingLink``, which
/// makes the stream durable. The session's own share of the work is re-sending
/// the settings the machine forgot — see ``handle(linkState:)``.
public actor LitaSession {

    // MARK: Configuration

    /// The scaling flags the telemetry decoder runs with.
    ///
    /// - Warning: three of the four are not readable over BLE (see
    ///   ``TelemetryFlags``). Getting them wrong is a silent 10× error in time
    ///   and flow, so they are settable — a capture may well change
    ///   what we believe here.
    public var telemetryFlags: TelemetryFlags

    /// How long without a report before ``MachineState/isReportingLive`` drops.
    public var reportStaleAfter: TimeInterval

    /// What this session is permitted to write: the gate.
    ///
    /// Defaults to ``SafetyPolicy/readOnly``: nothing but reads and the
    /// telemetry enabler. Control has to be switched on deliberately, with
    /// ``enableControl(_:)``, before any command that drives the machine is
    /// accepted, and each start is confirmed by its own hold.
    ///
    /// Readable anywhere — the UI mirrors it to explain *why* a control is
    /// locked — but settable only from inside the session. If callers
    /// could set `allowsControl` or insert into `confirmedActions` themselves,
    /// ``enableControl(_:)`` and ``confirmAction(address:)`` would be advisory
    /// rather than mandatory. A gate anyone can open from the outside is a
    /// comment.
    public private(set) var safety: SafetyPolicy = .readOnly

    // MARK: Collaborators

    // `internal`, not `public`. Each of these reaches the machine
    // without passing `SafetyPolicy` — `client.writeCoil` says in its own doc
    // that it applies no clamping or interlocks, `commands.submit` goes
    // straight into the queue, and `link.write` puts arbitrary bytes on the
    // wire. The app honoured the "everything goes through `sendControl`" rule
    // by discipline; it now honours it by construction, which matters because
    // the FF55 and grinder work is about to add more call sites than the app
    // currently has.
    //
    // Still reachable from the test target through `@testable import`, which is
    // the point: tests need to drive the layers directly, production code does
    // not.
    let link: any PeripheralLink
    let client: LitaClient
    let commands: CommandQueue

    /// The frame journal, if one was attached.
    ///
    /// Shared with ``client`` so one export covers both the request/reply path
    /// and the frames the session sees on its own subscription. Optional, and
    /// never load-bearing: with no journal the session behaves exactly as it
    /// did before one existed.
    public private(set) var journal: FrameJournal?

    /// Attach a journal to this session and its client.
    ///
    /// An explicit `async` setter rather than a `didSet` that spawns a `Task`:
    /// the `didSet` version returned before the client had been told, so a
    /// caller that attached a journal and immediately connected could miss the
    /// first frames — which are exactly the ones worth having on first contact.
    /// Awaiting here means that when this returns, both sides are recording.
    public func attach(journal: FrameJournal?) async {
        self.journal = journal
        await client.setJournal(journal)
    }

    private let events_ = EventBroadcaster<MachineEvent>()
    private var machineState = MachineState()
    private var tasks: [Task<Void, Never>] = []
    private var pollTask: Task<Void, Never>?

    /// What ``startPolling(every:includeStatusCoils:)`` waits on between rounds.
    /// A test hands in a clock it steps by hand, so a round happens when the
    /// test says so instead of when the wall clock does.
    private let pollClock: any Clock<Duration>
    private var rateLimiter: WriteRateLimiter!

    /// When the accessory list was last asked for, and how often to ask again
    /// while polling.
    private var lastAccessoryQueryAt: Date?
    private let accessoryRequeryInterval: TimeInterval

    /// Set on every connect, spent by the next poll: re-read what a shot is
    /// filed with. See ``pollOnce(includeStatusCoils:)``.
    private var configurationReadPending = false

    /// Bumped each time the link leaves `.ready`; see ``CommandAuthorization/linkEpoch``.
    private(set) var linkEpoch = 0

    /// Whether the link has been up at least once, so the *next* `.ready` is
    /// known to be a re-connection rather than the first one.
    private var hasBeenReady = false

    // MARK: Construction

    public init(
        link: any PeripheralLink,
        telemetryFlags: TelemetryFlags = .litaLA,
        requestTimeout: Duration = .seconds(2),
        queuePolicy: CommandQueue.Policy = CommandQueue.Policy(),
        writeThrottle: Duration = .milliseconds(120),
        reportStaleAfter: TimeInterval = 5,
        accessoryRequeryInterval: TimeInterval = 8,
        pollClock: any Clock<Duration> = ContinuousClock()
    ) {
        self.pollClock = pollClock
        self.accessoryRequeryInterval = accessoryRequeryInterval
        self.link = link
        self.telemetryFlags = telemetryFlags
        self.reportStaleAfter = reportStaleAfter
        let client = LitaClient(link: link, requestTimeout: requestTimeout)
        self.client = client
        let queue = CommandQueue(executor: client, policy: queuePolicy)
        self.commands = queue
        self.rateLimiter = WriteRateLimiter(interval: writeThrottle) { command in
            await queue.submit(command)
        }
    }

    // MARK: Observation

    /// The machine as last reported. A snapshot, not a live view — observe
    /// ``events()`` for changes.
    public var state: MachineState { machineState }

    /// The one event stream. Each call returns an independent subscription that
    /// begins with the events published from now on.
    public func events() -> AsyncStream<MachineEvent> {
        events_.stream()
    }

    // MARK: Lifecycle

    /// Wire up the streams and start the command queue.
    ///
    /// Called before ``connect()`` so the very first link transition is
    /// observed. Idempotent.
    public func start() async {
        guard tasks.isEmpty else { return }

        // . The gate has to be asked again with the write about to
        // happen, not only when the command was accepted. Installed before the
        // queue is started so nothing can drain past an absent authorizer.
        await commands.setAuthorizer { [weak self] operation, authorization in
            guard let self else {
                // The session is gone, so there is nothing left that could say
                // yes. Fail closed.
                return .denied(reason: "the session that authorised this command is gone")
            }
            return await self.reauthorize(operation, authorization)
        }
        await commands.start()

        let stateStream = await link.stateUpdates()
        tasks.append(
            Task { [weak self] in
                for await linkState in stateStream {
                    await self?.handle(linkState: linkState)
                }
            })

        // Two channels, two decoders. `replies()` is the Modbus channel;
        // feeding the FF55 stream to `handle(frame:)` would be handing a Modbus
        // decoder someone else's protocol, which is how the machine's own 2 Hz
        // heartbeat would arrive as a flood of `.frameUndecodable`.
        let byteStream = await link.replies()
        tasks.append(
            Task { [weak self] in
                for await frame in byteStream {
                    await self?.handle(frame: frame)
                }
            })

        let eventStream = await link.notifications(
            from: BLEDeviceProfile.litaEventCharacteristicUUID)
        tasks.append(
            Task { [weak self] in
                for await frame in eventStream {
                    await self?.handle(moduleFrame: frame)
                }
            })

        let outcomeStream = await commands.outcomes()
        tasks.append(
            Task { [weak self] in
                for await outcome in outcomeStream {
                    await self?.handle(outcome: outcome)
                }
            })

        tasks.append(
            Task { [weak self] in
                await self?.watchForStaleReporting()
            })
    }

    /// Tear everything down. Safe to call more than once.
    public func stop() async {
        pollTask?.cancel()
        pollTask = nil
        for task in tasks { task.cancel() }
        tasks.removeAll()
        await rateLimiter.cancelAll()
        await commands.stop()
        events_.finish()
    }

    /// Connect the link. Transitions arrive as events either way.
    public func connect() async throws {
        try await client.connect()
    }

    public func disconnect() async {
        await client.disconnect()
    }

    // MARK: Commands

    /// Ask the machine's BLE module which accessories are linked.
    ///
    /// Sends the vendor's `8B` query, the one FF55 frame the safety policy allows unconditionally.
    /// The module answers on `…2C10` with one frame per accessory, and the
    /// answer lands in ``MachineState/accessories``. Sent on every connect,
    /// because a dropped link forgets what it said. Best-effort: a lost query
    /// leaves the state `.unknown`, and a weight shot is refused on unknown.
    @discardableResult
    public func queryAccessories() async -> UUID {
        lastAccessoryQueryAt = Date()
        return await commands.submit(
            .ff55(FF55.accessoryListQuery), vital: false, coalescingKey: "accessory-list")
    }

    /// Read the telemetry block once. The reply arrives as
    /// ``MachineEvent/telemetryReported(_:)`` like any other report.
    @discardableResult
    public func requestTelemetry(quantity: Int = LitaRegister.telemetryBlockCount) async -> UUID {
        await commands.submit(
            .readRegisters(address: LitaRegister.telemetryBlock, quantity: quantity),
            vital: false,
            coalescingKey: "poll.telemetry")
    }

    /// Read the seven-coil status block once.
    @discardableResult
    public func requestStatusCoils() async -> UUID {
        await commands.submit(
            .readCoils(address: LitaCoil.statusBlockA, quantity: LitaCoil.statusBlockACount),
            vital: false,
            coalescingKey: "poll.coils")
    }

    /// Read the eight-coil `0x00C1` block once: bit 0 is a free-mode run
    ///. Its own frame, as the vendor sends it.
    @discardableResult
    public func requestFreeRunStatus() async -> UUID {
        await commands.submit(
            .readCoils(address: LitaCoil.statusBlockB, quantity: LitaCoil.statusBlockBCount),
            vital: false,
            coalescingKey: "poll.coils.b")
    }

    /// Read the `0x0000` block once, at the vendor app's length (42). The reply
    /// arrives as ``MachineEvent/machineSettingsReported(_:)``.
    @discardableResult
    public func requestMachineSettings() async -> UUID {
        await commands.submit(
            .readRegisters(address: LitaRegister.mainBlock, quantity: LitaRegister.mainBlockCount),
            vital: false,
            coalescingKey: "read.settings")
    }

    /// Read the `0x0183` block once, at the vendor app's length (64). The reply
    /// arrives as ``MachineEvent/settingsBlockReported(_:)``.
    @discardableResult
    public func requestSettingsBlock() async -> UUID {
        await commands.submit(
            .readRegisters(
                address: LitaRegister.settingsBlock, quantity: LitaRegister.settingsBlockCount),
            vital: false,
            coalescingKey: "read.settingsBlock")
    }

    /// Read the firmware release (`0x05A1`). The reply arrives as
    /// ``MachineEvent/firmwareVersionReported(_:)``.
    @discardableResult
    public func requestFirmwareVersion() async -> UUID {
        await commands.submit(
            .readRegisters(address: LitaRegister.firmwareVersion, quantity: 1),
            vital: false,
            coalescingKey: "read.firmwareVersion")
    }

    /// Why ``writeSetting(_:to:)`` did not write, or could not tell that it had.
    public enum SettingWriteError: Error, Sendable, Equatable {
        /// The block has not been read on this link. It is the machine's build
        /// descriptor, so nothing is written into it unread.
        case notRead
        /// The write went out and no echo came back. The block is re-read
        /// either way, so what the machine holds is what shows.
        case failed(CommandFailure)
    }

    /// Change one machine setting the way the vendor app does, a one-register
    /// FC10, then read the block back.
    ///
    /// Tried once. A setpoint's confirmation is spent by the first attempt, so a
    /// retry would be refused, and the read that follows shows whether the
    /// write took. Not vital: a setting must not replay on a reconnect to a
    /// machine someone may have changed meanwhile.
    ///
    /// - Throws: a ``SafetyDenial`` if the gate refuses, else a
    ///   ``SettingWriteError``.
    public func writeSetting(_ register: UInt16, to value: UInt16) async throws {
        guard machineState.settings != nil else { throw SettingWriteError.notRead }
        let command = try authorizedCommand(
            .writeRegisters(address: register, values: [value]), vital: false)
        do {
            _ = try await commands.run(command)
        } catch let failure as CommandFailure {
            await requestMachineSettings()
            throw SettingWriteError.failed(failure)
        }
        await requestMachineSettings()
    }

    /// Submit a command through the safety gate.
    ///
    /// **This is the only way control commands should reach the machine.**
    /// `commands` is public for reads and diagnostics, and `LitaClient`
    /// deliberately applies no interlocks of its own — its doc comment explains
    /// why: a safety layer inside the transport is one that anything holding
    /// the link can bypass. This method is that layer, and it sits above the
    /// queue where it can see policy and machine state.
    ///
    /// Passing the gate here is necessary but no longer sufficient: the command
    /// carries what the gate granted and is re-checked immediately before the
    /// write, so a queued command cannot outlive the facts it was
    /// authorised on. This call is still where a refusal is *reported* — a
    /// caller gets its `SafetyDenial` synchronously, and nothing is queued.
    ///
    /// - Parameter urgent: whether the command jumps the queue. `nil`, the
    ///   default, means "decide from the operation": a stop is urgent.
    ///   Pass it explicitly to override that.
    ///
    /// - Throws: a ``SafetyDenial`` describing the refusal. Nothing is queued
    ///   when it throws, so a denied command cannot be sent later by accident.
    @discardableResult
    public func sendControl(
        _ operation: LitaOperation,
        vital: Bool = false,
        urgent: Bool? = nil,
        coalescingKey: String? = nil
    ) async throws -> UUID {
        await commands.submit(
            try authorizedCommand(
                operation, vital: vital, urgent: urgent, coalescingKey: coalescingKey))
    }

    /// How many times one curve write is tried before Start gives up.
    static let uploadAttempts = 3

    /// Why ``startShot(with:)`` did not press.
    public enum StartShotError: Error, Sendable, Equatable {
        /// The recipe does not encode, or encodes to a frame we must not send.
        case notUploadable(String)
        /// A write in the sequence failed on the link. Nothing after it was sent.
        case stepFailed(step: String, failure: CommandFailure)
        /// A shot started while the curve was going out, so a press now would stop it.
        case shotStartedDuringUpload
    }

    /// Start a profiled shot running `recipe`, the way the vendor app does.
    ///
    /// The vendor uploads before **every** profiled shot: header and stage
    /// records to slot 1, `0x0057 ← 2`, then the `0x0096` press, each after the
    /// last one's echo (nine captures on 2026-09-26). Pressing without the
    /// upload runs whatever slot 1 last held.
    ///
    /// The recipe always goes to slot 1 whatever its own `slot` says: slot 1 is
    /// the scratch slot, and slots 2–4 are the user's stored recipes.
    ///
    /// Every step is asked of the gate before anything is sent, so a refusal
    /// leaves slot 1 untouched. Each write is then awaited, and the press is
    /// sent only if every write echoed. None of it is vital: a start must never
    /// replay on reconnect.
    ///
    /// - Throws: a ``SafetyDenial`` if the gate refuses any step, else a
    ///   ``StartShotError``.
    public func startShot(with recipe: SlotRecipe) async throws {
        var slotOne = recipe
        slotOne.slot = .key1
        let uploads: [LitaOperation]
        do {
            uploads = try BrewCurveEncoder.encode(slotOne).map(Self.uploadOperation)
        } catch let error as StartShotError {
            throw error
        } catch {
            throw StartShotError.notUploadable(String(describing: error))
        }
        let press = LitaOperation.pressCoil(address: LitaCoil.make)
        for step in uploads + [press] { _ = try safety.authorize(step) }

        for step in uploads {
            // . A lost echo is retried: the same values to the same
            // registers, so a write that did land is harmless to repeat. Only a
            // timeout, only while linked, and never the press below, whose
            // repeat is a second edge.
            var attempt = 1
            while true {
                do {
                    try await commands.run(try authorizedCommand(step, vital: false))
                    break
                } catch CommandFailure.link(.timedOut) where attempt < Self.uploadAttempts {
                    attempt += 1
                    ExactExtractLog.session.notice(
                        "curve write echo lost, retrying (\(attempt)/\(Self.uploadAttempts))")
                } catch let failure as CommandFailure {
                    throw StartShotError.stepFailed(step: String(describing: step), failure: failure)
                }
            }
        }
        // The gate would take this press as a STOP now, and it would be right to.
        guard !safety.isShotAdvancing() else { throw StartShotError.shotStartedDuringUpload }
        do {
            try await commands.run(try authorizedCommand(press, vital: false))
        } catch let failure as CommandFailure {
            throw StartShotError.stepFailed(step: String(describing: press), failure: failure)
        }
    }

    /// Start a free-mode run the vendor's way (the free-mode work,
    /// `LITA-FREE-MODE-SEQUENCE`): `0x000F ← 4`, `0x05B3 ← priority`, a
    /// `0x009D` press, each after the last one's echo. Then the setpoint
    /// `[0, 0]`, as the vendor sends first, so the run never starts on whatever
    /// the last session left in `0x058B`.
    ///
    /// One confirmation of ``LitaCoil/freeMode`` covers the set-up writes and
    /// the press. Every step is asked of the gate before anything is sent. None
    /// of it is vital: a start must never replay on reconnect.
    ///
    /// The machine ends the run itself at 60 s on the shot clock
    /// (`LITA-FREE-MODE-ENDS-AT-60S`); the app's STOP presses `0x009D` again.
    ///
    /// - Throws: a ``SafetyDenial`` if the gate refuses any step, else a
    ///   ``StartShotError``.
    public func startFreeRun(priority: FreeRunPriority) async throws {
        let setup: [LitaOperation] = [
            .writeRegister(address: LitaRegister.freeModeParam, value: 4),
            .writeRegister(address: LitaRegister.freeModePriority, value: priority.rawValue),
        ]
        let press = LitaOperation.pressCoil(address: LitaCoil.freeMode)
        for step in setup + [press] { _ = try safety.authorize(step) }

        for step in setup {
            do {
                try await commands.run(try authorizedCommand(step, vital: false))
            } catch let failure as CommandFailure {
                throw StartShotError.stepFailed(step: String(describing: step), failure: failure)
            }
        }
        guard !safety.isShotAdvancing() else { throw StartShotError.shotStartedDuringUpload }
        do {
            try await commands.run(try authorizedCommand(press, vital: false))
        } catch let failure as CommandFailure {
            throw StartShotError.stepFailed(step: String(describing: press), failure: failure)
        }
        do {
            try await setFreeRunSetpoint(0, priority: priority)
        } catch {
            // The run is going; the slider's next move sends a setpoint anyway.
            ExactExtractLog.session.notice(
                "free run started but its first setpoint was refused: \(String(describing: error), privacy: .public)")
        }
    }

    /// The throttle key the free-mode setpoint stream shares, so a dragged
    /// slider sends its first and last values and drops the rest.
    public static let freeRunSetpointKey = "free.setpoint"

    /// Send the free-mode setpoint for a slider at `value` (bar or ml/s),
    /// throttled; call ``flushThrottledWrite(key:)`` with
    /// ``freeRunSetpointKey`` on release. Refused unless a free-mode run is in
    /// progress (``SafetyPolicy/isFreeRunLive(at:)``).
    public func setFreeRunSetpoint(_ value: Double, priority: FreeRunPriority) async throws {
        try await throttledWrite(
            .writeRegisters(
                address: LitaRegister.freeModeSetpoint, values: priority.setpoint(value)),
            key: Self.freeRunSetpointKey)
    }

    /// One encoded curve write as a queue operation.
    ///
    /// Refuses a self-inconsistent write (the vendor's short mode-2 stage,
    /// ) rather than letting ``LitaOperation/writeRegisters(address:values:)``
    /// quietly re-derive its quantity: the machine drops the vendor's frame, and
    /// "fixing" it here would send one nobody has verified.
    static func uploadOperation(_ op: CurveWriteOperation) throws -> LitaOperation {
        guard op.isSelfConsistent else {
            throw StartShotError.notUploadable(
                "a mode-2 stage record declares 6 registers and carries 5")
        }
        switch op {
        case .writeRegisters(let address, _, let registers):
            return .writeRegisters(address: address, values: registers)
        case .writeRegister(let address, let value):
            return .writeRegister(address: address, value: value)
        case .writeCoil:
            throw StartShotError.notUploadable("a slot recipe never presses a coil")
        }
    }

    /// Pass `operation` through the gate and wrap it for the queue, spending
    /// its confirmation. Shared by ``sendControl`` and ``startShot(with:)``.
    private func authorizedCommand(
        _ operation: LitaOperation,
        vital: Bool,
        urgent: Bool? = nil,
        coalescingKey: String? = nil
    ) throws -> QueuedCommand {
        let jumpsTheQueue = urgent ?? isStop(operation)
        let confirmedBefore = safety.confirmedActions
        let authorized: LitaOperation
        do {
            authorized = try safety.authorizeConsumingConfirmation(operation)
        } catch {
            // The gate refused a command that drives the machine. Logged so the
            // audit trail records what was asked and why it was blocked
            // — a denial is the gate doing its job, so `.notice`, not `.error`.
            ExactExtractLog.safety.notice(
                "control denied: \(String(describing: operation), privacy: .public) — \(String(describing: error), privacy: .public)"
            )
            throw error
        }
        // Which confirmation the gate just spent, learned by watching it be
        // spent rather than by re-deriving the rule here — that rule lives in
        // `SafetyPolicy` and there should be exactly one copy of it.
        let spent = confirmedBefore.subtracting(safety.confirmedActions).first
        // The actuation audit line: software that heats water and drives a pump
        // should record every control command it accepts, always-on and
        // independent of whether a frame journal is attached.
        ExactExtractLog.safety.notice(
            "control accepted: \(String(describing: authorized), privacy: .public)\(jumpsTheQueue ? " [urgent]" : "")"
        )
        return QueuedCommand(
            operation: authorized,
            isVital: vital,
            isUrgent: jumpsTheQueue,
            coalescingKey: coalescingKey,
            authorization: CommandAuthorization(
                spentConfirmation: spent,
                revocationsAtSubmit: spent.map { safety.revocations[$0] ?? 0 } ?? 0,
            linkEpoch: linkEpoch))
    }

    /// Whether `operation` is asking the machine to stop doing something.
    ///
    /// A stop is urgent by definition, so this is what wires the STOP button and
    /// the stop-at-weight controller to the priority lane without every call
    /// site having to remember to say so. Marking something a stop
    /// that is not one costs an ordering change and nothing else — urgency
    /// grants no permission.
    ///
    /// A press is the ambiguous one: the action coils are edge-triggered, so the
    /// same frames start and stop a shot. Only the machine's observed
    /// state separates them, and ``SafetyPolicy/isStoppingPress(_:at:)`` is the
    /// one place that judgement is made — address-scoped since the emergency-stop fix, so a
    /// press at any coil but ``LitaCoil/make`` is not a stop and does not get the
    /// priority lane.
    private func isStop(_ operation: LitaOperation) -> Bool {
        switch operation {
        case .pressCoil(let address): safety.isStoppingPress(address)
        case .writeCoil(_, let on): !on
        case .writeRegister(_, let value): value == 0
        // FF55 is never a stop. Nothing on that channel is known to halt
        // anything, and the urgency lane exists to get a *stop* past a retrying
        // command — granting it to a channel we have only ever listened to
        // would be handing priority to the least understood path we have.
        case .readRegisters, .readCoils, .writeRegisters, .ff55:
            false
        }
    }

    /// Ask the safety gate again, immediately before the write.
    ///
    /// Installed on the queue in ``start()``. It asks ``SafetyPolicy`` and
    /// returns whatever it says — deliberately no second opinion here, so that
    /// whatever the policy decides about a given operation is decided in one
    /// place.
    ///
    /// Evaluated against a **copy** of the policy, for two reasons. The check is
    /// a re-check, so it must spend nothing: consuming a confirmation twice for
    /// one command would silently eat the tick the operator gave for the next
    /// action. And the confirmation this command already spent is reinstated on
    /// that copy, because re-demanding it would be incoherent — the operator did
    /// confirm this action, and one confirmation buys one start. What
    /// the re-check is for is the standing evidence: control still on, the same
    /// link, address still permitted, value still in range — and, for a
    /// press, whether the machine is still observably brewing, which is what
    /// makes it a stop rather than a start.
    private func reauthorize(
        _ operation: LitaOperation,
        _ authorization: CommandAuthorization
    ) -> AuthorizationVerdict {
        // A start confirmed over a link that has since dropped is not a start
        // anyone confirmed for this connection.
        if authorization.spentConfirmation != nil, authorization.linkEpoch != linkEpoch {
            ExactExtractLog.safety.error(
                "control blocked at execute: \(String(describing: operation), privacy: .public) — confirmed before the link dropped"
            )
            return .denied(reason: "confirmed before the link dropped; confirm it again")
        }
        let policy = safety.reinstating(authorization)
        do {
            let allowed = try policy.authorize(operation)
            // . The press is about to go out, so this is the moment to
            // record it: a second press re-checked after this is refused.
            if case .pressCoil(let address) = allowed, policy.isStoppingPress(address) {
                safety.noteStopPressSent()
            } else if case .pressCoil(LitaCoil.freeMode) = allowed {
                // . A free-mode START: its first setpoint may follow
                // before a poll has seen the run.
                safety.noteFreeRunStartSent()
            }
            return .allowed(allowed)
        } catch {
            // A command that passed the gate at submit time is being refused
            // immediately before the write, because the standing evidence
            // changed under it. That is the last line of defence
            // actually firing, so it is logged at `.error` — louder than a
            // submit-time refusal, which is routine.
            ExactExtractLog.safety.error(
                "control blocked at execute: \(String(describing: operation), privacy: .public) — \(String(describing: error), privacy: .public)"
            )
            return .denied(reason: String(describing: error))
        }
    }

    /// Turn on control writes. Off by default; M1 is a read-only companion.
    /// Change the flags telemetry is decoded with.
    ///
    /// ``telemetryFlags`` is `var` and always has been, carrying a warning that
    /// these are not readable over BLE and that getting them wrong is a silent
    /// 10× error. It could not actually be *set* from outside, though: this is
    /// an actor, so a caller could read the property and never assign it. The
    /// setting existed in the type and not in the world.
    ///
    /// Takes effect on the **next report**. Already-decoded reports keep the
    /// flags they were decoded under, which is the honest behaviour: restating
    /// them would assert the machine reported something it did not.
    public func setTelemetryFlags(_ flags: TelemetryFlags) {
        telemetryFlags = flags
    }

    public func enableControl(_ enabled: Bool = true) {
        safety.allowsControl = enabled
        // A change to whether this session can drive the machine at all is the
        // top of the audit trail — every accepted control below it is gated on
        // this having been switched on deliberately.
        ExactExtractLog.safety.notice("control \(enabled ? "enabled" : "disabled", privacy: .public)")
    }


    /// Confirm a single consequential action, by address.
    ///
    /// Spent by the next ``sendControl(_:vital:coalescingKey:)`` that relies on
    /// it, so it is not a standing permission — starting the same action again
    /// needs another confirmation. A *stop* spends nothing, because stopping is
    /// never gated.
    public func confirmAction(address: UInt16) {
        safety.confirmedActions.insert(address)
    }

    /// Withdraw a confirmation granted by ``confirmAction(address:)``.
    ///
    /// For an arming gesture that can expire or be cancelled: grant on arm,
    /// revoke on timeout, and the operator who walks away leaves nothing behind
    ///. Safe to call when there is nothing to withdraw.
    ///
    /// ⚠️ Also refuses an **already-submitted** command that spent this
    /// confirmation, at the pre-write re-check. A revoke that only worked when
    /// it beat the queue would be a revoke you could not rely on.
    public func revokeAction(address: UInt16) {
        safety.revokeAction(address: address)
    }

    /// Send a write, throttled per `key`.
    ///
    /// For anything driven by a continuous control. One-shot actions (start a
    /// shot, toggle free mode) should go through ``commands`` directly — a
    /// button press must not be swallowed by a throttle window.
    ///
    /// Gated like ``sendControl(_:vital:urgent:coalescingKey:)``: authorized
    /// now, and re-checked before the write. A command reaching the queue with
    /// no authorization is passed unchecked, which is what this was until
    ///
    /// - Throws: a ``SafetyDenial``; nothing is offered to the throttle then.
    public func throttledWrite(_ operation: LitaOperation, key: String, vital: Bool = false)
        async throws
    {
        let command = try authorizedCommand(operation, vital: vital, coalescingKey: key)
        await rateLimiter.send(command, key: key)
    }

    /// Send `key`'s pending throttled write immediately — on slider release.
    public func flushThrottledWrite(key: String) async {
        await rateLimiter.flush(key: key)
    }

    // MARK: Polling

    /// Poll telemetry (and optionally the status coils) on a timer.
    ///
    /// **This is how the real machine is read.** It answers FC03 and does not
    /// push reports (iPad frame journal, 2026-09-26), and it needs no
    /// enabling write first — `0x057C ← 1` is the vendor's detection latch, not
    /// a reporting switch, so this app never sends it. The vendor app
    /// polls every ~500 ms. Both polls use
    /// coalescing keys, so a slow link makes the poll rate drop rather than
    /// letting requests pile up behind each other.
    public func startPolling(every interval: Duration, includeStatusCoils: Bool = true) {
        pollTask?.cancel()
        let clock = pollClock
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce(includeStatusCoils: includeStatusCoils)
                try? await clock.sleep(for: interval)
            }
        }
    }

    public func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func pollOnce(includeStatusCoils: Bool) async {
        guard machineState.isConnected else { return }
        // . The module pushes 88/86 on its own, but a push we miss would
        // leave the Bookoo's state wrong until the next connect. The vendor
        // re-asks about every 8 s; so does this.
        if let last = lastAccessoryQueryAt,
            Date().timeIntervalSince(last) >= accessoryRequeryInterval
        {
            await queryAccessories()
        }
        // . What every shot is filed with: both settings blocks and the
        // firmware release, once per connect because the vendor app may have
        // changed them while we could not hear. The machine has no settings
        // screen, and the vendor app can only connect while we are not.
        // Reads only, at the vendor app's lengths; a hardware capture read all three on
        // our machine. On the first poll rather than in the connect itself, so
        // a connect stays silent on the Modbus channel.
        //
        // The release goes ahead of the telemetry read: the gate
        // refuses every write until it is known, and the queue is FIFO, so a
        // first reading on screen means the release has already been heard.
        // One register, so the first reading waits one round trip. The two
        // blocks follow the telemetry read, so it is not queued behind them.
        let readsConfiguration = configurationReadPending
        configurationReadPending = false
        if readsConfiguration {
            await requestFirmwareVersion()
        }
        await requestTelemetry()
        if includeStatusCoils {
            await requestStatusCoils()
            await requestFreeRunStatus()
        }
        if readsConfiguration {
            await requestMachineSettings()
            await requestSettingsBlock()
        }
    }

    // MARK: Inbound handling

    private func handle(linkState: LinkState) async {
        ingest(.linkStateChanged(linkState))
        // . A release read is evidence about the link it was read on:
        // an update can only land while we are not connected. So a new link
        // starts unknown, before the queue drains, and anything retained
        // across the outage is re-checked against that (`reauthorize`).
        // Kept while the link is down, when nothing can be written anyway.
        if linkState == .ready {
            safety.firmware = nil
        }
        await commands.setConnected(linkState == .ready)
        if linkState != .ready {
            await rateLimiter.cancelAll()
            // A confirmation attests to someone at a physical machine, now.
            // Once the link drops that is not known to still hold, so unspent
            // ones go, and the epoch moves so that spent ones still queued are
            // refused at execute (`reauthorize`).
            safety.confirmedActions.removeAll()
            linkEpoch += 1
            // `safety.revocations` is deliberately NOT reset. It is only ever
            // compared against a count captured at submit time, so a stale
            // entry can cause a refusal and never a grant — and the queue is
            // cleared on disconnect anyway, so there is nothing left holding
            // an old count.
            return
        }

        // The link is up. Everything below is about what a connect must
        // re-establish.
        //
        // The machine needs no enabling write before it answers a poll
        //, so the only thing a (re)connect has to redo is the
        // accessory query. Nothing is re-sent blindly: anything a caller sent
        // through `sendControl` is a one-shot action whose meaning depends on
        // the machine state at the time, and replaying those after an outage
        // is how you brew a shot nobody asked for.
        //
        // A vital command *already queued* when the link dropped is retained by
        // the queue and re-sent at the head on reconnect; `reauthorize`
        // re-checks it against the gates reset above immediately before the
        // write, so that reset is what stops such a command rather
        // than merely embarrassing it.
        defer { hasBeenReady = true }
        // Every connect, first or not: what the module said about the Bookoo
        // did not survive the drop.
        await queryAccessories()
        // the drop cleared what a shot is filed with, so the next
        // poll re-reads it.
        configurationReadPending = true
    }

    /// A frame from the FF55 event channel.
    ///
    /// Undecodable bytes here are reported the same way undecodable Modbus is:
    /// this channel is the module's, and a frame on it that fails its own
    /// checksum is exactly as interesting as a corrupt Modbus reply.
    private func handle(moduleFrame bytes: [UInt8]) async {
        // step 1. The journal had an `.unsolicited` case and nothing
        // wrote it, so "no FF55 in any journal" said nothing about whether the
        // app hears `…2C10`. Recorded before decoding: a corrupt frame on this
        // channel is exactly as worth having as a good one.
        await journal?.record(bytes, characteristic: "2C10", outcome: .unsolicited)
        guard let frame = try? FF55.decode(bytes) else {
            ingest(.frameUndecodable(bytes))
            return
        }
        ingest(.moduleFrameReceived(frame))
    }

    private func handle(frame: [UInt8]) async {
        // . `isPlausibleReport` documents a precondition — that it is
        // only ever called on frames arriving with no request outstanding —
        // which this method did not honour, because `start()` feeds it every
        // frame from `replies()`, replies to our own requests included.
        //
        // That precondition is not decoration. An FC03 reply is a byte count
        // and some registers; a 22-register read of *any* block is shaped
        // exactly like a telemetry report and there is nothing in the frame to
        // tell them apart — Modbus RTU has no transaction id. The next phase of
        // this project is exploratory reads of unmapped blocks (`0x0000` qty 37,
        // `0x0183` qty 16/64) *while telemetry is flowing*, and without this guard
        // each of those answers would be published as telemetry and fed to the
        // reducer, which reads register 1 as a shot clock. A phantom shot on
        // the dashboard is the mild version; a phantom shot in the reducer's
        // movement-based `isRunning` is the one that matters.
        //
        // The cost is that a genuine unsolicited report arriving inside a
        // request window is dropped rather than published. That window is a
        // couple of hundred milliseconds, telemetry repeats at 2–5 Hz, and the
        // polling read *is itself* a telemetry read — so the information is not
        // actually lost. Mistaking another block for a shot clock has no such
        // consolation.
        // The guard is on *which block* is outstanding, not merely on whether
        // something is. The session's own telemetry poll goes through the queue
        // and its reply arrives here, on this same stream — a blanket "a
        // request is outstanding" test would suppress the primary telemetry
        // path, which is exactly what the session exists to deliver. So a read
        // of the telemetry block is allowed through, and a read of anything
        // else is not.
        if let outstanding = await client.outstandingReadAddress,
            outstanding != LitaRegister.telemetryBlock
        {
            await journal?.record(
                frame, characteristic: "reply", outcome: .matchedRequest,
                detail:
                    "not read as telemetry: a read of 0x"
                    + String(format: "%04X", outstanding) + " was outstanding")
            return
        }
        guard LitaTelemetryDecoder.isPlausibleReport(frame: frame) else {
            // Valid Modbus of some other shape is a reply to a queued command;
            // the queue delivers it. Only genuinely unrecognisable bytes are
            // worth surfacing.
            if !Self.isRecognisableModbus(frame) {
                ingest(.frameUndecodable(frame))
            }
            return
        }
        guard
            let telemetry = try? LitaTelemetryDecoder.decode(
                frame: frame, flags: telemetryFlags)
        else {
            ingest(.frameUndecodable(frame))
            return
        }
        ingest(.telemetryReported(telemetry))
    }

    /// Whether a frame is *some* well-formed Modbus response — not necessarily
    /// one we asked for.
    ///
    /// Used only to decide whether an unrecognised frame is worth reporting. A
    /// full parse is not needed and would be wrong to attempt: an FC01 reply
    /// cannot be parsed without knowing the coil count that was requested, and
    /// the session does not have it here.
    private static func isRecognisableModbus(_ frame: [UInt8]) -> Bool {
        guard frame.count >= 4, CRC16Modbus.isValid(frame: frame) else { return false }
        let function = frame[1]
        // Bit 7 marks an exception response; the low bits still name the
        // function it is refusing.
        return ModbusFunctionCode(rawValue: function & 0x7F) != nil
    }

    private func handle(outcome: CommandOutcome) {
        // Status coils are the one reply the session interprets itself, because
        // an FC01 response carries neither an address nor an unpadded bit count
        // — it can only be read in the context of the request that asked for it,
        // and the queue is the only place that context exists.
        if case .readCoils(let address, _) = outcome.operation,
            address == LitaCoil.statusBlockA,
            case .succeeded(.coils(let bits)) = outcome.result
        {
            ingest(.statusCoilsReported(bits))
        }
        if case .readCoils(let address, _) = outcome.operation,
            address == LitaCoil.statusBlockB,
            case .succeeded(.coils(let bits)) = outcome.result
        {
            ingest(.freeRunStatusReported(bits))
        }
        // Same reason: an FC03 reply names no block, and this one is shaped
        // like any other (keeps it out of the telemetry path).
        if case .readRegisters(let address, _) = outcome.operation,
            address == LitaRegister.mainBlock,
            case .succeeded(.holdingRegisters(let registers)) = outcome.result
        {
            ingest(.machineSettingsReported(registers))
        }
        if case .readRegisters(let address, _) = outcome.operation,
            address == LitaRegister.settingsBlock,
            case .succeeded(.holdingRegisters(let registers)) = outcome.result
        {
            ingest(.settingsBlockReported(registers))
        }
        if case .readRegisters(let address, _) = outcome.operation,
            address == LitaRegister.firmwareVersion,
            case .succeeded(.holdingRegisters(let registers)) = outcome.result,
            let version = registers.first
        {
            ingest(.firmwareVersionReported(FirmwareBuild(version: Int(version))))
        }
        ingest(.commandCompleted(outcome))
    }

    private func watchForStaleReporting() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            pruneStaleReporting()
        }
    }

    /// Run the staleness check once. Exposed so a test does not have to wait for
    /// the watchdog's tick.
    public func pruneStaleReporting(now: Date = Date()) {
        let derived = MachineReducer.expireStaleReporting(
            &machineState, now: now, after: reportStaleAfter)
        for event in derived { events_.publish(event) }
    }

    /// Feed one observation through the reducer and publish it, followed by
    /// whatever it derived. Order matters: a consumer sees the cause before the
    /// effect.
    private func ingest(_ event: MachineEvent, at now: Date = Date()) {
        let derived = MachineReducer.reduce(&machineState, event, at: now)
        // Keep the safety gate's view of the machine in step with the reducer's.
        //
        // a press is the only command the action coils have, so the
        // same frames start a shot and stop one, and only the machine's observed
        // state tells the gate which it is being asked to do. This is the single
        // place the two are joined, and it is here — inside `ingest` — so that
        // it cannot drift: every report that moves the shot clock updates both.
        safety.brew = SafetyPolicy.BrewObservation(
            // A clean files no shot, but a press stops it the way one stops a
            // shot, so the bypass must see it running.
            isRunning: machineState.shot.phase == .running
                || machineState.shot.clockCycle == LitaCoil.cleanRunStatus,
            lastAdvancedAt: machineState.shot.lastElapsedAt,
            runningCoils: machineState.currentStatusCoils.map(SafetyPolicy.runningActionCoils))
        // the release the gate judges every write by. A new link
        // forgets it (`handle(linkState:)`).
        if case .firmwareVersionReported(let build) = event {
            safety.firmware = build
        }
        events_.publish(event)
        for event in derived { events_.publish(event) }
    }
}
