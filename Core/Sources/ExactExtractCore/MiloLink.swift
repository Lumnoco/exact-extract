/// The Milo grinder as the machine relays it, and the one command we send it
///.
///
/// Everything here is pinned to `samples/milo linked 123-777 then 234-888.pklg`
/// (2026-09-27; decoded `research/captures/2026-09-27-milo-linked-grind.txt`):
/// the vendor app, the Milo in Linked mode, the grinder set to 234 µm / 888 rpm
/// and 123 µm / 777 rpm in turn and tapping test grind at each.

/// One Milo heartbeat: FF55 standing `0x0259`, cmd `0x20`, six big-endian u16s.
public struct MiloHeartbeat: Sendable, Equatable, Hashable {
    /// Field 0: the burr gap in µm, the physical one (`MILO-FIELD0-BURR-SPACING`).
    public let gapMicrons: Int
    /// Field 3: 600 in every capture, the machine's register 33; the Milo's range.
    public let maxGapMicrons: Int
    /// Field 4 low byte: the active mode. 10 = Linked; 11 is a state within it.
    public let modeIndex: Int
    /// Field 4 high byte: `0x01` grind motor, `0x02` burr adjustment, `0x04`
    /// pending dose (`MILO-FIELD4-*`).
    public let motorBits: Int
    /// Field 5: the speed. In Linked mode it follows the pushed rpm (777 → 888
    /// within a second of the push); on the presets it read 500 whatever they
    /// stored (`MILO-FIELD5-NOT-ACTIVE-PROFILE-RPM`), so it is only a speed here.
    public let speed: Int

    public init?(_ frame: FF55.Frame) {
        guard frame.isAccessoryHeartbeat, frame.payload.count >= 12 else { return nil }
        let field = { (i: Int) in Int(frame.payload[2 * i]) << 8 | Int(frame.payload[2 * i + 1]) }
        gapMicrons = field(0)
        maxGapMicrons = field(3)
        modeIndex = field(4) & 0xFF
        motorBits = field(4) >> 8
        speed = field(5)
    }

    /// Whether the Milo is in Linked mode, the only mode the vendor was seen
    /// pushing a grind in.
    public var isLinked: Bool { modeIndex == 10 || modeIndex == 11 }

    /// The burr-adjustment motor is running: the gap is on its way somewhere.
    public var isAdjusting: Bool { motorBits & 0x02 != 0 }
}

extension FF55 {

    /// The Milo's Linked grind, as the vendor sends it on test grind:
    /// `ff55 0259 20 000a 0000 0000 0000 <µm> <rpm> <sum>`. On receipt the Milo
    /// takes the speed and drives its burrs to the gap (the adjustment motor
    /// runs, field 0 travels; about 2.5 s for 110 µm). The safety policy
    /// allows exactly this shape: the one the vendor app sends.
    public static func miloLinkedGrind(microns: Int, rpm: Int) -> Frame {
        let size = UInt16(clamping: microns)
        let speed = UInt16(clamping: rpm)
        return Frame(
            standing: .accessory, command: .accessoryData,
            payload: [0, 0, 0, 0, 0, 0, UInt8(size >> 8), UInt8(size & 0xFF),
                      UInt8(speed >> 8), UInt8(speed & 0xFF)])
    }

    /// The gap the app will send: the Milo's whole range. 0 µm was tested
    /// on hardware and is safe (2026-09-27); 600 is the maximum the Milo reports (field 3).
    public static let miloGapRange: ClosedRange<Int> = 0...600

    /// The speed the app will send. 200 is the vendor app's floor;
    /// the 1200 ceiling is ours and unverified: nothing tells us the Milo's.
    public static let miloSpeedRange: ClosedRange<Int> = 200...1200

    /// Whether `frame` is a Linked-grind push of exactly the approved shape,
    /// with both values in range. The one FF55 write to the grinder we make.
    public static func isMiloLinkedGrind(_ frame: Frame) -> Bool {
        guard frame.standing == Standing.accessory.rawValue,
            frame.command == Command.accessoryData.rawValue,
            frame.payload.count == 10,
            frame.payload.prefix(6).allSatisfy({ $0 == 0 })
        else { return false }
        let size = Int(frame.payload[6]) << 8 | Int(frame.payload[7])
        let speed = Int(frame.payload[8]) << 8 | Int(frame.payload[9])
        return miloGapRange.contains(size) && miloSpeedRange.contains(speed)
    }
}
