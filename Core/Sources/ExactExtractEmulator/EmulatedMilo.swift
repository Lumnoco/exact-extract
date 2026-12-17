import ExactExtractCore
import Foundation

/// The Milo grinder, as it exists from our side of the wire: not a peer device,
/// but state living behind the Lita.
///
/// This shape is the evidence, not a simplification. `docs/11-peripherals.md`:
/// the vendor app pairs the grinder *to the machine* and drives it with frames
/// sent to the machine — our app never opens a connection to a Milo. The grinder link-register map
/// then found that the traffic splits across two protocols on the same link:
///
/// * the **auto-link closed-loop parameters** are ordinary Modbus holding
///   registers — `0x01C8` error count, `0x01CA` target time, `0x01CB` error
///   time; and
/// * everything else — grind size, RPM, running a dose, pairing, unpairing,
///   listing linked devices, the link-mode flags — rides the `FF55`
///   sub-protocol, addressed by a one-byte command with no register at all.
///
/// So this type is driven from two places inside ``EmulatedLita``, and owns no
/// link of its own. If the grinder link-register map's open question ever resolves the other way and a
/// Milo turns out to expose its own GATT, a direct driver can drive this same
/// state — which is why the state is here rather than smeared through the
/// machine.
///
/// ## What is deliberately not modelled
///
/// **The auto-grind closed loop.** After `errorCount` consecutive shots more
/// than `errorTime` off `targetTime`, step the grind (`docs/11` §2). It runs on
/// the machine's STM32, a static reading with the
/// output's direction mapping `(unverified)`. Running it here would assert
/// state semantics that reading cannot confirm. The three parameters are
/// stored and the shot history is recorded, so a client-side loop can still be
/// tested against this. The loop itself is not here.
public struct EmulatedMilo: Sendable, Equatable {

    /// What the grinder is doing.
    ///
    /// Names taken from the status strings the vendor app displays
    /// (`docs/11` §1): `grind_idle` / `grind_link`, "Adjusting grind",
    /// "Grinding in progress", "Coffee grinder error", "Paused".
    public enum Phase: Sendable, Equatable, Hashable {
        case idle
        /// A dose is running. Carries the emulator time it began.
        case grinding(startedAt: Double)
        case paused
        case error
    }

    /// One completed dose, as the vendor app's `GrindHistoryItem` records them.
    public struct GrindRun: Sendable, Equatable, Hashable {
        public let startedAt: Double
        public let finishedAt: Double
        public let sizeMicrons: UInt16
        public let rpm: UInt16
    }

    /// The three auto-link parameters, as written to Modbus.
    ///
    /// Units: `targetTenths` and `errorTenths` are tenths of a second, the
    /// shot clock's unit, because the STM32 subtracts the shot clock from the
    /// target directly. `errorCount` is a plain count. All are raw u16,
    /// one register each.
    public struct AutoLinkSettings: Sendable, Equatable, Hashable {
        public var errorCount: UInt16 = 0
        public var targetTenths: UInt16 = 0
        public var errorTenths: UInt16 = 0
    }

    /// The three link-mode "open" flags.
    ///
    /// - Warning: the payload layout these are read from is marked **guess** in
    ///   the command byte `0x9A` is confirmed, the eight-element
    ///   payload is not. A test asserting on these is asserting on a guess, and
    ///   ``lastLinkModePayload`` keeps the raw bytes so it can assert on the
    ///   frame instead.
    public struct LinkModes: Sendable, Equatable, Hashable {
        public var scaleOpen = false
        public var operateOpen = false
        public var autoOpen = false
    }

    // MARK: - State

    public private(set) var phase: Phase = .idle

    /// Whether the Lita reports a grinder on the other end of its link.
    public var isConnected = true

    /// **Burr spacing** in microns, from `FF55 0x20` payload word 3.
    ///
    /// ⚠️ Not resulting particle size, and the distinction is load-bearing
    /// (owner, 2026-09-04; Run 07 §1). The burr gap is the setting; the
    /// particle-size distribution that comes out of it is a consequence of the
    /// gap, the beans and the burr geometry. The vendor's own naming conflates
    /// them — `graininess`, `updateGrindingSize`, "grind fineness" — and a UI
    /// that inherits that vocabulary shows "grind size: 450 µm" to someone who
    /// reads it as particle size.
    ///
    /// Confirmed 1:1 in microns on hardware in the *reporting* direction: the
    /// `0x0259` heartbeat's field 0 settled on exactly 450 and exactly 150 when
    /// the grinder was set to those values.
    public private(set) var sizeMicrons: UInt16 = 0

