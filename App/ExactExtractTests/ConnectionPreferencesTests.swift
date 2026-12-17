import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtract

// `isolatedConnection` now lives in TestSupport.swift, so
// every app test isolates the same way.

@Suite("Connection preferences", .serialized)
@MainActor
struct ConnectionPreferencesTests {

    @Test("Both links default to the simulator")
    func defaultsToSimulator() {
        let c = isolatedConnection()
        #expect(c.machine == .simulator)
        #expect(c.scale == .simulator)
        #expect(!c.usesAnyRealDevice)
    }

    @Test("A choice persists across instances of the same store")
    func persists() {
        let defaults = isolatedDefaults("connection")
        ConnectionPreferences(defaults: defaults).machine = .real

        let reloaded = ConnectionPreferences(defaults: defaults)
        #expect(reloaded.machine == .real)
        #expect(reloaded.scale == .simulator, "the scale is independent and was never changed")
    }

    /// The generation is what `RootView` keys the rebuild on, so it must move
    /// exactly once per real change and never on a no-op assignment.
    @Test("Generation bumps only when a mode actually changes")
    func generationBumps() {
        let c = isolatedConnection()
        #expect(c.generation == 0)

        c.machine = .real
        #expect(c.generation == 1)

        c.machine = .real
        #expect(c.generation == 1, "assigning the current value must not rebuild the dashboard")

        c.scale = .real
        #expect(c.generation == 2)
    }

    @Test("Reset returns both links to the simulator")
    func reset() {
        let c = isolatedConnection()
        c.machine = .real
        c.scale = .real
        #expect(c.usesAnyRealDevice)

        c.reset()
        #expect(c.machine == .simulator)
        #expect(c.scale == .simulator)
        #expect(!c.usesAnyRealDevice)
    }

    /// Reset also forgets which specific peripheral was chosen — a
    /// clean slate should not leave a device identifier behind for a mode that
    /// no longer uses it.
    @Test("Reset also forgets the remembered peripherals")
    func resetForgetsPeripherals() {
        let c = isolatedConnection()
        c.machinePeripheralIdentifier = "AAAA"
        c.machinePeripheralName = "WDG_Data_AAAA"
        c.scalePeripheralIdentifier = "BBBB"
        c.scalePeripheralName = "BOOKOO_1"

        c.reset()

        #expect(c.machinePeripheralIdentifier == nil)
        #expect(c.machinePeripheralName == nil)
        #expect(c.scalePeripheralIdentifier == nil)
        #expect(c.scalePeripheralName == nil)
    }

    /// A stored value this build does not recognise must degrade to the
    /// stand-in, never leave the app trying to drive real hardware nobody chose.
    @Test("An unparseable stored value falls back to the simulator")
    func unknownStoredValueFallsBack() {
        let defaults = isolatedDefaults("connection")
        defaults.set("teleporter", forKey: "connection.machine")

        #expect(ConnectionPreferences(defaults: defaults).machine == .simulator)
    }
}

/// The device picker's memory: which specific peripheral was chosen,
/// and whether the first-run screen has ever run.
@Suite("Remembered peripheral and first run", .serialized)
@MainActor
struct RememberedPeripheralTests {

    @Test("No peripheral is remembered by default")
    func defaultsToNoPeripheral() {
        let c = isolatedConnection()
        #expect(c.machinePeripheralIdentifier == nil)
        #expect(c.machinePeripheralName == nil)
        #expect(c.scalePeripheralIdentifier == nil)
        #expect(c.scalePeripheralName == nil)
    }

    @Test("A remembered machine peripheral persists across instances")
    func machinePeripheralPersists() {
        let defaults = isolatedDefaults("connection")
        let c = ConnectionPreferences(defaults: defaults)
        c.machinePeripheralIdentifier = "12345678-ABCD"
        c.machinePeripheralName = "WDG_Data_112233"

        let reloaded = ConnectionPreferences(defaults: defaults)
        #expect(reloaded.machinePeripheralIdentifier == "12345678-ABCD")
        #expect(reloaded.machinePeripheralName == "WDG_Data_112233")
    }

    @Test("The scale's remembered peripheral is independent of the machine's")
    func scalePeripheralIsIndependent() {
        let c = isolatedConnection()
        c.machinePeripheralIdentifier = "machine-id"
        c.scalePeripheralIdentifier = "scale-id"

        #expect(c.machinePeripheralIdentifier == "machine-id")
        #expect(c.scalePeripheralIdentifier == "scale-id")
    }

    /// `RootView` keys the dashboard rebuild on `generation`, and re-picking a
    /// device while already `.real` has to reach it — the model was built
    /// against the *old* identifier and would otherwise keep dialling it.
    @Test("Changing the remembered machine identifier bumps generation")
    func changingMachineIdentifierBumpsGeneration() {
        let c = isolatedConnection()
        c.machinePeripheralIdentifier = "A"
        #expect(c.generation == 1)

        c.machinePeripheralIdentifier = "A"
        #expect(c.generation == 1, "assigning the current value must not rebuild the dashboard")

        c.machinePeripheralIdentifier = "B"
        #expect(c.generation == 2)
    }

