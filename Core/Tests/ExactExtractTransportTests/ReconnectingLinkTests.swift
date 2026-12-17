import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

// MARK: - Harness

/// Poll a condition until it holds or the deadline passes.
///
/// Reconnection happens on its own task, so a test has to wait for it. Waiting
/// on the *condition* rather than on a fixed sleep makes a slow machine slower
/// rather than flakier.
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

/// Assert a condition *keeps* being true for a while.
///
/// The mirror image of `waitUntil`, and the only honest way to test that
/// something does **not** happen: "no reconnect occurred" cannot be observed at
/// an instant, only over an interval.
private func expectStable(
    _ description: String,
    for duration: Duration = .milliseconds(120),
    _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock().now + duration
    while ContinuousClock().now < deadline {
        if await !condition() {
            Issue.record("stopped holding: \(description)", sourceLocation: sourceLocation)
            return
        }
        try? await Task.sleep(for: .milliseconds(4))
    }
}

/// Backoffs short enough that a reconnect test finishes in milliseconds. The
/// *shape* of the schedule is asserted separately, against the real numbers.
private let fastPolicy = ReconnectingLink.Policy(
    baseBackoff: .milliseconds(1), maximumBackoff: .milliseconds(4))

/// A link that can be told to fail its next few connect attempts.
///
/// ``SimulatedLitaPeripheral`` always connects, which is right for every other
/// suite and useless here: the retry path only exists for attempts that fail.
/// This wraps a real simulated machine so a *successful* attempt still produces
/// a working Modbus link, and only the failures are synthetic.
///
/// A failed attempt publishes `.scanning` then `.failed(.peripheralNotFound)`,
/// which is what ``CoreBluetoothCentral`` does when a scan times out with no
/// name-prefix match.
private actor UnreliableLink: PeripheralLink {

    let machine: SimulatedLitaPeripheral
    private var failuresRemaining: Int
    private let states = LinkStateBroadcaster()
    private(set) var connectAttempts = 0

    nonisolated var profile: BLEDeviceProfile { machine.profile }

    /// - Parameter failuresBeforeSuccess: how many attempts to reject before
    ///   letting one through. `Int.max` never succeeds.
    init(
        machine: SimulatedLitaPeripheral = SimulatedLitaPeripheral(),
        failuresBeforeSuccess: Int = 0
    ) {
        self.machine = machine
        self.failuresRemaining = failuresBeforeSuccess
    }

    /// Make the next `count` attempts fail.
    func failNext(_ count: Int) { failuresRemaining = count }

    func connect() async throws {
        connectAttempts += 1
        guard failuresRemaining <= 0 else {
            failuresRemaining -= 1
            states.update(.scanning)
            states.update(.failed(.peripheralNotFound))
            throw LinkError.peripheralNotFound
        }
        states.update(.scanning)
        states.update(.connecting)
        try await machine.connect()
        states.update(.ready)
    }

    func disconnect() async {
        await machine.disconnect()
        states.update(.disconnected)
    }

    /// Drop the link without anyone asking, as ``SimulatedLitaPeripheral`` does.
    func simulateDrop() async {
        await machine.simulateDrop()
        states.update(.failed(.disconnected("radio link lost")))
    }

    func state() async -> LinkState { states.state }
    func stateUpdates() async -> AsyncStream<LinkState> { states.stream() }
    func notifications() async -> AsyncStream<InboundFrame> { await machine.notifications() }
    func write(_ bytes: [UInt8]) async throws { try await machine.write(bytes) }
    func maximumWriteLength() async -> Int { await machine.maximumWriteLength() }
}

/// Collects everything a link publishes on its state stream.
private actor StateRecorder {
    private(set) var states: [LinkState] = []
    func record(_ state: LinkState) { states.append(state) }
    func count(of state: LinkState) -> Int { states.filter { $0 == state }.count }
    func contains(_ state: LinkState) -> Bool { states.contains(state) }
}

