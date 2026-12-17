import ExactExtractCore
import ExactExtractStore
import ExactExtractTransport
import SwiftUI

/// Saved shot history, with export.
///
/// `docs/08`'s "my data is my data": everything here is on device, and every
/// shot can leave as CSV or JSON. A log you cannot get out of the app is not
/// really yours, so export is on the same screen as the list rather than
/// buried in settings.
struct HistoryView: View {

    let store: ShotStore?
    /// Told about deletes so they reach the other devices, and watched so a
    /// sync that brings shots in reloads the list.
    var sync: SyncCoordinator?

    @State private var summaries: [ShotSummary] = []
    @State private var loadError: String?
    @State private var detail: ShotSummary?
    @State private var showingBeans = false
    /// Runs started at the machine's M button are filed but left out of the list
    ///: the owner cleaned with them, and a clean is not a shot. Off
    /// each time History opens, so it never reads as a log of cleaning.
    @State private var showsManualRuns = false
    @State private var confirmingDeleteAll = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if store == nil {
                    ContentUnavailableView(
                        "History unavailable",
                        systemImage: "externaldrive.badge.xmark",
                        description: Text("The shot database could not be opened."))
                } else if summaries.isEmpty {
                    ContentUnavailableView(
                        "No shots yet",
                        systemImage: "clock",
                        description: Text("Shots are saved automatically when they finish."))
                } else {
                    list
                }
            }
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingBeans = true
                    } label: {
                        Label("Coffees", systemImage: "bag")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Toggle("Show M-button runs", isOn: $showsManualRuns)
                        if !summaries.isEmpty {
                            Divider()
                            Button("Delete all shots…", role: .destructive) {
                                confirmingDeleteAll = true
                            }
                        }
                    } label: {
                        Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
            }
            .task(id: ReloadKey(showsManualRuns: showsManualRuns, pulled: sync?.pulledGeneration ?? 0)) {
                await reload()
            }
            // An alert, not a confirmation dialog: on iPad the dialog became a
            // popover pinned beside the sheet, away from the menu that raised it.
            .alert("Delete all shots?", isPresented: $confirmingDeleteAll) {
                Button("Delete all shots", role: .destructive) {
                    Task { await deleteAll() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(Self.deleteAllWarning)
            }
            .sheet(item: $detail) { summary in
                // Reload on change so the row picks up a new coffee, dose or
                // score without the user having to leave and come back.
                ShotDetailView(summary: summary, store: store) {
                    Task { await reload() }
                }
            }
            .sheet(isPresented: $showingBeans) {
                BeanLibraryView(store: store)
            }
        }
    }

    private var list: some View {
        List {
            if let loadError {
                Text(loadError).font(.caption).foregroundStyle(.red)
            }
            // Grouped by day rather than one flat list: the
            // timestamp used to be the only thing telling two shots apart, and
            // a day header does more of that work for free than a smarter row
            // ever could.
            ForEach(groupedSummaries, id: \.day) { group in
                Section(dayLabel(group.day)) {
                    ForEach(group.shots) { summary in
                        Button {
                            detail = summary
                        } label: {
                            ShotRow(summary: summary, store: store)
                        }
                        .buttonStyle(.plain)
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { group.shots[$0].id }
                        Task { await delete(ids: ids) }
                    }
                }
            }
        }
    }

    /// Shots bucketed by calendar day, most recent day and most recent shot
    /// within it first.
    private var groupedSummaries: [(day: Date, shots: [ShotSummary])] {
        let calendar = Calendar.current
        let byDay = Dictionary(grouping: summaries) { calendar.startOfDay(for: $0.startedAt) }
        // Map each (day, shots) pair straight from the grouping — no `byDay[day]!`
        // round-trip through the subscript — then order days newest-first.
        return byDay
            .map { (day: $0.key, shots: $0.value.sorted { $0.startedAt > $1.startedAt }) }
            .sorted { $0.day > $1.day }
    }

    private func dayLabel(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }

    private func reload() async {
        guard let store else { return }
        do {
            summaries = try await store.summaries(includeManualRuns: showsManualRuns)
        } catch {
            loadError = String(describing: error)
        }
    }

    private func delete(ids: [Int64]) async {
        guard let store else { return }
        for id in ids {
            try? await store.delete(id: id)
        }
        await reload()
        sync?.requestSync()
    }

    /// The owner's call: say plainly that this reaches every synced
    /// device, because a delete syncs like any other change.
    static let deleteAllWarning =
        "This deletes shot history on this device and on every device that syncs "
        + "with it. Your coffees are kept. It can't be undone."

    private func deleteAll() async {
        guard let store else { return }
        do {
            try await store.deleteAll()
        } catch {
            loadError = String(describing: error)
        }
        await reload()
        sync?.requestSync()
    }

    private struct ReloadKey: Equatable {
        var showsManualRuns: Bool
        var pulled: Int
    }
}

private struct ShotRow: View {
    let summary: ShotSummary
    let store: ShotStore?

