import ExactExtractCore
import ExactExtractTransport
import Foundation

/// A Lita that has a clock and a shot.
///
/// . ``SimulatedLitaPeripheral`` answers Modbus correctly and
/// models nothing: registers hold what a test puts in them, and starting a shot
/// flips a coil. That is exactly right for codec tests and useless for the
/// question this type exists to answer — *does a command go out, change
/// something, and come back as a report the app understands?*
///
/// The difference is a clock and a script. Write coil `0x0096` and the machine
/// starts a shot: the brew timeline begins advancing, register 1 counts, the
/// pressure and flow registers follow the scenario, and every poll gets a
/// different answer. Write it off, or run past the end of the timeline, and it
/// stops.
///
/// ## Where the numbers come from
///
/// A ``Scenario``, and never from here. This type has no opinion about what
/// 9 bar looks like — it samples a timeline someone else wrote, encodes it
/// through ``TelemetryEncoder``, and puts it on the wire. The scenario carries
/// its own provenance and ``ScenarioLoader`` refuses to load one that does not,
/// so nothing this emulator emits is unlabelled. `SimulatedLitaPeripheral`'s
/// rule — we have never seen a Lita run, and inventing a thermal model inside
/// the package would be fabricating evidence — is kept by moving the invention
/// out into data that says it is invented.
///
/// ## Two protocols, one link
///
/// The write characteristic carries both: Modbus RTU frames, and `FF55` frames
/// for the module and the linked accessories. ``write(_:)`` dispatches on the
/// `FF 55` magic. Replies come back on the two characteristics they belong to —
/// Modbus on `…2B10`, `FF55` on `…2C10` — which is the shape the notify-subscription fix got wrong
/// once and cost a working command path with no replies ever.
public actor EmulatedLita: PeripheralLink {

    /// Whether a shot is running, and since when.
    public enum ShotState: Sendable, Equatable, Hashable {
        case idle
        case brewing(startedAt: Double)
    }

    public nonisolated let profile: BLEDeviceProfile

    private let notifications_ = InboundFrameBroadcaster()
    private let states = LinkStateBroadcaster()

    private var memory: ModbusRegisterFile
    private let slave: UInt8
    private var connected = false
    private var faults: FaultEngine
    private var hasDroppedForFault = false

    /// Set by a write to ``LitaRegister/otaEntryReboot``; the link goes on the
    /// next tick, so the echo lands first exactly as it does on the machine.
    private var pendingReboot = false
    private var hasSentActivityPing = false

    /// Emulator time in seconds. Advanced by the caller, never by a wall clock:
    /// a test that steps time gets the same bytes every run, and the wall-clock
    /// driver lives in the harness above (``EmulatorBench``) where it can be
    /// left out.
    public private(set) var now: Double = 0

    /// What the machine goes on reporting after a shot ends.
    ///
    /// ## The behaviour
    ///
    /// A Lita that has finished a shot **does not zero its telemetry**. It
    /// freezes the accumulators at their final values and reports them until
    /// the next shot starts. Measured three independent ways on hardware
    /// §6 — a freshly-woken idle machine reporting `12` across reads a minute
    /// apart, a finished manual shot frozen at `51` for the next eighty
    /// seconds, and a hardware capture's profiled shot freezing at `6.7` while the
    /// pressure was still falling.
    ///
    /// ## Why the machine does that
    ///
    /// There are **two register banks**: `0x2000007C`, the one a
    /// Modbus client reads, and `0x20000078`, the one the control loop runs
    /// from. They are not the same memory and they are not continuously
    /// equal — two firmware routines copy selected fields between
    /// them on their own schedules, field by field, some of them gated on a
    /// channel-enable byte. So what a client reads is the last thing a sync
    /// pushed, not the live state, and a value nothing re-pushes simply stays.
    ///
    /// ⚠️ That explanation is **read out of the firmware, not executed.** The
    /// firmware emulation calls the 1 ms tick and the main-loop step, and neither
    /// populates the telemetry block at all: a whole 80-second shot runs on it
    /// with registers 1405–1425 flat zero in *both* banks. Whatever maintains
    /// them is in a periodic task the emulation does not reach. The behaviour
    /// modelled here is the **hardware-measured** one; the two banks are the
    /// mechanism we believe produces it, and the emulator would report the same
    /// bytes if that belief were wrong.
    ///
    /// ## Which fields, and on what grounds
    ///
    /// The clock is the one anybody has watched. Volume, weight and
    /// pump-active time are held by analogy — the same argument
    /// `DemoMachineDriver` makes and for the same reason: a counter that
    /// survives its shot is the behaviour there is evidence *for* on the one
    /// register anyone has measured, and inventing the opposite for its
    /// neighbours would be choosing the shape known to be wrong somewhere.
    ///
    /// Pressure, flow and the temperatures are **not** held. Those genuinely
    /// fall when the pump stops, and the idle timeline says so.
    private struct HeldTelemetry: Sendable, Equatable {
        var elapsed: Double
        var pumpedVolumeMl: Double
        var weight: Double
        var pumpActiveTime: Double
    }

    /// `nil` until a shot has ended; cleared when the next one begins.
    private var heldAfterShot: HeldTelemetry?

    public private(set) var scenario: Scenario
    public private(set) var shot: ShotState = .idle
    public private(set) var grinder = EmulatedMilo()

    /// The scaling flags the emulator encodes with.
    ///
    /// Must match what the consumer decodes with. They are not readable from the
    /// machine — they come from the vendor's cloud device record — so getting
    /// them wrong is a clean 10× error that no amount of protocol correctness
    /// catches. Exposed rather than hard-coded so a test can deliberately create
    /// that disagreement and prove the app notices.
    public var flags: TelemetryFlags

    public private(set) var writeLog: [[UInt8]] = []
    public private(set) var responseLog: [[UInt8]] = []

    /// The last sample encoded onto the wire, in decoded units — what the
    /// machine believes it just reported.
    public private(set) var lastSample = MachineSample()

    public init(
        profile: BLEDeviceProfile = .lita,
        slave: UInt8 = ModbusLimits.litaSlaveAddress,
        scenario: Scenario,
        flags: TelemetryFlags = .litaLA,
        faults: FaultProfile = .none,
        seed: UInt64 = 0
    ) {
        self.profile = profile
        self.slave = slave
        self.scenario = scenario
        self.flags = flags
        self.faults = FaultEngine(profile: faults, seed: seed)
        var memory = ModbusRegisterFile()
        for offset in 0..<UInt16(LitaCoil.statusBlockACount) {
            memory[coil: LitaCoil.statusBlockA + offset] = false
        }
        // Polled beside 0x00B6 since the free-mode work; bit 0 is a free-mode run.
        for offset in 0..<UInt16(LitaCoil.statusBlockBCount) {
            memory[coil: LitaCoil.statusBlockB + offset] = false
        }
        // The release our machine reported. The gate refuses every
        // write until a tested one is read, so without it a client
        // on the emulator could never drive anything.
        memory[register: LitaRegister.firmwareVersion] =
            SimulatedLitaPeripheral.benchFirmwareVersion
        self.memory = memory
        self.grinder.grindSeconds = scenario.grindSeconds
        self.grinder.link(deviceId: Self.defaultGrinderId)
        // Seed the telemetry block so a read that arrives before the first
        // `advance(to:)` returns the scenario's t=0 state rather than zeroes.
        let seeded = Self.encode(
            scenario: scenario, elapsed: nil, held: nil, at: 0, flags: flags)
        self.lastSample = seeded.sample
        self.memory.write(from: LitaRegister.telemetryBlock, values: seeded.registers)
    }

    /// Sample a timeline and encode it, without touching actor state.
    ///
    /// `static` so `init` can use it too: an initialiser cannot call an
    /// actor-isolated method, and duplicating the sampling rule between the two
    /// is exactly how the emulator would come to report one thing at t=0 and
    /// another at every tick after.
    private static func encode(
        scenario: Scenario, elapsed: Double?, held: HeldTelemetry?, at now: Double,
        flags: TelemetryFlags
    ) -> (sample: MachineSample, registers: [UInt16]) {
        var sample =
            elapsed.map { scenario.brew.sample(at: $0).machine }
            ?? scenario.idle.sample(at: now).machine
        var reported = elapsed
        // Idle, but a shot has run: the accumulators keep the values the last
        // sync pushed. Applied here rather than by patching registers after the
        // fact so that `lastSample` — "what the machine believes it just
        // reported" — stays true of the bytes on the wire.
        if elapsed == nil, let held {
            sample.pumpedVolumeMl = held.pumpedVolumeMl
            sample.weight = held.weight
            sample.pumpActiveTime = held.pumpActiveTime
            reported = held.elapsed
        }
        return (
            sample,
            TelemetryEncoder.registers(for: sample, elapsedSeconds: reported, flags: flags)
        )
    }

    /// End the shot, freezing the accumulators at `finalElapsed`.
    ///
    /// Sampled at the terminus rather than taken from ``lastSample``, which is
    /// whatever the previous tick happened to encode — on the profile-exhausted
    /// path that is a moment *before* the end, and holding it would report a
    /// shot slightly shorter than the one that ran.
    private func endShot(finalElapsed: Double) {
        let final = scenario.brew.sample(at: finalElapsed).machine
        heldAfterShot = HeldTelemetry(
            elapsed: finalElapsed,
            pumpedVolumeMl: final.pumpedVolumeMl,
            weight: final.weight,
            pumpActiveTime: final.pumpActiveTime)
        shot = .idle
    }

    /// A stand-in linked-grinder id, so the machine starts with a grinder
    /// attached rather than requiring every test to pair one. Arbitrary — no
    /// real Milo id has been observed.
    public static let defaultGrinderId = "MILO-EMULATOR"

    // MARK: - PeripheralLink

    public func state() async -> LinkState { states.state }

    public func connect() async throws {
        states.update(.scanning)
        states.update(.connecting)
        connected = true
        states.update(.ready)
        // A hardware capture measured this: the module pushes `FF55FFFF 9A 0001 05`
        // about 1.5 s after the link reaches ready, with the client having sent
        // NOTHING. The prior-art review read the same command byte as firing on "the first
        // Modbus activity after connect" and this emulator was built to that,
        // which is why it used to live in the Modbus path with payload `01`.
        // The trigger is connect, and the payload byte varies — `05` here, `01`
        // in the third-party capture — so it is a field, not a constant.
        if !hasSentActivityPing {
            hasSentActivityPing = true
            emit(
                FF55.encode(
                    FF55.Frame(standing: .module, command: .linkModeFlags, payload: [0x05])),
                on: BLEDeviceProfile.litaEventCharacteristicUUID)
        }
    }

    public func disconnect() async {
        connected = false
        states.update(.disconnected)
        notifications_.finish()
    }

    public func notifications() async -> AsyncStream<InboundFrame> { notifications_.stream() }
    public func stateUpdates() async -> AsyncStream<LinkState> { states.stream() }
    public func maximumWriteLength() async -> Int { faults.profile.maximumWriteLength }

    public func write(_ bytes: [UInt8]) async throws {
        guard connected else { throw LinkError.notConnected }
        let limit = faults.profile.maximumWriteLength
        guard bytes.count <= limit else {
            throw LinkError.payloadTooLarge(bytes: bytes.count, maximum: limit)
        }
        writeLog.append(bytes)

        if faults.profile.responseLatency != .zero {
            try? await Task.sleep(for: faults.profile.responseLatency)
        }

        if bytes.starts(with: FF55.magic) {
            handleFF55(bytes)
            return
        }
        handleModbus(bytes)
    }

    // MARK: - Modbus

    private func handleModbus(_ bytes: [UInt8]) {
        let outcome = memory.respond(to: bytes, slave: slave)
        switch outcome.write {
        case .register(let address, let value):
            applyRegisterSideEffects(address: address, value: value)
        case .registers(let address, let values):
            for (offset, value) in values.enumerated() {
                applyRegisterSideEffects(address: address &+ UInt16(offset), value: value)
            }
        case .coil(let address, let on):
            applyCoilSideEffects(address: address, on: on)
        case nil:
            break
        }

        guard var response = outcome.response else { return }
        // A busy device answers a well-formed request with an exception rather
        // than the reply. Injected after the request has been applied, because
        // that is the ugly case: the write landed and the client was told it
        // did not.
        if faults.shouldFailWithException() {
            response = ModbusResponseBuilder.exception(
                function: bytes.count > 1 ? bytes[1] : 0, code: .serverDeviceBusy, slave: slave)
        }
        emit(response, on: profile.replyCharacteristicUUID)
    }

    /// The action coils are **edge-triggered** (the edge-triggered STOP fix, measured in the hardware capture sessions).
    ///
    /// `FF00` is the button going down and it **toggles**: it starts a shot on an
    /// idle machine and stops a running one. `0000` is the button coming back up
    /// and does nothing at all — on hardware the vendor app's `OFF` was followed
    /// by nine more seconds of brewing.
    ///
    /// Modelling this correctly is the whole point of having an emulator. Until
    /// this method reproduced the toggle, every test agreed with our level-held
    /// assumption and the app's STOP button was a no-op that nothing caught.
    private func applyCoilSideEffects(address: UInt16, on: Bool) {
        // 0x96 starts recipe slot 1; 0x97/0x98/0x99 start slots 2, 3 and 4. All
        // four are read by the STM32 **by number** and all four are toggles
        //. The three extra ones were missing from our command map
        // entirely, so a client that used them got nothing here while the real
        // machine would have brewed.
        //
        // 0x9A is the unprofiled pump run — "manual brew" and "manual clean" are
        // the same physical action. Watched on hardware in a capture, and the
        // firmware agrees: `actuator_on(2)` with no profile and no state machine.
        let triggers: Set<UInt16> = [
            LitaCoil.make, LitaCoil.presetSlot2, LitaCoil.presetSlot3,
            LitaCoil.presetSlot4, LitaCoil.manualRun,
        ]
        guard triggers.contains(address) else { return }
        // The release half is inert. Deliberately not a no-op with a comment
        // elsewhere: this line IS the finding.
        guard on else { return }
        switch shot {
        case .idle:
            // A new shot clears the freeze. A hardware capture watched register 1 "reset to
            // `0.5` at the start", and the totals ramp from zero.
            heldAfterShot = nil
            shot = .brewing(startedAt: now)
        case .brewing(let startedAt):
            endShot(finalElapsed: now - startedAt)
        }
        applyScenario()
    }

    private func applyRegisterSideEffects(address: UInt16, value: UInt16) {
        if address == LitaRegister.telemetryBlock, value == 1 {
            // The vendor engineering page's detection latch: the STM32
            // applies coils 100–107 to actuators 0–7, then writes 0 back. Only
            // the value 1 is cleared; any other value stays, and reads back as
            // register 0 of the block (`LITA-057C-LATCH-CLEARS`, hardware,
            // 2026-10-07). The coils here are never set, so there is nothing to
            // apply. The write itself still echoes: the clear happens after the
            // reply was built.
            memory[register: LitaRegister.telemetryBlock] = 0
        }
        if address == LitaRegister.otaEntryReboot {
            // ⛔ This reboots the machine into its bootloader.
            //
            // Modelled because of the shape of the failure, not the feature: the
            // write ECHOES like any other FC06 and the machine goes away a
            // moment afterwards. A client that cannot tell those apart is a
            // client that will misdiagnose a fat-fingered address as a dropped
            // connection. `SafetyPolicy` refuses this address, so nothing the
            // app sends reaches here — a raw probe can.
            pendingReboot = true
        }
        grinder.applyRegister(address, value: value)
    }

    // MARK: - FF55

    private func handleFF55(_ bytes: [UInt8]) {
        guard let frame = try? FF55.decode(bytes) else {
            // A bad checksum gets silence, matching the Modbus half and matching
            // what a device with nothing to say does.
            return
        }
        grinder.apply(frame, now: now)
    }

    // MARK: - Time and reporting

    /// Advance the emulator to `seconds`, updating the shot and the registers.
    ///
    /// Time only moves forward; an attempt to move it backwards is ignored
    /// rather than trapped, because the harness above may round.
    public func advance(to seconds: Double) async {
        guard seconds > now else { return }
        now = seconds
        grinder.advance(to: now)

        if case .brewing(let startedAt) = shot,
            scenario.brew.duration > 0,
            now - startedAt > scenario.brew.duration
        {
            // The profile ran out. A machine executing a stored curve ends the
            // shot when the curve ends rather than holding the last stage
            // forever, and the coil follows, so a client polling coil state sees
            // the same ending the telemetry shows.
            endShot(finalElapsed: scenario.brew.duration)
            memory[coil: LitaCoil.make] = false
        }
        applyScenario()

        if pendingReboot {
            pendingReboot = false
            // A reset loses RAM, and both banks with it. Nothing is held across
            // a reboot, which is the one way the block genuinely does zero.
            heldAfterShot = nil
            shot = .idle
            await simulateDrop(reason: "rebooted into the bootloader (0xFF00)")
            return
        }

        if let dropAt = faults.profile.dropAtSeconds, !hasDroppedForFault, now >= dropAt {
            hasDroppedForFault = true
            await simulateDrop(reason: "scheduled fault at t=\(dropAt)s")
        }
    }

    /// Elapsed shot time, or `nil` when idle.
    public var elapsedShotSeconds: Double? {
        guard case .brewing(let startedAt) = shot else { return nil }
        return now - startedAt
    }

    /// Sample the active timeline and encode it into the telemetry block.
    private func applyScenario() {
        let encoded = Self.encode(
            scenario: scenario, elapsed: elapsedShotSeconds, held: heldAfterShot, at: now,
            flags: flags)
        lastSample = encoded.sample
        // From register 1: register 0 is `0x057C`, which a client can write
        //, and a value other than 1 stays there (`LITA-057C-LATCH-CLEARS`).
        // The scenario never has anything to say about it.
        memory.write(
            from: LitaRegister.telemetryBlock + 1, values: Array(encoded.registers.dropFirst()))
    }

    /// Push an unsolicited telemetry frame.
    ///
    /// The real machine never pushes: it answers polls and is
    /// otherwise silent, and needs no write to do that. This exists
    /// so tests and the demo can exercise a client's handling of an unsolicited
    /// report. It is not gated on anything the client sent.
    ///
    /// - Returns: the frame published, or `nil` if a fault swallowed it.
    @discardableResult
    public func emitTelemetryReport(quantity: Int = 22) async -> [UInt8]? {
        let frame = ModbusResponseBuilder.holdingRegisters(
            memory.read(from: LitaRegister.telemetryBlock, count: quantity), slave: slave)
        return emit(frame, on: profile.replyCharacteristicUUID)
    }

    /// Push the module's `FF55` status heartbeat.
    ///
    /// The payload is the **captured** `heartbeat_accessory` frame from
    /// `tests/vectors/ff55-frames.json`, byte for byte. It is emitted
    /// unchanged rather than synthesised from emulator state because exactly one
    /// of its twelve bytes has ever been identified (`0x0258` = 600 = register
    /// 33's standby setpoint) and writing live values into the other eleven
    /// would be inventing a decode nobody has.
    @discardableResult
    public func emitHeartbeat() async -> [UInt8]? {
        emit(
            FF55.encode(
                FF55.Frame(
                    standing: .accessory, command: .accessoryData,
                    payload: Self.capturedHeartbeatPayload)),
            on: BLEDeviceProfile.litaEventCharacteristicUUID)
    }

    /// The twelve payload bytes of the captured heartbeat.
    ///
    /// **Ours**, from a hardware capture — 39 byte-identical frames at 480–510 ms
    /// with a Milo attached. It replaced the prior-art review third-party capture that
    /// was here before, under the `evidence_source` rule that our own hardware
    /// outranks a third party's. As six big-endian u16 fields it reads
    /// `[99, 3, 0, 600, 11, 500]`; field 0 is the Milo's burr spacing in
    /// microns and field 3 is the machine's register 33 standby setpoint.
    public static let capturedHeartbeatPayload: [UInt8] = [
        0x00, 0x63, 0x00, 0x03, 0x00, 0x00, 0x02, 0x58, 0x00, 0x0B, 0x01, 0xF4,
    ]

    /// Drop the link the way a radio does — without anyone asking.
    public func simulateDrop(reason: String = "radio link lost") async {
        connected = false
        states.update(.failed(.disconnected(reason)))
        notifications_.finish()
    }

    // MARK: - Harness control

    public func setScenario(_ scenario: Scenario) {
        self.scenario = scenario
        grinder.grindSeconds = scenario.grindSeconds
        applyScenario()
    }

    public func setFlags(_ flags: TelemetryFlags) {
        self.flags = flags
        applyScenario()
    }

    public func register(_ address: UInt16) -> UInt16 { memory[register: address] }
    public func coil(_ address: UInt16) -> Bool { memory[coil: address] }
    public func setRegister(_ address: UInt16, to value: UInt16) { memory[register: address] = value }
    public func setCoil(_ address: UInt16, to value: Bool) { memory[coil: address] = value }

    /// How many frames the fault engine has dropped, corrupted, or refused.
    public var faultCounts: (dropped: Int, corrupted: Int, exceptions: Int) {
        (faults.dropped, faults.corrupted, faults.exceptions)
    }

    /// Publish arbitrary bytes, bypassing both engines.
    public func injectNotification(_ bytes: [UInt8], from source: BLEUUID? = nil) async {
        notifications_.broadcast(bytes, from: source ?? profile.replyCharacteristicUUID)
    }

    public func resetLogs() {
        writeLog.removeAll()
        responseLog.removeAll()
    }

    /// Mutate the grinder from a test — jam it, unlink it, pair a second device.
    public func withGrinder(_ body: (inout EmulatedMilo) -> Void) {
        body(&grinder)
    }

    // MARK: - Outbound

    /// Send one frame, letting the fault engine drop or corrupt it first.
    @discardableResult
    private func emit(_ frame: [UInt8], on characteristic: BLEUUID) -> [UInt8]? {
        guard !faults.shouldDropNotification() else { return nil }
        let outbound = faults.corrupting(frame)
        responseLog.append(outbound)
        notifications_.broadcast(outbound, from: characteristic)
        return outbound
    }
}
