import ExactExtractCore
import Foundation

/// A Lita machine that exists only in memory.
///
/// . With no hardware available this is the only way to exercise the
/// stack end to end: it conforms to ``PeripheralLink`` exactly as
/// ``CoreBluetoothCentral`` does, so app code cannot tell the two apart.
/// Swap the link and the same dashboard, poller and command paths run against a
/// machine that never existed.
///
/// What it models:
///
/// * **FC03 reads of the `0x057C` telemetry block** (qty 20 or 22) answered from
///   a configurable register vector, CRC-correct, in the exact frame layout
///   a research note that is not in the public release describes.
/// * **The `01 06 057C 0001` write**, which is the vendor's detection latch
///  : echoed per Modbus rules, and then the register reads back `0`.
///   Any other value stays.
/// * **The monitor-loop coil read `01 01 00B6 0007`**, answered from a coil map.
/// * **FC05 / FC06 / FC10 echoes**, built to the same rules
///   `ExactExtractCore.ModbusDecoder` already models — and verified by round-
///   tripping through that decoder in the tests, so the two cannot drift.
///
/// What it deliberately does **not** model: physics. Registers hold whatever
/// they are set to. Temperatures do not rise, pressure does not build, and
/// starting a shot changes a coil and nothing else. That is a feature — the
/// machine has a pressurised, heated boiler and we have never seen one run, so
/// inventing a thermal model would be fabricating evidence. Tests drive the
/// register vector explicitly instead.
///
/// Timing is caller-driven for the same reason: ``emitTelemetryReport()``
/// publishes a frame when asked rather than on a wall-clock timer, so tests are
/// deterministic. A real-time poll loop is the caller's business — that is what
/// ``LitaClient`` and the app-level poller are for.
public actor SimulatedLitaPeripheral: PeripheralLink {

    public nonisolated let profile: BLEDeviceProfile

    private let notifications_ = InboundFrameBroadcaster()
    private let states = LinkStateBroadcaster()

    /// Registers, coils, and the rules for answering a request against them.
    ///
    /// moved the Modbus engine out into ``ModbusRegisterFile`` so this
    /// simulator and the stateful `EmulatedLita` share one responder rather than
    /// growing two that can disagree.
    private var memory = ModbusRegisterFile()

    private var slave: UInt8
    private var mtuPayloadLimit: Int
    private var connected = false

    /// Every frame the client has written, in order. Lets a test assert on what
    /// the app *sent*, not only on what it did with the reply.
    public private(set) var writeLog: [[UInt8]] = []

    /// Frames the simulator has answered with, in order. Useful when a test
    /// wants to inspect a reply that no consumer was listening for.
    public private(set) var responseLog: [[UInt8]] = []

    // MARK: - Construction

    /// - Parameters:
    ///   - profile: defaults to ``BLEDeviceProfile/lita``.
    ///   - slave: the Modbus slave address to answer as.
    ///   - telemetry: the initial `0x057C` register vector. Defaults to
    ///     ``SimulatedLitaPeripheral/nominalTelemetry``.
    ///   - maximumWriteLength: simulated ATT payload limit, so `ModbusChunker`
    ///     behaviour can be exercised at realistic MTUs.
    public init(
        profile: BLEDeviceProfile = .lita,
        slave: UInt8 = ModbusLimits.litaSlaveAddress,
        telemetry: [UInt16] = SimulatedLitaPeripheral.nominalTelemetry,
        maximumWriteLength: Int = 180
    ) {
        self.profile = profile
        self.slave = slave
        self.mtuPayloadLimit = maximumWriteLength
        var memory = ModbusRegisterFile(registers: Self.telemetryBlockRegisters(telemetry))
        // The monitor loop reads seven coils at 0x00B6. Seed them present-and-
        // idle so a read before any write returns a well-formed frame rather
        // than an exception.
        for offset in 0..<UInt16(LitaCoil.statusBlockACount) {
            memory[coil: LitaCoil.statusBlockA + offset] = false
        }
        // And the eight at 0x00C1, polled beside them since the free-mode work.
        for offset in 0..<UInt16(LitaCoil.statusBlockBCount) {
            memory[coil: LitaCoil.statusBlockB + offset] = false
        }
        for (offset, value) in Self.benchMainBlock.enumerated() {
            memory[register: LitaRegister.mainBlock + UInt16(offset)] = value
        }
        // A connect reads these two as well.
        for (offset, value) in Self.benchSettingsBlock.enumerated() {
            memory[register: LitaRegister.settingsBlock + UInt16(offset)] = value
        }
        memory[register: LitaRegister.firmwareVersion] = Self.benchFirmwareVersion
        self.memory = memory
    }

    /// The `0x0183` block as Run 09 read it from our machine, as found
    /// (a research note that is not in the public release, the  baseline):
    /// offsets 8–14, 55 and 56 set, the rest zero. Offset 12 is Flow Meter
    /// Type, `1` here.
    public static let benchSettingsBlock: [UInt16] = {
        var block = [UInt16](repeating: 0, count: LitaRegister.settingsBlockCount)
        let asFound: [Int: UInt16] = [
            8: 21, 9: 1, 10: 135, 11: 30000, 12: 1, 13: 150, 14: 50, 55: 28000, 56: 800,
        ]
        for (offset, value) in asFound { block[offset] = value }
        return block
    }()

    /// `0x05A1` as Run 09 read it: release 215.
    public static let benchFirmwareVersion = UInt16(FirmwareBuild.measuredOnOurMachine.version)

    /// The `0x0000` block as the bench machine held it on 2026-09-30, before
    /// anything was changed (`research/captures/bench-2026-09-30/fc03-0000-asfound.txt`):
    /// clean 5 s / 5 s / 3, steam 120 °C, brew 95 °C. That read was 37
    /// registers; the vendor app reads 42, so 37–41 are zero here, not observed.
    public static let benchMainBlock: [UInt16] =
        [50, 50, 3, 0, 0, 1, 0, 0, 120, 95]
        + [0, 0, 0, 0, 695, 2, 1, 300, 90, 90]
        + [0, 0, 1, 0, 1, 1, 1, 1, 1, 0]
        + [1, 0, 0, 600, 50, 50, 0]
        + [0, 0, 0, 0, 0]

    /// A plausible mid-shot register vector.
    ///
    /// Taken verbatim from the `qty22_nominal` vector in
    /// `tests/vectors/telemetry-057c.json`, which was itself
    /// constructed from the static decode map — **not** captured from a
    /// machine. Values are representative, not measured. Decoded through
    /// `tools/decode_telemetry.py` this reads as roughly: steam 123.4 °C,
    /// brew 93.2 °C, 9.0 bar, 36.1 g on the scale, 2.1 mL/s present flow.
    public static let nominalTelemetry: [UInt16] = [
        0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
        0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
    ]

    // MARK: - PeripheralLink

    public func state() async -> LinkState {
        states.state
    }

    public func connect() async throws {
        states.update(.scanning)
        states.update(.connecting)
        connected = true
        states.update(.ready)
    }

    public func disconnect() async {
        connected = false
        states.update(.disconnected)
        notifications_.finish()
    }

    public func notifications() async -> AsyncStream<InboundFrame> {
        notifications_.stream()
    }

    public func stateUpdates() async -> AsyncStream<LinkState> {
        states.stream()
    }

    public func maximumWriteLength() async -> Int {
        mtuPayloadLimit
    }

    /// Accept a frame from the client and answer it.
    ///
    /// Any response is published on the notification stream, because that is how
    /// the real machine replies: the client writes to `…2B10` and the answer
    /// notifies back **on that same characteristic**, which is full duplex.
    /// There is no read-response channel, and `…2C10` is a different protocol
    /// — see ``emitEventFrame(_:)``.
    public func write(_ bytes: [UInt8]) async throws {
        guard connected else { throw LinkError.notConnected }
        guard bytes.count <= mtuPayloadLimit else {
            throw LinkError.payloadTooLarge(bytes: bytes.count, maximum: mtuPayloadLimit)
        }
        writeLog.append(bytes)

        guard let response = respond(to: bytes) else { return }
        // The write landed; only its echo is lost (2026-09-26 `214116Z`).
        if bytes.count > 1, bytes[1] == 0x10, uploadEchoesToDrop > 0 {
            uploadEchoesToDrop -= 1
            return
        }
        responseLog.append(response)
        notifications_.broadcast(response, from: profile.replyCharacteristicUUID)
    }

    /// Accept an FF55 frame on `…2C10`.
    ///
    /// Logged apart from ``writeLog``, which is Modbus only. The accessory-list
    /// query is answered the way the real module answered it in the vendor
    /// capture: one frame per accessory, on the event channel.
    public func write(_ bytes: [UInt8], to characteristic: BLEUUID) async throws {
        if characteristic == profile.writeCharacteristicUUID { return try await write(bytes) }
        guard connected else { throw LinkError.notConnected }
        guard characteristic == BLEDeviceProfile.litaEventCharacteristicUUID else {
            throw LinkError.characteristicNotWritable(characteristic)
        }
        moduleWriteLog.append(bytes)
        guard bytes == FF55.encode(FF55.accessoryListQuery) else { return }
        for frame in accessoryListReply {
            notifications_.broadcast(frame, from: BLEDeviceProfile.litaEventCharacteristicUUID)
        }
    }

    /// Lose the echo of the next `count` FC10 writes, as one was lost on the
    /// bench (2026-09-26, journal `214116Z`). The write itself still lands.
    public func dropNextUploadEchoes(_ count: Int = 1) {
        uploadEchoesToDrop = count
    }

    private var uploadEchoesToDrop = 0

    /// FF55 frames written to `…2C10`, oldest first.
    public private(set) var moduleWriteLog: [[UInt8]] = []

    /// What this machine answers the accessory-list query with.
    public private(set) var accessoryListReply: [[UInt8]] = SimulatedLitaPeripheral.capturedAccessoryList

    /// Change the accessory-list answer, e.g. to a Bookoo that is off.
    public func setAccessoryListReply(_ frames: [[UInt8]]) {
        accessoryListReply = frames
    }

    /// The module's answer in the vendor capture with everything linked
    /// (`2026-09-26-vendor-bookoo-on-off-on.txt`, 1.239 s): the Milo, the
    /// auto-link switch (off), the Bookoo.
    public static let capturedAccessoryList: [[UInt8]] = [
        "ff55ffff8b000f00014d696c6f20726e6731613262333f",
        "ff55ffff8b00020100e1",
        "ff55ffff8b00140201424f4f4b4f4f5f53435f5520313233343536bc",
    ].map(bytes(hex:))

    /// The same answer after the owner switched the Bookoo off (28.989 s).
    public static let capturedAccessoryListScaleOff: [[UInt8]] = [
        "ff55ffff8b000f00014d696c6f20726e6731613262333f",
        "ff55ffff8b00020100e1",
        "ff55ffff8b00020200e2",
    ].map(bytes(hex:))

    private static func bytes(hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            out.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return out
    }

    // MARK: - Test / harness control surface

    /// Replace the `0x057C` block contents.
    ///
    /// Accepts any length; a read of qty 20 or 22 takes a prefix and pads with
    /// zeroes if the vector is short. Padding rather than failing matches the
    /// app's own behaviour, which substitutes `0` when
    /// `_elementAtOrNull` returns `nil` for registers 20 and 21 on a qty-20 read
    ///.
    public func setTelemetryRegisters(_ values: [UInt16]) {
        memory.merge(Self.telemetryBlockRegisters(values))
    }

    /// Set one register anywhere in the map.
    public func setRegister(_ address: UInt16, to value: UInt16) {
        memory[register: address] = value
    }

    /// Read one register back — what the machine would report now.
    public func register(_ address: UInt16) -> UInt16 {
        memory[register: address]
    }

    /// Set one coil.
    public func setCoil(_ address: UInt16, to value: Bool) {
        memory[coil: address] = value
    }

    /// Read one coil back.
    public func coil(_ address: UInt16) -> Bool {
        memory[coil: address]
    }

    /// Push an unsolicited telemetry frame.
    ///
    /// The real machine never pushes: it answers polls and is
    /// otherwise silent, and needs no write to do that. This exists
    /// so tests and the demo can exercise a client's handling of an unsolicited
    /// report. It is not gated on anything the client sent; nothing may rely on
    /// it, which is why the app polls.
    ///
    /// - Returns: the frame published.
    @discardableResult
    public func emitTelemetryReport(quantity: Int = 22) async -> [UInt8]? {
        let frame = ModbusResponseBuilder.holdingRegisters(
            telemetryVector(quantity: quantity), slave: slave)
        responseLog.append(frame)
        notifications_.broadcast(frame, from: profile.replyCharacteristicUUID)
        return frame
    }

    /// Drop the link the way a radio does — without anyone asking.
    ///
    /// turns on the difference between "the user hung up" and "the link
    /// fell over", and the simulator could not previously express the second:
    /// ``disconnect()`` is a hang-up, and there was no way to say *the phone
    /// left the kitchen*. This is that, and it is the only way to exercise
    /// ``ReconnectingLink`` without standing next to a machine pulling its
    /// power.
    ///
    /// Publishes `.failed(.disconnected(reason))`, matching what
    /// ``CoreBluetoothCentral`` reports from `didDisconnectPeripheral`, and
    /// ends the notification stream, which both shipping links also do.
    public func simulateDrop(reason: String = "radio link lost") async {
        connected = false
        states.update(.failed(.disconnected(reason)))
        notifications_.finish()
    }

    /// Publish arbitrary bytes on the notify stream, bypassing the Modbus
    /// engine — for testing how the client handles corrupt or unexpected
    /// traffic.
    ///
    /// Defaults to the reply channel, which is where a malformed *Modbus*
    /// frame would come from. Pass `source` to inject on another channel.
    public func injectNotification(
        _ bytes: [UInt8],
        from source: BLEUUID? = nil
    ) async {
        notifications_.broadcast(bytes, from: source ?? profile.replyCharacteristicUUID)
    }

    /// Publish a frame on the FF55 event channel (`…2C10`).
    ///
    /// The real machine pushes a status heartbeat here roughly twice a second
    /// with nobody asking, and it is *not* Modbus. Nothing decodes it yet
    ///; this exists so a consumer can be tested against a link that
    /// carries two protocols at once, which is the shape that the notify-subscription fix got
    /// wrong.
    public func emitEventFrame(_ bytes: [UInt8]) async {
        notifications_.broadcast(bytes, from: BLEDeviceProfile.litaEventCharacteristicUUID)
    }

    /// Forget the recorded write/response history.
    public func resetLogs() {
        writeLog.removeAll()
        responseLog.removeAll()
        moduleWriteLog.removeAll()
    }

    // MARK: - The Modbus engine

    /// Decide the reply to one request frame.
    ///
    /// Delegates to ``ModbusRegisterFile``, which owns the framing rules —
    /// including staying silent on a bad CRC or a foreign slave address. What
    /// stays here is the *meaning* of a write, which is the one thing a
    /// simulator and an emulator legitimately disagree about.
    func respond(to bytes: [UInt8]) -> [UInt8]? {
        let outcome = memory.respond(to: bytes, slave: slave)
        if case .register(let address, let value) = outcome.write {
            applySideEffects(address: address, value: value)
        }
        return outcome.response
    }

    /// The register writes that mean something to the machine beyond storing
    /// a value.
    ///
    /// Only one is modelled, because only one is established. Anything else
    /// stays a plain register store rather than a guessed behaviour.
    ///
    /// `0x057C` is also telemetry register 0, and a write of `1` there is the
    /// vendor engineering page's detection latch: the STM32 applies coils
    /// 100–107 to actuators 0–7 and writes `0` back. On hardware a
    /// `1` read back as `0` and a `2` read back as `2`
    /// (`LITA-057C-LATCH-CLEARS`, 2026-10-07). The reply was already built, so
    /// the write still echoes. No coil here is ever set, so there is nothing to
    /// apply.
    private func applySideEffects(address: UInt16, value: UInt16) {
        if address == LitaRegister.telemetryBlock, value == 1 {
            memory[register: LitaRegister.telemetryBlock] = 0
        }
    }

    private func telemetryVector(quantity: Int) -> [UInt16] {
        memory.read(from: LitaRegister.telemetryBlock, count: quantity)
    }

    /// The `0x057C` span as a register map, zero-filled to the documented
    /// 22-register width.
    ///
    /// Zero-filling matters: a caller who sets a 20-entry vector must not see
    /// registers 20 and 21 left over from a previous 22-entry one. `static` so
    /// it is callable from `init` without touching actor-isolated state.
    private static func telemetryBlockRegisters(_ values: [UInt16]) -> [UInt16: UInt16] {
        var map: [UInt16: UInt16] = [:]
        let width = max(values.count, LitaRegister.telemetryBlockCount)
        for offset in 0..<width {
            map[LitaRegister.telemetryBlock &+ UInt16(offset)] =
                offset < values.count ? values[offset] : 0
        }
        return map
    }
}
