import Foundation

/// Where a link is in its lifecycle.
public enum LinkState: Sendable, Equatable, Hashable {
    /// Never connected, or deliberately torn down.
    case disconnected
    /// Scanning for a peripheral matching the profile's name prefixes.
    case scanning
    /// Found; connecting and discovering service + characteristics.
    case connecting
    /// Connected, characteristics resolved, notifications subscribed.
    case ready
    /// Dropped or failed. Carries the reason for display and for backoff.
    case failed(LinkError)
}

/// Everything the transport layer can fail with.
///
/// Distinct from `ModbusError`: these are radio and lifecycle problems, not
/// codec problems. A caller usually retries these and reports codec errors.
public enum LinkError: Error, Sendable, Equatable, Hashable {
    /// Bluetooth is off, unauthorised, or unsupported on this device.
    case bluetoothUnavailable(String)
    /// Scanned for the configured timeout without a name-prefix match.
    case peripheralNotFound
    /// Connected, but the profile's service was not in the GATT table.
    case serviceNotFound(BLEUUID)
    /// The service was there but a required characteristic was not.
    case characteristicNotFound(BLEUUID)
    /// The write characteristic advertises neither `write` nor
    /// `writeWithoutResponse`, so no write mode can be chosen.
    case characteristicNotWritable(BLEUUID)
    /// The peripheral disconnected. `nil` description means a clean local hangup.
    case disconnected(String?)
    /// A write or request exceeded its deadline.
    case timedOut
    /// Asked to write while not `.ready`.
    case notConnected
    /// A payload larger than the negotiated ATT MTU allows.
    case payloadTooLarge(bytes: Int, maximum: Int)
    /// Anything the platform reported that does not map onto the above.
    case underlying(String)
}

/// One inbound payload, and the characteristic it arrived on.
///
/// The source is not decoration. The Lita exposes **two** notifying
/// characteristics on one service and they carry different protocols: Modbus
/// replies come back on the same characteristic the command was written to
/// (`…2B10`, which is full duplex), while `…2C10` pushes FF55 status frames at
/// ~2 Hz whether or not anything was asked for. A consumer that cannot tell
/// them apart will try to CRC-check a heartbeat.
///
/// an earlier version of this layer modelled one notify characteristic
/// per device and subscribed to `…2C10` only, which would have written commands
/// successfully and received no Modbus reply ever. The evidence was already in
/// a research note that is not in the public release §2b/§2c; the single-notify shape
/// came from the type, not from the machine.
/// ## One notification is assumed to be one whole frame — and that is unverified
///
/// . Every consumer above this type — ``LitaClient``'s reply matcher,
/// `LitaSession.handle(frame:)`, `FF55.decode` — takes the payload as a
/// complete frame. At the 197 B usable payload measured in Run 00 a 22-register
/// telemetry response is 49 bytes, so it holds comfortably *if* the peripheral
/// respects frame boundaries.
///
/// The Lita's radio is an **ESP32-S3 bridging to the control board over UART**
/// (`docs/04`). Transparent UART-over-BLE bridges commonly chunk on
/// UART timing and buffer size rather than on protocol framing, and Modbus RTU
/// has no length delimiter to resynchronise on — the frame's extent is implied
/// by its function code.
///
/// **No reassembler is built here, deliberately.** A correct one must be
/// function-code-length-aware, and guessing at that before a capture would bake
/// in an assumption exactly where this project has been burned before. What is
/// done instead:
///
/// - the failure is now *visible* rather than silent — a truncated frame is
///   recorded in ``FrameJournal`` as `.shortRead` instead of vanishing into a
///   bare `catch { continue }`;
/// - the seam below is kept clean, so a `ModbusFrameAssembler` can be inserted
///   between the broadcaster and ``LitaClient`` without either of them
///   changing;
/// - "does a telemetry response ever span notifications?" is on the capture run
///   sheet (a research note that is not in the public release).
///
/// If first contact shows split frames, the journal will say so in the shape of
/// `.shortRead` entries whose bytes concatenate into a valid frame. That is the
/// evidence to design the reassembler from.
public struct InboundFrame: Sendable, Equatable, Hashable {
    /// The characteristic that notified.
    public let source: BLEUUID
    /// The payload, verbatim.
    ///
    /// Verbatim means verbatim: whatever the peripheral handed us, unjoined and
    /// unsplit. If reassembly is ever needed it belongs in a distinct stage
    /// above this type, so that the raw record and the reconstructed one stay
    /// separable — a journal of frames we have already glued together is a
    /// journal that cannot prove the glue was right.
    public let bytes: [UInt8]

