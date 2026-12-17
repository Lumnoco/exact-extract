import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

// MARK: - Harness

/// A ``CommandExecuting`` whose every answer is scripted.
///
/// Retry and backoff cannot be tested against a real link — a timeout that
/// happens on its own schedule is not a test. Here the failure is the input.
private actor StubExecutor: CommandExecuting {

    enum Step: Sendable {
        case succeed(ModbusResponse)
        case fail(CommandFailure)
    }

    private var script: [Step]
    private let fallback: Step
    /// Holds the *first* command in flight until the test releases it, so
    /// commands can be queued up behind one that is about to fail.
    private let gate: Gate?
    private(set) var calls: [LitaOperation] = []

    init(
        script: [Step] = [],
        fallback: Step = .succeed(.coilWritten(address: 0, on: true)),
        gate: Gate? = nil
    ) {
        self.script = script
        self.fallback = fallback
        self.gate = gate
    }

    func execute(_ operation: LitaOperation) async throws -> ModbusResponse {
        calls.append(operation)
        if calls.count == 1, let gate { await gate.wait() }
        let step = script.isEmpty ? fallback : script.removeFirst()
        switch step {
        case .succeed(let response): return response
        case .fail(let failure): throw failure
        }
    }

    var callCount: Int { calls.count }
}

/// Poll a condition until it holds or the deadline passes.
///
/// The queue does its work on its own task, so a test has to wait for it. This
/// waits on the *condition* rather than on a fixed sleep, so a slow machine
/// makes the suite slower rather than flakier.
private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(2),
    _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock().now + timeout
    while ContinuousClock().now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("timed out waiting for: \(description)", sourceLocation: sourceLocation)
}

/// The stand-in for "a vital command that must reach the machine": a
/// single-register write to the free-mode priority. The queue's rules (retry,
/// retention across a reconnect, ordering) do not depend on which register it
/// is; this one is a real, permitted write.
private let vitalWrite = LitaOperation.writeRegister(address: 0x05B3, value: 1)

/// A policy with backoffs short enough that a retry test finishes in
/// milliseconds. The *shape* of the backoff is tested separately.
private let fastPolicy = CommandQueue.Policy(
    maximumAttempts: 3, baseBackoff: .milliseconds(1), maximumBackoff: .milliseconds(4))

private func startedQueue(
    _ executor: StubExecutor,
    policy: CommandQueue.Policy = fastPolicy,
    connected: Bool = true
) async -> CommandQueue {
    let queue = CommandQueue(executor: executor, policy: policy)
    await queue.start()
    await queue.setConnected(connected)
    return queue
}

// MARK: - Tests

@Suite("Command queue")
struct CommandQueueTests {

    @Test("Commands run one at a time, in the order submitted")
    func fifoOrder() async throws {
        let executor = StubExecutor()
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        let operations: [LitaOperation] = [
            .writeCoil(address: 0x0096, on: true),
            .writeRegister(address: 0x05B3, value: 1),
            .readRegisters(address: 0x057C, quantity: 22),
        ]
        for operation in operations {
            await queue.submit(operation)
        }

        await waitUntil("all three commands ran") { await executor.callCount == 3 }
        #expect(await executor.calls == operations)
    }

    // MARK: Retry policy

    @Test("A non-vital command is attempted exactly once")
    func nonVitalDoesNotRetry() async throws {
        let executor = StubExecutor(fallback: .fail(.link(.timedOut)))
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        await #expect(throws: CommandFailure.link(.timedOut)) {
            try await queue.run(.bestEffort(.writeCoil(address: 0x0096, on: true)))
        }

