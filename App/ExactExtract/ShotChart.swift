import Charts
import ExactExtractCore
import ExactExtractStore
import ExactExtractTransport
import SwiftUI

/// A chart over a **recorded** shot's samples, drawing the same
/// lines as the live chart (``ShotTraces``), so a shot reads the same
/// in History as it did while it ran.
///
/// Its axis is sized to the shot rather than fixed: it must render *any* saved
/// shot, and never narrower than the dashboard's 0...12, so an ordinary shot
/// still looks like the one on the dashboard.
struct ShotChart: View {

    let shot: RecordedShot

    /// The scale is the one peripheral verified against real hardware
    /// (`docs/11` §3), so its weight is used whenever one was
    /// recording. The machine's relayed weight is the fallback for shots
    /// pulled with no scale connected.
    private var weightIsFromScale: Bool { !shot.scaleSamples.isEmpty }

    private var weights: [(time: Double, value: Double)] {
        weightIsFromScale
            ? shot.scaleSamples.map { (time: $0.time, value: $0.weight) }
            : shot.samples.map { (time: $0.time, value: $0.weight) }
    }

    private var ceiling: Double {
        let peaks: [Double] = [
            shot.samples.map(\.pressure).max() ?? 0,
            ChartSeries.pumpFlow(shot.samples).map(\.rate).max() ?? 0,
            ChartSeries.cupFlow(weights).map(\.rate).max() ?? 0,
        ]
        return max(12, (peaks.max() ?? 12) * 1.15)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            if shot.samples.isEmpty {
                Text("No samples were recorded for this shot.")
                    .provenanceNote()
            } else {
                Chart {
                    ShotTraces(samples: shot.samples, weights: weights, ceiling: ceiling)
                }
                .chartYScale(domain: 0...ceiling)
                .temperatureAxis(ceiling: ceiling)
                .chartXAxisLabel("seconds")
                .frame(height: 200)

                ShotChartLegend(cupFlowSource: weightIsFromScale ? nil : "machine's weight")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        // One element for VoiceOver rather than a wall of unlabelled line
        // marks: Swift Charts does not give individual LineMarks meaningful
        // spoken content on their own, so without this the chart would be
        // either silent or read as noise.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilitySummary))
    }

    private var accessibilitySummary: String {
        guard !shot.samples.isEmpty else {
            return "Shot chart. No samples were recorded for this shot."
        }
        var parts = ["Shot chart of pressure, pump flow, flow into the cup and brew temperature over time."]
        if let duration = shot.wallClockDuration {
            parts.append(String(format: "%.0f seconds.", duration))
        }
        if let peak = shot.peakPressure {
            parts.append(String(format: "Peak pressure %.1f bar.", peak))
        }
        if let yield = shot.finalScaleWeight ?? shot.finalWeight {
            parts.append(
                String(
                    format: "Finished at %.1f grams, by the %@.", yield,
                    weightIsFromScale ? "scale" : "machine"))
        }
        return parts.joined(separator: " ")
    }
}

/// A minimal pressure trace for a history row.
///
/// Every history row currently reads `30.0s · 55.1g · 42.1g scale · 9.0 bar ·
/// 300 samples` — shots are told apart only by their timestamp, when the
/// actual distinguishing feature of a shot is its *shape*: a fast declining
/// pull looks nothing like a long flat hold, and neither looks like one with
/// a pre-infusion shoulder. This draws just that shape, small enough for a
/// list row.
///
/// Pressure only, not the full three-series ``ShotChart``: at 28pt tall, axes
/// and a legend do not survive, and a second or third line would only make
/// the one shape that does render harder to read. It is marked hidden from
/// VoiceOver on purpose — ``HistoryView``'s row already speaks the numbers
/// this shape stands in for, and an unlabelled line chart has nothing useful
/// to add to that announcement.
struct ShotSparkline: View {

    let samples: [ShotSample]

    private var peak: Double { samples.map(\.pressure).max() ?? 0 }

    var body: some View {
        Group {
            if samples.count < 2 {
                Rectangle().fill(.clear)
            } else {
                Chart {
                    ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                        LineMark(
                            x: .value("Time", sample.time),
                            y: .value("Pressure", sample.pressure)
                        )
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.catmullRom)
                    }
                }
                .foregroundStyle(.blue)
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartLegend(.hidden)
                .chartYScale(domain: 0...max(12, peak * 1.15))
            }
        }
        .frame(width: 60, height: 28)
        .accessibilityHidden(true)
    }
}
