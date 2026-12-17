import ExactExtractCore
import Foundation

// MARK: - What a command is

/// One Modbus transaction, as a value.
///
/// A value rather than a closure so a command can be compared, logged,
/// coalesced and asserted on in a test. `LitaClient` knows how to perform each
/// case (``CommandExecuting``); the queue only schedules them.
public enum LitaOperation: Sendable, Equatable {
    case readRegisters(address: UInt16, quantity: Int)
    case readCoils(address: UInt16, quantity: Int)
    case writeCoil(address: UInt16, on: Bool)
    case writeRegister(address: UInt16, value: UInt16)
    /// FC10. Split across as many frames as the MTU needs; the queue treats the
    /// whole block as one command, so a partial upload is a failure, not a
    /// half-success.
    case writeRegisters(address: UInt16, values: [UInt16])
    /// Press a coil: `FF00` then `0000`, as one indivisible command.
    ///
    /// . The machine's action coils are **edge-triggered**, not level-
    /// held. The vendor's own JavaScript has said so all along —
    /// `ble_action_js(reg)` returns two frames (`curve-encoding.json`
    /// → `makeCommand.coil_pulse`) — and Run 04 watched it on the wire:
    /// the app wrote `ON` then `OFF` 54 ms apart and the machine brewed for nine
    /// more seconds, so the `OFF` stopped nothing. Press again, it stops.
    ///
    /// This is one operation and not two writes because a half-sent press is not
    /// a half-press: it is a button held down. The queue must never split it.
    case pressCoil(address: UInt16)

    /// A frame on the `FF55` side-channel — the second characteristic.
    ///
    /// Added **before** the first FF55 send path exists, deliberately. FF55 is
    /// how grind size and RPM are set (`0x20`) and how devices are paired and
    /// unpaired (`0x82`/`0x87`/`0x89`), so the grinder work is about to need it.
    /// Introducing the case now makes `SafetyPolicy`'s exhaustive switch stop
    /// compiling, which is the only reliable way to guarantee the gate is not
    /// simply forgotten on a channel that has never had one.
    ///
    /// `FF55.swift` is blunt about the stakes: "the provisioning space plausibly
    /// includes factory reset and enter-bootloader, and a wrong guess there is
    /// not recoverable over the air."
    case ff55(FF55.Frame)

    /// Whether the queue may send this operation a second time **on its own**.
    ///
    /// . Everything else is level-valued: re-writing a register or a coil
    /// to the value it already holds raises no new edge and lands the same
    /// state, so a retry after a lost echo is harmless. ``pressCoil(address:)``
    /// is not — it is an *edge*, and the machine's action coils toggle on it, so
    /// a second press on a machine that has just stopped starts it again.
    ///
    /// The distinction is about the *echo*, not the write. A press whose echo was
    /// lost may have landed in full; the queue cannot tell that apart from one
    /// that never arrived, and the two need opposite responses. So the press is
    /// never auto-resent and a failed stop is surfaced to the operator instead
    /// (`lastDenial`) — which is also the safer default given the STM32
    /// self-terminates the extraction on its own.
    ///
    /// This is *not* about permission or ordering: a press is still vital enough
    /// to jump the queue (``QueuedCommand/isUrgent``). It just must not be
    /// repeated without a human asking again.
    public var isSafeToResend: Bool {
        switch self {
        case .pressCoil: false
        case .readRegisters, .readCoils, .writeCoil, .writeRegister, .writeRegisters,
            .ff55:
            true
        }
    }

    /// Whether this operation changes the machine.
    ///
    /// Reads are safe to repeat. Writes are not necessarily — see the retry
    /// rules on ``QueuedCommand/isVital``.
    public var isWrite: Bool {
        switch self {
        case .readRegisters, .readCoils: false
        case .writeCoil, .writeRegister, .writeRegisters, .pressCoil, .ff55:
            true
        }
    }
}

/// Anything that can perform a ``LitaOperation``. `LitaClient` conforms.
///
/// The seam exists so ``CommandQueue`` can be tested against a stub that fails
/// on demand — retry and backoff behaviour is impossible to test otherwise.
public protocol CommandExecuting: Sendable {
    func execute(_ operation: LitaOperation) async throws -> ModbusResponse
}

