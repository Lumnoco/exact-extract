import SwiftUI

struct ShotClockCard: View {
    let model: DashboardModel
    @State private var showingTimerProvenance = false

    /// Scaled with Dynamic Type, so the clock grows with the labels around it.
    /// A fixed size left the one figure being watched smaller than its own
    /// card's text at accessibility sizes.
    @ScaledMetric(relativeTo: .largeTitle) private var timerSize: CGFloat = 56

    private var isRunning: Bool { model.state.shot.isRunning }

    var body: some View {
        VStack(spacing: Theme.Spacing.tight) {
            HStack(spacing: Theme.Spacing.snug) {
                Text(shotPhaseLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isRunning ? Theme.Role.live : .secondary)
                // Provenance sits behind an affordance rather than under the
                // number, to save vertical room above the fold. It is still one
                // tap away, and still in the timer's accessibility label below.
                Button {
                    showingTimerProvenance = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Where the shot time comes from")
                .popover(isPresented: $showingTimerProvenance) {
                    Text("Seconds, as reported by the machine. Not measured by this app.")
                        .font(.footnote)
                        .padding()
                        .presentationCompactAdaptation(.popover)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.tight) {
                Text(elapsedText)
                    .font(.system(size: min(timerSize, 96), weight: .light, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .contentTransition(.numericText())
                // The unit, because this is the one figure read at a glance.
                // Suppressed when there is no value for it to qualify.
                if elapsedText != "—" {
                    Text("s")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Shot time, as reported by the machine")
            .accessibilityValue(
                model.displayedElapsed.map {
                    String(format: "%.1f seconds", $0)
                } ?? "no shot running")
        }
        .frame(maxWidth: .infinity)
        .card(padding: Theme.Spacing.card, radius: Theme.Radius.panel)
    }

    /// What the shot card calls the current state. `PAUSED`, not
    /// ended: the extraction's totals are still accumulating and starting again
    /// continues it. The segment count is shown because the chart's axis is
    /// continuous across a pause, so a two-segment extraction would otherwise
    /// look like a one-segment one.
    private var shotPhaseLabel: String {
        if isRunning {
            return model.extractionSegments > 1
                ? "SHOT RUNNING · SEGMENT \(model.extractionSegments)" : "SHOT RUNNING"
        }
        // `PAUSED`: the operator interrupted this shot and a press would resume
        // it. `SHOT ENDED`: it finished, which profiled shots do by themselves
        //.
        if model.isExtractionComplete {
            return model.extractionSegments > 1
                ? "SHOT ENDED · \(model.extractionSegments) SEGMENTS" : "SHOT ENDED"
        }
        guard model.isExtractionPaused else { return "IDLE" }
        return model.extractionSegments > 1
            ? "PAUSED · \(model.extractionSegments) SEGMENTS" : "PAUSED"
    }

    /// One source, ``DashboardModel/displayedElapsed``. A stopped
    /// shot keeps its final time rather than blanking: an emptied timer reads
    /// as the shot having been erased, and the trace is still on the chart.
    private var elapsedText: String {
        model.displayedElapsed.map { String(format: "%.1f", $0) } ?? "—"
    }
}