    public init(source: BLEUUID, bytes: [UInt8]) {
        self.source = source
        self.bytes = bytes
    }
}

/// A byte pipe to one BLE peripheral.
///
/// This is the seam the whole app is built on: ``CoreBluetoothCentral`` and
/// ``SimulatedLitaPeripheral`` both conform, and nothing above this protocol can
/// tell which one it is holding. That is what makes end-to-end testing possible
/// with no hardware.
///
/// The protocol is deliberately dumb — connect, write bytes, receive bytes. It
/// knows nothing about Modbus. Framing lives in `ExactExtractCore`, and the
/// request/response conversation lives in ``LitaClient``, so a second device
/// with a different codec (the Bookoo scale, whose profile is already defined)
/// reuses this layer unchanged. Mirrors despresso's `DeviceCommunication`.
public protocol PeripheralLink: Sendable {

    /// The GATT layout and scan rule this link is driving.
    var profile: BLEDeviceProfile { get }

    /// Current lifecycle state.
    func state() async -> LinkState

    /// Scan, connect, discover, and subscribe. Returns once the link is
    /// `.ready`, or throws.
    func connect() async throws

    /// Tear down. Idempotent, and never throws — a disconnect that fails is
    /// still a disconnect.
    func disconnect() async

    /// Write one complete frame to the profile's write characteristic.
    ///
    /// The link chooses with-response vs without-response from the
    /// characteristic's advertised properties (``BLEWritePolicy``); callers do
    /// not get a say, because the choice is a property of the peripheral.
    func write(_ bytes: [UInt8]) async throws

    /// Write one complete frame to a specific characteristic of the profile.
    ///
    /// For the Lita's `…2C10` FF55 channel, where the vendor writes
    /// its accessory-list query and the replies notify back. The default,
    /// below, only knows the write characteristic and refuses anything else;
    /// a link that can reach another characteristic implements this itself.
    func write(_ bytes: [UInt8], to characteristic: BLEUUID) async throws

    /// A stream of complete inbound payloads from **every** subscribed notify
    /// characteristic, each tagged with the one it arrived on.
    ///
    /// Each call returns an independent stream; several consumers may observe
    /// the same traffic. Buffering is unbounded-with-newest-dropped, so a slow
    /// consumer cannot stall the radio.
    ///
    /// Most callers want ``PeripheralLink/replies()`` or
    /// ``PeripheralLink/notifications(from:)`` instead — consuming this stream
    /// raw means handling more than one protocol.
    func notifications() async -> AsyncStream<InboundFrame>

    /// A stream of lifecycle transitions, starting with the current state.
    func stateUpdates() async -> AsyncStream<LinkState>

    /// Largest payload one write can carry, from the negotiated ATT MTU.
    ///
    /// `ModbusChunker` needs this to size FC10 curve chunks.
    func maximumWriteLength() async -> Int
}

extension PeripheralLink {

    public func write(_ bytes: [UInt8], to characteristic: BLEUUID) async throws {
        guard characteristic == profile.writeCharacteristicUUID else {
            throw LinkError.characteristicNotWritable(characteristic)
        }
        try await write(bytes)
    }