/// Evidence that a command passed a policy gate on the way into the queue.
///
/// Carried so the gate can be asked **again**, immediately before the write
///. A command without one was submitted straight to the queue — the
/// documented reads-and-diagnostics path — and is not re-checked, because there
/// was no check to repeat.
///
/// The queue does not interpret this; it hands the value back to the authorising
/// callback, which is the only thing that knows what a confirmation means.
public struct CommandAuthorization: Sendable, Equatable, Hashable {

    /// The per-action confirmation the gate consumed to let this command in.
    ///
    /// One confirmation buys one start, and this command already
    /// bought it. Re-asking for the same tick at execute time would be
    /// incoherent — the operator gave it, for this action — so it is handed
    /// back to the gate for the re-check rather than being demanded again. What
    /// the re-check is actually for is the *standing* evidence: that control is
    /// still on, the address still permitted, and the link the operator
    /// confirmed over is still the one in use (``linkEpoch``).
    public let spentConfirmation: UInt16?

    /// ``SafetyPolicy/revocations`` for ``spentConfirmation`` at submit time.
    ///
    /// The re-check reinstates the spent confirmation so it is not demanded
    /// twice — which means a revoke arriving while this command sits in the
    /// queue would otherwise be invisible to it. Comparing this against the
    /// current count is how the re-check tells "the operator confirmed this"
    /// from "the operator confirmed this and then took it back".
    public let revocationsAtSubmit: Int

    /// Which connection the command was confirmed over. A confirmation is
    /// someone at the machine saying "now"; after an outage it no longer says
    /// that, so the re-check refuses a spent confirmation from an earlier link.
    /// The pre-flight checklist's reset-on-disconnect used to be what enforced
    /// this, and it went with the checklist.
    public let linkEpoch: Int

    public init(spentConfirmation: UInt16? = nil, revocationsAtSubmit: Int = 0, linkEpoch: Int = 0) {
        self.spentConfirmation = spentConfirmation
        self.revocationsAtSubmit = revocationsAtSubmit
        self.linkEpoch = linkEpoch
    }
}

/// The gate's answer at execute time.
public enum AuthorizationVerdict: Sendable, Equatable {
    /// Permitted. The associated value is what to actually write, so a gate that
    /// clamps a value clamps the bytes that go out rather than a copy the queue
    /// has already forgotten about.
    case allowed(LitaOperation)
    /// Refused, with a human-readable reason for the outcome stream.
    case denied(reason: String)
}

/// Asked immediately before every write of a command carrying a
/// ``CommandAuthorization``.
public typealias CommandAuthorizing = @Sendable (LitaOperation, CommandAuthorization) async ->
    AuthorizationVerdict

/// A command as submitted to the queue.
public struct QueuedCommand: Sendable, Equatable, Identifiable {

    public let id: UUID
    public let operation: LitaOperation

    /// Whether this command matters enough to survive a transient failure.
    ///
    /// The Decent lesson (a research note that is not in the public release): de1app retried
    /// *everything* in 500 ms loops, which spammed the logs and acted on stale
    /// global error state. So:
    ///
    /// * **Vital** — retried up to ``CommandQueue/Policy/maximumAttempts`` with
    ///   exponential backoff, and re-queued across a reconnect. For settings
    ///   that must reach the machine: curve uploads.
    /// * **Not vital** — attempted once. If it fails, it fails. For anything a
    ///   UI will send again on its own, and for anything whose meaning depends
    ///   on machine state at the moment it is sent.
    ///
    /// A retry is never attempted while disconnected, and never for a Modbus
    /// exception response: the machine understood and refused, so sending it
    /// again just gets refused again.
    public let isVital: Bool

    /// Whether this command may wait out a link outage in the queue.
    ///
    /// Vital, and safe to send without a human asking again. A press is
    /// neither: its meaning is decided by the machine's state when it lands
    ///, and a press held through an outage lands on a machine nobody
    /// has seen since. If the shot ended by itself in the meantime, the "stop"
    /// starts one. So a press is failed with
    /// ``CommandFailure/notConnected`` and the operator is told, never delayed.
    public var survivesOutage: Bool { isVital && operation.isSafeToResend }

