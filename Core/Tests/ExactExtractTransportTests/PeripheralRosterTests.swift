import Foundation
import Testing

@testable import ExactExtractTransport

/// ``PeripheralRoster`` is the pure decision core of the device picker
///: which sighting wins when a peripheral advertises twice, and when
/// a stale one drops off the list.
///
/// `CoreBluetoothCentral` itself stays untestable here for the same reason
/// ``NotifySubscriptionGateTests`` gives — `CBPeripheral` has no public
/// initialiser, so `didDiscover` cannot be driven from a test without real
/// hardware. Everything this type decides is exercised here instead.
@Suite("PeripheralRoster — device-picker sightings")
struct PeripheralRosterTests {

    static let now = Date(timeIntervalSince1970: 1_000_000)

    static func sighting(
        id: String, name: String = "WDG_Data_AABBCC", rssi: Int = -50, secondsAgo: TimeInterval = 0
    ) -> DiscoveredPeripheral {
        DiscoveredPeripheral(
            id: id, name: name, rssi: rssi, lastSeen: now.addingTimeInterval(-secondsAgo))
    }

    @Test("A fresh roster is empty")
    func startsEmpty() {
        let roster = PeripheralRoster()
        #expect(roster.isEmpty)
        #expect(roster.count == 0)
        #expect(roster.sorted.isEmpty)
    }

    @Test("Updating adds a new sighting")
    func updatingAdds() {
        let roster = PeripheralRoster().updating(Self.sighting(id: "A"))
        #expect(roster.count == 1)
        #expect(roster.sorted.first?.id == "A")
    }

    @Test("A repeat sighting from the same identity replaces, not duplicates")
    func repeatSightingReplaces() {
        let roster = PeripheralRoster()
            .updating(Self.sighting(id: "A", rssi: -80))
            .updating(Self.sighting(id: "A", rssi: -40))
        #expect(roster.count == 1, "one device, seen twice, is one row")
        #expect(roster.sorted.first?.rssi == -40, "the later reading wins")
    }

    @Test("Sorted strongest-signal-first")
    func sortedByRSSIDescending() {
        let roster = PeripheralRoster()
            .updating(Self.sighting(id: "faint", rssi: -90))
            .updating(Self.sighting(id: "strong", rssi: -35))
            .updating(Self.sighting(id: "middling", rssi: -60))

        #expect(roster.sorted.map(\.id) == ["strong", "middling", "faint"])
    }

    @Test("A tie in signal breaks by name, so the list does not visibly reshuffle")
    func tiedSignalBreaksByName() {
        let roster = PeripheralRoster()
            .updating(Self.sighting(id: "z", name: "Zulu", rssi: -50))
            .updating(Self.sighting(id: "a", name: "Alpha", rssi: -50))

        #expect(roster.sorted.map(\.name) == ["Alpha", "Zulu"])
    }

    @Test("Pruning drops a sighting older than the TTL")
    func pruningDropsStaleSightings() {
        let roster = PeripheralRoster()
            .updating(Self.sighting(id: "fresh", secondsAgo: 1))
            .updating(Self.sighting(id: "stale", secondsAgo: 20))

        let pruned = roster.pruned(olderThan: 8, now: Self.now)
        #expect(pruned.sorted.map(\.id) == ["fresh"])
    }

    @Test("Pruning keeps a sighting exactly at the TTL boundary")
    func pruningKeepsExactlyAtBoundary() {
        let roster = PeripheralRoster().updating(Self.sighting(id: "A", secondsAgo: 8))
        let pruned = roster.pruned(olderThan: 8, now: Self.now)
        #expect(!pruned.isEmpty, "exactly at the boundary has not yet gone stale")
    }

    @Test("Two independent devices both survive")
    func multipleDevicesCoexist() {
        let roster = PeripheralRoster()
            .updating(Self.sighting(id: "lita", name: "WDG_Data_112233"))
            .updating(Self.sighting(id: "bookoo", name: "BOOKOO_SCALE"))
        #expect(roster.count == 2)
    }

    @Test("CoreBluetooth's unknown-RSSI sentinel is recognised")
    func unknownSignalSentinel() {
        let known = Self.sighting(id: "A", rssi: -50)
        let unknown = Self.sighting(id: "B", rssi: DiscoveredPeripheral.unknownRSSI)
        #expect(known.hasKnownSignal)
        #expect(!unknown.hasKnownSignal)
    }

    @Test("Seeding a roster from a literal list is equivalent to folding updates")
    func seededConstructorMatchesFold() {
        let seeded = PeripheralRoster(sightings: [
            Self.sighting(id: "A"), Self.sighting(id: "B"),
        ])
        let folded = PeripheralRoster()
            .updating(Self.sighting(id: "A"))
            .updating(Self.sighting(id: "B"))
        #expect(seeded == folded)
    }
}