    /// Payloads from one characteristic only, untagged.
    public func notifications(from source: BLEUUID) async -> AsyncStream<[UInt8]> {
        let tagged = await notifications()
        return AsyncStream<[UInt8]> { continuation in
            let task = Task {
                for await frame in tagged where frame.source == source {
                    continuation.yield(frame.bytes)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Payloads from the characteristic that answers our writes.
    ///
    /// This is what a request/response client wants: for the Lita it is the
    /// write characteristic itself, and for the Bookoo it is a different one.
    /// Either way the caller does not have to know which.
    public func replies() async -> AsyncStream<[UInt8]> {
        await notifications(from: profile.replyCharacteristicUUID)
    }
}

/// Fans one byte stream out to any number of `AsyncStream` consumers.
///
/// Both link implementations need this and it is fiddly enough to be worth
/// having exactly one copy: continuations have to be registered and torn down
/// under a lock, or a cancelled consumer leaks its continuation.
///
/// Lock-guarded rather than an `actor` on purpose. `broadcast` has to be
/// callable synchronously from a CoreBluetooth delegate callback, and an actor
/// would force that into a `Task`, which reorders: two frames broadcast in order
/// could reach consumers out of order, and for a telemetry stream that is a
/// correctness bug, not a nicety. The critical sections here are a dictionary
/// lookup and a `yield`, so contention is not a concern.
public final class InboundFrameBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<InboundFrame>.Continuation] = [:]

    public init() {}

    /// A new independent stream of everything broadcast from now on.
    public func stream() -> AsyncStream<InboundFrame> {
        let id = UUID()
        // `.bufferingNewest` rather than `.unbounded`: telemetry is a live
        // signal, so a stalled consumer should see recent frames and drop old
        // ones rather than grow without bound.
        let (stream, continuation) = AsyncStream<InboundFrame>.makeStream(
            bufferingPolicy: .bufferingNewest(64))
        lock.withLock { continuations[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.remove(id)
        }
        return stream
    }

    /// Deliver `frame` to every live consumer.
    public func broadcast(_ frame: InboundFrame) {
        let targets = lock.withLock { Array(continuations.values) }
        for continuation in targets {
            continuation.yield(frame)
        }
    }

    /// Convenience for a link with a single notifying characteristic.
    public func broadcast(_ bytes: [UInt8], from source: BLEUUID) {
        broadcast(InboundFrame(source: source, bytes: bytes))
    }

    /// End every stream. Consumers see their `for await` loop finish.
    public func finish() {
        let targets = lock.withLock {
            let values = Array(continuations.values)
            continuations.removeAll()
            return values
        }
        for continuation in targets {
            continuation.finish()
        }
    }

    /// Number of live consumers. Exposed for tests.
    public var consumerCount: Int {
        lock.withLock { continuations.count }
    }

    private func remove(_ id: UUID) {
        _ = lock.withLock { continuations.removeValue(forKey: id) }
    }
}

/// The same fan-out for lifecycle states.
///
/// Kept separate rather than made generic because a new subscriber must
/// immediately receive the *current* state, which has no analogue for bytes:
/// there is no "current byte".
public final class LinkStateBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<LinkState>.Continuation] = [:]
    private var current: LinkState

    public init(initial: LinkState = .disconnected) {
        self.current = initial
    }

    /// The state right now.
    public var state: LinkState {
        lock.withLock { current }
    }

    /// A new stream that replays the current state, then follows changes.
    public func stream() -> AsyncStream<LinkState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<LinkState>.makeStream(
            bufferingPolicy: .bufferingNewest(16))
        let replay: LinkState = lock.withLock {
            continuations[id] = continuation
            return current
        }
        continuation.yield(replay)
        continuation.onTermination = { [weak self] _ in
            self?.remove(id)
        }
        return stream
    }

    /// Record and publish a transition. A no-op if the state is unchanged, so
    /// consumers are not woken for nothing.
    public func update(_ newState: LinkState) {
        let targets: [AsyncStream<LinkState>.Continuation]? = lock.withLock {
            guard newState != current else { return nil }
            current = newState
            return Array(continuations.values)
        }
        guard let targets else { return }
        for continuation in targets {
            continuation.yield(newState)
        }
    }

    /// End every stream.
    public func finish() {
        let targets = lock.withLock {
            let values = Array(continuations.values)
            continuations.removeAll()
            return values
        }
        for continuation in targets {
            continuation.finish()
        }
    }

    private func remove(_ id: UUID) {
        _ = lock.withLock { continuations.removeValue(forKey: id) }
    }
}