@discardableResult
private func recordStates(of link: ReconnectingLink, into recorder: StateRecorder) async -> Task<
    Void, Never
> {
    let stream = await link.stateUpdates()
    return Task { for await state in stream { await recorder.record(state) } }
}

// MARK: - Tests

@Suite("Reconnecting link")
struct ReconnectingLinkTests {

    // MARK: The deliberate/unexpected distinction

    @Test("A deliberate disconnect is never followed by a reconnect")
    func hangUpDoesNotReconnect() async throws {
        let machine = SimulatedLitaPeripheral()
        let link = ReconnectingLink(wrapping: machine, policy: fastPolicy)
        defer { Task { await link.shutdown() } }

        try await link.connect()
        await link.disconnect()

        // The whole point of storing intent rather than sniffing the disconnect
        // reason. If this ever regresses, the app becomes impossible to hang up
        // from: every "disconnect" button press would be undone a millisecond
        // later by the supervisor.
        #expect(await link.isReconnectionArmed == false)
        await expectStable("the machine stays disconnected") {
            await machine.state() == .disconnected
        }
        #expect(await link.state() == .disconnected)
    }

    @Test("An unexpected drop brings the link back on its own")
    func dropReconnects() async throws {
        let machine = SimulatedLitaPeripheral()
        let link = ReconnectingLink(wrapping: machine, policy: fastPolicy)
        defer { Task { await link.shutdown() } }

        try await link.connect()
        #expect(await link.state() == .ready)

        await machine.simulateDrop()

        await waitUntil("the link came back by itself") { await link.state() == .ready }
        // The counter is reset by the success, so a link that flaps once an
        // hour gets a fast first retry every time rather than inheriting the
        // schedule from the last outage.
        #expect(await link.reconnectAttempts == 0)
    }

    @Test("Reconnect attempts appear on the link state stream instead of the link going quiet")
    func attemptsAreObservable() async throws {
        let underlying = UnreliableLink()
        let link = ReconnectingLink(wrapping: underlying, policy: fastPolicy)
        let recorder = StateRecorder()
        defer { Task { await link.shutdown() } }

        // Subscribed before connecting, so the replayed state is the known
        // `.disconnected` and the count below is exact rather than dependent on
        // how far the forwarder had got.
        let pump = await recordStates(of: link, into: recorder)
        defer { pump.cancel() }

        try await link.connect()
        await underlying.failNext(2)
        await underlying.simulateDrop()

        await waitUntil("the link came back") { await link.state() == .ready }

        // Four `.scanning`s: the deliberate connect, then two rejected
        // reconnect attempts, then the one that worked. Each attempt is visible
        // on the stream, so a UI bound to it shows the app trying rather than a
        // frozen "disconnected" that is indistinguishable from a hang.
        await waitUntil("every attempt was observed") {
            await recorder.count(of: .scanning) == 4
        }
        #expect(await recorder.contains(.failed(.peripheralNotFound)))
        #expect(await recorder.contains(.ready))
    }

    @Test("Disconnecting during a backoff wait stops the pending reconnect")
    func disconnectDuringBackoffStops() async throws {
        // Long enough that the disconnect lands mid-wait rather than between
        // attempts, which is the race worth pinning: a sleeping reconnect task
        // that resurrects a link the user just hung up on.
        let underlying = UnreliableLink()
        let link = ReconnectingLink(
            wrapping: underlying,
            policy: ReconnectingLink.Policy(
                baseBackoff: .milliseconds(400), maximumBackoff: .milliseconds(400)))
        defer { Task { await link.shutdown() } }

        try await link.connect()
        await underlying.failNext(Int.max)
        await underlying.simulateDrop()

        let attemptsAtDrop = await underlying.connectAttempts
        await link.disconnect()

        #expect(await link.isReconnectionArmed == false)
        await expectStable("no further attempt was made", for: .milliseconds(600)) {
            await underlying.connectAttempts == attemptsAtDrop
        }
    }

