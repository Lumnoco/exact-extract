import ExactExtractTransport
import Testing

@testable import ExactExtract

/// ``DeviceSelection``, and the two functions that convert it to and from
/// ``ConnectionPreferences``.
///
/// `DevicePickerView` itself drives a real `CoreBluetoothCentral` and stays
/// as unverifiable here as that type's own doc comment says it is everywhere
/// else in this codebase — no radio, no `CBPeripheral` to construct. What is
/// tested is the part that is pure: given a selection, what gets written; given
/// what was written, what selection is reconstructed. Both directions have to
/// agree, or a relaunch would show a different choice than the one that was
/// made.
@Suite("DeviceSelection — reading and writing a device choice")
@MainActor
struct DeviceSelectionTests {

    @Test("A real mode with no remembered identifier reads back as the simulator")
    func realWithNoIdentifierReadsBackAsSimulator() {
        // The mode says "real" but nothing was ever picked — state saved
        // before a picker existed, or the mode flipped by hand. Never guess a
        // device; fall back the same way an unparseable stored value does.
        let selection = DeviceSelection.current(
            mode: .real, identifier: nil, name: "WDG_Data_AABBCC")
        #expect(selection == .simulator)
    }

    @Test("A real mode with a remembered identifier and name reads back as that device")
    func realWithIdentifierReadsBackAsThatDevice() {
        let selection = DeviceSelection.current(
            mode: .real, identifier: "AABBCC", name: "WDG_Data_AABBCC")
        #expect(selection == .real(identifier: "AABBCC", name: "WDG_Data_AABBCC"))
    }

    @Test("The simulator mode always reads back as the simulator, identifier or not")
    func simulatorModeAlwaysReadsBackAsSimulator() {
        #expect(
            DeviceSelection.current(mode: .simulator, identifier: "A", name: "X") == .simulator)
        #expect(
            DeviceSelection.current(mode: .simulator, identifier: nil, name: nil) == .simulator)
    }

    @Test("Applying .simulator clears nothing, but sets the mode")
    func applyingSimulatorSetsMode() {
        let c = isolatedConnection()
        c.machinePeripheralIdentifier = "stale"
        c.machinePeripheralName = "stale name"
        c.machine = .real

        c.apply(
            .simulator, mode: \.machine, identifier: \.machinePeripheralIdentifier,
            name: \.machinePeripheralName)

        #expect(c.machine == .simulator)
        // Not cleared — see `simulatorDoesNotForgetTheDevice` in
        // ConnectionPreferencesTests: switching to the simulator preserves the
        // remembered device so switching back returns to the same one.
        #expect(c.machinePeripheralIdentifier == "stale")
    }

    @Test("Applying .real writes identifier, name, and mode together")
    func applyingRealWritesAllThree() {
        let c = isolatedConnection()
        c.apply(
            .real(identifier: "AABBCC", name: "WDG_Data_AABBCC"), mode: \.machine,
            identifier: \.machinePeripheralIdentifier, name: \.machinePeripheralName)

        #expect(c.machine == .real)
        #expect(c.machinePeripheralIdentifier == "AABBCC")
        #expect(c.machinePeripheralName == "WDG_Data_AABBCC")
    }

    @Test("Apply and current round-trip a real selection")
    func applyAndCurrentRoundTrip() {
        let c = isolatedConnection()
        let chosen = DeviceSelection.real(identifier: "AABBCC", name: "WDG_Data_AABBCC")

        c.apply(
            chosen, mode: \.machine, identifier: \.machinePeripheralIdentifier,
            name: \.machinePeripheralName)
        let readBack = DeviceSelection.current(
            mode: c.machine, identifier: c.machinePeripheralIdentifier,
            name: c.machinePeripheralName)

        #expect(readBack == chosen)
    }

    @Test("Apply and current round-trip the simulator")
    func applyAndCurrentRoundTripSimulator() {
        let c = isolatedConnection()
        c.apply(
            .simulator, mode: \.machine, identifier: \.machinePeripheralIdentifier,
            name: \.machinePeripheralName)
        let readBack = DeviceSelection.current(
            mode: c.machine, identifier: c.machinePeripheralIdentifier,
            name: c.machinePeripheralName)

        #expect(readBack == .simulator)
    }

    @Test("displayName shows the device's advertised name, not its identifier")
    func displayNameShowsTheAdvertisedName() {
        #expect(DeviceSelection.simulator.displayName == "Simulator")
        #expect(
            DeviceSelection.real(identifier: "AABBCC", name: "WDG_Data_AABBCC").displayName
                == "WDG_Data_AABBCC")
    }

    @Test("isReal only holds for .real")
    func isRealOnlyHoldsForReal() {
        #expect(!DeviceSelection.simulator.isReal)
        #expect(DeviceSelection.real(identifier: "A", name: "B").isReal)
    }
}

/// The RSSI-to-bars mapping used by ``DevicePickerView``'s device rows.
///
/// Pulled into a free function specifically so these thresholds are pinned
/// somewhere other than "however the icon happened to render" — see
/// ``SignalStrength``'s own doc comment.
@Suite("SignalStrength — RSSI display")
struct SignalStrengthTests {

    @Test("CoreBluetooth's unknown-RSSI sentinel renders as empty, not full")
    func unknownRSSIRendersAsEmpty() {
        #expect(SignalStrength.fraction(forRSSI: DiscoveredPeripheral.unknownRSSI) == 0)
    }

    @Test("A strong signal is at or near full")
    func strongSignalIsNearFull() {
        #expect(SignalStrength.fraction(forRSSI: -40) == 1)
    }

    @Test("A very weak signal clamps to the floor rather than going negative")
    func veryWeakSignalClampsToFloor() {
        #expect(SignalStrength.fraction(forRSSI: -120) == 0)
    }

    @Test("Fraction increases monotonically as signal strengthens")
    func fractionIncreasesMonotonically() {
        let weak = SignalStrength.fraction(forRSSI: -95)
        let fair = SignalStrength.fraction(forRSSI: -70)
        let strong = SignalStrength.fraction(forRSSI: -45)
        #expect(weak < fair)
        #expect(fair < strong)
    }

    @Test("Descriptions are distinct across the weak/fair/strong bands")
    func descriptionsAreDistinct() {
        #expect(SignalStrength.description(forRSSI: -95) == "Weak signal")
        #expect(SignalStrength.description(forRSSI: -70) == "Fair signal")
        #expect(SignalStrength.description(forRSSI: -45) == "Strong signal")
        #expect(
            SignalStrength.description(forRSSI: DiscoveredPeripheral.unknownRSSI)
                == "Signal strength unknown")
    }
}
