#if canImport(CoreBluetooth)

import CoreBluetooth
import Dispatch
import ExactExtractCore
import Foundation

/// A ``PeripheralLink`` backed by a real CoreBluetooth radio.
///
/// . Scans by **advertised-name prefix** — not by service UUID — because
/// that is what the vendor app does and the Lita does not advertise its 128-bit
/// service (a research note that is not in the public release §1). A service-UUID scan
/// filter would simply never find the machine.
///
/// ### Concurrency: why this is a queue-confined class and not an `actor`
///
/// `CBPeripheral`, `CBService` and `CBCharacteristic` are not `Sendable`. Under
/// Swift 6 that rules out an actor: every delegate callback would have to *send*
/// a non-`Sendable` CoreBluetooth object across an isolation boundary, which the
/// compiler correctly rejects — and `assumeIsolated` does not rescue it, because
/// the values are still captured out of a nonisolated context.
///
/// So this type uses the pattern CoreBluetooth was designed for: **one serial
/// queue owns everything.** `CBCentralManager` is created with `queue`, every
/// delegate callback arrives on `queue`, and every piece of mutable state below
/// is read and written on `queue` and nowhere else. The `async` methods of
/// ``PeripheralLink`` hop onto it and suspend until it answers. No
/// CoreBluetooth object ever escapes. `@unchecked Sendable` is the honest label
/// for that: the invariant is real, but it is enforced by discipline and review
/// rather than by the compiler.
///
/// The two broadcasters are independently thread-safe (`NSLock`), so the
/// stream accessors need no hop at all.
///
/// ### Why this file is not unit-tested
///
/// It needs a radio and a machine, and we have neither: the Lita is not yet
/// owned and `swift test` on macOS cannot conjure a peripheral — `CBPeripheral`
/// and `CBCharacteristic` have no public initialiser, so a test cannot build
/// one to hand to a delegate callback. Everything in here that contains a
/// *decision* has therefore been pushed out into pure, tested code —
/// ``BLEScanMatcher`` for the scan rule, ``BLEWritePolicy`` for the write
/// mode, ``NotifySubscriptionGate`` for counting CCCD acknowledgements,
/// `ExactExtractCore` for every byte on the wire. What remains is plumbing, to
/// be verified against the machine, not in a test.
///
/// The whole file is behind `#if canImport(CoreBluetooth)` so the package still
/// builds and the simulator's tests still run anywhere.
///
/// ### Multi-peripheral
///
/// One instance drives one peripheral, and each holds its own
/// `CBCentralManager` and its own queue. A Bookoo scale is
/// `CoreBluetoothCentral(profile: .bookooScale)` — no new transport code,
/// because the profile carries everything that differs.
///
/// ### Reconnection
///
/// This type does **not** decide when to try again; ``ReconnectingLink`` wraps
/// it and does, for the reason given above — the policy is a decision, and
/// decisions do not belong in the file that cannot be tested. What lives here
/// is what only CoreBluetooth can do: making `connect()` safe to call a second
/// time on the same object, and enforcing ``knownIdentity`` so the second call
/// cannot land on a different machine.
///
/// ### Browsing
///
/// ``connect()`` has always scanned and connected to the *first* peripheral
/// matching the profile — correct for a kitchen with one machine, and the
/// entire reason a device picker never existed: there was nothing to show a
/// list of. ``scanForDevices()`` is the same scan with the auto-connect
/// removed, publishing every match as a ``PeripheralRoster`` instead. A picker
/// uses a short-lived instance purely to browse, then discards it;
/// ``setPreferredIdentifier(_:)`` is how the chosen peripheral's identity
/// reaches the real, long-lived instance that will actually be connected.
public final class CoreBluetoothCentral: NSObject, PeripheralLink, @unchecked Sendable {

    public let profile: BLEDeviceProfile

    /// The one queue that owns all mutable state below, and the queue
    /// CoreBluetooth delivers every callback on.
    private let queue: DispatchQueue

    private let notificationHub = InboundFrameBroadcaster()
    private let states = LinkStateBroadcaster()
    private let rosterHub = PeripheralRosterBroadcaster()

    // MARK: Queue-confined state. Touch only on `queue`.

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    /// Every characteristic we subscribed to, keyed by its normalised UUID, so
    /// an arriving notification can be tagged with the channel it came from.
    /// The Lita has two and they carry different protocols.
    private var notifyCharacteristics: [BLEUUID: CBCharacteristic] = [:]

    /// Set while a `connect()` is waiting for every resolved characteristic to
    /// acknowledge its CCCD write, and `nil` before subscribing starts and
    /// after it settles either way. See ``NotifySubscriptionGate``.
    private var notifySubscriptionGate: NotifySubscriptionGate?