    /// Commands sharing a key supersede one another while pending.
    ///
    /// This is the slider rate-limit. A pending command with the same key is
    /// removed and its caller resumed with ``CommandFailure/superseded`` — the
    /// machine never sees an intermediate value it was going to overwrite a
    /// millisecond later. `nil` means never coalesce.
    public let coalescingKey: String?

    /// Whether this command jumps the queue.
    ///
    /// For one thing only: **stopping the machine**. A stop submitted behind a
    /// vital command that is midway through its retry schedule waits for that
    /// command's remaining attempts — up to
    /// ``CommandQueue/Policy/maximumAttempts`` round trips plus their backoff,
    /// the better part of ten seconds at the shipping policy — with the pump
    /// running the whole time. Both the STOP button and the stop-at-weight
    /// controller reach the queue this way.
    ///
    /// Urgency is about *ordering*, not about permission: an urgent command is
    /// still re-authorised at execute time like any other (see
    /// ``authorization``). And it is not a second retry policy — an urgent
    /// command that fails is treated exactly as its ``isVital`` says.
    ///
    /// Urgent commands keep their order relative to one another. Two stops
    /// arriving in a row is not a reason to send the second one first.
    public let isUrgent: Bool

    /// What the safety gate said when this command was admitted, if it came
    /// through one. See ``CommandAuthorization`` — and note that its presence,
    /// not its contents, is what makes the queue re-check before writing.
    public let authorization: CommandAuthorization?

    public init(
        id: UUID = UUID(),
        operation: LitaOperation,
        isVital: Bool = false,
        isUrgent: Bool = false,
        coalescingKey: String? = nil,
        authorization: CommandAuthorization? = nil
    ) {
        self.id = id
        self.operation = operation
        self.isVital = isVital
        self.isUrgent = isUrgent
        self.coalescingKey = coalescingKey
        self.authorization = authorization
    }

    /// A vital command: retried on transient failure, re-sent after a reconnect.
    public static func vital(
        _ operation: LitaOperation,
        urgent: Bool = false,
        coalescingKey: String? = nil
    ) -> QueuedCommand {
        QueuedCommand(
            operation: operation, isVital: true, isUrgent: urgent,
            coalescingKey: coalescingKey)
    }

    /// A best-effort command: one attempt, no retry, dropped while disconnected.
    public static func bestEffort(
        _ operation: LitaOperation,
        urgent: Bool = false,
        coalescingKey: String? = nil
    ) -> QueuedCommand {
        QueuedCommand(
            operation: operation, isVital: false, isUrgent: urgent,
            coalescingKey: coalescingKey)
    }
}

// MARK: - Outcomes

/// Why a command did not succeed.
///
/// A closed, `Equatable` set rather than an `any Error`, on purpose: de1app's
/// blind-retry trap was fed by a shared mutable `errorInfo` global that call
/// sites read long after the fact and reported stale. Here the failure is a
/// value attached to the one command it belongs to, and there is no global to
/// go stale.
public enum CommandFailure: Error, Sendable, Equatable, Hashable {
    /// Submitted, or still pending, while the link was down.
    case notConnected
    /// A later command with the same coalescing key replaced this one.
    case superseded
    /// The queue was stopped with this command still pending.
    case cancelled
    /// The transport gave up. Retried first if the command was vital.
    case link(LinkError)
    /// The machine answered, and the answer was a refusal or was unparseable.
    /// Never retried.
    case modbus(ModbusError)
    /// The safety gate refused the command at execute time.
    ///
    /// Never retried, and never re-queued across a reconnect: the gate did not
    /// fail to answer, it answered no. The reason string is the denial as the
    /// gate described it, carried so the refusal is visible on
    /// ``CommandQueue/outcomes()`` — and so, through
    /// ``MachineEvent/commandCompleted(_:)``, to anything watching the session —
    /// rather than a command silently evaporating.
    case unauthorized(String)
    /// Anything else the executor threw.
    case other(String)

