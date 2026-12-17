import SwiftUI

/// The screen the first-run and pairing work said, verbatim, did not exist.
///
/// Before this, `RootView` went straight to the dashboard, `DashboardModel`
/// silently built two simulators, and the only way to reach real hardware was
/// Settings ▸ Connection — which nobody visits before they know the app has an
/// opinion to change. Someone handed a fresh install and a real machine had no
/// path to it at all short of reading the source.
///
/// This is that path: shown once, before the dashboard, using the same
/// ``DevicePickerView`` that Settings now also uses for "change device" — one
/// screen, not two drifting copies of "what does choosing a device look like."
/// Confirming here — even confirming the simulator — is what sets
/// ``ConnectionPreferences/hasCompletedFirstRun``, which is the acceptance
/// criterion this exists to satisfy: the "SIMULATED" badge from then on
/// reflects a choice someone made, not a default nobody was ever asked about.
struct FirstRunView: View {

    @State private var connection = ConnectionPreferences.shared

    @State private var machineSelection: DeviceSelection
    @State private var scaleSelection: DeviceSelection

    init() {
        let shared = ConnectionPreferences.shared
        _machineSelection = State(
            initialValue: .current(
                mode: shared.machine, identifier: shared.machinePeripheralIdentifier,
                name: shared.machinePeripheralName))
        _scaleSelection = State(
            initialValue: .current(
                mode: shared.scale, identifier: shared.scalePeripheralIdentifier,
                name: shared.scalePeripheralName))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(
                        "Every number on the dashboard comes from one of two places: an "
                            + "invented simulator, or a real Bluetooth link. Pick which for the "
                            + "machine and the scale — you can always come back and change this "
                            + "in Settings.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Section {
                    NavigationLink {
                        DevicePickerView(target: .machine, current: machineSelection) {
                            machineSelection = $0
                        }
                    } label: {
                        deviceRow(title: "Machine", selection: machineSelection)
                    }
                    NavigationLink {
                        DevicePickerView(target: .scale, current: scaleSelection) {
                            scaleSelection = $0
                        }
                    } label: {
                        deviceRow(title: "Scale", selection: scaleSelection)
                    }
                } footer: {
                    Text(
                        "The scale can also arrive through the machine instead of its own "
                            + "link — see Settings ▸ Connection ▸ Weight from, once you're "
                            + "in.")
                }
            }
            .navigationTitle("Set Up Devices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") { commit() }
                }
            }
        }
        // Deliberately not dismissible by swipe. This is a `fullScreenCover`
        // from `RootView`, not a sheet the user can flick away to reach a
        // dashboard nobody has configured yet — "Continue" is the one way out,
        // and choosing the simulator on both rows (already selected by
        // default) is a perfectly good answer to give it.
        .interactiveDismissDisabled()
    }

    private func deviceRow(title: String, selection: DeviceSelection) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(selection.displayName)
                .foregroundStyle(.secondary)
        }
    }

    /// Apply both rows and mark first run complete. Runs once, on "Continue" —
    /// unlike `SettingsView`, which edits `ConnectionPreferences` on
    /// `onDisappear`, this view has no reason to defer: it is the only thing
    /// on screen, so there is no sheet transition for a live write to
    /// interrupt.
    private func commit() {
        connection.apply(
            machineSelection, mode: \.machine, identifier: \.machinePeripheralIdentifier,
            name: \.machinePeripheralName)
        connection.apply(
            scaleSelection, mode: \.scale, identifier: \.scalePeripheralIdentifier,
            name: \.scalePeripheralName)
        connection.hasCompletedFirstRun = true
    }
}
