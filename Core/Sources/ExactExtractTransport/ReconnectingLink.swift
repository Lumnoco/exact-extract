import Foundation

/// A ``PeripheralLink`` that puts itself back together after an *unexpected*
/// drop, with capped exponential backoff.
///
/// . Someone walks out of range, the radio glitches, the machine sleeps
/// — before this, the app stayed disconnected until the user noticed and
/// retried by hand.
///
/// ### Why this is a decorator and not code inside `CoreBluetoothCentral`
///
/// ``CoreBluetoothCentral``'s own doc comment states the rule this file
/// follows: *anything containing a decision gets pushed out of the CoreBluetooth
/// file, because that file needs a radio and a machine to exercise and we have
/// neither.* "Should we try again, and when?" is entirely decision. Put it
/// beside the `CBCentralManager` and it is verified only by standing next to a
/// machine and pulling its power; put it here and
/// ``SimulatedLitaPeripheral`` exercises every branch of it in milliseconds.
///
/// Two further things fall out of the placement, and neither is incidental:
///
/// * **The Bookoo scale gets it for free.** Reconnection is a property of
///   holding a link open, not a property of espresso, so wrapping
///   `CoreBluetoothCentral(profile: .bookooScale)` is the whole integration.
/// * **The stream-durability bug is a composition bug, not a CoreBluetooth
///   bug.** Both shipping links end their notification stream when the link
///   goes down — `CoreBluetoothCentral.handleDisconnect` and
///   `SimulatedLitaPeripheral.disconnect` both call
///   `InboundFrameBroadcaster.finish()`. ``LitaSession`` subscribes to
///   `notifications()` exactly once, in `start()`. So a reconnect performed
///   *underneath* an unchanged session would produce a link that is `.ready`,
///   a dashboard that never updates again, and no error anywhere. Fixing that
///   inside `CoreBluetoothCentral` would leave the simulator broken in the same
///   way; fixing it here fixes both, and the fix is directly testable. See
///   ``notifications()``.
///
/// ### What deliberately stays underneath
///
/// The `knownIdentity` rule — with `bleMacIsName`, only reconnect to the device
/// whose advertised name we first connected to — lives in
/// `CoreBluetoothCentral.centralManager(_:didDiscover:…)` and stays there,
/// because it can only be applied against advertisement data that never leaves
/// CoreBluetooth. This type reconnects by calling `underlying.connect()`, which
/// runs that scan-match rule again in full. It has no path that bypasses it, and
/// must not grow one: a reconnect that silently attached to the neighbour's
/// machine would then be sending brew commands to a stranger's boiler.
///
/// - Note: that guarantee is inherited, not tested here. It cannot be tested
///   without two Lita machines and a radio.
public actor ReconnectingLink: PeripheralLink {

    /// How long to wait between attempts, and how many to make.
    public struct Policy: Sendable, Equatable {

        /// Delay before the first reconnect attempt. Doubles each attempt.
        public var baseBackoff: Duration

        /// Ceiling for the doubling. Reached, the link retries at this rate
        /// forever rather than backing off into uselessness — a machine that
        /// comes back after an hour should be picked up within
        /// `maximumBackoff`, not an hour later.
        public var maximumBackoff: Duration

        /// Consecutive failed attempts before giving up, or `nil` to keep
        /// trying.
        ///
        /// `nil` by default. The overwhelmingly common cause is the phone
        /// leaving the kitchen, and the overwhelmingly common cure is it coming
        /// back; a link that gave up after five minutes would be a link that is
        /// dead exactly when the user walks in with the milk. Capped backoff is
        /// what makes unlimited safe: at the default ceiling this is one scan
        /// every 30 s, which no battery notices.
        public var maximumAttempts: Int?

        public init(
            baseBackoff: Duration = .seconds(1),
            maximumBackoff: Duration = .seconds(30),
            maximumAttempts: Int? = nil
        ) {
            self.baseBackoff = baseBackoff
            self.maximumBackoff = maximumBackoff
            self.maximumAttempts = maximumAttempts
        }
    }

    /// The link being supervised.
    ///
    /// `nonisolated` so the pass-through members below reach it without an
    /// actor hop. Nothing here mutates it; the state this actor protects is its
    /// own bookkeeping.
    public nonisolated let underlying: any PeripheralLink

    public nonisolated var profile: BLEDeviceProfile { underlying.profile }

    private let policy: Policy

    private let notificationHub = InboundFrameBroadcaster()
    private let states = LinkStateBroadcaster()

    /// **Whether this link is supposed to be up.**
    ///
    /// The entire feature turns on this one flag, and it is stored intent
    /// rather than something inferred from the disconnect reason on purpose.
    /// CoreBluetooth reports a local `cancelPeripheralConnection` with
    /// `error == nil`, but a peripheral that closes the connection cleanly by
    /// itself — a machine going to sleep — can arrive the same way. The reason
    /// is a hint. Intent is the truth, and only this layer knows it.
    ///
    /// Set by ``connect()``, cleared by ``disconnect()``, and read before every
    /// single reconnect decision.
    private var wantsConnection = false

    /// Consecutive failed attempts since the link was last `.ready`.
    private var attempt = 0

    /// True while a connect is in flight, so a `.failed` published *during* an
    /// attempt cannot start a second, overlapping one.
    private var isAttempting = false

    private var stateForwarder: Task<Void, Never>?
    private var notificationForwarder: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    /// Identifies the current notification subscription. See ``forward(_:from:)``.
    private var subscription: UInt64 = 0

    /// Whether the durable byte stream is currently attached to the link.
    ///
    /// Exposed because "the link says `.ready`" and "bytes are flowing again"
    /// are different facts, and after a reconnect it is the second one that
    /// matters. A test — or a diagnostics screen — cannot get at it any other
    /// way.
    public var isForwardingNotifications: Bool { notificationForwarder != nil }

    /// Identifies the current reconnect loop, so a cancelled loop cannot clear
    /// its successor's registration on the way out.
    private var reconnectEpoch: UInt64 = 0

    public init(wrapping underlying: any PeripheralLink, policy: Policy = Policy()) {
        self.underlying = underlying
        self.policy = policy
    }

    // MARK: - Observation

    /// Consecutive failed reconnect attempts since the link was last `.ready`.
    /// Zero while connected.
    public var reconnectAttempts: Int { attempt }

    /// Whether an unexpected drop would currently be followed by a reconnect.
    ///
    /// False before the first successful ``connect()``, after ``disconnect()``,
    /// and after the attempt limit is exhausted.
    public var isReconnectionArmed: Bool { wantsConnection }

    // MARK: - PeripheralLink

    public nonisolated func state() async -> LinkState {
        // Answered from the link itself rather than from this actor's
        // republished copy, so a caller polling `state()` can never see a value
        // staler than the radio's.
        await underlying.state()
    }

    /// A byte stream that **survives a reconnect**.
    ///
    /// This is the reason the decorator owns a broadcaster instead of returning
    /// the underlying link's stream. The links below end their stream when the
    /// connection drops, and a consumer's `for await` loop ends with it — so a
    /// session that subscribed once at startup would be permanently deaf after
    /// the first reconnect, while every other signal said the link was healthy.
    /// Here the subscription is re-made after each reconnect and forwarded into
    /// one long-lived stream, so subscribing once is correct.
    public func notifications() async -> AsyncStream<InboundFrame> {
        notificationHub.stream()
    }

    /// Lifecycle transitions, including the reconnect attempts.
    ///
    /// The underlying link's states are republished verbatim, which is what
    /// makes reconnection observable without inventing a `LinkState` case for
    /// it: every attempt publishes `.scanning` → `.connecting` → `.ready`, and
    /// a failed attempt publishes `.failed`. A UI watching this stream shows
    /// "scanning…" each time we try and the reason each time we fail, with no
    /// changes of its own. Going quiet between attempts — which returning the
    /// underlying stream unchanged would do — is the thing the issue asked us
    /// to avoid.
    public func stateUpdates() async -> AsyncStream<LinkState> {
        states.stream()
    }

    public nonisolated func maximumWriteLength() async -> Int {
        await underlying.maximumWriteLength()
    }

    /// Straight through to the link, including while it is down.
    ///
    /// Deliberately **not** buffered here. A write attempted mid-reconnect
    /// fails with ``LinkError/notConnected``, and ``CommandQueue``
    /// already knows exactly what to do with that: a vital command goes back to
    /// the head of the queue and is re-sent when the link returns, a non-vital
    /// one is dropped as stale. Holding writes here would be a second, blinder
    /// copy of that policy — blinder because this layer cannot see the `vital`
    /// flag, so it would have to treat a slider value and a curve upload the
    /// same, which is precisely the "settings applied thirty seconds late"
    /// behaviour the flag exists to prevent.
    public nonisolated func write(_ bytes: [UInt8]) async throws {
        try await underlying.write(bytes)
    }

    /// Forwarded for the same reason, and explicitly: the protocol's default
    /// only knows the write characteristic, so without this the FF55 query to
    /// `…2C10` would be refused by the wrapper rather than the radio.
    public nonisolated func write(_ bytes: [UInt8], to characteristic: BLEUUID) async throws {
        try await underlying.write(bytes, to: characteristic)
    }

    /// Connect, and arm automatic reconnection.
    ///
    /// A failure here is **not** retried. The caller asked for a machine and
    /// there was no machine; they get told so, and the app can say "not found"
    /// rather than sitting on a screen that scans forever and explains nothing.
    /// Reconnection covers links that *were* up and dropped — that is the
    /// distinction the issue draws, and it is why arming happens on this path
    /// rather than at construction.
    public func connect() async throws {
        await startStateForwarder()

        // An explicit connect supersedes an automatic one. Two overlapping
        // connects on one `CBCentralManager` is the "connect() is already in
        // progress" rejection, and a stale loop would then keep scanning behind
        // this call.
        cancelReconnect()

        // Armed *before* the attempt, not after. If the machine came up and
        // dropped again inside this call, the supervisor has to already be
        // allowed to act on that drop; arming afterwards would silently swallow
        // it. `isAttempting` is what stops the arming from causing an
        // overlapping attempt in the meantime.
        wantsConnection = true
        attempt = 0

        // `isAttempting` is cleared in the same isolation window that reacts to
        // the outcome, in both this method and the reconnect loop, rather than
        // in a `defer` on a shared helper. An actor is re-entrant at every
        // `await`: clearing the flag and *then* suspending would let a
        // `.failed` state forwarded in that gap see no attempt in progress and
        // start an overlapping one. Nothing between the `catch` and the
        // `throw` suspends, so the whole handling is atomic.
        isAttempting = true
        do {
            try await underlying.connect()
            isAttempting = false
        } catch {
            isAttempting = false
            wantsConnection = false
            cancelReconnect()
            throw error
        }
        // Attached here rather than left to the `.ready` the state forwarder is
        // about to deliver, so that `connect()` returning *means* the byte
        // stream is live. Otherwise a machine that notifies the instant it
        // connects (the module's FF55 frames do) gets its first frames dropped
        // on the floor.
        await startNotificationForwarder()
    }

    /// Hang up. Nothing reconnects after this.
    ///
    /// The deliberate/unexpected distinction is this method and the flag it
    /// clears — not a heuristic on the disconnect reason.
    public func disconnect() async {
        wantsConnection = false
        cancelReconnect()
        attempt = 0

        // Orphan anything the current subscription still has in flight before
        // the link goes away.
        subscription &+= 1

        await underlying.disconnect()

        notificationForwarder?.cancel()
        notificationForwarder = nil

        // Published here rather than left to the forwarder task: `disconnect()`
        // should be observably finished when it returns, and the forwarder is a
        // separate task that may not have run yet. `LinkStateBroadcaster`
        // de-duplicates, so the forwarder repeating it is a no-op.
        states.update(.disconnected)
    }

    /// Tear down for good: stop supervising and end both streams.
    ///
    /// ``disconnect()`` deliberately leaves the streams open, because a
    /// consumer that subscribed once has to survive a reconnect — that is the
    /// point of this type. So there has to be exactly one call that really does
    /// end them, and this is it. Call it when the link object itself is being
    /// discarded.
    public func shutdown() async {
        await disconnect()
        stateForwarder?.cancel()
        stateForwarder = nil
        notificationForwarder?.cancel()
        notificationForwarder = nil
        notificationHub.finish()
        states.finish()
    }

    // MARK: - Supervision

    /// Watch the underlying link's lifecycle for as long as this object lives.
    ///
    /// Started on the first ``connect()`` rather than in `init` so that a link
    /// nobody has connected yet costs nothing.
    private func startStateForwarder() async {
        guard stateForwarder == nil else { return }

        // Subscribed *before* the task is created, not inside it. A task is
        // scheduled, not run, so a subscription made in its body can be later
        // than the `underlying.connect()` that follows this call — and
        // `AsyncStream` only delivers what is broadcast after the subscription
        // exists. The transitions of the very first connection would then be
        // missing from the republished stream, which is precisely the
        // observability this type is supposed to add.
        let initial = await underlying.stateUpdates()

        stateForwarder = Task { [weak self, underlying] in
            var stream = initial
            while !Task.isCancelled {
                // `LinkStateBroadcaster` replays the current state to every new
                // subscriber, so the first value out of a fresh stream is a
                // snapshot rather than a transition. See `handle`.
                var isSnapshot = true
                for await state in stream {
                    guard let self else { return }
                    await self.handle(underlyingState: state, isSnapshot: isSnapshot)
                    isSnapshot = false
                }
                // The stream ended. Neither shipping link ever calls
                // `LinkStateBroadcaster.finish()`, so this should not happen —
                // but a supervisor that has silently stopped supervising is the
                // worst possible failure for this type, so re-subscribe rather
                // than assume. The pause keeps that from becoming a spin if a
                // future link finishes its stream permanently.
                guard self != nil, !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(50))
                stream = await underlying.stateUpdates()
            }
        }
    }

    /// - Parameter isSnapshot: whether this is the value the broadcaster
    ///   replayed on subscription rather than a change.
    private func handle(underlyingState state: LinkState, isSnapshot: Bool) async {
        states.update(state)

        // A snapshot is republished but never acted on, and the difference is
        // not academic. `startStateForwarder()` runs at the top of `connect()`,
        // so its first value is the `.disconnected` the link has been sitting
        // in since construction. Treated as news, that reads as "the link just
        // dropped": it schedules a reconnect nobody asked for — which then
        // races the connect that is already in flight — and it tears down the
        // byte-stream forwarder that `connect()` has just attached, so the
        // first frames of a healthy connection vanish. Both were observed
        // before this guard existed.
        guard !isSnapshot else { return }

        switch state {
        case .ready:
            // A success wipes the backoff. A link that flaps once an hour
            // should get a fast first retry each time, not inherit the schedule
            // from the last outage.
            attempt = 0
            await startNotificationForwarder()

        case .failed, .disconnected:
            // The old subscription is over — both shipping links end their byte
            // stream on a drop. Clearing it here is what lets the next `.ready`
            // make a new one, and it happens before any reconnect is scheduled,
            // so a reconnect can never observe a stale forwarder as live.
            notificationForwarder?.cancel()
            notificationForwarder = nil
            scheduleReconnect()

        case .scanning, .connecting:
            break
        }
    }

    /// Start the reconnect loop, if a reconnect is what this drop calls for.
    private func scheduleReconnect() {
        // The gate. A deliberate `disconnect()` cleared this, so a hang-up is
        // never followed by a reconnect.
        guard wantsConnection else { return }
        // One loop, and never one that overlaps an attempt already running.
        guard reconnectTask == nil, !isAttempting else { return }

        reconnectEpoch &+= 1
        let epoch = reconnectEpoch
        reconnectTask = Task { [weak self] in
            await self?.reconnectLoop(epoch: epoch)
        }
    }

    private func reconnectLoop(epoch: UInt64) async {
        while wantsConnection, !Task.isCancelled, epoch == reconnectEpoch {
            attempt += 1

            if let limit = policy.maximumAttempts, attempt > limit {
                // Disarm and stop. Nothing is published: the link's own
                // `.failed(reason)` from the last attempt is already the
                // current state and is *more* informative than anything this
                // layer could add — overwriting `.bluetoothUnavailable` with a
                // generic "not found" because we ran out of tries would be a
                // downgrade. The stream is therefore not quiet, it says
                // "failed"; ``isReconnectionArmed`` is what distinguishes
                // failed-and-still-trying from failed-and-given-up.
                wantsConnection = false
                break
            }

            try? await Task.sleep(for: backoff(forAttempt: attempt))
            guard wantsConnection, !Task.isCancelled, epoch == reconnectEpoch else { break }

            // See `connect()` for why the flag is cleared this way rather than
            // in a `defer`.
            isAttempting = true
            do {
                try await underlying.connect()
                isAttempting = false
                // Reset here and not only in `handle(state:)`. `state()`
                // delegates to the underlying link, so the moment
                // `underlying.connect()` returns this link publicly reports
                // `.ready` — while the `.ready` that resets the counter is
                // still queued behind the state-forwarder task. A caller
                // reading `reconnectAttempts` right after seeing `.ready`, the
                // most natural moment to read it, would get the pre-success
                // count. The reconnect-counter fix.
                attempt = 0
                // Re-attached here for the same reason `connect()` does it:
                // returning from the link's `connect()` has to mean bytes can
                // flow, or the first frames after a reconnect are lost.
                await startNotificationForwarder()
                break
            } catch {
                // The link already published its own `.failed(reason)`, so
                // there is nothing to add here. Go round again.
                isAttempting = false
                continue
            }
        }

        if epoch == reconnectEpoch {
            reconnectTask = nil
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectEpoch &+= 1
    }

    /// Exponential, capped. Never a tight loop.
    ///
    /// The de1app trap, from a research note that is not in the public release: retries fired
    /// on a fixed short interval forever, which spams the log and the radio and
    /// never gets better. Doubling means a machine that is genuinely gone costs
    /// a handful of scans an hour instead of thousands.
    ///
    /// Deliberately a *separate* implementation from
    /// ``CommandQueue/backoff(afterAttempt:)`` rather than a shared helper. The
    /// two answer different questions — how long before re-sending a command,
    /// versus how long before re-opening the radio — and want numbers an order
    /// of magnitude apart. Sharing the code would invite sharing the constants.
    ///
    /// Not `private`, so the schedule can be asserted directly instead of by
    /// timing real attempts, which would be both slow and flaky.
    func backoff(forAttempt attempt: Int) -> Duration {
        // Clamped so a long outage cannot overflow the shift.
        let multiplier = 1 << min(max(attempt - 1, 0), 16)
        let scaled = policy.baseBackoff * multiplier
        return scaled < policy.maximumBackoff ? scaled : policy.maximumBackoff
    }

    // MARK: - Byte-stream forwarding

    /// Re-subscribe to the link's notifications and pipe them into the durable
    /// stream. Called on every transition to `.ready`, first connection
    /// included.
    private func startNotificationForwarder() async {
        guard notificationForwarder == nil else { return }

        subscription &+= 1
        let subscription = self.subscription

        // Subscribed before the task exists, for the reason spelled out in
        // ``startStateForwarder()``: a task is scheduled, not run.
        let stream = await underlying.notifications()

        // That `await` released isolation, so a second caller may have got in
        // and taken a newer subscription. Whoever holds the newest wins; the
        // loser drops its stream rather than installing a second forwarder.
        guard subscription == self.subscription else { return }

        notificationForwarder = Task { [weak self] in
            for await frame in stream {
                guard let self else { return }
                await self.forward(frame, from: subscription)
            }
        }
    }

    /// Publish one frame, unless it came from a subscription we have replaced.
    ///
    /// The generation check is not belt-and-braces. Cancellation is observed at
    /// the *next* suspension point, so a forwarder for a link that just dropped
    /// can still deliver a buffered frame after the new one is live — and
    /// ``LitaClient`` matches a reply to the outstanding request by function
    /// code within a deadline, with no sequence number to fall back on. A stale
    /// frame arriving there is not noise, it is the wrong answer to a live
    /// question.
    ///
    /// Routing every frame through the actor costs a hop. At telemetry rates
    /// (single-digit hertz) that is free, and because one task awaits these
    /// sequentially, frame order within a subscription is preserved.
    private func forward(_ frame: InboundFrame, from subscription: UInt64) {
        guard subscription == self.subscription else { return }
        notificationHub.broadcast(frame)
    }
}
