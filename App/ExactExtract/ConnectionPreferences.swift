import Foundation
import Observation

/// Which link the app should build for the machine and for the scale.
///
/// ### Why this exists
///
/// Until this type, both BLE links were hard-coded to simulators in
/// `DashboardModel.init` — the app could run on a phone but could never talk to
/// the real machine, because there was no way to say "use the radio, not the
/// stand-in." The `PeripheralLink` seam always made the swap a one-liner
/// (`CoreBluetoothCentral(profile:)` in place of `SimulatedLitaPeripheral`);
/// what was missing was somewhere to *record the choice* and a screen to make
/// it. This is that record.
///
/// The machine and the scale are **independent** — they are two separate BLE
/// devices with nothing to do with each other, and the only hardware the owner
/// has today makes "real scale, simulated machine" a perfectly ordinary
/// combination. So each carries its own mode.
///
/// ### How a change takes effect
///
/// Links are built once, when a ``DashboardModel`` is constructed. Changing a
/// mode bumps ``generation``; `RootView` keys the dashboard on that value, so a
/// change tears down the old links and builds fresh ones — no relaunch. The
/// choice is persisted, so the next launch honours it too.
///
/// ### Picking a specific device, and the first-run screen
///
/// `LinkMode` alone recorded *simulator or real* but never *which real
/// peripheral* — `CoreBluetoothCentral` connected to the first one matching
/// the profile's name prefixes, silently correct with one machine in the room
/// and silently wrong with two. ``machinePeripheralIdentifier`` /
/// ``scalePeripheralIdentifier`` are what a device picker (`DevicePickerView`)
/// writes once the user chooses a specific row from a scan, and what
/// `DashboardModel.init` now hands to `CoreBluetoothCentral` before
/// connecting. ``hasCompletedFirstRun`` is the flag `RootView` checks to decide
/// whether that picker has to run before the dashboard can, which is the part
/// of the first-run and pairing work that, before this, simply did not exist.
@MainActor
@Observable
final class ConnectionPreferences {

    /// The shared store, backed by the standard `UserDefaults`. Tests inject
    /// their own suite so a parallel run cannot change what another observes.
    static let shared = ConnectionPreferences()

    /// A link is either a deterministic in-process stand-in, or the real radio.
    enum LinkMode: String, CaseIterable, Sendable {
        /// The in-process ``SimulatedLitaPeripheral`` / ``SimulatedBookooScale``.
        /// Invents nothing it has not been told to; the dashboard shows a
        /// "SIMULATED" badge so a screenshot is never mistaken for real data.
        case simulator
        /// `CoreBluetoothCentral` over the air — the actual device.
        case real

        var isReal: Bool { self == .real }

        /// For the picker.
        var label: String {
            switch self {
            case .simulator: return "Simulator"
            case .real: return "Real device"
            }
        }
    }

    /// Where the app gets weight from.
    ///
    /// ### This is not a preference so much as a fact about the room
    ///
    /// The original design assumed the app would always open its own link to the
    /// Bookoo — the scale being "a second, independent device with nothing to do
    /// with the machine". Run 09 showed that is only half true. **When the scale
    /// is bound to the Lita as an accessory, the app cannot reach it at all**: a
    /// BLE peripheral does not advertise while it is connected to something
    /// else, so a scan finds nothing even with the scale powered on and in the
    /// room. That is not a bug to fix; it is how BLE works.
    ///
    /// The reading is not lost, though — the machine relays it into Modbus
    /// telemetry registers 8 and 11 at 0.1 g, live even at idle (204.3 g on the
    /// pan read back as `2043` on both). So in the bound configuration the
    /// weight comes *through* the machine, and that is the configuration the
    /// owner actually uses.
    ///
    /// Both paths are real, and which one is correct depends on how the user has
    /// their scale paired — something the app cannot detect, because the failure
    /// looks identical to a scale that is switched off.
    enum ScaleSource: String, CaseIterable, Sendable {

        /// Our own BLE link to the Bookoo. Requires the scale to be **unbound**
        /// from the machine, so that it advertises.
        case ownLink

        /// The machine's telemetry, relaying a scale bound to it as an
        /// accessory. No second link; weight arrives with every telemetry poll.
        case machineRelay