    /// Motor RPM, from `FF55 0x20` payload word 4. Range 200–1000 (owner,
    /// 2026-09-04).
    ///
    /// ⚠️ Write-direction only. Run 07 §3 established that RPM does
    /// **not** come back on the `0x0259` heartbeat: a full-scale 200 → 1000
    /// change produced no accessory frames at all. Anything that wants to *read*
    /// the grinder's speed has to get it somewhere we have not found yet.
    public private(set) var rpm: UInt16 = 200

    /// True if a `0x20` frame ever arrived carrying an RPM below the app's own
    /// floor of 200.
    ///
    /// The vendor app clamps before sending, so a value under the
    /// floor reaching the wire means the *client* skipped the clamp. Recorded
    /// rather than clamped away, because clamping here would hide the bug this
    /// exists to catch.
    public private(set) var sawRpmBelowFloor = false

    public private(set) var autoLink = AutoLinkSettings()
    public private(set) var linkModes = LinkModes()

    /// The raw payload of the last `0x9A` frame, before the guessed decode.
    public private(set) var lastLinkModePayload: [UInt8] = []

    /// Device ids the machine considers linked.
    public private(set) var linkedDeviceIds: [String] = []

    public private(set) var history: [GrindRun] = []

    /// Every `FF55` frame addressed to the accessory tunnel, in order —
    /// including ones this type did not act on, so a test can assert on what was
    /// sent as well as on what it did.
    public private(set) var frameLog: [FF55.Frame] = []

    /// Seconds a single dose takes. Set from the scenario; fabricated.
    public var grindSeconds: Double = 8

    public init() {}

    // MARK: - Modbus half

    /// Absorb a holding-register write, if it is one of ours.
    ///
    /// - Returns: true if the address belonged to the grinder's link settings.
    @discardableResult
    public mutating func applyRegister(_ address: UInt16, value: UInt16) -> Bool {
        switch address {
        case MiloRegister.autoLinkErrorCount: autoLink.errorCount = value
        case MiloRegister.autoLinkTargetTime: autoLink.targetTenths = value
        case MiloRegister.autoLinkErrorTime: autoLink.errorTenths = value
        default: return false
        }
        return true
    }

    // MARK: - FF55 half

    /// Absorb an `FF55` frame.
    ///
    /// - Parameter now: emulator time in seconds, used to stamp a grind run.
    /// - Returns: true if the frame meant something to the grinder.
    @discardableResult
    public mutating func apply(_ frame: FF55.Frame, now: Double) -> Bool {
        frameLog.append(frame)
        switch frame.knownCommand {
        case .accessoryData:
            return applyGrindPush(frame.payload, now: now)

        case .linkModeFlags:
            lastLinkModePayload = frame.payload
            // 's reading: the three flags are the last three elements.
            // Taken from the tail rather than fixed offsets so a payload of a
            // different length than the guessed eight still decodes the part
            // the guess is most confident about.
            guard frame.payload.count >= 3 else { return true }
            let tail = frame.payload.suffix(3)
            let flags = Array(tail)
            linkModes = LinkModes(
                scaleOpen: flags[0] != 0, operateOpen: flags[1] != 0, autoOpen: flags[2] != 0)
            return true

        case .disconnectDevice:
            // Payload is the device id as ASCII code points (`method:"strToHex"`).
            let id = String(decoding: frame.payload, as: UTF8.self)
            linkedDeviceIds.removeAll { $0 == id }
            if linkedDeviceIds.isEmpty { isConnected = false }
            return true

        case .forgetDevice:
            // One integer via `upplowByte` — an index into the linked list, or
            // an id. The grinder link-register map marks which of the two *likely*, not confirmed, so
            // only the index reading is acted on and only when it is in range.
            guard frame.payload.count == 2 else { return true }
            let index = Int(UInt16(frame.payload[0]) << 8 | UInt16(frame.payload[1]))
            guard linkedDeviceIds.indices.contains(index) else { return true }
            linkedDeviceIds.remove(at: index)
            if linkedDeviceIds.isEmpty { isConnected = false }
            return true

        case .refreshLinkIds, .pairScanScale:
            // Both are requests for the machine to go and look. The *response*
            // layout was never isolated statically (the grinder link-register map, "unresolved —
            // capture while pairing"), so nothing is sent back: inventing a
            // reply frame would put bytes on the wire that no machine has ever
            // produced, and a client written against them would fail on
            // hardware in exactly the way this module exists to prevent.
            return true

        default:
            return false
        }
    }

