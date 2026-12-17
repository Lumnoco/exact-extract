import ExactExtractTransport
import SwiftUI

/// Which device one instance of ``DevicePickerView`` is browsing for.
///
/// 's device screen owes the machine and the scale the same picker with
/// a different profile behind it — they are separate BLE peripherals,
/// discovered and remembered independently (``ConnectionPreferences``), and
/// two near-identical views would be exactly the drift the shared
/// ``LinkStatus/describing(_:reportingLive:silentWord:)`` mapping was written
/// to avoid on the dashboard side.
enum DevicePickerTarget: Equatable {
    case machine
    case scale

    var profile: BLEDeviceProfile {
        switch self {
        case .machine: .lita
        case .scale: .bookooScale
        }
    }

    var title: String {
        switch self {
        case .machine: "Machine"
        case .scale: "Scale"
        }
    }
}

/// What the user chose. Reported to the caller through
/// ``DevicePickerView/onSelect`` rather than written straight into
/// ``ConnectionPreferences`` — see that property's doc comment for why the two
/// call sites need different commit timing.
enum DeviceSelection: Equatable {
    case simulator
    case real(identifier: String, name: String)

    var isReal: Bool {
        if case .real = self { return true }
        return false
    }

    /// What `FirstRunView` and `SettingsView` both put next to the device row
    /// — one definition so the two screens cannot describe the same choice
    /// two different ways.
    var displayName: String {
        switch self {
        case .simulator: return "Simulator"
        case .real(_, let name): return name
        }
    }

    /// Reconstruct a selection from what ``ConnectionPreferences`` persisted.
    /// Falls back to `.simulator` when the mode says "real" but no identifier
    /// was ever recorded — a mode flipped by hand, or state saved before
    /// 's picker existed — the same "never guess a device" posture
    /// ``ConnectionPreferences``'s own loader takes for an unparseable stored
    /// value.
    static func current(
        mode: ConnectionPreferences.LinkMode, identifier: String?, name: String?
    ) -> DeviceSelection {
        guard mode.isReal, let identifier, let name else { return .simulator }
        return .real(identifier: identifier, name: name)
    }
}

extension ConnectionPreferences {
    /// Apply one device-picker selection to the three fields it spans, the
    /// inverse of ``DeviceSelection/current(mode:identifier:name:)``.
    ///
    /// Takes key paths rather than being three copies of the same `switch` —
    /// one for the machine, one for the scale, and (per the issue's own
    /// owner-added scope) a third coming for the grinder — which is exactly
    /// the drift a shared mapping like ``LinkStatus`` exists to avoid
    /// elsewhere in this app.
    func apply(
        _ selection: DeviceSelection,
        mode: ReferenceWritableKeyPath<ConnectionPreferences, LinkMode>,
        identifier: ReferenceWritableKeyPath<ConnectionPreferences, String?>,
        name: ReferenceWritableKeyPath<ConnectionPreferences, String?>
    ) {
        switch selection {
        case .simulator:
            self[keyPath: mode] = .simulator
        case .real(let deviceIdentifier, let deviceName):
            self[keyPath: identifier] = deviceIdentifier
            self[keyPath: name] = deviceName
            self[keyPath: mode] = .real
        }
    }
}

/// Scan, list, choose.
///
/// Before this there was a two-case `Picker` — Simulator or Real — and "real"
/// meant whatever advertised first. This is the screen the issue actually
/// asked for: what CoreBluetooth can hear right now, strongest signal first,
/// with the simulator kept as its own explicit row so choosing it is a
/// decision on record, not a fallback nobody was asked about.
///
/// It drives its **own**, disposable ``CoreBluetoothCentral`` purely to browse
/// (``CoreBluetoothCentral/scanForDevices()``) and never calls `connect()` on
/// it. The long-lived link that actually talks to the device is a separate
/// instance, built later in `DashboardModel.init` and pointed at whatever this
/// screen wrote down (``ConnectionPreferences/machinePeripheralIdentifier``).
/// Two instances rather than handing one off keeps a browse's lifetime (this
/// view's, seconds) cleanly apart from a session's (the dashboard's, the
/// whole time the app is open) — the two have no moment in common where
/// handing off a live `CBCentralManager` would be clean.
///
/// - Note: the iOS Simulator has no CoreBluetooth radio at all (confirmed on
///   ), so on it this screen can only ever show the Bluetooth-off /
///   unsupported failure state, never an actual peripheral. That is not a bug
///   in this view — it is the one thing about it that genuinely cannot be
///   verified without the machine.
struct DevicePickerView: View {