    /// Races the CCCD acknowledgements. `setNotifyValue` has no contract that
    /// guarantees `didUpdateNotificationStateFor` ever fires — a peripheral
    /// that silently drops the write would otherwise hang `connect()`
    /// forever, the same failure mode ``scanTimeout`` exists to prevent one
    /// phase earlier.
    private var subscriptionTimeoutTask: Task<Void, Error>?

    /// Chosen from the write characteristic's advertised properties on
    /// discovery — never hardcoded. See ``BLEWritePolicy``.
    private var writeMode: BLEWriteMode?

    /// Set when `bleMacIsName` and we have connected once, so a reconnect can
    /// insist on the same device rather than any device with a matching prefix.
    ///
    /// Deliberately **not** cleared by ``disconnect()`` or by a dropped link.
    /// It is the identity of the machine this link was pointed at, and a
    /// reconnect that attached to any device sharing the `WDG_Data`
    /// prefix could be sending brew commands to a neighbour's boiler. There is
    /// no device picker yet; if one is added, choosing a different machine has
    /// to clear this.
    private var knownIdentity: String?

    /// True while browsing for peripherals to show a picker, as
    /// opposed to pursuing a single ``connect()`` attempt. Set by
    /// ``scanForDevices()``, cleared by ``stopScanForDevices()``.
    ///
    /// The two modes are mutually exclusive in the app that calls this: a
    /// picker's ``CoreBluetoothCentral`` is a short-lived instance used only to
    /// browse and discarded once the user chooses, never asked to
    /// ``connect()``. The flag exists so `didDiscover` does the right thing
    /// regardless — it decides by state, not by which caller it trusts to
    /// behave.
    private var isDiscovering = false

    /// Sightings collected during the current browse. Replaced at the start of
    /// every ``scanForDevices()`` call so a stale roster from an earlier browse
    /// of a different profile can never bleed into a new one.
    private var roster = PeripheralRoster()

    /// How long a sighting survives with no fresh advertisement before
    /// ``PeripheralRoster/pruned(olderThan:now:)`` drops it from the browse.
    /// Long enough to absorb CoreBluetooth's normal advertisement cadence,
    /// short enough that a machine switched off mid-browse does not linger as
    /// a row a tap can never reach.
    private static let staleSightingAfter: TimeInterval = 8

    /// A specific peripheral chosen from a browse, or `nil` to fall back to
    /// "first advertisement matching the profile" — the only behaviour that
    /// existed before the first-run and pairing work. Set by ``setPreferredIdentifier(_:)`` before
    /// ``connect()`` runs; read only in `didDiscover`, on `queue`.
    private var preferredIdentifier: String?

    private var connectContinuation: CheckedContinuation<Void, Error>?

    /// Writes waiting for the radio, oldest first, each with its own target
    /// and mode: most go to the write characteristic, the FF55 query to
    /// `…2C10`.
    private var pendingWrites:
        [(
            bytes: [UInt8], characteristic: CBCharacteristic, mode: BLEWriteMode,
            continuation: CheckedContinuation<Void, Error>
        )] = []
    /// The with-response write currently awaiting its `didWriteValueFor`.
    private var inFlightWrite: CheckedContinuation<Void, Error>?

    private let scanTimeout: Duration

    /// How long to wait for every resolved characteristic to acknowledge its
    /// CCCD write before failing the connect. See ``subscriptionTimeoutTask``.
    private let subscriptionTimeout: Duration

    public init(
        profile: BLEDeviceProfile = .lita,
        scanTimeout: Duration = .seconds(15),
        subscriptionTimeout: Duration = .seconds(5)
    ) {
        self.profile = profile
        self.scanTimeout = scanTimeout
        self.subscriptionTimeout = subscriptionTimeout
        self.queue = DispatchQueue(label: "com.exactextract.ble.\(profile.name)")
        super.init()
    }

    // MARK: - PeripheralLink

    public func state() async -> LinkState {
        states.state
    }

    public func notifications() async -> AsyncStream<InboundFrame> {
        notificationHub.stream()
    }

    public func stateUpdates() async -> AsyncStream<LinkState> {
        states.stream()
    }