    private mutating func applyGrindPush(_ payload: [UInt8], now: Double) -> Bool {
        // `[0, 0, 0, size, rpm]`, five u16 big-endian — ten bytes. Confirmed
        // against the live `grinder_settings_push` vector in
        // tests/vectors/ff55-frames.json, whose payload decodes to
        // size = 0x4C, rpm = 0x0237.
        guard payload.count == 10 else { return false }
        var words: [UInt16] = []
        for index in stride(from: 0, to: 10, by: 2) {
            words.append(UInt16(payload[index]) << 8 | UInt16(payload[index + 1]))
        }
        sizeMicrons = words[3]
        rpm = words[4]
        if rpm < MiloLimits.minimumRpm { sawRpmBelowFloor = true }
        // `0x20` sets the values *and runs a dose*. A push arriving
        // mid-grind restarts the run rather than queueing, which is a guess —
        // but the alternative guesses (ignore it, or queue it) are no better
        // supported, and restarting is the one that makes a double-send
        // visible in the history rather than silent.
        guard isConnected else {
            phase = .error
            return true
        }
        phase = .grinding(startedAt: now)
        return true
    }

    // MARK: - Time

    /// Advance to `now`, finishing a grind whose time is up.
    public mutating func advance(to now: Double) {
        guard case .grinding(let startedAt) = phase else { return }
        guard now - startedAt >= grindSeconds else { return }
        history.append(
            GrindRun(
                startedAt: startedAt, finishedAt: startedAt + grindSeconds,
                sizeMicrons: sizeMicrons, rpm: rpm))
        phase = .idle
    }

    // MARK: - Harness control

    public mutating func link(deviceId: String) {
        guard !linkedDeviceIds.contains(deviceId) else { return }
        linkedDeviceIds.append(deviceId)
        isConnected = true
    }

    /// Drive the grinder into its error state, as a jammed burr or an empty
    /// hopper would.
    public mutating func fail() { phase = .error }

    public mutating func pause() { phase = .paused }

    public var isGrinding: Bool {
        if case .grinding = phase { return true }
        return false
    }
}

/// Holding registers the Milo's link settings live at on the Lita.
///
/// , confidence *likely* for all three: recovered as inline immediates
/// in the `_updateLinkSetting` call setup, so they are not subject to the
/// doubling artefact in our analysis tooling that bit the curve-register constant correction — but they have not been seen
/// on a wire. `0x01C9` sits between the two writes and is skipped by both;
/// its purpose is unknown and it is deliberately absent here.
public enum MiloRegister {
    /// Consecutive out-of-range shots before the loop steps the grind. Written
    /// as FC16 quantity 1.
    public static let autoLinkErrorCount: UInt16 = 0x01C8
    /// Target extraction time, tenths of a second. First of an FC16
    /// quantity-2 write.
    public static let autoLinkTargetTime: UInt16 = 0x01CA
    /// Acceptable deviation from the target, tenths of a second. Second of that
    /// pair.
    public static let autoLinkErrorTime: UInt16 = 0x01CB
}

public enum MiloLimits {
    /// The RPM floor the vendor app enforces before sending.
    public static let minimumRpm: UInt16 = 200
    /// **Burr-spacing** range in microns, from the Milo's published spec
    /// (`docs/11` §2) — not a particle-size range. The real ceiling is
    /// device-reported (`graininessMax`), not this.
    public static let sizeMicronRange: ClosedRange<UInt16> = 0...600
}

/// Build the frames a client sends to the grinder.
///
/// Only the commands the grinder link-register map names are here. The `FF55` provisioning space
/// plausibly includes factory reset and enter-bootloader, and a wrong guess
/// there is not recoverable over the air — the same rule `FF55.Command` states.
public enum MiloCommand {

    /// `FF55 0259 20` — set grind size and RPM, and run a single dose.
    ///
    /// - Parameter standing: the live grinder standby state, which the vendor
    ///   app puts in the `standing` field for this command rather than the
    ///   usual `FFFF`. Defaults to the accessory tunnel value seen in every
    ///   captured frame.
    public static func grind(
        sizeMicrons: UInt16,
        rpm: UInt16,
        standing: UInt16 = FF55.Standing.accessory.rawValue
    ) -> [UInt8] {
        let words: [UInt16] = [0, 0, 0, sizeMicrons, max(rpm, MiloLimits.minimumRpm)]
        var payload: [UInt8] = []
        for word in words {
            payload.append(UInt8(truncatingIfNeeded: word >> 8))
            payload.append(UInt8(truncatingIfNeeded: word))
        }
        return FF55.encode(
            FF55.Frame(
                standing: standing, command: FF55.Command.accessoryData.rawValue,
                payload: payload))
    }
}