/// The same fan-out again, for a browse's discovered-peripheral roster
///.
///
/// A third copy of the same shape as ``InboundFrameBroadcaster`` and
/// ``LinkStateBroadcaster`` rather than a shared generic: as the latter's own
/// comment says, a new subscriber must immediately receive the *current*
/// value, and generalising the two existing ones together was already declined
/// for that reason. A third purpose-built copy is consistent with that call,
/// not a departure from it.
public final class PeripheralRosterBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<PeripheralRoster>.Continuation] = [:]
    private var current = PeripheralRoster()

    public init() {}

    /// A new stream that replays the roster as it stands, then follows updates.
    public func stream() -> AsyncStream<PeripheralRoster> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<PeripheralRoster>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let replay: PeripheralRoster = lock.withLock {
            continuations[id] = continuation
            return current
        }
        continuation.yield(replay)
        continuation.onTermination = { [weak self] _ in
            self?.remove(id)
        }
        return stream
    }

    /// Publish a new snapshot of the roster.
    public func update(_ roster: PeripheralRoster) {
        let targets: [AsyncStream<PeripheralRoster>.Continuation] = lock.withLock {
            current = roster
            return Array(continuations.values)
        }
        for continuation in targets {
            continuation.yield(roster)
        }
    }

    /// Reset to empty. Called at the start of every browse so a stale roster
    /// from an earlier scan of a different profile can never bleed into a new
    /// one.
    public func reset() {
        update(PeripheralRoster())
    }

    private func remove(_ id: UUID) {
        _ = lock.withLock { continuations.removeValue(forKey: id) }
    }
}

/// What a live link can tell us about the peripheral it is attached to.
///
/// Everything here is a fact the simulator cannot produce and the unit tests
/// therefore cannot check: the *negotiated* ATT MTU, the properties a real
/// characteristic actually advertises, and which write mode those properties
/// selected. The CoreBluetooth hardware validation exists because those were unverified — the whole test
/// suite runs against a simulator we wrote to match our own assumptions, so it
/// agrees with us by construction.
///
/// Also useful in the app itself: a connection-details screen showing "MTU 185,
/// write without response" is the difference between a diagnosable bug report
/// and "it doesn't work".
public struct LinkDiagnostics: Sendable, Equatable {

    /// The profile the link was configured with.
    public let profileName: String

    /// Lifecycle state at the moment the snapshot was taken.
    public let state: LinkState

    /// The peripheral's advertised local name, once connected.
    public let peripheralName: String?

    /// The platform's identifier for the peripheral. On Apple platforms this is
    /// a per-app UUID, not the BT MAC — Apple hides the MAC.
    public let peripheralIdentifier: String?

    /// The write mode chosen from the characteristic's advertised properties.
    /// `nil` until characteristics are discovered.
    public let writeMode: BLEWriteMode?

    /// What the write characteristic actually advertises.
    public let writeProperties: GATTCharacteristicProperties?

    /// What the notify characteristic actually advertises.
    public let notifyProperties: GATTCharacteristicProperties?

    /// Largest payload for each write mode, from the negotiated MTU. Both are
    /// reported rather than only the chosen one, because the gap between them
    /// is itself informative — they differ on real hardware.
    public let maximumWriteWithResponse: Int?
    public let maximumWriteWithoutResponse: Int?

    public init(
        profileName: String,
        state: LinkState,
        peripheralName: String? = nil,
        peripheralIdentifier: String? = nil,
        writeMode: BLEWriteMode? = nil,
        writeProperties: GATTCharacteristicProperties? = nil,
        notifyProperties: GATTCharacteristicProperties? = nil,
        maximumWriteWithResponse: Int? = nil,
        maximumWriteWithoutResponse: Int? = nil
    ) {
        self.profileName = profileName
        self.state = state
        self.peripheralName = peripheralName
        self.peripheralIdentifier = peripheralIdentifier
        self.writeMode = writeMode
        self.writeProperties = writeProperties
        self.notifyProperties = notifyProperties
        self.maximumWriteWithResponse = maximumWriteWithResponse
        self.maximumWriteWithoutResponse = maximumWriteWithoutResponse
    }
}

extension GATTCharacteristicProperties: CustomStringConvertible {
    /// Render as the GATT property names, so a probe's output reads like a
    /// GATT dump rather than a bitmask.
    public var description: String {
        var names: [String] = []
        if contains(.broadcast) { names.append("broadcast") }
        if contains(.read) { names.append("read") }
        if contains(.writeWithoutResponse) { names.append("writeWithoutResponse") }
        if contains(.write) { names.append("write") }
        if contains(.notify) { names.append("notify") }
        if contains(.indicate) { names.append("indicate") }
        return names.isEmpty ? "none" : names.joined(separator: ", ")
    }
}