        var label: String {
            switch self {
            case .ownLink: return "Its own link"
            case .machineRelay: return "Through the machine"
            }
        }

        /// One line for the picker, saying what the choice actually requires.
        var detail: String {
            switch self {
            case .ownLink:
                return "The app connects to the scale directly. The scale must not be "
                    + "paired to the machine — a peripheral cannot advertise while it is "
                    + "connected to something else."
            case .machineRelay:
                return "Weight comes from the machine's telemetry (registers 8 and 11, "
                    + "0.1 g), which is how a scale paired to the machine reaches us. No "
                    + "second Bluetooth link is opened."
            }
        }

        /// Whether this source needs a scale link of its own to be built.
        var opensOwnLink: Bool { self == .ownLink }
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// Bumped on every change. `RootView` observes it and rebuilds the dashboard
    /// so a new mode is applied without a relaunch. Observed, not the modes
    /// themselves, because a single trigger is enough and it keeps the rebuild
    /// to exactly one per change even when both modes move together (``reset``).
    private(set) var generation = 0

    var machine: LinkMode {
        didSet {
            guard machine != oldValue else { return }
            defaults.set(machine.rawValue, forKey: Key.machine)
            generation += 1
        }
    }

    var scale: LinkMode {
        didSet {
            guard scale != oldValue else { return }
            defaults.set(scale.rawValue, forKey: Key.scale)
            generation += 1
        }
    }

    /// The specific peripheral to connect to under ``LinkMode/real``, or `nil`
    /// to fall back to first-match — the only behaviour that existed before
    /// . This is CoreBluetooth's per-app peripheral identifier
    /// (`CBPeripheral.identifier.uuidString`), written by the device picker
    /// when the user chooses a row, never typed or guessed.
    ///
    /// Kept independent of ``machine``: switching to ``LinkMode/simulator``
    /// does not forget it, so switching back to `.real` returns to the same
    /// device rather than to "whichever one answers first" again. It is
    /// consulted only while `machine == .real`.
    var machinePeripheralIdentifier: String? {
        didSet {
            guard machinePeripheralIdentifier != oldValue else { return }
            defaults.set(machinePeripheralIdentifier, forKey: Key.machinePeripheralIdentifier)
            generation += 1
        }
    }

    /// The advertised name shown for ``machinePeripheralIdentifier`` without
    /// re-scanning — Settings reads this to show "connects to WDG_Data_…"
    /// even while the link itself is disconnected. Display only; nothing
    /// matches against it.
    var machinePeripheralName: String? {
        didSet {
            guard machinePeripheralName != oldValue else { return }
            defaults.set(machinePeripheralName, forKey: Key.machinePeripheralName)
        }
    }

    /// The scale's equivalent of ``machinePeripheralIdentifier``. Only
    /// meaningful while ``scaleSource`` is ``ScaleSource/ownLink`` — under the
    /// relay there is no scale link to point anywhere.
    var scalePeripheralIdentifier: String? {
        didSet {
            guard scalePeripheralIdentifier != oldValue else { return }
            defaults.set(scalePeripheralIdentifier, forKey: Key.scalePeripheralIdentifier)
            generation += 1
        }
    }

    /// The scale's equivalent of ``machinePeripheralName``.
    var scalePeripheralName: String? {
        didSet {
            guard scalePeripheralName != oldValue else { return }
            defaults.set(scalePeripheralName, forKey: Key.scalePeripheralName)
        }
    }

    /// Whether the first-run device screen has ever been completed.
    ///
    /// 's whole complaint was that this screen did not exist — the app
    /// simply came up already on the simulator, with no moment that ever asked
    /// "which device?" This is that moment's memory. `false` on a fresh
    /// install and only there — `UserDefaults.bool(forKey:)` already answers
    /// `false` for a key that was never written, so there is no separate
    /// fallback to get wrong the way an unparseable ``LinkMode`` needs one.
    /// `RootView` shows ``FirstRunView`` for exactly as long as this is
    /// `false`.
    ///
    /// Deliberately **not** inferred from "both links are still the simulator
    /// default," which would be indistinguishable from someone who opened the
    /// app, saw the first-run screen, and chose the simulator on purpose. That
    /// distinction is the acceptance criterion in the first-run and pairing work: the badge must
    /// reflect a choice, not a compile-time default nobody was ever asked
    /// about.
    var hasCompletedFirstRun: Bool {
        didSet {
            guard hasCompletedFirstRun != oldValue else { return }
            defaults.set(hasCompletedFirstRun, forKey: Key.hasCompletedFirstRun)
            // Does not bump `generation` — completing first run does not by
            // itself change which links get built; whatever mode the user
            // picked already did that through its own setter.
        }
    }