    /// The display name is exactly that — display only — so changing it must
    /// never rebuild the dashboard: it changes nothing about which link is
    /// built.
    @Test("Changing the remembered name does not bump generation")
    func changingNameDoesNotBumpGeneration() {
        let c = isolatedConnection()
        c.machinePeripheralName = "WDG_Data_AABBCC"
        #expect(c.generation == 0)
    }

    @Test("First run has not happened by default")
    func firstRunNotCompletedByDefault() {
        #expect(!isolatedConnection().hasCompletedFirstRun)
    }

    @Test("Completing first run persists across instances")
    func firstRunPersists() {
        let defaults = isolatedDefaults("connection")
        ConnectionPreferences(defaults: defaults).hasCompletedFirstRun = true

        #expect(ConnectionPreferences(defaults: defaults).hasCompletedFirstRun)
    }

    /// Completing first run does not, by itself, change which links get
    /// built — whatever mode the user picked already bumped `generation`
    /// through its own setter. A redundant bump here would rebuild the
    /// dashboard a second time for nothing.
    @Test("Completing first run does not bump generation")
    func firstRunDoesNotBumpGeneration() {
        let c = isolatedConnection()
        c.hasCompletedFirstRun = true
        #expect(c.generation == 0)
    }

    @Test("Switching to the simulator does not forget the remembered device")
    func simulatorDoesNotForgetTheDevice() {
        // So that switching back to `.real` returns to the same machine
        // rather than to "whichever one answers first" again.
        let c = isolatedConnection()
        c.machine = .real
        c.machinePeripheralIdentifier = "A"
        c.machine = .simulator

        #expect(c.machinePeripheralIdentifier == "A")
    }
}

/// The wiring that is the whole point of the first-run and pairing work: the chosen mode has to decide
/// which link the model actually builds. `isSimulated` / `isScaleSimulated` are
/// the honest read-out of that (they drive the "SIMULATED" badge), so asserting
/// on them asserts on what the app will really talk to.
@Suite("Connection choice builds the right links", .serialized)
@MainActor
struct ConnectionModelTests {

    private func model(
        machine: ConnectionPreferences.LinkMode,
        scale: ConnectionPreferences.LinkMode
    ) -> DashboardModel {
        let connection = isolatedConnection()
        connection.machine = machine
        connection.scale = scale
        return isolatedModel(connection: connection)
    }

    @Test("Simulator on both → both links are the stand-ins")
    func bothSimulated() {
        let m = model(machine: .simulator, scale: .simulator)
        #expect(m.isSimulated)
        #expect(m.isScaleSimulated)
    }

    @Test("Real machine → the machine link is the radio; the scale is untouched")
    func realMachine() {
        let m = model(machine: .real, scale: .simulator)
        #expect(!m.isSimulated)
        #expect(m.isScaleSimulated, "the scale is independent and stays simulated")
    }

    @Test("Real scale → the scale link is the radio; the machine is untouched")
    func realScale() {
        let m = model(machine: .simulator, scale: .real)
        #expect(m.isSimulated)
        #expect(!m.isScaleSimulated)
    }

    @Test("Real on both → neither link is a stand-in")
    func bothReal() {
        let m = model(machine: .real, scale: .real)
        #expect(!m.isSimulated)
        #expect(!m.isScaleSimulated)
    }
}

/// Where weight comes from.
///
/// The original design took it as settled that the scale is a second,
/// independent device the app talks to directly. Run 09 showed that only holds
/// when the scale is **unbound**: paired to the Lita as an accessory it stops
/// advertising, so the app's own link cannot find it at all — confirmed twice on
/// the owner's machine with the scale powered on and in the room. The reading
/// still arrives, through the machine's telemetry registers 8 and 11, and that
/// is the configuration the owner actually uses.
@Suite("Scale source", .serialized)
@MainActor
struct ScaleSourceTests {

    @Test("Defaults to the app's own link")
    func defaultsToOwnLink() {
        // Not because it is the likelier configuration — the owner's scale is
        // bound to the machine — but because it is the one that works against
        // the simulator, which is what a fresh install comes up in. Defaulting
        // to the relay would show no weight at all until two other settings
        // were also changed.
        let c = isolatedConnection()
        #expect(c.scaleSource == .ownLink)
        #expect(c.scaleSource.opensOwnLink)
    }

    @Test("A choice persists across instances of the same store")
    func persists() {
        let defaults = isolatedDefaults("connection")
        ConnectionPreferences(defaults: defaults).scaleSource = .machineRelay

        #expect(ConnectionPreferences(defaults: defaults).scaleSource == .machineRelay)
    }

    @Test("Changing the source rebuilds the dashboard")
    func generationBumps() {
        let c = isolatedConnection()
        c.scaleSource = .machineRelay
        #expect(c.generation == 1)
        c.scaleSource = .machineRelay
        #expect(c.generation == 1, "assigning the current value must not rebuild the dashboard")
    }