    // MARK: Backoff

    @Test("Backoff grows and is capped, so a machine that stays away is not scanned in a loop")
    func backoffIsBoundedAndGrowing() async {
        let link = ReconnectingLink(
            wrapping: SimulatedLitaPeripheral(),
            policy: ReconnectingLink.Policy(
                baseBackoff: .seconds(1), maximumBackoff: .seconds(8)))

        let delays = await (1...6).asyncMap { await link.backoff(forAttempt: $0) }

        #expect(delays[0] == .seconds(1))
        #expect(delays[1] == .seconds(2))
        #expect(delays[2] == .seconds(4))
        #expect(delays[3] == .seconds(8))  // capped
        #expect(delays[4] == .seconds(8))
        // The de1app trap in one assertion (docs/10): retries on a fixed short
        // interval, forever. A machine that is genuinely gone costs a handful
        // of scans an hour here, not thousands.
        #expect(delays[5] == .seconds(8))
    }

    @Test("A run of failures is retried until the machine comes back")
    func retriesThroughFailures() async throws {
        let underlying = UnreliableLink()
        let link = ReconnectingLink(wrapping: underlying, policy: fastPolicy)
        defer { Task { await link.shutdown() } }

        try await link.connect()
        await underlying.failNext(3)
        await underlying.simulateDrop()

        await waitUntil("the link came back after three failures") {
            await link.state() == .ready
        }
        // One deliberate connect plus three rejected attempts plus the one that
        // worked. Asserting the exact count is what proves the loop is bounded
        // by its schedule rather than spinning: a tight loop would have made
        // hundreds in the same window.
        #expect(await underlying.connectAttempts == 5)
    }

    @Test("Giving up after the attempt limit is reported, not silent")
    func givingUpIsAnnounced() async throws {
        let underlying = UnreliableLink()
        let link = ReconnectingLink(
            wrapping: underlying,
            policy: ReconnectingLink.Policy(
                baseBackoff: .milliseconds(1), maximumBackoff: .milliseconds(2),
                maximumAttempts: 2))
        defer { Task { await link.shutdown() } }

        try await link.connect()
        await underlying.failNext(Int.max)
        await underlying.simulateDrop()

        await waitUntil("reconnection was disarmed") {
            await link.isReconnectionArmed == false
        }
        // Two retries after the deliberate connect, then it stops — and stays
        // stopped. Without the limit being honoured this would climb forever.
        let attempts = await underlying.connectAttempts
        #expect(attempts == 3)
        await expectStable("no attempts after giving up") {
            await underlying.connectAttempts == attempts
        }
        // The link is left in a definite failure, not an indefinite
        // "scanning…". The reason is the last attempt's own, deliberately not
        // overwritten with a generic one by the give-up path — and
        // `isReconnectionArmed` above is what separates "failed, still trying"
        // from "failed, stopped", which `LinkState` alone cannot say.
        #expect(await link.state() == .failed(.peripheralNotFound))
    }

    @Test("A connect that never finds the machine fails the caller rather than retrying forever")
    func initialConnectFailureIsNotRetried() async throws {
        let underlying = UnreliableLink(failuresBeforeSuccess: Int.max)
        let link = ReconnectingLink(wrapping: underlying, policy: fastPolicy)
        defer { Task { await link.shutdown() } }

        await #expect(throws: LinkError.peripheralNotFound) {
            try await link.connect()
        }

