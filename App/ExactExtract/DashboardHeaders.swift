import SwiftUI

struct DashboardHeader: View {
    let model: DashboardModel
    let showProfiles: () -> Void
    let showHistory: () -> Void
    let showSettings: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: Theme.Spacing.snug) {
                Text("Exact Extract")
                    .font(.title2.weight(.semibold))
                StatusChip(status: .machine(model), device: "Machine")
            }
            Spacer()
            Button {
                showProfiles()
            } label: {
                Image(systemName: "list.bullet.rectangle")
            }
            // Reachable from the dashboard rather than tucked behind control:
            // authoring a profile sends nothing and needs no safety gate, and
            // its curve pane is where a refused curve is explained.
            .accessibilityLabel("Profiles")
            Button {
                showHistory()
            } label: {
                Image(systemName: "clock.arrow.circlepath")
            }
            .accessibilityLabel("Shot history")
            Button {
                showSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("Settings")
            if model.isSimulated {
                // Loud on purpose. Every number on this screen is invented, and
                // a screenshot of it must never be mistaken for hardware.
                SimulatedBadge()
            }
        }
    }
}

/// The landscape header: the two links as status lights and the
/// boiler temperatures as plain text on the left, the machine's actions on the
/// right. Nothing that only reports is drawn like a button. The app's name,
/// History and Settings live in the profile sidebar.
struct LandscapeHeader: View {
    let model: DashboardModel
    let library: ProfileLibrary
    /// One row on a landscape phone: Clean, Hot water and Free run
    /// are icons there, because their words do not fit beside the readings.
    var compact = false
    @State private var showingHotWater = false
    @State private var showingClean = false

    var body: some View {
        HStack(alignment: .center, spacing: compact ? Theme.Spacing.small : Theme.Spacing.card) {
            StatusChip(status: .machine(model), device: "Machine", compact: compact)
            StatusChip(status: .scale(model), device: "Scale", compact: compact)
            Divider().frame(height: 16)
            // Unlabelled where the labelled pair does not fit (an iPhone 17
            // Pro): brew sits near 93°, steam well above 100°.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Spacing.card) { temperatures(labelled: true) }
                HStack(spacing: Theme.Spacing.small) { temperatures(labelled: false) }
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            // The Bookoo's own tare, not the machine's, which does nothing
            //.
            Button("Tare") { Task { await model.tareScale() } }
                .buttonStyle(.bordered)
                .controlSize(compact ? .small : .regular)
                .disabled(!model.canTareScale || model.scaleLinkState != .ready)
            // One Clean, replacing Backflush (owner), in a popover like
            // Hot water: its settings and the hold that starts it.
            if model.isCleanRunning {
                Button("Stop clean") {
                    Task { await model.stopClean() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(compact ? .small : .regular)
                .onAppear { showingClean = false }
            } else {
                Button("Clean", systemImage: "sparkles") { showingClean = true }
                    .labelStyle(HeaderLabelStyle(compact: compact))
                    .buttonStyle(.bordered)
                    .controlSize(compact ? .small : .regular)
                    .disabled(model.state.shot.isRunning)
                    .popover(isPresented: $showingClean) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                            CleanControls(model: model)
                            Text("Blank basket in. Hold to start. Tap again, or STOP, to stop.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(Theme.Spacing.page)
                        .frame(width: 320)
                        // A phone would otherwise make it a full sheet.
                        .presentationCompactAdaptation(.popover)
                    }
            }
            // Hot water had no landscape home (owner). Held to start
            // like Start, in a popover because the hold button is too tall for
            // this row; while it runs, this button is the tap to stop.
            if model.isHotWaterRunning {
                Button("Stop hot water") {
                    Task { await model.stopHotWater() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.teal)
                .controlSize(compact ? .small : .regular)
                // Starting from the popover removed its anchor, which closed it;
                // without this it would reopen when the hot water stops.
                .onAppear { showingHotWater = false }
            } else {
                Button("Hot water", systemImage: "drop") { showingHotWater = true }
                    .labelStyle(HeaderLabelStyle(compact: compact))
                    .buttonStyle(.bordered)
                    .controlSize(compact ? .small : .regular)
                    .disabled(model.state.shot.isRunning)
                    .popover(isPresented: $showingHotWater) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                            HotWaterButton(model: model)
                            Text("Hold to start. Tap again, or STOP, to stop.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(Theme.Spacing.page)
                        .frame(width: 300)
                        .presentationCompactAdaptation(.popover)
                    }
            }
            FreeRunButton(model: model, library: library)
                .labelStyle(HeaderLabelStyle(compact: compact))
                .controlSize(compact ? .small : .regular)
            if model.isSimulated { SimulatedBadge() }
        }
    }

    // No water-tank reading: the machine has no level sensor, only
    // have-water / need-water (owner).
    @ViewBuilder
    private func temperatures(labelled: Bool) -> some View {
        temperature(labelled ? "Brew" : nil, model.state.telemetry?.brewTemperature, "%.1f°")
        temperature(labelled ? "Steam" : nil, model.state.telemetry?.steamTemperature, "%.0f°")
    }

    /// Plain text, not a chip: it reports, so it must not look pressable
    ///.
    private func temperature(_ label: String?, _ value: Double?, _ format: String) -> some View {
        Text([label, value.map { String(format: format, $0) } ?? "—"].compactMap { $0 }.joined(separator: " "))
            .font((compact ? Font.caption : .subheadline).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
    }
}

extension LinkStatus {
    @MainActor
    static func machine(_ model: DashboardModel) -> LinkStatus {
        LinkStatus.describing(
            model.state.link, reportingLive: model.state.isReportingLive,
            silentWord: "No reports")
    }

    /// The scale's status, as its own chip.
    ///
    /// "Connected, silent" survives the move from dot to chip and gets its own
    /// word and its own symbol: it is exactly the condition an armed
    /// stop-at-weight cannot survive, and it was previously separated from
    /// "Live" by nothing but green against yellow.
    @MainActor
    static func scale(_ model: DashboardModel) -> LinkStatus {
        LinkStatus.describing(
            model.scaleLinkState, reportingLive: model.scaleIsLive, silentWord: "Silent")
    }
}

/// Icon only in a landscape phone's header row; the title alone
/// everywhere else, with no icon beside it.
private struct HeaderLabelStyle: LabelStyle {
    let compact: Bool

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if compact {
            Label(configuration).labelStyle(.iconOnly)
        } else {
            Label(configuration).labelStyle(.titleOnly)
        }
    }
}