    /// Whether re-sending could plausibly work.
    ///
    /// A Modbus exception is the machine saying no — the DE1 gates Clean and
    /// Descale behind a priming sequence and we expect the Lita to gate things
    /// too, so a refusal is information, not noise to retry through.
    public var isTransient: Bool {
        switch self {
        case .link(let error):
            switch error {
            case .timedOut, .disconnected, .underlying: true
            case .bluetoothUnavailable, .peripheralNotFound, .serviceNotFound,
                .characteristicNotFound, .characteristicNotWritable, .notConnected,
                .payloadTooLarge:
                false
            }
        case .notConnected, .superseded, .cancelled, .modbus, .unauthorized, .other: false
        }
    }

    /// Build from whatever the executor threw.
    public init(_ error: any Error) {
        switch error {
        case let failure as CommandFailure: self = failure
        case let modbus as ModbusError: self = .modbus(modbus)
        case LinkError.notConnected: self = .notConnected
        case let link as LinkError: self = .link(link)
        default: self = .other(String(describing: error))
        }
    }
}

/// What happened to one command.
public enum CommandResult: Sendable, Equatable {
    case succeeded(ModbusResponse)
    case failed(CommandFailure)
}

/// A completed command, published on ``CommandQueue/outcomes()``.
public struct CommandOutcome: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let operation: LitaOperation
    /// How many times the operation was attempted. `1` unless it was retried.
    public let attempts: Int
    public let result: CommandResult

    public init(id: UUID, operation: LitaOperation, attempts: Int, result: CommandResult) {
        self.id = id
        self.operation = operation
        self.attempts = attempts
        self.result = result
    }

    public var succeeded: Bool {
        if case .succeeded = result { return true }
        return false
    }

    public var failure: CommandFailure? {
        if case .failed(let failure) = result { return failure }
        return nil
    }
}

// MARK: - The queue