    @Test("An unparseable stored value falls back to the app's own link")
    func unknownStoredValueFallsBack() {
        let defaults = isolatedDefaults("connection")
        defaults.set("telepathy", forKey: "connection.scaleSource")
        #expect(ConnectionPreferences(defaults: defaults).scaleSource == .ownLink)
    }

    /// A real *scale link mode* means nothing when no scale link is built. The
    /// live-hardware warning must not fire on a setting that is inert.
    @Test("A real scale mode does not count as real hardware under the relay")
    func realScaleModeIsInertUnderTheRelay() {
        let c = isolatedConnection()
        c.scale = .real
        #expect(c.usesAnyRealDevice)

        c.scaleSource = .machineRelay
        #expect(!c.usesAnyRealDevice, "no scale link is built, so its mode is not in use")

        c.machine = .real
        #expect(c.usesAnyRealDevice, "the machine is still real")
    }

    @Test("Reset returns the source to the app's own link")
    func reset() {
        let c = isolatedConnection()
        c.scaleSource = .machineRelay
        c.reset()
        #expect(c.scaleSource == .ownLink)
    }
}

/// The wiring: the chosen source has to decide whether a scale link is built at
/// all, and where the displayed grams come from.
@Suite("Scale source builds the right links", .serialized)
@MainActor
struct ScaleSourceModelTests {

    private func model(source: ConnectionPreferences.ScaleSource) -> DashboardModel {
        let connection = isolatedConnection()
        connection.scaleSource = source
        return isolatedModel(connection: connection)
    }

    @Test("Own link → the app reports weight as coming from the scale")
    func ownLink() {
        let m = model(source: .ownLink)
        #expect(!m.weightComesFromMachine)
        #expect(m.canTareScale, "there is a scale link to send a tare on")
    }

    /// The point of the pivot: no second link is opened. Building a
    /// `CoreBluetoothCentral` for a peripheral that cannot advertise would scan
    /// forever and report a failure that is not one.
    @Test("Machine relay → no scale link, and no tare to send on it")
    func machineRelay() {
        let m = model(source: .machineRelay)
        #expect(m.weightComesFromMachine)
        #expect(!m.canTareScale)
        #expect(m.scaleReport == nil, "the relay produces no Bookoo frames")
        #expect(m.scaleDecodeFailures == 0)
    }

    /// The dose exists only so the *scale* can show a brew ratio on its own
    /// display. With no channel to the scale it would go nowhere — and nowhere
    /// silently, since nothing else in the app reads it.
    @Test("Machine relay → no dose to push either")
    func machineRelayCannotSetDose() {
        #expect(!model(source: .machineRelay).canSetDose)
        #expect(model(source: .ownLink).canSetDose)
    }

    /// Under the relay there is only one link, so the scale's state is the
    /// machine's. Reporting a permanently-disconnected scale beside a live
    /// machine would be a lie about a device we are successfully reading.
    @Test("Machine relay → the scale's link state is the machine's")
    func relayLinkStateFollowsTheMachine() {
        let m = model(source: .machineRelay)
        #expect(m.scaleLinkState == m.state.link)
    }

    /// ⚠️ The dependency the relay has on a decode flag, pinned.
    ///
    /// `hasScale` does not omit the weight fields when it is clear — it reports
    /// them as a hard `0`. So a machine faithfully relaying a real reading would
    /// show `0.0 g` for a whole shot and look like an empty cup rather than a
    /// misconfiguration. The flag is one of the three that come from the
    /// vendor's cloud record and cannot be read from the machine, so
    /// nothing corrects it on its own.
    ///
    /// It is not currently user-settable and ships `true`, so the only way the
    /// relay breaks this way is somebody changing that shipped default. This is
    /// the test that stops them doing it quietly.
    @Test("The relay depends on the shipped hasScale flag being set")
    func relayDependsOnTheScaleFlag() {
        #expect(
            TelemetryFlags.litaLA.hasScale,
            """
            the machine-relay weight path reads LitaTelemetry.weight, which this flag \
            zeroes rather than omits — turning it off reports every shot as 0.0 g. If \
            this default has to change, hasScale must become settable and the relay must \
            surface DashboardModel.weightSourceBlocker in the UI.
            """)

        let connection = isolatedConnection()
        connection.scaleSource = .machineRelay
        let m = isolatedModel(connection: connection)
        #expect(m.weightSourceBlocker == nil, "with the flag set there is nothing to warn about")
    }

    /// The own-link path must never inherit the relay's blocker: it does not
    /// read weight out of telemetry at all, so `hasScale` is irrelevant to it.
    @Test("The scale flag never blocks the app's own link")
    func ownLinkIgnoresTheScaleFlag() {
        let connection = isolatedConnection()
        connection.scaleSource = .ownLink
        let m = isolatedModel(connection: connection)
        #expect(m.weightSourceBlocker == nil)
    }
}