    /// Where weight comes from. Changing it rebuilds the dashboard the
    /// same way a link mode does, because it decides whether a scale link is
    /// built at all.
    var scaleSource: ScaleSource {
        didSet {
            guard scaleSource != oldValue else { return }
            defaults.set(scaleSource.rawValue, forKey: Key.scaleSource)
            generation += 1
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.machine = Self.load(Key.machine, from: defaults)
        self.scale = Self.load(Key.scale, from: defaults)
        self.scaleSource = Self.loadScaleSource(from: defaults)
        self.machinePeripheralIdentifier = defaults.string(forKey: Key.machinePeripheralIdentifier)
        self.machinePeripheralName = defaults.string(forKey: Key.machinePeripheralName)
        self.scalePeripheralIdentifier = defaults.string(forKey: Key.scalePeripheralIdentifier)
        self.scalePeripheralName = defaults.string(forKey: Key.scalePeripheralName)
        self.hasCompletedFirstRun = defaults.bool(forKey: Key.hasCompletedFirstRun)
    }

    private enum Key {
        static let machine = "connection.machine"
        static let scale = "connection.scale"
        static let scaleSource = "connection.scaleSource"
        static let machinePeripheralIdentifier = "connection.machinePeripheralIdentifier"
        static let machinePeripheralName = "connection.machinePeripheralName"
        static let scalePeripheralIdentifier = "connection.scalePeripheralIdentifier"
        static let scalePeripheralName = "connection.scalePeripheralName"
        static let hasCompletedFirstRun = "connection.hasCompletedFirstRun"
    }

    /// Defaults to ``LinkMode/simulator`` — the app must never come up trying to
    /// drive a real machine that nobody has chosen. A stored value that does not
    /// parse (a future mode this build does not know) also falls back to the
    /// stand-in rather than guessing.
    private static func load(_ key: String, from defaults: UserDefaults) -> LinkMode {
        guard let raw = defaults.string(forKey: key), let mode = LinkMode(rawValue: raw) else {
            return .simulator
        }
        return mode
    }

    /// Defaults to ``ScaleSource/ownLink``.
    ///
    /// Not because it is the more likely configuration — the owner's scale is
    /// bound to the machine — but because it is the one that keeps working when
    /// the machine is a simulator, which is the default for `machine` and the
    /// state the app comes up in. A fresh install defaulting to the relay would
    /// show no weight at all until two *other* settings were also changed, and
    /// "the feature appears broken out of the box" is a worse first run than one
    /// setting to flip.
    private static func loadScaleSource(from defaults: UserDefaults) -> ScaleSource {
        guard let raw = defaults.string(forKey: Key.scaleSource),
            let source = ScaleSource(rawValue: raw)
        else {
            return .ownLink
        }
        return source
    }

    /// True when either link is pointed at real hardware. Surfaced so the UI can
    /// carry a live-hardware warning only when it is warranted.
    ///
    /// The scale's link mode does not count while weight arrives through the
    /// machine: no scale link is built in that configuration, so its mode says
    /// nothing about what hardware is in use.
    var usesAnyRealDevice: Bool {
        machine.isReal || (scaleSource.opensOwnLink && scale.isReal)
    }

    /// Back to both-simulator. Assigns through the normal setters, so each
    /// change persists and bumps ``generation`` exactly when it actually moved.
    func reset() {
        machine = .simulator
        scale = .simulator
        scaleSource = .ownLink
        machinePeripheralIdentifier = nil
        machinePeripheralName = nil
        scalePeripheralIdentifier = nil
        scalePeripheralName = nil
    }
}
