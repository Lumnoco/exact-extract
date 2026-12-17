import Foundation

/// One sighting of a peripheral while browsing, before any connection is made.
///
/// . Everything ``CoreBluetoothCentral/connect()`` already knows how to
/// do — scan by name prefix, discover, subscribe — happens *after* a device has
/// been chosen. Choosing one is the part that never existed: the app matched
/// the first advertisement it saw and stayed with it, which is correct for a
/// kitchen with one machine in it and silent about every other one. This type
/// is what a browse screen shows instead of that silence.
///
/// - Important: ``id`` is CoreBluetooth's per-app peripheral identifier
///   (`CBPeripheral.identifier.uuidString`), not the advertised name. Apple
///   guarantees that identifier is stable for a given peripheral and app
///   install across scans and relaunches, which is what makes "remember the
///   device the user picked" possible without depending on
///   ``BLEDeviceProfile/bleMacIsName`` — a Bookoo scale and a Lita are
///   identified the same way here, even though only the Lita's advertised name
///   happens to be its MAC.
public struct DiscoveredPeripheral: Sendable, Equatable, Hashable, Identifiable {

    public let id: String

    /// The advertised local name, or a fallback when the peripheral did not
    /// advertise one. Never empty, so a list row always has something to show.
    public let name: String

    /// Received signal strength, in dBm — more negative is fainter. CoreBluetooth
    /// reports `127` when it has no reading; callers that render a bar graph
    /// should treat that as "unknown" rather than "extremely strong."
    public let rssi: Int

    /// When this sighting was recorded. Used only by ``PeripheralRoster/pruned``
    /// to age a peripheral out of the list once it stops advertising —
    /// switched off, walked out of range — without waiting for an explicit
    /// disconnect that a never-connected peripheral cannot send.
    public let lastSeen: Date

    public init(id: String, name: String, rssi: Int, lastSeen: Date) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.lastSeen = lastSeen
    }

    /// CoreBluetooth's sentinel for "no RSSI reading."
    public static let unknownRSSI = 127

    public var hasKnownSignal: Bool { rssi != Self.unknownRSSI }
}

/// The peripherals seen so far in one browse, deduplicated by identity.
///
/// A pure value type on purpose — the same reasoning as ``NotifySubscriptionGate``
/// and ``BLEScanMatcher``: it is the one piece of *decision* in browsing (which
/// sighting wins when the same device advertises twice, when a stale one drops
/// off the list) and pure code is the only code around CoreBluetooth that
/// `swift test` can actually exercise. ``CoreBluetoothCentral`` calls
/// ``updating(_:)`` and ``pruned(olderThan:now:)`` on every advertisement it
/// sees while discovering; nothing here has ever touched a radio.
public struct PeripheralRoster: Sendable, Equatable {

    private var sightings: [String: DiscoveredPeripheral]

    public init(sightings: [DiscoveredPeripheral] = []) {
        self.sightings = Dictionary(uniqueKeysWithValues: sightings.map { ($0.id, $0) })
    }

    public var isEmpty: Bool { sightings.isEmpty }
    public var count: Int { sightings.count }

    /// Every sighting, strongest signal first. Ties keep a stable order by name
    /// so the list does not visibly reshuffle between two updates that changed
    /// nothing about their relative strength.
    public var sorted: [DiscoveredPeripheral] {
        sightings.values.sorted {
            $0.rssi != $1.rssi ? $0.rssi > $1.rssi : $0.name < $1.name
        }
    }

    /// Record or refresh one sighting. A repeat advertisement from a device
    /// already in the roster replaces its entry outright — this is a snapshot
    /// of "what do we hear right now," not a history of every RSSI ever seen.
    public func updating(_ peripheral: DiscoveredPeripheral) -> PeripheralRoster {
        var copy = self
        copy.sightings[peripheral.id] = peripheral
        return copy
    }

    /// Drop sightings older than `ttl`. Scanning with duplicates allowed keeps
    /// refreshing every peripheral still in range; one that stops advertising
    /// simply stops being refreshed; nothing calls `disconnect()` on our behalf
    /// because we were never connected to it. Without this, switching a machine
    /// off mid-browse would leave a phantom row a tap could never actually
    /// reach.
    public func pruned(olderThan ttl: TimeInterval, now: Date) -> PeripheralRoster {
        var copy = self
        copy.sightings = sightings.filter { now.timeIntervalSince($0.value.lastSeen) <= ttl }
        return copy
    }
}