        // Reconnection covers links that *were* up and dropped. A machine that
        // was never there is a different answer, and the user needs to hear it
        // — silently scanning forever behind a screen that explains nothing is
        // the failure mode this distinction exists to avoid.
        #expect(await link.isReconnectionArmed == false)
        await expectStable("no reconnect was armed") {
            await underlying.connectAttempts == 1
        }
    }

    // MARK: Stream durability

    @Test("A byte stream subscribed once keeps delivering across a reconnect")
    func notificationsSurviveAReconnect() async throws {
        let machine = SimulatedLitaPeripheral()
        let link = ReconnectingLink(wrapping: machine, policy: fastPolicy)
        defer { Task { await link.shutdown() } }

        try await link.connect()

        // Subscribed once, before the drop — exactly what `LitaSession.start()`
        // does, and never repeated.
        let frames = FrameRecorder()
        let stream = await link.replies()
        let pump = Task { for await frame in stream { await frames.record(frame) } }
        defer { pump.cancel() }

        await machine.injectNotification([0xAA])
        await waitUntil("the first frame arrived") { await frames.count == 1 }

        await machine.simulateDrop()
        // `.ready` alone is not enough to inject against: it says the radio is
        // up, not that this link has re-attached to its byte stream. Those are
        // different facts and the gap between them is real.
        await waitUntil("the link came back with its byte stream re-attached") {
            let ready = await link.state() == .ready
            let attached = await link.isForwardingNotifications
            return ready && attached
        }

        await machine.injectNotification([0xBB])

        // Without the durable stream this is the bug that costs an afternoon:
        // `SimulatedLitaPeripheral.disconnect()` and
        // `CoreBluetoothCentral.handleDisconnect()` both call
        // `InboundFrameBroadcaster.finish()`, which ends the consumer's `for
        // await`. The link then reports `.ready`, the queue reports connected,
        // no error is raised anywhere — and the dashboard never updates again.
        await waitUntil("a frame arrived on the original subscription after the reconnect") {
            await frames.frames == [[0xAA], [0xBB]]
        }
    }

    @Test("Nothing reaches a consumer after a hang-up, even though the stream stays open")
    func noTrafficAfterHangUp() async throws {
        let machine = SimulatedLitaPeripheral()
        let link = ReconnectingLink(wrapping: machine, policy: fastPolicy)
        defer { Task { await link.shutdown() } }

        try await link.connect()
        let frames = FrameRecorder()
        let stream = await link.replies()
        let pump = Task { for await frame in stream { await frames.record(frame) } }
        defer { pump.cancel() }

        // The stream deliberately outlives `disconnect()` — that is what makes
        // subscribing once correct across a reconnect. The price is that a
        // consumer cannot tell "hung up" from "quiet" by the stream ending, so
        // it had better not be fed anything either.
        await link.disconnect()
        await machine.injectNotification([0xCC])

        await expectStable("nothing was forwarded from the dead subscription") {
            await frames.count == 0
        }

        // - Note: this exercises the orphaning, not the narrow interleaving the
        //   subscription counter in `forward(_:from:)` guards against. That
        //   window — a cancelled forwarder delivering one buffered frame after
        //   its replacement is live — depends on task-scheduling order and
        //   cannot be reproduced deterministically here. The guard is reasoned,
        //   not proven.
    }

    // MARK: Pass-through

    @Test("Writes go straight to the link, and fail honestly while it is down")
    func writesArePassedThrough() async throws {
        // A link that stays down, so the assertion below cannot race a
        // reconnect that has already succeeded.
        let underlying = UnreliableLink()
        let link = ReconnectingLink(wrapping: underlying, policy: fastPolicy)
        defer { Task { await link.shutdown() } }

        try await link.connect()
        try await link.write(hex(TelemetryVectors.request22))
        #expect(await underlying.machine.writeLog == [hex(TelemetryVectors.request22)])

        await underlying.failNext(Int.max)
        await underlying.simulateDrop()

        // Not buffered here, deliberately. `CommandQueue` is the layer that
        // knows which commands deserve to survive an outage, because it is the
        // layer holding the `vital` flag; a buffer here would have to treat a
        // curve upload and a slider drag alike.
        await #expect(throws: LinkError.notConnected) {
            try await link.write(hex(TelemetryVectors.request22))
        }
    }

    @Test("The wrapped profile is reported unchanged, so the scan rule is the link's own")
    func profilePassesThrough() async {
        let link = ReconnectingLink(wrapping: SimulatedLitaPeripheral(profile: .bookooScale))
        // Reconnection is a property of holding a link open, not of espresso.
        // The Bookoo scale gets it by being wrapped, with no transport changes
        // — and `knownIdentity` matching stays where the advertisement is,
        // inside `CoreBluetoothCentral`, which this type never bypasses.
        #expect(link.profile.name == BLEDeviceProfile.bookooScale.name)
        #expect(link.profile.bleMacIsName == false)
    }
}