    /// Largest payload one write can carry **in a single ATT packet**.
    ///
    /// Falls back to 20 — the ATT default MTU of 23 less a 3-byte opcode and
    /// handle — when nothing is connected yet, so `ModbusChunker` gets a legal
    /// answer rather than an optimistic one.
    public func maximumWriteLength() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let peripheral = self.peripheral, self.writeMode != nil else {
                    continuation.resume(returning: 20)
                    return
                }
                continuation.resume(returning: Self.singlePacketLimit(for: peripheral))
            }
        }
    }

    /// The true MTU-derived write size, whichever mode is in use.
    ///
    /// - Important: this is deliberately **not**
    ///   `maximumWriteValueLength(for: mode)`. That is what this code used to
    ///   do, and the CoreBluetooth hardware validation's first run against real hardware showed why it is
    ///   wrong: the Bookoo scale reported `withResponse 512B` and
    ///   `withoutResponse 244B`. 512 is not an MTU at all — it is the GATT
    ///   maximum *attribute* length, the ceiling for a **long write**
    ///   (prepare-write / execute-write), which CoreBluetooth will silently
    ///   fall back to for a with-response write larger than one packet. 244 is
    ///   the real number: ATT MTU 247 less the 3-byte opcode and handle.
    ///
    ///   Believing 512 is not harmless. `ModbusChunker` would size FC10 frames
    ///   at the Modbus ceiling of 123 registers — 255 bytes — and every one of
    ///   them would become a long write. The Lita's radio is an Ai-Thinker /
    ///   HLK module (`LitaScanTable`), and cheap embedded stacks frequently do
    ///   not implement prepare/execute write at all; a curve upload would fail
    ///   on hardware while passing every test we have, because the simulator
    ///   answers `maximumWriteLength()` from a plain stored integer.
    ///
    ///   Taking the minimum yields MTU − 3 in both modes, which is the largest
    ///   payload guaranteed to cross in one packet.
    private static func singlePacketLimit(for peripheral: CBPeripheral) -> Int {
        min(
            peripheral.maximumWriteValueLength(for: .withResponse),
            peripheral.maximumWriteValueLength(for: .withoutResponse))
    }

    /// A snapshot of what this link knows about the peripheral right now.
    ///
    /// Read on the owning queue like everything else, so it cannot observe
    /// half-updated state mid-discovery.
    public func diagnostics() async -> LinkDiagnostics {
        await withCheckedContinuation { continuation in
            queue.async {
                let write = self.writeCharacteristic
                let notify = self.notifyCharacteristics[self.profile.replyCharacteristicUUID]
                continuation.resume(
                    returning: LinkDiagnostics(
                        profileName: self.profile.name,
                        state: self.states.state,
                        peripheralName: self.peripheral?.name,
                        peripheralIdentifier: self.peripheral?.identifier.uuidString,
                        writeMode: self.writeMode,
                        writeProperties: write.map { Self.properties(of: $0.properties) },
                        notifyProperties: notify.map { Self.properties(of: $0.properties) },
                        maximumWriteWithResponse: self.peripheral?
                            .maximumWriteValueLength(for: .withResponse),
                        maximumWriteWithoutResponse: self.peripheral?
                            .maximumWriteValueLength(for: .withoutResponse)))
            }
        }
    }

    public func connect() async throws {
        let timeout = Task { [scanTimeout] in
            try await Task.sleep(for: scanTimeout)
            self.queue.async { self.failConnect(.peripheralNotFound) }
        }
        defer { timeout.cancel() }

        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.connectContinuation == nil else {
                    continuation.resume(
                        throwing: LinkError.underlying("connect() is already in progress"))
                    return
                }
                self.connectContinuation = continuation

                // Drop whatever a previous connection left behind. Without
                // this, a reconnect starts holding the dead
                // peripheral's characteristics — and `write()` gates on
                // `writeCharacteristic != nil`, so it would accept frames for a
                // radio that is gone instead of reporting `.notConnected`,
                // which is the one signal `CommandQueue` uses to decide what to
                // re-send.
                self.clearConnectionState()
                self.states.update(.scanning)

                if let central = self.central {
                    // Reuse the manager across a reconnect. A second
                    // `CBCentralManager` means a second power-on handshake for
                    // nothing, and the first would go on delivering callbacks
                    // to this same delegate. A *deliberate* `disconnect()`
                    // still releases it — see below — so the radio is only held
                    // while we intend to be connected.
                    self.handle(centralState: central)
                } else {
                    // Delegate callbacks land on `queue`, which is this object's
                    // single owner — see the type doc.
                    self.central = CBCentralManager(delegate: self, queue: self.queue)
                }
            }
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                if let central = self.central, let peripheral = self.peripheral {
                    central.cancelPeripheralConnection(peripheral)
                }
                self.central?.stopScan()
                self.clearConnectionState()
                // The manager goes too, and only on this path: a hang-up is the
                // user saying they are done, so the app should stop holding the
                // radio. An unexpected drop keeps it, because a reconnect is
                // about to want it.
                self.central = nil
                self.failPendingWrites(with: .disconnected(nil))
                self.states.update(.disconnected)
                self.notificationHub.finish()
                continuation.resume()
            }
        }
    }

    // MARK: - Browsing

    /// Remember which specific peripheral ``connect()`` should insist on next,
    /// or forget one and go back to first-match.
    ///
    /// Call this before ``connect()``, not concurrently with it. It is
    /// deliberately fire-and-forget rather than `async`: the value only has to
    /// land on `queue` before the *next* advertisement callback, and
    /// CoreBluetooth cannot deliver one synchronously with this call —
    /// `scanForPeripherals` has not even been issued yet when a caller sets
    /// this from `DashboardModel.init`, well before `start()` calls
    /// `connect()`.
    public func setPreferredIdentifier(_ identifier: String?) {
        queue.async { self.preferredIdentifier = identifier }
    }

    /// Browse for every peripheral matching ``profile``, without connecting to
    /// any of them.
    ///
    /// This is the scan half of ``connect()`` with the auto-connect removed —
    /// same `CBCentralManager`, same queue, same ``BLEScanMatcher`` rule — so a
    /// device picker sees exactly the population `connect()` would otherwise
    /// have picked its first match from, not a parallel notion of "found."
    ///
    /// Scans with duplicates allowed
    /// (`CBCentralManagerScanOptionAllowDuplicatesKey`), which is what keeps
    /// RSSI and "still in range" live for as long as the picker is on screen,
    /// at the cost of the extra radio use CoreBluetooth throttles for exactly
    /// this option. A picker is expected to be open for seconds, not hours, so
    /// that trade is right here and wrong for ``connect()``, which does not
    /// request it.
    ///
    /// The returned stream replays the roster as it stands (empty, the first
    /// time) and then every subsequent update; see ``PeripheralRosterBroadcaster``.
    /// Bluetooth-unavailable failures (off, unauthorised, unsupported) are
    /// **not** delivered on this stream — they publish onto ``stateUpdates()``,
    /// the same lifecycle stream ``connect()`` uses, so a caller watching both
    /// gets "why is the list empty" from the type the rest of the app already
    /// reads it from (``LinkStatus``).
    public func scanForDevices() async -> AsyncStream<PeripheralRoster> {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.isDiscovering = true
                self.roster = PeripheralRoster()
                self.rosterHub.reset()
                // Published immediately, before power state is even known —
                // the same thing `connect()` does, and for the same reason: a
                // picker watching `stateUpdates()` should see "scanning" the
                // instant it asked, not only once CoreBluetooth confirms the
                // radio is on.
                self.states.update(.scanning)
                if let central = self.central {
                    self.handle(centralState: central)
                } else {
                    self.central = CBCentralManager(delegate: self, queue: self.queue)
                }
                continuation.resume()
            }
        }
        return rosterHub.stream()
    }

    /// Stop browsing. Idempotent, like ``disconnect()``, and for the same
    /// reason: a picker dismissed twice — once by the user, once by a state
    /// change it triggered — must not crash on the second call.
    public func stopScanForDevices() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.isDiscovering = false
                self.central?.stopScan()
                self.states.update(.disconnected)
                continuation.resume()
            }
        }
    }

    /// Queue one frame for the write characteristic.
    ///
    /// Returns when the frame has actually gone to the radio — for a
    /// with-response write, when the peripheral has acknowledged it. That is
    /// what makes `LitaClient`'s one-request-at-a-time discipline meaningful:
    /// without it, "written" would only mean "handed to the OS".
    public func write(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let peripheral = self.peripheral, self.writeCharacteristic != nil,
                    self.writeMode != nil
                else {
                    continuation.resume(throwing: LinkError.notConnected)
                    return
                }
                // Same limit `maximumWriteLength()` advertises, so a caller that
                // sized its frames from that number cannot be rejected here —
                // and one that ignored it cannot smuggle through an oversized
                // frame that would become a long write.
                let limit = Self.singlePacketLimit(for: peripheral)
                guard bytes.count <= limit else {
                    continuation.resume(
                        throwing: LinkError.payloadTooLarge(
                            bytes: bytes.count, maximum: limit))
                    return
                }
                guard let characteristic = self.writeCharacteristic, let mode = self.writeMode
                else {
                    continuation.resume(throwing: LinkError.notConnected)
                    return
                }
                self.pendingWrites.append((bytes, characteristic, mode, continuation))
                self.drainWrites()
            }
        }
    }

    /// Queue one frame for a subscribed characteristic other than the write
    /// one: the Lita's `…2C10`, for the FF55 accessory-list query.
    /// Its mode comes from that characteristic's own properties.
    public func write(_ bytes: [UInt8], to uuid: BLEUUID) async throws {
        if uuid == profile.writeCharacteristicUUID { return try await write(bytes) }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let peripheral = self.peripheral else {
                    continuation.resume(throwing: LinkError.notConnected)
                    return
                }
                guard let characteristic = self.notifyCharacteristics[uuid],
                    let mode = Self.properties(of: characteristic.properties).writeMode
                else {
                    continuation.resume(throwing: LinkError.characteristicNotWritable(uuid))
                    return
                }
                let limit = Self.singlePacketLimit(for: peripheral)
                guard bytes.count <= limit else {
                    continuation.resume(
                        throwing: LinkError.payloadTooLarge(bytes: bytes.count, maximum: limit))
                    return
                }
                self.pendingWrites.append((bytes, characteristic, mode, continuation))
                self.drainWrites()
            }
        }
    }

    // MARK: - Write pump (queue only)

    /// Send as many queued writes as the radio will currently accept.
    ///
    /// Without-response writes are not flow-controlled by the ATT layer, so
    /// firing a burst silently drops frames. `canSendWriteWithoutResponse` plus
    /// the `peripheralIsReady` callback is CoreBluetooth's backpressure signal,
    /// and this is the pump that respects it.
    private func drainWrites() {
        guard let peripheral else { return }

        while let head = pendingWrites.first {
            if head.mode == .withResponse {
                // One at a time: the next goes out when this one is acked.
                guard inFlightWrite == nil else { return }
                let next = pendingWrites.removeFirst()
                inFlightWrite = next.continuation
                peripheral.writeValue(
                    Data(next.bytes), for: next.characteristic, type: .withResponse)
                return
            } else {
                guard peripheral.canSendWriteWithoutResponse else { return }
                let next = pendingWrites.removeFirst()
                peripheral.writeValue(
                    Data(next.bytes), for: next.characteristic, type: .withoutResponse)
                // Nothing will ever acknowledge this, so it is complete as soon
                // as it is handed over.
                next.continuation.resume()
            }
        }
    }

    private func failPendingWrites(with error: LinkError) {
        let waiting = pendingWrites
        pendingWrites.removeAll()
        for entry in waiting {
            entry.continuation.resume(throwing: error)
        }
        inFlightWrite?.resume(throwing: error)
        inFlightWrite = nil
    }

    // MARK: - Connection lifecycle (queue only)

    /// Forget everything that belongs to one connection, keeping the things
    /// that outlive it: the `CBCentralManager` and ``knownIdentity``.
    private func clearConnectionState() {
        peripheral = nil
        writeCharacteristic = nil
        notifyCharacteristics.removeAll()
        writeMode = nil
        // Cancelling here — rather than only in `finishSubscribing()` /
        // `failSubscription(characteristic:message:)` — is what keeps a
        // timeout from a *previous* attempt from ever judging a later one: by
        // the time a new `connect()` sets up its own gate, the old task is
        // both cancelled and no longer the thing `notifySubscriptionGate`
        // points at.
        subscriptionTimeoutTask?.cancel()
        subscriptionTimeoutTask = nil
        notifySubscriptionGate = nil
    }

    private func failConnect(_ error: LinkError) {
        // Only a connection *attempt* can fail this way.
        //
        // The scan timeout is a `Task` that races `connect()`; cancelling it in
        // `connect()`'s `defer` closes most of the window but not all of it, so
        // a timeout firing microseconds after the link came up would otherwise
        // publish `.failed(.peripheralNotFound)` over a healthy `.ready`. With
        // 's supervisor watching that stream, that lie does not just
        // flicker a label — it tears down a working link and starts scanning.
        guard connectContinuation != nil else { return }
        // A timed-out scan would otherwise keep running: `stopScan()` is only
        // called on a match today, so every failed attempt would leave another
        // scan burning the radio. That is the tight-loop trap wearing a
        // different hat.
        central?.stopScan()
        states.update(.failed(error))
        resumeConnect(.failure(error))
    }

    private func resumeConnect(_ result: Result<Void, Error>) {
        guard let continuation = connectContinuation else { return }
        connectContinuation = nil
        continuation.resume(with: result)
    }

    /// Every resolved characteristic has acknowledged its CCCD write.
    private func finishSubscribing() {
        subscriptionTimeoutTask?.cancel()
        subscriptionTimeoutTask = nil
        notifySubscriptionGate = nil
        states.update(.ready)
        resumeConnect(.success(()))
        drainWrites()
    }

    /// One characteristic refused the CCCD write, or CoreBluetooth reported an
    /// error establishing it.
    ///
    /// Named in the error so "the machine refused to let us subscribe" is
    /// diagnosable from the message alone, rather than surfacing minutes
    /// later as an unrelated `LinkError.timedOut` on the first write.
    private func failSubscription(characteristic: BLEUUID, message: String) {
        subscriptionTimeoutTask?.cancel()
        subscriptionTimeoutTask = nil
        notifySubscriptionGate = nil
        failConnect(.underlying("subscribe failed for \(characteristic): \(message)"))
    }

    /// `subscriptionTimeoutTask` fired: some resolved characteristic never
    /// acknowledged its CCCD write.
    ///
    /// Guarded on the gate still being present and `.pending` — not merely on
    /// the task not having been cancelled — for the same reason `failConnect`
    /// guards on `connectContinuation`: this races `finishSubscribing()` and
    /// `failSubscription(characteristic:message:)`, both of which can beat it
    /// onto `queue` in the instant before cancellation takes effect, and
    /// `clearConnectionState()` can have moved `notifySubscriptionGate` on to
    /// a later attempt entirely. Any of those must make this a no-op.
    private func handleSubscriptionTimeout() {
        guard let gate = notifySubscriptionGate, gate.outcome == .pending else { return }
        notifySubscriptionGate = nil
        failConnect(.timedOut)
    }

    /// Translate CoreBluetooth's property bitmask onto the pure mirror, so the
    /// policy that consumes it can be tested without a radio.
    static func properties(
        of cbProperties: CBCharacteristicProperties
    ) -> GATTCharacteristicProperties {
        var result: GATTCharacteristicProperties = []
        if cbProperties.contains(.broadcast) { result.insert(.broadcast) }
        if cbProperties.contains(.read) { result.insert(.read) }
        if cbProperties.contains(.writeWithoutResponse) { result.insert(.writeWithoutResponse) }
        if cbProperties.contains(.write) { result.insert(.write) }
        if cbProperties.contains(.notify) { result.insert(.notify) }
        if cbProperties.contains(.indicate) { result.insert(.indicate) }
        return result
    }
}

