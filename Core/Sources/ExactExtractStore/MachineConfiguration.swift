import Foundation

/// How the machine was configured for a shot, as last read before it started
///.
///
/// Every sample keeps its raw `0x057C` registers so a corrected decoding can
/// re-derive history, but the decoding also depends on settings outside that
/// block: Flow Meter Type (`0x0183` offset 12) scales register 7 itself
///. So the blocks are kept raw too, beside the shot. Their offsets are
/// largely unmapped, which is the reason for raw rather than named.
///
/// **As last read, not as run.** Each part carries the time it was read. A
/// read from before the shot is evidence about the shot only as far as nothing
/// changed in between, and the timestamp is what lets a reader judge that. The
/// machine has no settings screen and every connect re-reads, so only an
/// unmapped path could change one under us, such as the pressure slider
/// (unknown).
///
/// Each part is `nil` when it was never read on the link the shot ran on; a
/// shot archived before schema 11 has no configuration at all.
public struct MachineConfiguration: Sendable, Equatable {
    /// The `0x0000` block (42 registers): setpoints and the clean cycle.
    public var mainBlock: [UInt16]?
    public var mainBlockReadAt: Date?

    /// The `0x0183` block (64 registers), Flow Meter Type among them.
    public var settingsBlock: [UInt16]?
    public var settingsBlockReadAt: Date?

    /// Register `0x05A1`, the firmware release.
    public var firmwareVersion: Int?
    public var firmwareVersionReadAt: Date?

    public init(
        mainBlock: [UInt16]? = nil, mainBlockReadAt: Date? = nil,
        settingsBlock: [UInt16]? = nil, settingsBlockReadAt: Date? = nil,
        firmwareVersion: Int? = nil, firmwareVersionReadAt: Date? = nil
    ) {
        self.mainBlock = mainBlock
        self.mainBlockReadAt = mainBlockReadAt
        self.settingsBlock = settingsBlock
        self.settingsBlockReadAt = settingsBlockReadAt
        self.firmwareVersion = firmwareVersion
        self.firmwareVersionReadAt = firmwareVersionReadAt
    }

    /// Nothing was read at all, which a shot stores as no configuration.
    public var isEmpty: Bool {
        mainBlock == nil && settingsBlock == nil && firmwareVersion == nil
    }
}