/// Serialises commands to the machine, with a retry policy that only vital
/// commands get and that never runs while disconnected.
///
/// `LitaClient` already serialises the wire — one frame outstanding at a time —
/// so this is not about frame correlation. It is about *scheduling*: what may be
/// retried, what is dropped when the link is down, what supersedes what, and how
/// long to wait between attempts. Those are policy questions, and they belong
/// one layer above the codec.
///
/// ### Connection rules
///
/// * Nothing is attempted while disconnected.
/// * A **non-vital** command submitted or left pending while disconnected fails
///   immediately with ``CommandFailure/notConnected``. A slider write that lands
///   thirty seconds late against a machine in a different state is worse than a
///   write that never happened.
/// * A **vital** command waits, and is sent when the link comes back — the
///   "settings re-sent on reconnect" behaviour.
///
/// ### Priority
///
/// Order is FIFO with one exception: a command marked
/// ``QueuedCommand/isUrgent`` goes to the head, ahead of everything not urgent
/// and behind everything that is. That exception exists for stops, and
/// head-insertion alone would not deliver it — see ``QueuedCommand/isUrgent``
/// and the backoff wait in `attempt`.
///
/// ### Authorisation
///
/// The queue asks nothing about safety on its own. It carries whatever a gate
/// attached to a command (``QueuedCommand/authorization``) and asks that gate
/// again through ``setAuthorizer(_:)``, immediately before each write. It is the
/// gate that decides; the queue only makes sure the question is asked late
/// enough to be worth asking.
public actor CommandQueue {

    public struct Policy: Sendable, Equatable {
        /// Total attempts for a vital command, including the first.
        public var maximumAttempts: Int
        /// Delay before the second attempt. Doubles each time, up to ``maximumBackoff``.
        public var baseBackoff: Duration
        public var maximumBackoff: Duration

        public init(
            maximumAttempts: Int = 3,
            baseBackoff: Duration = .milliseconds(250),
            maximumBackoff: Duration = .seconds(4)
        ) {
            self.maximumAttempts = maximumAttempts
            self.baseBackoff = baseBackoff
            self.maximumBackoff = maximumBackoff
        }
    }

    private let executor: any CommandExecuting
    private let policy: Policy
    private let outcomes_ = EventBroadcaster<CommandOutcome>()

    private var pending: [QueuedCommand] = []
    private var waiters: [UUID: CheckedContinuation<ModbusResponse, any Error>] = [:]
    private var connected = false
    private var runner: Task<Void, Never>?

    /// The gate asked before each write of a command that came through one.
    private var authorizer: CommandAuthorizing?

    /// Wake-up plumbing for the run loop. `pendingWake` closes the gap where a
    /// signal arrives between the loop deciding to sleep and actually sleeping.
    private var workSignal: CheckedContinuation<Void, Never>?
    private var pendingWake = false

    /// The retry backoff, parked. Held so an urgent arrival can cut it short —
    /// see ``waitOutBackoff(_:)``.
    private var backoffWaiter: CheckedContinuation<Void, Never>?

    /// Which backoff the parked continuation belongs to, so a timer whose wait
    /// was already woken early cannot resume the next one.
    private var backoffGeneration = 0

    public init(executor: any CommandExecuting, policy: Policy = Policy()) {
        self.executor = executor
        self.policy = policy
    }

    // MARK: Lifecycle

    /// Install the gate consulted immediately before each write of a command
    /// that carries a ``CommandAuthorization``.
    ///
    /// Authorising at enqueue time and never again is the defect this closes: a
    /// vital command is deliberately retained across an outage and re-sent on
    /// reconnect, by which point ``LitaSession/handle(linkState:)`` has wiped
    /// the checklist and the per-action confirmations the authorisation rested
    /// on. Re-asking here also covers the case a drop-on-reconnect rule would
    /// miss entirely: the policy changing while the link stays up.
    ///
    /// Without an authorizer installed, a command that carries an
    /// authorisation is **discarded**, not sent. Fail closed: a gated command
    /// with no gate to ask is exactly the situation where guessing is worst.
    public func setAuthorizer(_ authorizer: CommandAuthorizing?) {
        self.authorizer = authorizer
    }

    /// Begin draining. Idempotent.
    public func start() {
        guard runner == nil else { return }
        runner = Task { [weak self] in
            await self?.runLoop()
        }
    }

    /// Stop draining and fail everything still queued with
    /// ``CommandFailure/cancelled``.
    public func stop() {
        runner?.cancel()
        runner = nil
        signalWork()
        // A run loop parked in a retry backoff would otherwise sit there until
        // the timer expired before noticing it had been cancelled.
        wakeFromBackoff()
        let stranded = pending
        pending.removeAll()
        for command in stranded {
            complete(command, attempts: 0, result: .failed(.cancelled))
        }
    }

    /// Tell the queue whether the link is up.
    ///
    /// Driven by ``LinkState`` rather than inferred from failures — the queue
    /// should not have to guess at connectivity from a timeout.
    public func setConnected(_ value: Bool) {
        if value {
            guard !connected else { return }
            connected = true
            signalWork()
        } else {
            markDisconnected()
        }
    }

    /// The one way the queue goes down, whichever way it hears about it.
    ///
    /// An outage is reported twice: the in-flight command fails with a link
    /// error, and a moment later the ``LinkState`` stream says the same thing.
    /// Guarding the prune on the `connected` flag changing meant whichever
    /// report arrived second did nothing — and since the first one to arrive
    /// was the command failure, which only settled *its own* command, the
    /// commands queued behind it were never dropped and replayed on reconnect
    ///. So this is deliberately not guarded: it is cheap to run
    /// twice, and running it zero times brews a shot nobody asked for.
    private func markDisconnected() {
        connected = false
        // Nothing is going to succeed on the next attempt either, so do not
        // spend the rest of the backoff finding that out.
        wakeFromBackoff()
        // Everything non-vital is now stale, and so is any press.
        // Vital commands that are safe to send later stay for the reconnect.
        let dropped = pending.filter { !$0.survivesOutage }
        pending.removeAll { !$0.survivesOutage }
        for command in dropped {
            complete(command, attempts: 0, result: .failed(.notConnected))
        }
    }

    public var isConnected: Bool { connected }

    /// Commands waiting to be sent, in order. For tests and diagnostics.
    public var pendingCommands: [QueuedCommand] { pending }

    /// A stream of every command outcome, in completion order.
    public func outcomes() -> AsyncStream<CommandOutcome> {
        outcomes_.stream()
    }

    // MARK: Submitting

    /// Enqueue and wait for the result.
    ///
    /// - Throws: a ``CommandFailure``. Never any other error type — the point of
    ///   the closed set is that a caller can exhaustively handle it.
    @discardableResult
    public func run(_ command: QueuedCommand) async throws -> ModbusResponse {
        try await withCheckedThrowingContinuation { continuation in
            waiters[command.id] = continuation
            admit(command)
        }
    }

    /// Enqueue without waiting. The outcome lands on ``outcomes()``.
    ///
    /// This is what a UI slider uses: it does not care when the write lands, and
    /// blocking a gesture on a BLE round trip is exactly the freeze de1app hit.
    @discardableResult
    public func submit(_ command: QueuedCommand) -> UUID {
        admit(command)
        return command.id
    }

    /// Convenience for the common shape.
    @discardableResult
    public func submit(
        _ operation: LitaOperation,
        vital: Bool = false,
        urgent: Bool = false,
        coalescingKey: String? = nil
    ) -> UUID {
        submit(
            QueuedCommand(
                operation: operation, isVital: vital, isUrgent: urgent,
                coalescingKey: coalescingKey))
    }

    private func admit(_ command: QueuedCommand) {
        // A non-vital command has no future while the link is down, and a press
        // must not have one. Fail it now rather than letting it rot.
        guard connected || command.survivesOutage else {
            complete(command, attempts: 0, result: .failed(.notConnected))
            return
        }
        if let key = command.coalescingKey {
            let superseded = pending.filter { $0.coalescingKey == key }
            pending.removeAll { $0.coalescingKey == key }
            for old in superseded {
                complete(old, attempts: 0, result: .failed(.superseded))
            }
        }
        if command.isUrgent {
            pending.insert(command, at: headOfTheNonUrgent())
            // Head insertion is half the fix. The other half: if the run loop
            // is parked in a retry backoff, the stop we just put at the head is
            // behind a `Task.sleep` that could be seconds long.
            wakeFromBackoff()
        } else {
            pending.append(command)
        }
        signalWork()
    }

    /// Where an urgent command goes: after every urgent command already
    /// waiting, before everything else.
    ///
    /// Urgent commands therefore keep the order they were submitted in relative
    /// to one another, and jump only the ordinary traffic.
    private func headOfTheNonUrgent() -> Int {
        pending.firstIndex { !$0.isUrgent } ?? pending.count
    }

    /// Put a command that was already in flight back at the front of the queue.
    ///
    /// Used by the two paths that give a vital command back to the queue rather
    /// than settling it: a mid-flight disconnect, and a link that drops during a
    /// retry backoff. Both used to insert at index 0 unconditionally, which put
    /// an ordinary vital command **ahead of an urgent one that was already
    /// waiting** — the exact inversion the priority lane exists to prevent, and
    /// invisible until reconnect, when the re-send goes out first and the stop
    /// follows it. An urgent command still re-queues at 0, because it was at the
    /// front when it was picked up and the commands behind it are the ones it
    /// already outranked.
    private func requeueAtHead(_ command: QueuedCommand) {
        pending.insert(command, at: command.isUrgent ? 0 : headOfTheNonUrgent())
    }

    // MARK: The run loop

    private func runLoop() async {
        while !Task.isCancelled {
            guard connected, !pending.isEmpty else {
                await waitForWork()
                continue
            }
            let command = pending.removeFirst()
            await attempt(command)
        }
    }

    private func attempt(_ command: QueuedCommand) async {
        var attempts = 0
        while true {
            // Ask the gate again, here, with the write about to happen — not
            // back when the command was enqueued, which may have been an outage
            // and a policy reset ago. Asked before *every* attempt,
            // including retries, so a policy that changes mid-retry-schedule
            // stops the next write rather than the one after it.
            let operation: LitaOperation
            switch await verdict(for: command) {
            case .allowed(let approved):
                operation = approved
            case .denied(let reason):
                // Discarded, not retried and not re-queued. The gate did not
                // fail to answer; it answered no.
                complete(command, attempts: attempts, result: .failed(.unauthorized(reason)))
                return
            }

            // . `isVital` means "survives a transient failure", and for
            // everything level-valued that is the same thing as "may be sent
            // again". For an edge it is not: re-sending a press is a *second*
            // press, not another attempt at the same one. Computed from the
            // operation the gate approved — the thing that actually went on the
            // wire — and used by all three paths below that would otherwise
            // replay it: the retry, the mid-flight disconnect, and a link that
            // drops during a backoff.
            let mayBeResent = command.isVital && operation.isSafeToResend

            attempts += 1
            do {
                let response = try await executor.execute(operation)
                complete(command, attempts: attempts, result: .succeeded(response))
                return
            } catch {
                let failure = CommandFailure(error)

                // Losing the link mid-flight is not the command's fault. A vital
                // command goes back to the head of the queue and is re-sent when
                // the link returns; the attempt count restarts with it.
                if failure == .notConnected || isDisconnect(failure) {
                    // This command settles first: it failed before anything
                    // still queued behind it did.
                    if !mayBeResent {
                        complete(command, attempts: attempts, result: .failed(.notConnected))
                    }
                    markDisconnected()
                    // Re-queued *after* the prune, so the prune cannot drop it
                    // and the re-send finds it at the head.
                    if mayBeResent {
                        requeueAtHead(command)
                    }
                    return
                }

                let mayRetry =
                    mayBeResent
                    && failure.isTransient
                    && attempts < policy.maximumAttempts
                guard mayRetry else {
                    complete(command, attempts: attempts, result: .failed(failure))
                    return
                }
                await waitOutBackoff(backoff(afterAttempt: attempts))
                guard connected, !Task.isCancelled else {
                    // The link went down during the backoff. Same rule as above.
                    if mayBeResent && !Task.isCancelled {
                        requeueAtHead(command)
                    } else {
                        complete(
                            command, attempts: attempts,
                            result: .failed(Task.isCancelled ? .cancelled : .notConnected))
                    }
                    return
                }
                // Something urgent arrived while we were waiting. Step aside:
                // waking early achieves nothing if we then take the next retry
                // slot anyway. The command goes back in ahead of the ordinary
                // traffic but behind the stop, and its attempt count restarts
                // when it is picked up again — the same rule the re-queue on a
                // mid-flight disconnect uses, for the same reason: the attempts
                // it has left were budgeted against a failing machine, not
                // against having been asked to wait.
                if !command.isUrgent, pending.contains(where: \.isUrgent) {
                    pending.insert(command, at: headOfTheNonUrgent())
                    signalWork()
                    return
                }
            }
        }
    }

    /// The gate's answer for `command`, or a straight pass for one that never
    /// went through a gate.
    private func verdict(for command: QueuedCommand) async -> AuthorizationVerdict {
        guard let authorization = command.authorization else {
            return .allowed(command.operation)
        }
        guard let authorizer else {
            // Fail closed. A command that was gated on the way in and has no
            // gate to ask on the way out is not a command to guess about.
            return .denied(reason: "no authorizer is installed to re-check a gated command")
        }
        return await authorizer(command.operation, authorization)
    }

    /// Sleep out a retry backoff, unless an urgent command arrives first.
    ///
    /// . Putting a STOP at the head of the queue accomplishes nothing
    /// while the run loop is parked inside `Task.sleep`: the loop is not looking
    /// at the queue, so the stop waits out the full backoff — capped at four
    /// seconds by the shipping policy, on top of the attempts around it. So the
    /// wait is a continuation the actor can resume early instead.
    ///
    /// The early-return guard is not an optimisation. It closes the window
    /// where an urgent command is admitted after the failure but before this
    /// call: ``admit(_:)`` would have nothing to resume, and the wake-up would
    /// be lost.
    private func waitOutBackoff(_ duration: Duration) async {
        guard !pending.contains(where: \.isUrgent) else { return }
        backoffGeneration &+= 1
        let generation = backoffGeneration
        // Unstructured on purpose: cancelling the run loop must not cancel the
        // timer out from under a continuation that nothing else would resume.
        // `stop()` and `markDisconnected()` resume it directly instead.
        let timer = Task { [weak self] in
            try? await Task.sleep(for: duration)
            await self?.wakeFromBackoff(generation: generation)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            backoffWaiter = continuation
        }
        timer.cancel()
    }

    /// Resume a parked backoff on behalf of *its own* timer.
    ///
    /// `timer.cancel()` above cannot un-fire a timer that has already finished
    /// sleeping and is queued for its hop onto the actor. Woken early — by an
    /// urgent arrival, a disconnect or `stop()` — that stale hop still lands,
    /// and without this check it would resume whatever backoff happened to be
    /// parked by then: a *later* retry, cut short by an earlier command's
    /// expired timer. The generation makes a timer able to wake only the wait it
    /// was started for.
    private func wakeFromBackoff(generation: Int) {
        guard generation == backoffGeneration else { return }
        wakeFromBackoff()
    }

    /// Resume a parked backoff, if there is one. Idempotent.
    private func wakeFromBackoff() {
        guard let continuation = backoffWaiter else { return }
        backoffWaiter = nil
        continuation.resume()
    }

    private func isDisconnect(_ failure: CommandFailure) -> Bool {
        if case .link(.disconnected) = failure { return true }
        return false
    }

    /// Exponential, capped. Never a tight loop — that was the trap.
    ///
    /// Not private so the schedule can be asserted on directly; testing it by
    /// timing real retries would be slow and flaky.
    func backoff(afterAttempt attempt: Int) -> Duration {
        let multiplier = 1 << min(attempt - 1, 16)
        let scaled = policy.baseBackoff * multiplier
        return scaled < policy.maximumBackoff ? scaled : policy.maximumBackoff
    }

    private func complete(_ command: QueuedCommand, attempts: Int, result: CommandResult) {
        let outcome = CommandOutcome(
            id: command.id, operation: command.operation, attempts: attempts, result: result)
        if let waiter = waiters.removeValue(forKey: command.id) {
            switch result {
            case .succeeded(let response): waiter.resume(returning: response)
            case .failed(let failure): waiter.resume(throwing: failure)
            }
        }
        outcomes_.publish(outcome)
    }

    // MARK: Wake-up

    private func waitForWork() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if pendingWake || Task.isCancelled {
                pendingWake = false
                continuation.resume()
            } else {
                workSignal = continuation
            }
        }
    }

    private func signalWork() {
        if let continuation = workSignal {
            workSignal = nil
            continuation.resume()
        } else {
            pendingWake = true
        }
    }
}