/// Tracks CCCD ("enable notifications") acknowledgements for the
/// characteristics resolved during `connect()`.
///
/// Pulled out as a pure, ID-keyed state machine for the same reason
/// ``BLEScanMatcher`` and ``BLEWritePolicy`` are pure: it is the one piece of
/// *decision* in the setNotifyValue dance — how many acknowledgements are
/// still outstanding, and whether one of them came back as a failure — and
/// pure code is the only code in this file `swift test` can actually
/// exercise (see ``CoreBluetoothCentral``'s "Why this file is not
/// unit-tested"). Keying on ``BLEUUID`` rather than `CBCharacteristic` is
/// what makes that possible: `CBCharacteristic` has no public initialiser, so
/// a test cannot build one to drive this with, but a `BLEUUID` is just a
/// string.
struct NotifySubscriptionGate: Equatable {
    enum Outcome: Equatable {
        case pending
        case ready
        case failed(characteristic: BLEUUID, message: String)
    }

    private var awaiting: Set<BLEUUID>
    private(set) var outcome: Outcome

    /// - Parameter awaiting: every characteristic whose CCCD write is in
    ///   flight. An empty set starts (and stays) `.ready` — there is nothing
    ///   to wait for.
    init(awaiting: Set<BLEUUID>) {
        self.awaiting = awaiting
        self.outcome = awaiting.isEmpty ? .ready : .pending
    }

