/// The `FF55` side-channel frame family — the second protocol on the Lita link.
///
/// The machine's BLE module (an ESP32-S3 on its own board) speaks two
/// protocols on two characteristics of one service. `…2B10` carries Modbus RTU
/// for the machine itself. `…2C10` carries *this*: the module's own frames —
/// a status heartbeat it pushes at roughly 2 Hz with nobody asking, plus
/// provisioning, naming, and the tunnel to a linked grinder or scale.
///
/// Nothing hydraulic rides `FF55`. A frame here never starts a shot.
///
/// ## Layout
///
/// ```
/// FF 55 [standing (2B)] [command (1B)] [length (2B, big-endian)] [payload…] [checksum (1B)]
/// ```
///
/// - `standing` selects the addressee. `FFFF` is the module itself (session,
///   naming, provisioning); `0259` is the linked-accessory tunnel.
/// - `length` counts **payload bytes only** — not the checksum, and not itself.
/// - `checksum` is an 8-bit sum of every byte from the `0x55` onward, i.e.
///   excluding the leading `0xFF`.
///
/// ## On the "two variants" reading
///
/// Third-party notes describe two different framings here — an opcode-indexed
/// `FF55FFFF<op>…` and a position-indexed `FF55 02 59 20 00 <len>…` with a
/// hard-coded six-byte header. They are **one framing**. The
/// second is just `standing = 0259`, `command = 0x20`, and `0x20` is the
/// grinder grind-size/RPM push that the grinder link-register map already identified from the vendor
/// app. A parser built around two fixed prefixes rejects every frame with a
/// third `standing` value; this one does not.
///
/// Two more corrections fall out of the same reading, both checked against
/// captured frames in the vector file:
///
/// - The length field is **two** bytes, not one. For any payload under 256
///   bytes a 2-byte big-endian length and a 1-byte length preceded by a
///   constant `0x00` are the same bytes, which is why both readings survive
///   every frame captured so far. `upplowByte` in the vendor's own JavaScript
///   settles it: the field is built as a 16-bit value.
/// - The length does **not** include the checksum byte. Both published sample
///   frames disprove that: the heartbeat declares `0x0C` and carries 12 payload
///   bytes plus a checksum, for 20 bytes total.
///
/// ## Safety
///
/// Commands whose meaning we have not established are not built by this type
/// and must not be sent. The provisioning space plausibly includes factory
/// reset and enter-bootloader, and a wrong guess there is not recoverable over
/// the air. ``FF55Command`` lists only what is named.
public enum FF55 {

    /// Magic prefix. Every frame starts with these two bytes.
    public static let magic: [UInt8] = [0xFF, 0x55]

    /// Shortest legal frame: magic + standing + command + length + checksum,
    /// with an empty payload.
    public static let minimumFrameLength = 8

    /// The addressee field.
    public enum Standing: UInt16, Sendable, Hashable, CaseIterable {
        /// The BLE module itself — session token, device name, provisioning.
        case module = 0xFFFF
        /// The linked-accessory tunnel — grinder settings, and the status
        /// heartbeat the module pushes back on the same command.
        case accessory = 0x0259
    }

    /// Command bytes we have a name for.
    ///
    /// Names come from the grinder link-register map (recovered from the vendor app) and the prior-art review
    /// (observed live by a third party). Where the two disagree the doc comment
    /// says so rather than picking a winner — see a tool that is not in the public release.
    public enum Command: UInt8, Sendable, Hashable, CaseIterable {
        /// Host→module, ASCII session token, sent on connect.
        case sessionToken = 0x04
        /// Host→accessory: grind size + RPM push. Also the command the module's
        /// status heartbeat arrives under.
        case accessoryData = 0x20
        /// Host→module, ASCII device name push.
        case pushDeviceName = 0x80
        /// Host→module, ASCII set-name.
        case setName = 0x81
        /// Host→module. The grinder link-register map reads this as pair-scan-scale with payload
        /// `[2]`; a third-party reading calls it a generic 1-byte flag set.
        case pairScanScale = 0x82
        /// ⚠️ **Named for a direction it does not have.** Static analysis read
        /// this as a host→module 1-byte get-request, and the name still says so.
        /// Run 00 measured the opposite: `0x83` arrives **inbound** from
        /// the machine on a roughly 6-second `01`/`00` cycle, unasked, with no
        /// host request in front of it — a heartbeat, not a request. We never
        /// send it. Renaming is deferred only because the name is load-bearing
        /// across the codec's tests; the behaviour above is the truth.
        /// (a research note that is not in the public release §3b.)
        case getRequest = 0x83
        /// Host→module. The grinder link-register map: disconnect / switch device off, payload is the
        /// device id as ASCII-hex. Third-party reading: bond-confirm name push.
        case disconnectDevice = 0x87
        /// Host→module, forget / unpair a device.
        case forgetDevice = 0x89
        /// Host→module, refresh the external-link id list.
        case refreshLinkIds = 0x8B
        /// Get/set device name pair.
        case getSetName = 0x8C
        /// Both directions, and the two readings reconcile rather than
        /// compete: The grinder link-register map recovered `0x9A` from the vendor app's **send**
        /// path as "push link-mode flags (scale / operate / auto)", while a
        /// third party observed an inbound `0x9A`. Same command byte,
        /// different direction — which is what a request/acknowledge pair looks
        /// like. Named for the send path, because that is the one we would ever
        /// build.
        ///
        /// ⚠️ **Two details of that inbound frame were wrong** until the hardware capture sessions
        /// Run 00 measured it. It fires on **connect**, not on the first Modbus
        /// activity after connect — the trigger was never Modbus traffic, and
        /// the run proved it by sending none. And it carries payload `05`, not
        /// the `01` previously documented.
        /// (a research note that is not in the public release §3a.)
        case linkModeFlags = 0x9A
    }