        // The de1app trap: everything retried in tight loops, spamming logs and
        // acting on stale error state. A best-effort command gets one shot.
        #expect(await executor.callCount == 1)
    }

    @Test("A vital command retries up to the policy limit, then reports the last failure")
    func vitalRetriesToTheLimit() async throws {
        let executor = StubExecutor(fallback: .fail(.link(.timedOut)))
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        await #expect(throws: CommandFailure.link(.timedOut)) {
            try await queue.run(.vital(vitalWrite))
        }

        #expect(await executor.callCount == fastPolicy.maximumAttempts)
    }

    @Test("A vital command that succeeds on a retry reports success and its attempt count")
    func vitalSucceedsOnRetry() async throws {
        let executor = StubExecutor(script: [
            .fail(.link(.timedOut)),
            .succeed(.registerWritten(address: 0x05B3, value: 1)),
        ])
        let queue = await startedQueue(executor)
        var outcomes = await queue.outcomes().makeAsyncIterator()
        defer { Task { await queue.stop() } }

        let response = try await queue.run(.vital(vitalWrite))

        #expect(response == .registerWritten(address: 0x05B3, value: 1))
        let outcome = await outcomes.next()
        #expect(outcome?.attempts == 2)
        #expect(outcome?.succeeded == true)
    }

    @Test("A Modbus exception is never retried, however vital the command")
    func exceptionsAreNotRetried() async throws {
        let refusal = CommandFailure.modbus(
            .exception(function: .writeSingleCoil, code: .illegalDataAddress))
        let executor = StubExecutor(fallback: .fail(refusal))
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        await #expect(throws: refusal) {
            try await queue.run(.vital(.writeCoil(address: 0x009A, on: true)))
        }

        // The machine understood and said no. The DE1 refuses Clean and Descale
        // without a priming sequence; we expect the Lita to gate commands too,
        // and a refusal is information, not noise to retry through.
        #expect(await executor.callCount == 1)
        #expect(!refusal.isTransient)
    }

    // MARK: Edge-triggered presses are never re-sent

    /// A press is `FF00` then `0000`, and that pair *is* the command.
    /// The queue retries a vital command by re-executing the **whole**
    /// operation, so a retry is a complete second press — and against a toggle
    /// coil a second press on a machine that has just stopped **starts** it.
    ///
    /// The failure that matters is not a lost write, it is a lost *echo*: both
    /// writes reached the machine, the shot stopped, and the acknowledgement of
    /// the second one never came back. The queue cannot tell that apart from a
    /// write that never landed, which is why the answer has to be "never re-send
    /// it" rather than "re-send it when it is safe to".
    @Test("A vital coil press is attempted once — a transient failure must not re-press")
    func vitalPressIsNeverRetried() async throws {
        let executor = StubExecutor(fallback: .fail(.link(.timedOut)))
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        // Exactly how `DashboardModel.sendStop` submits it: vital and urgent.
        await #expect(throws: CommandFailure.link(.timedOut)) {
            try await queue.run(.vital(.pressCoil(address: LitaCoil.make), urgent: true))
        }

        // One press reached the machine. A stop that fails is surfaced to the
        // operator through `lastDenial`; the STM32 self-terminates the
        // shot anyway, so silently re-pressing buys nothing and risks
        // a restart.
        #expect(
            await executor.callCount == 1,
            "the press was re-sent — a second edge on a toggle coil is a START")
    }

    /// The other replay path, and the one that survives a reconnect: a vital
    /// command lost to a mid-flight disconnect goes back to the head of the
    /// queue and is re-sent when the link returns (`requeueAtHead`). For a press
    /// that is the same duplicate edge, delayed by the outage.
    @Test("A press lost to a mid-flight disconnect fails rather than replaying on reconnect")
    func midFlightDisconnectDoesNotReplayAPress() async throws {
        let executor = StubExecutor(script: [.fail(.link(.disconnected("radio")))])
        let queue = await startedQueue(executor)
        let log = await OutcomeLog(watching: queue)
        defer { Task { await queue.stop() } }

        let press = LitaOperation.pressCoil(address: LitaCoil.make)
        await queue.submit(.vital(press, urgent: true))
        await waitUntil("the mid-flight disconnect was handled") {
            await queue.isConnected == false
        }

        #expect(await executor.callCount == 1)
        #expect(
            await queue.pendingCommands.isEmpty,
            "the press was kept for replay on reconnect")
        // Told, not dropped in silence: the caller has to be able to say the
        // stop did not land.
        #expect(await log.failure(for: press) == .notConnected)

        // Reconnect, then run something behind it. The queue is serial and a
        // re-queued press would sit at the *head*, so if the press is going to
        // be replayed at all it is replayed before this — which makes the
        // assertion an ordering fact rather than a wait on a timer.
        await queue.setConnected(true)
        await queue.submit(.bestEffort(vitalWrite))
        await waitUntil("the command behind the outage ran") {
            await executor.calls.contains(vitalWrite)
        }
        #expect(
            await executor.calls == [press, vitalWrite],
            "the press was replayed after the reconnect")
    }

    /// not a replay but a *late first send*. A press's meaning is
    /// decided by the machine's state when it lands, so a press held
    /// through an outage lands on a machine nobody has looked at since. If the
    /// shot ended by itself meanwhile, the "stop" is a START.
    @Test("A press submitted while the link is down fails at once")
    func pressWhileDisconnectedIsNotHeldForTheReconnect() async throws {
        let executor = StubExecutor()
        let queue = await startedQueue(executor, connected: false)
        let log = await OutcomeLog(watching: queue)
        defer { Task { await queue.stop() } }

        let press = LitaOperation.pressCoil(address: LitaCoil.make)
        await queue.submit(.vital(press, urgent: true))

        await waitUntil("the press was failed") { await log.failure(for: press) != nil }
        #expect(await log.failure(for: press) == .notConnected)
        #expect(await queue.pendingCommands.isEmpty, "the press was held for the reconnect")

        await queue.setConnected(true)
        await queue.submit(.bestEffort(vitalWrite))
        await waitUntil("the command after the outage ran") {
            await executor.calls.contains(vitalWrite)
        }
        #expect(await executor.calls == [vitalWrite])
    }

    @Test("A press still waiting when the link drops is failed, not kept")
    func pendingPressIsDroppedOnDisconnect() async throws {
        let gate = Gate()
        let executor = StubExecutor(
            script: [.fail(.link(.disconnected("radio")))], gate: gate)
        let queue = await startedQueue(executor)
        let log = await OutcomeLog(watching: queue)
        defer { Task { await queue.stop() } }

        // A read in flight, the press queued behind it, then the link drops.
        let read = LitaOperation.readRegisters(address: 0x057C, quantity: 22)
        await queue.submit(.vital(read))
        await waitUntil("the read is in flight") { await executor.calls.count == 1 }
        let press = LitaOperation.pressCoil(address: LitaCoil.make)
        await queue.submit(.vital(press))
        await gate.open()

        await waitUntil("the press was failed") { await log.failure(for: press) != nil }
        #expect(await log.failure(for: press) == .notConnected)
        #expect(await !queue.pendingCommands.contains { $0.operation == press })
        // The read is still vital and still safe to send again.
        #expect(await queue.pendingCommands.contains { $0.operation == read })
    }

    /// Stated on the operation rather than at the three replay sites, so a new
    /// case cannot quietly inherit "safe to re-send" by default. Exhaustive on
    /// purpose — the same reason `SafetyPolicy`'s switch is (see
    /// ``LitaOperation/ff55(_:)``).
    @Test("Only a coil press is unsafe for the queue to re-send on its own")
    func onlyPressesAreUnsafeToResend() {
        #expect(!LitaOperation.pressCoil(address: LitaCoil.make).isSafeToResend)

        for operation: LitaOperation in [
            .readRegisters(address: 0x057C, quantity: 22),
            .readCoils(address: 0x0060, quantity: 8),
            .writeCoil(address: 0x0096, on: true),
            .writeRegister(address: 0x05B3, value: 1),
            .writeRegisters(address: 0x0183, values: [1, 2]),
            .ff55(FF55.Frame(standing: 0x0259, command: 0x20, payload: [0x50])),
        ] {
            #expect(operation.isSafeToResend, "\(operation) became unsafe to re-send")
        }
    }

    @Test("Backoff grows and is capped, so retries are never a tight loop")
    func backoffIsBoundedAndGrowing() async {
        let policy = CommandQueue.Policy(
            maximumAttempts: 8, baseBackoff: .milliseconds(100), maximumBackoff: .milliseconds(500)
        )
        let queue = CommandQueue(executor: StubExecutor(), policy: policy)

        let delays = await (1...5).asyncMap { await queue.backoff(afterAttempt: $0) }

        #expect(delays[0] == .milliseconds(100))
        #expect(delays[1] == .milliseconds(200))
        #expect(delays[2] == .milliseconds(400))
        #expect(delays[3] == .milliseconds(500))  // capped
        #expect(delays[4] == .milliseconds(500))
    }

    // MARK: Connection rules

    @Test("A non-vital command submitted while disconnected fails at once")
    func nonVitalRejectedWhileDisconnected() async throws {
        let executor = StubExecutor()
        let queue = await startedQueue(executor, connected: false)
        defer { Task { await queue.stop() } }

        await #expect(throws: CommandFailure.notConnected) {
            try await queue.run(.bestEffort(.writeRegister(address: 0x05B3, value: 1)))
        }

        // Not queued for later: a slider value that lands thirty seconds late,
        // against a machine in a different state, is worse than a write that
        // never happened.
        #expect(await executor.callCount == 0)
        #expect(await queue.pendingCommands.isEmpty)
    }

    @Test("A vital command waits out a disconnect and is sent on reconnect")
    func vitalSurvivesReconnect() async throws {
        let executor = StubExecutor()
        let queue = await startedQueue(executor, connected: false)
        defer { Task { await queue.stop() } }

        await queue.submit(.vital(vitalWrite))
        #expect(await executor.callCount == 0)
        #expect(await queue.pendingCommands.count == 1)

        await queue.setConnected(true)

        // This is despresso's "settings re-sent on reconnect".
        await waitUntil("the vital command ran after reconnect") {
            await executor.callCount == 1
        }
        #expect(await executor.calls == [vitalWrite])
    }

    @Test("Losing the link drops pending non-vital commands and keeps vital ones")
    func disconnectPrunesTheQueue() async throws {
        // Block the queue on a command that never returns, so the rest stay
        // pending and observable.
        let gate = Gate()
        let executor = GatedExecutor(gate: gate)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.start()
        await queue.setConnected(true)
        defer { Task { await queue.stop() } }

        await queue.submit(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))
        await waitUntil("the first command is in flight") { await executor.callCount == 1 }

        await queue.submit(.bestEffort(.writeRegister(address: 0x05B3, value: 1)))
        await queue.submit(.vital(vitalWrite))
        #expect(await queue.pendingCommands.count == 2)

        await queue.setConnected(false)

        let pending = await queue.pendingCommands
        #expect(pending.count == 1)
        #expect(pending.first?.operation == vitalWrite)
        await gate.open()
    }

    // MARK: Coalescing

    @Test("A newer command supersedes a pending one with the same key")
    func coalescingSupersedes() async throws {
        let gate = Gate()
        let executor = GatedExecutor(gate: gate)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.start()
        await queue.setConnected(true)
        var outcomes = await queue.outcomes().makeAsyncIterator()
        defer { Task { await queue.stop() } }

        // Occupy the queue so the next two both sit pending.
        await queue.submit(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))
        await waitUntil("the first command is in flight") { await executor.callCount == 1 }

        await queue.submit(.writeRegister(address: 0x05B3, value: 3), coalescingKey: "pressure")
        await queue.submit(.writeRegister(address: 0x05B3, value: 9), coalescingKey: "pressure")

        let pending = await queue.pendingCommands
        #expect(pending.count == 1)
        // Only the newest value survives — the machine has no use for a target
        // that was true for eight milliseconds.
        #expect(pending.first?.operation == .writeRegister(address: 0x05B3, value: 9))

        let superseded = await outcomes.next()
        #expect(superseded?.failure == .superseded)
        await gate.open()
    }

    @Test("A caller awaiting a superseded command is resumed, not stranded")
    func supersededCallerIsResumed() async throws {
        let gate = Gate()
        let executor = GatedExecutor(gate: gate)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.start()
        await queue.setConnected(true)
        defer { Task { await queue.stop() } }

        await queue.submit(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))
        await waitUntil("the first command is in flight") { await executor.callCount == 1 }

        let first = Task {
            try await queue.run(
                QueuedCommand(
                    operation: .writeRegister(address: 0x05B3, value: 3),
                    coalescingKey: "pressure"))
        }
        await waitUntil("the first write is pending") { await queue.pendingCommands.count == 1 }

        await queue.submit(.writeRegister(address: 0x05B3, value: 9), coalescingKey: "pressure")

        await #expect(throws: CommandFailure.superseded) { try await first.value }
        await gate.open()
    }

    @Test("Commands with different keys do not supersede each other")
    func coalescingIsPerKey() async throws {
        let gate = Gate()
        let executor = GatedExecutor(gate: gate)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.start()
        await queue.setConnected(true)
        defer { Task { await queue.stop() } }

        await queue.submit(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))
        await waitUntil("the first command is in flight") { await executor.callCount == 1 }

        await queue.submit(.writeRegister(address: 0x05B3, value: 3), coalescingKey: "pressure")
        await queue.submit(.writeRegister(address: 0x0183, value: 930), coalescingKey: "temp")

        #expect(await queue.pendingCommands.count == 2)
        await gate.open()
    }

    // MARK: Outcomes and teardown

    @Test("Every outcome names the command it belongs to")
    func outcomesAreAttributed() async throws {
        let executor = StubExecutor(script: [
            .succeed(.coilWritten(address: 0x0096, on: true)),
            .fail(.link(.timedOut)),
        ])
        let queue = await startedQueue(executor)
        var outcomes = await queue.outcomes().makeAsyncIterator()
        defer { Task { await queue.stop() } }

        let firstID = await queue.submit(.writeCoil(address: 0x0096, on: true))
        let secondID = await queue.submit(.writeCoil(address: 0x0096, on: false))

        let first = await outcomes.next()
        let second = await outcomes.next()

        #expect(first?.id == firstID)
        #expect(first?.succeeded == true)
        #expect(second?.id == secondID)
        // No shared mutable error state: the failure travels attached to the one
        // command it describes, so it cannot go stale under a later reader.
        #expect(second?.failure == .link(.timedOut))
    }

    @Test("Stopping the queue fails everything still pending rather than dropping it")
    func stopCancelsPending() async throws {
        let gate = Gate()
        let executor = GatedExecutor(gate: gate)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.start()
        await queue.setConnected(true)

        await queue.submit(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))
        await waitUntil("the first command is in flight") { await executor.callCount == 1 }

        let waiting = Task {
            try await queue.run(.vital(vitalWrite))
        }
        await waitUntil("the vital command is pending") { await queue.pendingCommands.count == 1 }

        await queue.stop()

        await #expect(throws: CommandFailure.cancelled) { try await waiting.value }
        await gate.open()
    }

    @Test("A link error that means 'disconnected' re-queues a vital command instead of failing it")
    func midFlightDisconnectRequeuesVital() async throws {
        let executor = StubExecutor(script: [.fail(.link(.disconnected("radio")))])
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        await queue.submit(.vital(vitalWrite))
        // Wait on the queue noticing the disconnect, not on the queue being
        // non-empty: it is non-empty the instant it is submitted, which would
        // let this pass before the command had run at all.
        await waitUntil("the mid-flight disconnect was handled") {
            await queue.isConnected == false
        }

        // It did not consume its retry budget on a failure that was the link's
        // fault, and it did not fail the caller.
        #expect(await executor.callCount == 1)
        #expect(await queue.pendingCommands.count == 1)

        await queue.setConnected(true)
        await waitUntil("it was re-sent on reconnect") { await executor.callCount == 2 }
    }

    // MARK: A disconnect the queue learns about from a failure

    /// The two writes queued behind the failing command. `0x0096` on = start a
    /// shot, which is the reason this bug mattered.
    private static let staleWrites: [LitaOperation] = [
        .writeRegister(address: 0x05B3, value: 1),
        .writeCoil(address: 0x0096, on: true),
    ]

    /// A vital command in flight and about to fail with a link error, with two
    /// non-vital writes queued behind it. The shape of the stranded-command fix bug.
    private func outageWithNonVitalBehindIt() async -> (
        queue: CommandQueue, executor: StubExecutor, gate: Gate, log: OutcomeLog
    ) {
        let gate = Gate()
        let executor = StubExecutor(
            script: [.fail(.link(.disconnected("radio")))], gate: gate)
        let queue = await startedQueue(executor)
        let log = await OutcomeLog(watching: queue)

        await queue.submit(.vital(vitalWrite))
        await waitUntil("the vital command is in flight") { await executor.callCount == 1 }

        for write in Self.staleWrites {
            await queue.submit(.bestEffort(write))
        }
        await waitUntil("both non-vital writes are queued") {
            await queue.pendingCommands.count == 2
        }
        return (queue, executor, gate, log)
    }

    @Test("A disconnect found through a command failure drops the non-vital commands behind it")
    func midFlightDisconnectPrunesNonVital() async throws {
        let (queue, _, gate, log) = await outageWithNonVitalBehindIt()
        defer { Task { await queue.stop() } }

        await gate.open()
        await waitUntil("the mid-flight disconnect was handled") {
            await queue.isConnected == false
        }

        // Only the vital command survives, and the two stale writes were told
        // they are not going to happen rather than left to rot in the queue.
        #expect(await queue.pendingCommands.map(\.operation) == [vitalWrite])
        for write in Self.staleWrites {
            await waitUntil("\(write) failed with notConnected") {
                await log.failure(for: write) == .notConnected
            }
        }
    }

    @Test("Nothing non-vital submitted before an outage is sent after the reconnect")
    func nonVitalNeverReplaysAcrossAnOutage() async throws {
        let (queue, executor, gate, log) = await outageWithNonVitalBehindIt()
        defer { Task { await queue.stop() } }

        await gate.open()
        await waitUntil("the mid-flight disconnect was handled") {
            await queue.isConnected == false
        }
        // The link-state stream reports the same outage a moment later, the way
        // `LitaSession.handle(linkState:)` does. Arriving second must not make
        // it a no-op.
        await queue.setConnected(false)

        await queue.setConnected(true)
        await waitUntil("the vital command was re-sent") { await executor.callCount == 2 }
        await waitUntil("the queue drained") { await queue.pendingCommands.isEmpty }

        // Two calls, both the vital one: nothing from before the outage was
        // replayed after it.
        #expect(await executor.calls == [vitalWrite, vitalWrite])
        for write in Self.staleWrites {
            #expect(await log.failure(for: write) == .notConnected)
        }
    }

    // MARK: The priority lane

    /// A stop, as the queue sees one.
    private static let stop = LitaOperation.pressCoil(address: 0x0096)
    /// A stop that may wait out an outage: a level write, safe to send again.
    /// A press may not, so the re-queue ordering tests use this.
    private static let levelStop = LitaOperation.writeRegister(address: 0x065F, value: 0)

    @Test("An urgent command cuts a retry backoff short and is written before the retry")
    func urgentPreemptsTheBackoff() async throws {
        // Half a minute of backoff: long enough that nothing but genuine
        // pre-emption gets the stop out inside this test's patience. Head
        // insertion on its own leaves the run loop parked inside `Task.sleep`,
        // not looking at the queue, and this times out — which is the whole
        // point of picking a duration no `waitUntil` will sit through.
        let glacial = CommandQueue.Policy(
            maximumAttempts: 3, baseBackoff: .seconds(30), maximumBackoff: .seconds(30))
        let executor = StubExecutor(script: [.fail(.link(.timedOut))])
        let queue = await startedQueue(executor, policy: glacial)
        defer { Task { await queue.stop() } }

        await queue.submit(.vital(vitalWrite))
        await waitUntil("the vital command's first attempt was made") {
            await executor.callCount == 1
        }

        await queue.submit(.bestEffort(Self.stop, urgent: true))

        await waitUntil("the stop and the retry both ran") { await executor.callCount == 3 }
        // The stop went out *between* the two attempts of the vital command,
        // not after them. On the shipping policy those two attempts are a
        // couple of two-second timeouts and up to four seconds of backoff, with
        // the pump running throughout.
        #expect(
            await executor.calls == [
                vitalWrite, Self.stop, vitalWrite,
            ])
    }

    @Test("Urgent commands jump the queue but keep their order among themselves")
    func urgentCommandsKeepTheirRelativeOrder() async throws {
        let gate = Gate()
        let executor = GatedExecutor(gate: gate)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.start()
        await queue.setConnected(true)
        defer { Task { await queue.stop() } }

        // Occupy the runner so everything after this sits pending and can be
        // inspected as an ordering rather than raced as a timing.
        await queue.submit(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))
        await waitUntil("the first command is in flight") { await executor.callCount == 1 }

        await queue.submit(.bestEffort(.writeRegister(address: 0x05B3, value: 1)))
        await queue.submit(.bestEffort(Self.stop, urgent: true))
        await queue.submit(.bestEffort(.writeCoil(address: 0x009A, on: false), urgent: true))
        await queue.submit(.bestEffort(.writeRegister(address: 0x05B3, value: 2)))

        // Both urgent commands are ahead of both ordinary ones, and the second
        // stop is still behind the first: two stops in a row is not a reason to
        // send them backwards.
        #expect(
            await queue.pendingCommands.map(\.operation) == [
                Self.stop,
                .writeCoil(address: 0x009A, on: false),
                .writeRegister(address: 0x05B3, value: 1),
                .writeRegister(address: 0x05B3, value: 2),
            ])
        await gate.open()
    }

    @Test("An urgent command outranks a vital one re-queued at the head by a disconnect")
    func urgentOutranksAReQueuedVital() async throws {
        let executor = StubExecutor(script: [.fail(.link(.disconnected("radio")))])
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        await queue.submit(.vital(vitalWrite))
        await waitUntil("the mid-flight disconnect was handled") {
            await queue.isConnected == false
        }

        // The stranded-command fix re-queue puts the vital command at index 0. A stop
        // admitted afterwards still goes in front of it.
        await queue.submit(QueuedCommand(operation: Self.levelStop, isVital: true, isUrgent: true))
        #expect(
            await queue.pendingCommands.map(\.operation) == [
                Self.levelStop, vitalWrite,
            ])

        await queue.setConnected(true)
        await waitUntil("both were sent") { await executor.callCount == 3 }
        #expect(
            await executor.calls == [
                vitalWrite, Self.levelStop, vitalWrite,
            ])
    }

    @Test("A vital command re-queued by a disconnect goes behind an urgent one already waiting")
    func reQueuedVitalDoesNotJumpAWaitingUrgent() async throws {
        // The mirror image of `urgentOutranksAReQueuedVital`, and the order the
        // two events happen in is the whole test: there the stop arrives after
        // the re-queue, here it is already waiting when the re-queue happens.
        // Inserting at index 0 satisfies the first case and inverts the second,
        // which is why the re-queue asks where the non-urgent traffic starts
        // rather than assuming it starts at the front.
        let gate = Gate()
        let executor = StubExecutor(
            script: [.fail(.link(.disconnected("radio")))], gate: gate)
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        await queue.submit(.vital(vitalWrite))
        await waitUntil("the vital command is in flight") { await executor.callCount == 1 }

        // Vital and safe to re-send, so it survives the prune a disconnect does
        // and is still there to be jumped. (A press would not: .)
        await queue.submit(QueuedCommand(operation: Self.levelStop, isVital: true, isUrgent: true))
        await gate.open()

        await waitUntil("the mid-flight disconnect was handled") {
            await queue.isConnected == false
        }
        #expect(
            await queue.pendingCommands.map(\.operation) == [
                Self.levelStop, vitalWrite,
            ])

        // And the order survives the reconnect, which is where it would have
        // been felt: the stop goes out first.
        await queue.setConnected(true)
        await waitUntil("both were sent after the reconnect") { await executor.callCount == 3 }
        #expect(
            await executor.calls == [
                vitalWrite, Self.levelStop, vitalWrite,
            ])
    }

    // MARK: Re-authorisation at execute time

    /// A command that reached the queue through a gate — the shape
    /// ``LitaSession/sendControl(_:vital:urgent:coalescingKey:)`` submits.
    private static func gated(_ operation: LitaOperation, vital: Bool = true) -> QueuedCommand {
        QueuedCommand(
            operation: operation,
            isVital: vital,
            authorization: CommandAuthorization(spentConfirmation: 0x0096))
    }

    @Test("The gate is asked with the write about to happen, not when the command was accepted")
    func authorizationHappensAtExecuteTime() async throws {
        let holdOpen = Gate()
        let executor = StubExecutor(gate: holdOpen)
        let policy = GateStub()
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.setAuthorizer { operation, authorization in
            await policy.decide(operation, authorization)
        }
        await queue.start()
        await queue.setConnected(true)
        let log = await OutcomeLog(watching: queue)
        defer { Task { await queue.stop() } }

        // Occupy the runner so the gated command waits its turn.
        await queue.submit(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))
        await waitUntil("the first command is in flight") { await executor.callCount == 1 }

        await queue.submit(Self.gated(Self.stop))
        // Accepted while the gate was open; the gate closes while it waits. No
        // disconnect anywhere in this test — that is the case a
        // drop-everything-on-reconnect rule would miss entirely.
        await policy.allow(false)
        await holdOpen.open()

        await waitUntil("the press was refused") {
            await log.failure(for: Self.stop) == .unauthorized("policy revoked")
        }
        #expect(await !executor.calls.contains(Self.stop))
        // Discarded, not retried: one refusal, one outcome, however vital it is.
        #expect(await log.outcomes.filter { $0.operation == Self.stop }.count == 1)
        #expect(await queue.pendingCommands.isEmpty)
    }

    @Test("A refused command is reported on the outcome stream rather than evaporating")
    func refusalIsObservable() async throws {
        let executor = StubExecutor()
        let policy = GateStub(allowing: false)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.setAuthorizer { operation, authorization in
            await policy.decide(operation, authorization)
        }
        await queue.start()
        await queue.setConnected(true)
        defer { Task { await queue.stop() } }

        // There is no logging framework in this repo, so the outcome stream is
        // the whole of the record. A caller awaiting the command is told too.
        await #expect(throws: CommandFailure.unauthorized("policy revoked")) {
            try await queue.run(Self.gated(Self.stop))
        }
        #expect(await executor.callCount == 0)
    }

    @Test("A command that never went through a gate is never shown to one")
    func ungatedCommandsAreNotReAuthorized() async throws {
        let executor = StubExecutor()
        let policy = GateStub(allowing: false)
        let queue = CommandQueue(executor: executor, policy: fastPolicy)
        await queue.setAuthorizer { operation, authorization in
            await policy.decide(operation, authorization)
        }
        await queue.start()
        await queue.setConnected(true)
        defer { Task { await queue.stop() } }

        // Reads and diagnostics go straight to the queue. There was no check on
        // the way in, so there is no check to repeat — asking a closed gate
        // about them would make `commands` unusable for the job it is public
        // for.
        _ = try await queue.run(.bestEffort(.readRegisters(address: 0x057C, quantity: 22)))

        #expect(await executor.callCount == 1)
        #expect(await policy.asked.isEmpty)
    }

    @Test("A gated command with no gate installed is discarded rather than sent")
    func missingAuthorizerFailsClosed() async throws {
        let executor = StubExecutor()
        let queue = await startedQueue(executor)
        defer { Task { await queue.stop() } }

        await #expect(throws: CommandFailure.self) {
            try await queue.run(Self.gated(Self.stop))
        }
        // Fail closed. A command that was gated on the way in, with nothing left
        // to ask on the way out, is the worst possible thing to guess about.
        #expect(await executor.callCount == 0)
    }
}

