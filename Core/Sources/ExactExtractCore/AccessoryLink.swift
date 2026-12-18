/// What the machine's BLE module says about the accessories bound to it
///.
///
/// The Bookoo and the Milo are both **accessories of the machine**: bound to
/// its ESP32, they stop advertising, and the app reaches them only through the
/// machine. The module reports their link state on the FF55 side channel
/// (`…2C10`), and nowhere else. No telemetry register or status coil tells
/// "Bookoo off" from "on and empty" (2026-09-26 findings §6), which is why a
/// weight shot with the Bookoo off runs away.
///
/// Decoded from one vendor capture, `samples/samples:vendor bookoo on off
/// on.pklg` (decoded: `research/captures/2026-09-26-vendor-bookoo-on-off-on.txt`),
/// with the official app agreeing on `86`/`88`. n = 1, so each meaning below is
/// OBSERVED, not confirmed (`LITA-FF55-ACCESSORY-LIST`).
public enum AccessoryKind: UInt8, Sendable, Hashable, CaseIterable {
    /// The Milo. Listed as `00 01 "Milo rng1a2b3"` while bound.
    case grinder = 0x00
    /// The auto-link switch, not a device: `01 00` in every capture.
    case autoLink = 0x01
    /// The Bookoo. `02 01 "BOOKOO_SC_U 123456"` while linked, `02 00` once
    /// it is switched off.
    case scale = 0x02
}

/// One inbound FF55 frame about an accessory's link.
public enum AccessoryLinkEvent: Sendable, Equatable, Hashable {
    /// One entry of the module's reply to the `8B` query: `[kind, linked,
    /// name…]`. The module answers with one frame per accessory; an unlinked
    /// scale carries no name.
    case listed(kind: UInt8, linked: Bool, name: String?)
    /// `86` + name. The Bookoo reconnecting (66.378 s in the capture).
    case connected(name: String)
    /// `88` + name. The Bookoo switched off (23.852 s in the capture).
    case disconnected(name: String)

    /// Decode an **inbound** module frame, or `nil` if it is not one of these.
    ///
    /// Direction matters: the host's own `8B` query is the same command byte
    /// with a one-byte payload, and it is not a list entry.
    public init?(_ frame: FF55.Frame) {
        guard frame.standing == FF55.Standing.module.rawValue else { return nil }
        switch frame.command {
        case FF55.Command.refreshLinkIds.rawValue:
            let payload = frame.payload
            guard payload.count >= 2, payload[1] <= 1 else { return nil }
            let name = payload.count > 2 ? Self.ascii(payload.dropFirst(2)) : nil
            self = .listed(kind: payload[0], linked: payload[1] == 1, name: name)
        case Self.connectedCommand, Self.disconnectedCommand:
            guard let name = Self.ascii(frame.payload[...]) else { return nil }
            self =
                frame.command == Self.connectedCommand
                ? .connected(name: name) : .disconnected(name: name)
        default:
            return nil
        }
    }

    /// `0x86`: an accessory connected. Matches the official app, and seen once on hardware.
    public static let connectedCommand: UInt8 = 0x86
    /// `0x88`: an accessory disconnected. Seen once on hardware.
    public static let disconnectedCommand: UInt8 = 0x88

    private static func ascii(_ bytes: ArraySlice<UInt8>) -> String? {
        guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

extension FF55 {
    /// The vendor's accessory-list query, byte for byte `ff55ffff8b000100df`.
    ///
    /// The one FF55 write the app sends unconditionally: a read-only query
    /// that drives nothing. The
    /// module answers with one ``AccessoryLinkEvent/listed(kind:linked:name:)``
    /// frame per accessory. The vendor sends it on connect and after each scan.
    public static let accessoryListQuery = Frame(
        standing: .module, command: .refreshLinkIds, payload: [0x00])
}

/// What the app knows about one accessory's link to the machine.
public struct AccessoryLink: Sendable, Equatable, Hashable {

    public enum Status: Sendable, Equatable, Hashable {
        /// Nothing heard since the machine link came up.
        case unknown
        case linked
        case unlinked
    }

    public private(set) var status: Status = .unknown
    /// The accessory's name as the module last listed or announced it.
    public private(set) var name: String?

    public init(status: Status = .unknown, name: String? = nil) {
        self.status = status
        self.name = name
    }

    public var isLinked: Bool { status == .linked }

    mutating func set(_ status: Status, name: String?) {
        self.status = status
        if let name { self.name = name }
    }

    /// The link to the machine dropped, so nothing reported over it still holds.
    /// The name is kept: it is how an `86`/`88` after the reconnect is matched.
    public mutating func forgetStatus() { status = .unknown }
}

/// The machine's accessories: the scale and the grinder, as the module
/// reports them.
public struct AccessoryLinks: Sendable, Equatable, Hashable {
    public var scale = AccessoryLink()
    public var grinder = AccessoryLink()

    public init() {}

    /// Fold one event in.
    ///
    /// A list entry names its kind. An `86`/`88` carries only a name, so it is
    /// matched to the accessory the module last listed under that name, or
    /// failing that by the vendor's own name prefix (`BOOKOO`, `Milo`). A name
    /// that matches neither changes nothing: guessing which device went away
    /// is how a weight shot gets refused, or allowed, for the wrong reason.
    public mutating func apply(_ event: AccessoryLinkEvent) {
        switch event {
        case .listed(let kind, let linked, let name):
            let status: AccessoryLink.Status = linked ? .linked : .unlinked
            switch AccessoryKind(rawValue: kind) {
            case .scale: scale.set(status, name: name)
            case .grinder: grinder.set(status, name: name)
            case .autoLink, nil: break
            }
        case .connected(let name):
            update(named: name, to: .linked)
        case .disconnected(let name):
            update(named: name, to: .unlinked)
        }
    }

    /// The machine link dropped.
    public mutating func forgetStatus() {
        scale.forgetStatus()
        grinder.forgetStatus()
    }

    private mutating func update(named name: String, to status: AccessoryLink.Status) {
        switch Self.kind(named: name, scale: scale.name, grinder: grinder.name) {
        case .scale: scale.set(status, name: name)
        case .grinder: grinder.set(status, name: name)
        case .autoLink, nil: break
        }
    }

    static func kind(named name: String, scale: String?, grinder: String?) -> AccessoryKind? {
        if name == scale { return .scale }
        if name == grinder { return .grinder }
        if name.hasPrefix("BOOKOO") { return .scale }
        if name.hasPrefix("Milo") { return .grinder }
        return nil
    }
}