    let target: DevicePickerTarget
    let current: DeviceSelection
    let onSelect: (DeviceSelection) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var roster: [DiscoveredPeripheral] = []
    @State private var availability: LinkState = .disconnected
    @State private var scanner: CoreBluetoothCentral?

    var body: some View {
        List {
            Section {
                simulatorRow
            } footer: {
                Text("Invents data. Nothing here touches a real \(target.title.lowercased()).")
            }
            Section {
                content
            } header: {
                Text("Nearby")
            } footer: {
                Text(
                    "Sorted by signal strength. A device that stops advertising drops off "
                        + "this list after a few seconds even if it is still switched on — "
                        + "Bluetooth only reports what it currently hears, never what it saw "
                        + "a minute ago.")
            }
        }
        .navigationTitle(target.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await startScanning() }
        .onDisappear {
            // Not `.task`'s own cancellation — that would cancel mid-`for
            // await` and skip this, leaving the disposable central scanning
            // (and holding the radio) after the screen is gone.
            let scanner = scanner
            Task { await scanner?.stopScanForDevices() }
        }
    }

    @ViewBuilder private var content: some View {
        if case .failed(let error) = availability {
            unavailableRow(reason: LinkStatus.describe(error))
        } else if roster.isEmpty {
            scanningRow
        } else {
            ForEach(roster) { peripheral in
                deviceRow(peripheral)
            }
        }
    }

    private var simulatorRow: some View {
        Button {
            onSelect(.simulator)
            dismiss()
        } label: {
            HStack {
                Label("Simulator", systemImage: "cpu")
                Spacer()
                if current == .simulator {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
        }
        .foregroundStyle(.primary)
    }

    private func deviceRow(_ peripheral: DiscoveredPeripheral) -> some View {
        let isCurrent: Bool = {
            guard case .real(let identifier, _) = current else { return false }
            return identifier == peripheral.id
        }()
        return Button {
            onSelect(.real(identifier: peripheral.id, name: peripheral.name))
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
                    Text(peripheral.name)
                    if isCurrent {
                        Text("Currently selected")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(
                    systemName: "dot.radiowaves.left.and.right",
                    variableValue: SignalStrength.fraction(forRSSI: peripheral.rssi)
                )
                .foregroundStyle(.secondary)
                .accessibilityLabel(SignalStrength.description(forRSSI: peripheral.rssi))
            }
        }
        .foregroundStyle(.primary)
    }

    private var scanningRow: some View {
        HStack(spacing: Theme.Spacing.small) {
            ProgressView()
            Text("Scanning for \(target.title.lowercased())s…")
                .foregroundStyle(.secondary)
        }
    }

    private func unavailableRow(reason: String) -> some View {
        // `LinkStatus.describe` only ever hands a browse `.bluetoothUnavailable`
        // (`reportUnavailable` is the one path that can fail discovery), and
        // that case's text already reads as a full sentence starting "Bluetooth
        // is…" — nothing further to capitalise or punctuate here.
        Label {
            Text(reason)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .foregroundStyle(Theme.Role.danger)
    }

    private func startScanning() async {
        let central = CoreBluetoothCentral(profile: target.profile)
        scanner = central
        async let availabilityTask: Void = observeAvailability(of: central)
        for await snapshot in await central.scanForDevices() {
            roster = snapshot.sorted
        }
        _ = await availabilityTask
    }

    private func observeAvailability(of central: CoreBluetoothCentral) async {
        for await state in await central.stateUpdates() {
            availability = state
        }
    }
}

/// A coarse read of an RSSI reading, for the bar icon next to a device row.
///
/// There is no standard mapping from dBm to "how many bars" — only convention,
/// borrowed loosely here from how iOS renders Wi-Fi and cellular strength.
/// Pulled out as a pure function (rather than inline in the view) so the
/// thresholds are something a test can pin down without instantiating SwiftUI.
enum SignalStrength {

    /// `0...1`, for `Image(systemName:variableValue:)`. `0` for
    /// ``DiscoveredPeripheral/unknownRSSI`` — CoreBluetooth's "no reading" —
    /// so an unresolved signal renders as empty bars rather than as a
    /// deceptively confident full one.
    static func fraction(forRSSI rssi: Int) -> Double {
        guard rssi != DiscoveredPeripheral.unknownRSSI else { return 0 }
        let clamped = min(max(rssi, -100), -40)
        return Double(clamped + 100) / 60
    }

    /// Read aloud by VoiceOver in place of the bar icon, which carries no text.
    static func description(forRSSI rssi: Int) -> String {
        guard rssi != DiscoveredPeripheral.unknownRSSI else { return "Signal strength unknown" }
        switch rssi {
        case ..<(-85): return "Weak signal"
        case -85..<(-60): return "Fair signal"
        default: return "Strong signal"
        }
    }
}
