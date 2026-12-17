import ExactExtractCore
import ExactExtractTransport
import SwiftUI

/// The app's first settings screen.
///
/// It exists for one setting, and that setting is not a preference — it is a
/// **belief about the owner's specific machine that cannot be read over BLE**.
/// Three of `TelemetryFlags`' four fields live on the vendor's cloud device
/// record, and `TelemetryFlags` deliberately refuses to give them defaults so
/// that a caller has to say what it believes. Until now that belief was a
/// compile-time constant, and if it was wrong every number the app displayed,
/// charted and *recorded* was out by a factor of ten.
///
/// So the screen is written to be read, not skimmed. Each toggle says what the
/// flag does to the numbers, what evidence stands behind the current value, and
/// what would settle it. A bare switch labelled "Fast speed" would be worse
/// than no screen at all: it invites someone to flip it because the other
/// position sounds better.
struct SettingsView: View {

    let model: DashboardModel

    @Environment(\.dismiss) private var dismiss

    // The connection choice is edited locally and committed on
    // dismiss, not live: committing bumps `ConnectionPreferences.generation`,
    // which rebuilds the whole dashboard (`RootView`). Doing that the instant
    // `DevicePickerView` reports a tap would tear this very sheet down
    // mid-change, since it is a descendant of the thing that rebuild replaces.
    // So the picker moves local state, and `commitConnection()` applies it
    // once, on the way out.
    @State private var machineSelection: DeviceSelection
    @State private var scaleSelection: DeviceSelection
    @State private var scaleSource: ConnectionPreferences.ScaleSource

    // The frame-journal switch. Edited locally and applied through
    // `.task(id:)`, so a tap moves the live session's
    // journal without rebuilding anything.
    @State private var frameJournalEnabled: Bool
    @State private var exportedJournal: ExportedFile?
    @State private var journalExportEmpty = false