// MARK: - Session integration

@Suite("Session across a reconnect")
struct SessionReconnectTests {

    @Test("Telemetry reaches the session again after a reconnect")
    func telemetryResumes() async throws {
        let machine = SimulatedLitaPeripheral()
        let link = ReconnectingLink(wrapping: machine, policy: fastPolicy)
        let session = LitaSession(link: link)
        await session.start()
        defer {
            Task {
                await session.stop()
                await link.shutdown()
            }
        }

        try await session.connect()
        await waitUntil("the session saw the link come up") { await session.state.isConnected }

        await machine.simulateDrop()
        await waitUntil("the link came back") { await session.state.isConnected }

        // Register 1 is the shot clock, in tenths on this firmware. A value
        // that could not have come from before the drop, so this cannot pass on
        // a stale reading.
        await machine.setRegister(LitaRegister.telemetryBlock + 1, to: 421)

        // The end-to-end statement of the whole issue: a machine that dropped
        // out and came back is a machine whose numbers are on screen again,
        // with nobody having pressed anything.
        //
        // The report is pushed again on every attempt. Nothing the session
        // sends on reconnect any longer round-trips with the machine, so there
        // is no moment at which the new notification stream is known to be
        // attached; a report pushed before that is simply lost. The
        // value is the same each time, so repeating it cannot fake a pass.
        await waitUntil("post-reconnect telemetry reached the state machine") {
            await machine.emitTelemetryReport()
            return await session.state.shot.elapsed == 42.1
        }
        #expect(await session.state.isReportingLive)
    }

    @Test("A deliberate disconnect leaves the session down and the safety gates reset")
    func hangUpLeavesSessionDown() async throws {
        let machine = SimulatedLitaPeripheral()
        let link = ReconnectingLink(wrapping: machine, policy: fastPolicy)
        let session = LitaSession(link: link)
        await session.start()
        defer {
            Task {
                await session.stop()
                await link.shutdown()
            }
        }

        try await session.connect()
        await waitUntil("connected") { await session.state.isConnected }
        await session.enableControl()
        await session.confirmAction(address: LitaCoil.make)

        await session.disconnect()
        await waitUntil("the session saw the link go down") { await !session.state.isConnected }

        // Checked at the session level rather than only the link's, because
        // this is where the consequence lands. `LitaSession` clears the
        // action confirmations on every transition away from `.ready` — the
        // ticks attest to a physical machine someone is standing next to. A
        // link that reconnected itself after a hang-up would put the session
        // back to `.ready` with the confirmations silently emptied, which is the
        // one combination that makes the safety gate look armed while it is
        // not.
        await expectStable("the session stays down") {
            await !session.state.isConnected
        }
        #expect(await session.safety.confirmedActions.isEmpty)
    }
}

// MARK: - Support

private actor FrameRecorder {
    private(set) var frames: [[UInt8]] = []
    func record(_ frame: [UInt8]) { frames.append(frame) }
    var count: Int { frames.count }
}

extension Sequence where Element: Sendable {
    /// `map` for an async transform. The standard library has no async `map`.
    fileprivate func asyncMap<T>(_ transform: (Element) async -> T) async -> [T] {
        var result: [T] = []
        for element in self { result.append(await transform(element)) }
        return result
    }
}
