import Charts
import ExactExtractCore
import SwiftUI

struct LiveShotChartCard: View {
    let model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            HStack {
                Text("This shot")
                    .font(.subheadline.weight(.medium))
                Spacer()
                // Only when there is a trace to clear and nothing running.
                // Reset archives the extraction and then clears it
                // (``DashboardModel/clearShotView()``).
                if model.canClearShotView {
                    Button("Reset") {
                        Task { await model.clearShotView() }
                    }
                    .font(.subheadline)
                    .accessibilityHint("Clears this shot from the dashboard. It stays in history.")
                }
            }
            Chart {
                // The same lines as the landscape chart. The weight is
                // plotted against the scale's own timer, which
                // `tareAndStartTimer` puts on the shot's zero when a
                // stop-at-weight is armed; otherwise the clocks are independent.
                ShotTraces(
                    samples: model.samples.map(\.sample),
                    weights: model.scaleSamples.map { (time: $0.time, value: $0.weight) },
                    ceiling: model.chartCeiling)
            }
            .chartYScale(domain: 0...model.chartCeiling)
            .temperatureAxis(ceiling: model.chartCeiling)
            .chartXAxisLabel("seconds")
            // The phone's plot height.
            .frame(height: 180)
            ShotChartLegend()
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .card(padding: Theme.Spacing.page, radius: Theme.Radius.panel)
    }
}