    /// A decoded frame.
    public struct Frame: Sendable, Equatable, Hashable {
        public let standing: UInt16
        public let command: UInt8
        public let payload: [UInt8]

        public init(standing: UInt16, command: UInt8, payload: [UInt8]) {
            self.standing = standing
            self.command = command
            self.payload = payload
        }

        public init(standing: Standing, command: Command, payload: [UInt8] = []) {
            self.init(standing: standing.rawValue, command: command.rawValue, payload: payload)
        }

        /// The named addressee, or `nil` for a value we have not seen.
        public var knownStanding: Standing? { Standing(rawValue: standing) }
        /// The named command, or `nil` for one we have not identified.
        public var knownCommand: Command? { Command(rawValue: command) }

        /// True for the module's unsolicited status push.
        ///
        /// Byte positions inside the payload are not decoded: exactly one is
        /// known (`0x0258` = 600 = register 33's standby setpoint) and guessing
        /// the rest would put invented numbers on a dashboard. Mapping them
        /// needs a capture that diffs successive frames against polled Modbus
        /// state — see a tool that is not in the public release §open.
        public var isAccessoryHeartbeat: Bool {
            standing == Standing.accessory.rawValue && command == Command.accessoryData.rawValue
        }
    }

    /// What can go wrong parsing one.
    public enum Error: Swift.Error, Sendable, Equatable, Hashable {
        /// Fewer bytes than the smallest legal frame.
        case frameTooShort(minimum: Int, actual: Int)
        /// Did not begin `FF 55`.
        case badMagic([UInt8])
        /// The declared payload length disagrees with the bytes present.
        case lengthMismatch(declared: Int, available: Int)
        /// The trailing 8-bit sum does not match.
        case checksumMismatch(expected: UInt8, actual: UInt8)
    }

    // MARK: - Checksum

    /// 8-bit additive sum over `bytes`, truncated.
    ///
    /// Applied from the `0x55` onward — the leading `0xFF` is not summed. That
    /// is the same number as summing the whole frame and adding one, because
    /// `0xFF + 1 ≡ 0 (mod 256)`; a third party derived it the second way from
    /// live fixtures and arrived at the identical function, which is a useful
    /// independent check on ours.
    public static func checksum(_ bytes: some Sequence<UInt8>) -> UInt8 {
        bytes.reduce(into: UInt8(0)) { $0 &+= $1 }
    }

    // MARK: - Encode

    /// Build a frame. The checksum is computed, never passed in.
    public static func encode(_ frame: Frame) -> [UInt8] {
        var bytes: [UInt8] = [0xFF]
        bytes.append(0x55)
        bytes.append(UInt8(truncatingIfNeeded: frame.standing >> 8))
        bytes.append(UInt8(truncatingIfNeeded: frame.standing))
        bytes.append(frame.command)
        let length = UInt16(truncatingIfNeeded: frame.payload.count)
        bytes.append(UInt8(truncatingIfNeeded: length >> 8))
        bytes.append(UInt8(truncatingIfNeeded: length))
        bytes.append(contentsOf: frame.payload)
        // From index 1: the leading 0xFF is outside the sum.
        bytes.append(checksum(bytes[1...]))
        return bytes
    }

    // MARK: - Decode

    /// Parse one complete frame.
    public static func decode(_ bytes: [UInt8]) throws -> Frame {
        guard bytes.count >= minimumFrameLength else {
            throw Error.frameTooShort(minimum: minimumFrameLength, actual: bytes.count)
        }
        guard bytes[0] == 0xFF, bytes[1] == 0x55 else {
            throw Error.badMagic(Array(bytes.prefix(2)))
        }

        let declared = Int(bytes[5]) << 8 | Int(bytes[6])
        let available = bytes.count - minimumFrameLength
        guard declared == available else {
            throw Error.lengthMismatch(declared: declared, available: available)
        }

        // Checksum before interpreting anything: a frame that fails here is
        // corrupt, and reporting "unknown command 0x37" for a flipped bit sends
        // the reader looking for a command that was never sent.
        let expected = checksum(bytes[1..<(bytes.count - 1)])
        let actual = bytes[bytes.count - 1]
        guard expected == actual else {
            throw Error.checksumMismatch(expected: expected, actual: actual)
        }

        return Frame(
            standing: UInt16(bytes[2]) << 8 | UInt16(bytes[3]),
            command: bytes[4],
            payload: Array(bytes[7..<(bytes.count - 1)]))
    }

    /// Whether `bytes` looks like an FF55 frame at all.
    ///
    /// Magic only — deliberately not a full parse. The caller that routes by
    /// characteristic already knows which protocol it is holding; this is for
    /// the diagnostic paths that see a mixed stream.
    public static func hasMagic(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0x55
    }
}