// MARK: - LitaClient as an executor

extension LitaClient: CommandExecuting {

    /// Perform one ``LitaOperation``.
    ///
    /// A chunked FC10 write reports a single ``ModbusResponse/registersWritten``
    /// for the whole block rather than one per chunk: the queue's unit of work
    /// is the block, and `writeRegisters` already aborts on the first chunk that
    /// fails to echo.
    public func execute(_ operation: LitaOperation) async throws -> ModbusResponse {
        switch operation {
        case .readRegisters(let address, let quantity):
            return .holdingRegisters(
                try await readRegisters(address: address, quantity: quantity))
        case .readCoils(let address, let quantity):
            let frame = try ModbusEncoder.readCoils(address: address, quantity: quantity)
            return try await request(frame, expecting: .readCoils, coilCount: quantity)
        case .ff55(let frame):
            // . The send path the FF55 safety-model work held back until a frame was cleared.
            // The gate lets exactly one through, the accessory-list query the
            // owner approved; everything else on this channel is still refused
            // before it gets here. The module answers on `…2C10` itself, where
            // the session decodes it, so there is no reply to wait for.
            let bytes = FF55.encode(frame)
            await journal?.record(bytes, characteristic: "2C10", outcome: .outbound)
            try await link.write(bytes, to: BLEDeviceProfile.litaEventCharacteristicUUID)
            return .moduleFrameWritten

        case .writeCoil(let address, let on):
            return try await writeCoil(address: address, on: on)
        case .pressCoil(let address):
            return try await pressCoil(address: address)
        case .writeRegister(let address, let value):
            return try await writeRegister(address: address, value: value)
        case .writeRegisters(let address, let values):
            _ = try await writeRegisters(address: address, values: values)
            return .registersWritten(
                address: address, quantity: UInt16(truncatingIfNeeded: values.count))
        }
    }
}