    init(model: DashboardModel) {
        self.model = model
        let shared = ConnectionPreferences.shared
        _machineSelection = State(
            initialValue: .current(
                mode: shared.machine, identifier: shared.machinePeripheralIdentifier,
                name: shared.machinePeripheralName))
        _scaleSelection = State(
            initialValue: .current(
                mode: shared.scale, identifier: shared.scalePeripheralIdentifier,
                name: shared.scalePeripheralName))
        _scaleSource = State(initialValue: shared.scaleSource)
        _frameJournalEnabled = State(initialValue: model.frameJournalEnabled)
    }

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                SyncSettingsSection(sync: model.sync)
                // Moved off the dashboard.
                Section("Boiler temperatures") { TemperatureSettings(model: model) }
                diagnosticsSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: frameJournalEnabled) {
                await model.setFrameJournalEnabled(frameJournalEnabled)
            }
            .sheet(item: $exportedJournal) { file in
                ShareSheet(url: file.url)
            }
            .alert("Nothing to export yet", isPresented: $journalExportEmpty) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(
                    "The frame journal has recorded no frames. Connect to a device "
                        + "and pull a shot (or run a poll) first, then export.")
            }
            // Apply the connection choice as the screen goes away — see the
            // note on `machineSelection`.
            .onDisappear { commitConnection() }
        }
    }

    // MARK: Diagnostics

    private var diagnosticsSection: some View {
        Section {
            Toggle(isOn: $frameJournalEnabled) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("Frame journal")
                    Text(
                        "Records every frame that crosses the link and what the app made "
                            + "of it — a bad CRC, a split frame, or a valid reply of an "
                            + "unexpected shape. The instrument for first contact with the "
                            + "machine.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if frameJournalEnabled {
                Button("Export frame journal") {
                    Task { await exportJournal() }
                }
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text(
                "Off by default; it costs a little memory and is only worth its keep "
                    + "when you are standing next to the machine reading the export. "
                    + "Turning it on starts a fresh capture on the live connection.")
        }
    }

    private func exportJournal() async {
        guard let text = await model.exportFrameJournal() else {
            journalExportEmpty = true
            return
        }
        // ISO8601 to the second, colons stripped so it is a valid filename and
        // two exports in one day do not collide.
        let stamp = Date().formatted(.iso8601).replacingOccurrences(of: ":", with: "")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("frame-journal-\(stamp).txt")
        do {
            try Data(text.utf8).write(to: url)
            exportedJournal = ExportedFile(url: url)
        } catch {
            // An export failure is not worth an alert that interrupts them; the
            // share sheet simply does not appear — same posture as the shot
            // export in `HistoryView`.
        }
    }

    // MARK: Connection

    private var connectionSection: some View {
        Section {
            deviceLink(title: "Machine", target: .machine, selection: $machineSelection)
            connectionStatus(
                selected: machineSelection, activeIsReal: !model.isSimulated,
                linkState: model.state.link, reportingLive: model.state.isReportingLive)

            // Where weight comes from, *before* how the scale link is built:
            // the second question only exists if the answer to the first is
            // "its own link".
            Picker("Weight from", selection: $scaleSource) {
                ForEach(ConnectionPreferences.ScaleSource.allCases, id: \.self) { source in
                    Text(source.label).tag(source)
                }
            }
            Text(scaleSource.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            if scaleSource.opensOwnLink {
                deviceLink(title: "Scale", target: .scale, selection: $scaleSelection)
                connectionStatus(
                    selected: scaleSelection, activeIsReal: !model.isScaleSimulated,
                    linkState: model.scaleLinkState, reportingLive: model.scaleIsLive)
            }
        } header: {
            Text("Connection")
        } footer: {
            connectionFooter
        }
    }

    /// A row that pushes to the shared ``DevicePickerView`` — the
    /// same screen `FirstRunView` uses — rather than a bare mode `Picker`.
    /// Choosing a row only moves `selection`; nothing is written to
    /// ``ConnectionPreferences`` until `commitConnection()` runs, same as
    /// every other control on this screen.
    private func deviceLink(
        title: String, target: DevicePickerTarget, selection: Binding<DeviceSelection>
    ) -> some View {
        NavigationLink {
            DevicePickerView(target: target, current: selection.wrappedValue) {
                selection.wrappedValue = $0
            }
        } label: {
            HStack {
                Text(title)
                Spacer()
                Text(selection.wrappedValue.displayName)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// One status line under a device row.
    ///
    /// Reuses ``LinkStatus`` — the same mapping the dashboard's `StatusChip`
    /// reads — rather than the two-state "Connected" / "Searching
    /// for the device…" this used to show regardless of what the link was
    /// actually doing. A real link that is off, unauthorised, timed out, or
    /// simply failed to find anything all used to render identically; this is
    /// the fix for "it says nothing and stays blank."
    ///
    /// Distinguishes the *selected* mode (what will apply when you leave) from
    /// the *active* one (what the running dashboard was built with), so a
    /// pending change reads as pending.
    private func connectionStatus(
        selected: DeviceSelection,
        activeIsReal: Bool,
        linkState: LinkState,
        reportingLive: Bool
    ) -> some View {
        let status =
            activeIsReal ? LinkStatus.describing(linkState, reportingLive: reportingLive) : nil
        return HStack(spacing: Theme.Spacing.tight) {
            Circle()
                .fill(status?.tint ?? .secondary)
                .frame(width: 8, height: 8)
            Text(
                status.map { $0.reason ?? $0.word }
                    ?? "Simulator — data is invented, not measured"
            )
            .foregroundStyle(.secondary)
            if selected.isReal != activeIsReal {
                Spacer()
                Text("applies on Done")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.caption)
    }

    @ViewBuilder private var connectionFooter: some View {
        if machineSelection.isReal || (scaleSource.opensOwnLink && scaleSelection.isReal) {
            Text(
                "Tap Machine or Scale above to browse for a specific device and remember "
                    + "it — this no longer settles for whichever one answers first. Keep "
                    + "other apps (including the vendor app) disconnected, or the machine "
                    + "will not advertise.\n\n"
                    + "⚠️ On a real machine, control is live: a shot you start here starts "
                    + "on the counter. The machine still owns every safety interlock and "
                    + "ends the shot itself.")
        } else {
            Text(
                "Both links are simulated: nothing here touches a real machine or scale, "
                    + "and every number on the dashboard is invented. Tap Machine or Scale "
                    + "above to browse for real hardware when you are next to it.")
        }
    }

    private func commitConnection() {
        // Setters guard on change, so this bumps the connection generation only
        // for fields that actually moved.
        ConnectionPreferences.shared.apply(
            machineSelection, mode: \.machine, identifier: \.machinePeripheralIdentifier,
            name: \.machinePeripheralName)
        ConnectionPreferences.shared.apply(
            scaleSelection, mode: \.scale, identifier: \.scalePeripheralIdentifier,
            name: \.scalePeripheralName)
        ConnectionPreferences.shared.scaleSource = scaleSource
    }
}