    /// Record one successful acknowledgement.
    ///
    /// A no-op once the outcome has already left `.pending`: a failure
    /// latches, so a success arriving for a different characteristic after
    /// that must not overwrite it, and once every characteristic has
    /// acknowledged there is nothing left to update.
    @discardableResult
    mutating func acknowledge(_ characteristic: BLEUUID) -> Outcome {
        guard outcome == .pending else { return outcome }
        awaiting.remove(characteristic)
        if awaiting.isEmpty { outcome = .ready }
        return outcome
    }

    /// Record one failed acknowledgement.
    ///
    /// Latches immediately: one refusal fails the whole connect regardless of
    /// how many other characteristics already succeeded or are still
    /// outstanding, which is what makes the failure diagnosable — the
    /// specific characteristic that was refused is preserved in the outcome
    /// rather than lost in a pile of otherwise-successful subscriptions.
    @discardableResult
    mutating func fail(_ characteristic: BLEUUID, message: String) -> Outcome {
        guard outcome == .pending else { return outcome }
        outcome = .failed(characteristic: characteristic, message: message)
        return outcome
    }
}

// MARK: - CBCentralManagerDelegate

extension CoreBluetoothCentral: CBCentralManagerDelegate {

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        handle(centralState: central)
    }

    /// Act on the manager's power state.
    ///
    /// Factored out of the delegate callback because ``connect()`` now has to
    /// ask the same question of a manager it is reusing: on the first connect
    /// the callback arrives on its own after `CBCentralManager.init`, but on a
    /// reconnect the manager is already powered on and will never fire it
    /// again. ``scanForDevices()`` reuses it for the same reason.
    private func handle(centralState central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if isDiscovering {
                // Duplicates allowed — see ``scanForDevices()`` for why a
                // browse wants that and a `connect()` attempt does not.
                central.scanForPeripherals(
                    withServices: nil,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            } else if connectContinuation != nil {
                // Only when somebody is actually waiting. With the manager now
                // outliving a single attempt, this also fires when Bluetooth is
                // toggled back on while the link is idle, and starting an
                // unrequested scan then would be a background radio drain
                // nobody asked for.
                //
                // A pure name-prefix scan: `withServices: nil`. Filtering by
                // service here would find nothing, so we see
                // every advertisement and match it ourselves below.
                central.scanForPeripherals(withServices: nil, options: nil)
            }
        case .poweredOff:
            reportUnavailable(.bluetoothUnavailable("Bluetooth is off"))
        case .unauthorized:
            reportUnavailable(.bluetoothUnavailable("Bluetooth permission denied"))
        case .unsupported:
            reportUnavailable(.bluetoothUnavailable("Bluetooth is unsupported"))
        default:
            // `.unknown` and `.resetting` are transitional: another callback
            // follows. An attempt waiting on one of those ends at its scan
            // timeout if nothing does.
            break
        }
    }

    /// Bluetooth itself is the problem, whichever mode this instance is in.
    ///
    /// A browse publishes the failure onto the same ``states`` broadcaster
    /// ``connect()`` uses — one link, one lifecycle stream — so a device
    /// picker gets "Bluetooth is off" for free from the type the dashboard
    /// already reads it from (`LinkStatus`), rather than a second notion of
    /// availability invented for the picker alone. ``failConnect`` still owns
    /// whether a `connect()` continuation exists to fail; this only adds what
    /// browsing needs on top, and is a no-op for it when there is none.
    private func reportUnavailable(_ error: LinkError) {
        if isDiscovering {
            isDiscovering = false
            central?.stopScan()
            states.update(.failed(error))
        }
        failConnect(error)
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover found: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        // Prefer the advertised local name over `peripheral.name`: the latter
        // can be a cached GAP name from an earlier connection, and with
        // `bleMacIsName` the advertised value is the identity we match on.
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? found.name
        guard BLEScanMatcher.matches(advertisedName: name, profile: profile) else { return }

        // Browsing: record every match and show them all, rather
        // than connecting to the first — that is the whole difference between
        // this mode and the one below.
        if isDiscovering {
            let sighting = DiscoveredPeripheral(
                id: found.identifier.uuidString,
                name: name ?? found.identifier.uuidString,
                rssi: RSSI.intValue,
                lastSeen: Date())
            roster = roster.updating(sighting)
                .pruned(olderThan: Self.staleSightingAfter, now: Date())
            rosterHub.update(roster)
            return
        }

        // On a reconnect, insist it is the *same* machine, not merely one whose
        // name happens to share the prefix.
        if profile.bleMacIsName, let knownIdentity, let name,
            BLEScanMatcher.normalizedIdentity(name) != knownIdentity
        {
            return
        }
        if profile.bleMacIsName, let name {
            knownIdentity = BLEScanMatcher.normalizedIdentity(name)
        }

        // A specific peripheral chosen from a browse: only that one
        // may be connected to, not merely the first to match the profile's
        // name prefixes. Checked in addition to the identity rule above, not
        // instead of it, so a `bleMacIsName` reconnect keeps its own guarantee
        // even where this is normally the stronger of the two.
        if let preferredIdentifier, found.identifier.uuidString != preferredIdentifier {
            return
        }

        central.stopScan()
        peripheral = found
        found.delegate = self
        states.update(.connecting)
        central.connect(found, options: nil)
    }

    public func centralManager(
        _ central: CBCentralManager,
        didConnect peripheral: CBPeripheral
    ) {
        peripheral.discoverServices([CBUUID(string: profile.serviceUUID.value)])
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        handleDisconnect(error: error)
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        handleDisconnect(error: error)
    }

    /// The link went down without us asking.
    ///
    /// Published as `.failed(.disconnected(…))` rather than `.disconnected`,
    /// which is what lets ``ReconnectingLink`` tell a drop from a hang-up on
    /// the state stream alone. It does not rely on that — intent is the real
    /// signal there — but keeping the two distinguishable costs nothing.
    private func handleDisconnect(error: Error?) {
        let reason = LinkError.disconnected(error?.localizedDescription)
        failPendingWrites(with: reason)
        // The peripheral and its characteristics are dead handles now. Leaving
        // them in place would let `write()` sail past its guard and hand frames
        // to a connection that no longer exists. `knownIdentity` and the
        // manager survive, because a reconnect wants both.
        clearConnectionState()
        states.update(.failed(reason))
        notificationHub.finish()
        resumeConnect(.failure(reason))
    }
}