    @State private var exported: ExportedFile?

    /// Loaded lazily, per row, for ``ShotSparkline``. The summary
    /// carries only a sample *count* — rendering the shape needs the series
    /// itself, and a history screen showing a hundred rows should not pull a
    /// hundred shots' worth of samples up front, so each row fetches its own
    /// only once it is actually on screen.
    @State private var samples: [ShotSample] = []

    var body: some View {
        HStack(spacing: 12) {
            ShotSparkline(samples: samples)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    // The date now lives in the day's section header, so the
                    // row only needs the time — which leaves room for the
                    // bean name right next to it (the shot-chart work: the app records a
                    // bean and a rating for every shot and was showing
                    // neither with any prominence).
                    Text(summary.startedAt.formatted(date: .omitted, time: .shortened))
                        .font(.subheadline.weight(.medium))
                    if let bean = summary.beanName {
                        Text(bean)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(1)
                    }
                    if summary.isManualRun {
                        Text("M button")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    Spacer(minLength: 0)
                    if let score = summary.ratingOverall {
                        RatingBadge(score: score)
                    }
                }

                // Plain text with separators rather than a row of `Label`s.
                // Four SF Symbols cost ~80pt of a 393pt row, which is what
                // pushed the measurements into truncating to "3…" apiece once
                // real data was in the list.
                Text(measurements)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if let dose = summary.dose {
                    Label(String(format: "%.1f g dose", dose), systemImage: "arrow.down.to.line")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            // One composed announcement for the row's text instead of
            // VoiceOver stepping through the time, bean, measurements, dose
            // and rating as four separate stops.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)

            Spacer(minLength: 0)

            Menu {
                Button("Export CSV") { Task { await export(.csv) } }
                Button("Export JSON") { Task { await export(.json) } }
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Export shot")
        }
        .task(id: summary.id) {
            guard let store else { return }
            samples = (try? await store.samples(forShot: summary.id)) ?? []
        }
        .sheet(item: $exported) { file in
            ShareSheet(url: file.url)
        }
    }

    private var accessibilitySummary: String {
        var parts = [summary.startedAt.formatted(date: .abbreviated, time: .shortened)]
        if summary.isManualRun { parts.append("M-button run") }
        if let bean = summary.beanName { parts.append(bean) }
        parts.append(measurements)
        if let dose = summary.dose { parts.append(String(format: "%.1f gram dose", dose)) }
        if let score = summary.ratingOverall {
            parts.append("rated \(score) of 5")
        } else {
            parts.append("not yet rated")
        }
        return parts.joined(separator: ", ")
    }

    /// The machine's and the scale's numbers on one line.
    ///
    /// Both weights, never one: when they disagree that is a fact about the
    /// shot rather than an error to smooth away. The scale's is
    /// suffixed rather than icon-coded because at this size an icon is the
    /// first thing to become ambiguous.
    private var measurements: String {
        var parts: [String] = []
        // Wall-clock — the only clock every shot has, since the extraction
        // clock needs a scale.
        if let duration = summary.wallClockDuration {
            parts.append(String(format: "%.1fs", duration))
        }
        if let weight = summary.finalWeight {
            parts.append(String(format: "%.1fg", weight))
        }
        if let scaleWeight = summary.finalScaleWeight {
            parts.append(String(format: "%.1fg scale", scaleWeight))
        }
        if let peak = summary.peakPressure {
            parts.append(String(format: "%.1f bar", peak))
        }
        // Folded in here rather than sharing a line with the labels: it is the
        // least interesting number on the row, and leaving it below was
        // truncating the dose and the score to make room for it.
        parts.append("\(summary.sampleCount) samples")
        return parts.joined(separator: "  ·  ")
    }

    private enum Format { case csv, json }

    private func export(_ format: Format) async {
        guard let store, let shot = try? await store.shot(id: summary.id) else { return }
        let stamp = summary.startedAt.formatted(.iso8601.year().month().day())
        let name = "shot-\(stamp)-\(summary.id)"
        do {
            let url: URL
            switch format {
            case .csv:
                url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(name).csv")
                try Data(ShotExport.csv(shot).utf8).write(to: url)
            case .json:
                url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(name).json")
                try ShotExport.json(shot).write(to: url)
            }
            exported = ExportedFile(url: url)
        } catch {
            // Nothing to show the user beyond the share sheet not appearing;
            // an export failure is not worth an alert that interrupts them.
        }
    }
}

// `ExportedFile` and `ShareSheet` moved to `ShareSheet.swift` when the curve
// editor needed the same two types.

/// The overall score, small enough for a history row.
///
/// Decorative only — ``ShotRow``'s composed accessibility label already says
/// "rated N of 5" or "not yet rated", so this carries no accessibility
/// content of its own.
private struct RatingBadge: View {
    let score: Int

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "star.fill")
                .font(.caption2)
            Text("\(score)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .foregroundStyle(.yellow)
        .accessibilityHidden(true)
    }
}