// MARK: - A stand-in for the safety gate

/// Answers the queue's execute-time authorisation question on demand.
///
/// The real gate is ``SafetyPolicy``, exercised through ``LitaSession`` in
/// `LitaSessionTests`. Here the answer is the input, so the queue's own
/// behaviour — discard, do not retry, publish the outcome — can be tested
/// without staging a policy state to produce each answer.
private actor GateStub {
    private(set) var asked: [LitaOperation] = []
    private var allowing: Bool

    init(allowing: Bool = true) { self.allowing = allowing }

    func allow(_ value: Bool) { allowing = value }

    func decide(
        _ operation: LitaOperation, _ authorization: CommandAuthorization
    ) -> AuthorizationVerdict {
        asked.append(operation)
        return allowing ? .allowed(operation) : .denied(reason: "policy revoked")
    }
}

// MARK: - Outcome log

/// Every outcome the queue publishes, kept so an assertion can be a poll that
/// times out rather than an `await` that hangs.
///
/// Awaiting the outcome of a command directly is fine when the command ends.
/// The stranded-command fix bug is a command that *never* ends, so a test written that way
/// hangs the whole suite instead of failing it — which is how this took ten
/// minutes to learn once already.
private actor OutcomeLog {
    private(set) var outcomes: [CommandOutcome] = []

    init(watching queue: CommandQueue) async {
        let stream = await queue.outcomes()
        Task { [weak self] in
            for await outcome in stream { await self?.record(outcome) }
        }
    }

    private func record(_ outcome: CommandOutcome) { outcomes.append(outcome) }

    /// How the first command for `operation` ended, or `nil` if none has.
    func failure(for operation: LitaOperation) -> CommandFailure? {
        outcomes.first { $0.operation == operation }?.failure
    }
}

// MARK: - Gated executor

/// Holds a command in flight until released, so a test can inspect the queue
/// while something is running.
private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor GatedExecutor: CommandExecuting {
    private let gate: Gate
    private(set) var callCount = 0

    init(gate: Gate) { self.gate = gate }

    func execute(_ operation: LitaOperation) async throws -> ModbusResponse {
        callCount += 1
        if callCount == 1 { await gate.wait() }
        return .coilWritten(address: 0, on: true)
    }
}

extension Sequence where Element: Sendable {
    /// `map` for an async transform. The standard library has no async `map`.
    fileprivate func asyncMap<T>(_ transform: (Element) async -> T) async -> [T] {
        var result: [T] = []
        for element in self { result.append(await transform(element)) }
        return result
    }
}