// MARK: - CBPeripheralDelegate

extension CoreBluetoothCentral: CBPeripheralDelegate {

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            failConnect(.underlying(error.localizedDescription))
            return
        }
        let wanted = CBUUID(string: profile.serviceUUID.value)
        guard let service = peripheral.services?.first(where: { $0.uuid == wanted }) else {
            failConnect(.serviceNotFound(profile.serviceUUID))
            return
        }
        // Write characteristic plus every notify channel, deduplicated: on the
        // Lita the write characteristic *is* the reply channel, so asking for
        // it twice is the normal case.
        var characteristics: [CBUUID] = [
            CBUUID(string: profile.writeCharacteristicUUID.value)
        ]
        for uuid in profile.notifyCharacteristicUUIDs {
            let cb = CBUUID(string: uuid.value)
            if !characteristics.contains(cb) { characteristics.append(cb) }
        }
        peripheral.discoverCharacteristics(characteristics, for: service)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if let error {
            failConnect(.underlying(error.localizedDescription))
            return
        }
        let writeUUID = CBUUID(string: profile.writeCharacteristicUUID.value)
        let found = service.characteristics ?? []

        guard let write = found.first(where: { $0.uuid == writeUUID }) else {
            failConnect(.characteristicNotFound(profile.writeCharacteristicUUID))
            return
        }

        // Resolve every notify channel the profile asks for. All of them are
        // required: the profile names exactly the characteristics this device
        // is known to expose, so a missing one means we are talking to
        // something other than what we think.
        var resolved: [BLEUUID: CBCharacteristic] = [:]
        for uuid in profile.notifyCharacteristicUUIDs {
            let cb = CBUUID(string: uuid.value)
            guard let characteristic = found.first(where: { $0.uuid == cb }) else {
                failConnect(.characteristicNotFound(uuid))
                return
            }
            resolved[uuid] = characteristic
        }

        // The decision the vendor app makes at runtime, made the same way here:
        // read the advertised properties, prefer with-response.
        guard let mode = Self.properties(of: write.properties).writeMode else {
            failConnect(.characteristicNotWritable(profile.writeCharacteristicUUID))
            return
        }

        writeCharacteristic = write
        notifyCharacteristics = resolved
        writeMode = mode
        // Subscribe to all of them before reporting `.ready`. Subscribing to
        // only the reply channel would work for request/response and silently
        // lose the FF55 heartbeat; subscribing after `.ready` would race a
        // caller that writes immediately.
        //
        // `setNotifyValue` only *issues* the CCCD write — the result arrives
        // later, in `didUpdateNotificationStateFor` — so `.ready` cannot be
        // reported here. `NotifySubscriptionGate` counts the acknowledgements
        // and `.ready` / `resumeConnect(.success)` / `drainWrites()` move to
        // `finishSubscribing()`, which only runs once every one of them has
        // come back positive. A refusal fails the connect with the
        // characteristic named (`failSubscription`); a peripheral that never
        // answers at all is caught by `subscriptionTimeoutTask` rather than
        // hanging `connect()` forever.
        notifySubscriptionGate = NotifySubscriptionGate(awaiting: Set(resolved.keys))
        subscriptionTimeoutTask = Task { [subscriptionTimeout] in
            try await Task.sleep(for: subscriptionTimeout)
            self.queue.async { self.handleSubscriptionTimeout() }
        }
        for characteristic in resolved.values {
            peripheral.setNotifyValue(true, for: characteristic)
        }
        // A profile with no notify characteristics at all (none today) would
        // otherwise wait on a gate that started `.ready` and a timeout that
        // will never matter.
        if notifySubscriptionGate?.outcome == .ready {
            finishSubscribing()
        }
    }

    /// The asynchronous other half of `setNotifyValue`. See the comment above
    /// that call in `didDiscoverCharacteristicsFor` for why `.ready` waits for
    /// this rather than for the write being issued.
    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard var gate = notifySubscriptionGate else { return }
        guard
            let uuid = notifyCharacteristics.first(where: { $0.value === characteristic })?.key
        else { return }

        if let error {
            failSubscription(characteristic: uuid, message: error.localizedDescription)
            return
        }

        let outcome = gate.acknowledge(uuid)
        notifySubscriptionGate = gate
        if outcome == .ready {
            finishSubscribing()
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let data = characteristic.value else { return }
        // Tag with the *profile's* spelling of the UUID rather than
        // `characteristic.uuid.uuidString`: CoreBluetooth abbreviates 16-bit
        // UUIDs ("FF11") and expands 128-bit ones, and `BLEUUID` equality is a
        // plain string compare. Looking it back up in what we subscribed to
        // keeps both spellings out of the stream.
        guard let source = notifyCharacteristics.first(
            where: { $0.value === characteristic })?.key
        else { return }
        notificationHub.broadcast(InboundFrame(source: source, bytes: [UInt8](data)))
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let continuation = inFlightWrite else { return }
        inFlightWrite = nil
        if let error {
            continuation.resume(throwing: LinkError.underlying(error.localizedDescription))
        } else {
            continuation.resume()
        }
        drainWrites()
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        drainWrites()
    }
}

extension GATTCharacteristicProperties {
    /// Convenience for the policy lookup, so call sites read as one thought.
    var writeMode: BLEWriteMode? { BLEWritePolicy.mode(for: self) }
}

#endif
