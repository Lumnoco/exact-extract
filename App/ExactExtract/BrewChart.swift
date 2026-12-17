import Charts
import ExactExtractCore
import ExactExtractStore
import SwiftUI

/// The shot to compare against: the armed preset's latest filed shot.
///
/// Before shot 1 that is yesterday's last shot; while shot 2 runs it is this
/// morning's shot 1, because starting shot 2 is what filed it. The owner reads
/// the two side by side to decide whether to move the grind, so it is drawn
/// behind the live trace rather than kept in History.
struct ComparisonShot: Equatable {
    struct Point: Identifiable, Equatable {
        let id: Int
        let time: Double
        let value: Double
    }

    let startedAt: Date
    let pressure: [Point]
    /// Grams.
    let weight: [Point]
    /// Flow into the cup, g/s, derived from ``weight`` the way the live line is.
    let cupFlow: [Point]
    let duration: Double?
    let yield: Double?

    init(_ shot: RecordedShot) {
        startedAt = shot.startedAt
        pressure = shot.samples.enumerated().map {
            Point(id: $0.offset, time: $0.element.time, value: $0.element.pressure)
        }
        // The Bookoo's trace when there is one, the machine's weight when not:
        // the same preference as the live chart and ``RecordedShot/finalScaleWeight``.
        weight =
            shot.scaleSamples.isEmpty
            ? shot.samples.enumerated().map {
                Point(id: $0.offset, time: $0.element.time, value: $0.element.weight)
            }
            : shot.scaleSamples.enumerated().map {
                Point(id: $0.offset, time: $0.element.time, value: $0.element.weight)
            }
        cupFlow = RateOfChange.rates(weight.map { (time: $0.time, value: $0.value) })
            .enumerated().map { Point(id: $0.offset, time: $0.element.time, value: $0.element.rate) }
        duration = shot.wallClockDuration
        yield = shot.finalScaleWeight ?? shot.finalWeight
    }

    /// "Yesterday", "This morning" or a date: what the grey line is.
    func label(now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(startedAt, inSameDayAs: now) {
            return "Earlier today, " + startedAt.formatted(date: .omitted, time: .shortened)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(startedAt, inSameDayAs: yesterday)
        {
            return "Yesterday, " + startedAt.formatted(date: .omitted, time: .shortened)
        }
        return startedAt.formatted(date: .abbreviated, time: .omitted)
    }
}

/// The profile's target, with the shot drawn over it.
///
/// Always on screen. Before a shot it is the answer to "what will this profile
/// do": the target pressure and flow, with each step shaded. During and after
/// a shot the actual trace draws over the same target, which is how the owner
/// judges whether to move the grinder. The previous shot on this profile is
/// behind a toggle (owner, 2026-09-27), off by default.
///
/// Colours and series follow Decent's Insight skin (`research/de1app/de1plus/
/// skins/Insight/skin.tcl`): pressure green, flow blue, the flow into the cup
/// brown, each with a paler `_goal` colour for the target line, and its `_god`
/// colours for the reference shot, which is what the previous-shot toggle is.
/// As there, the three rates share one axis so they read against each other,
/// and the running weight is the big number above the chart, not a line.
/// Brew temperature is a thin red line on its own axis, on the right.
/// What the stage timeline under the chart needs beyond the plan.
struct StageTimeline: Equatable {
    /// Seconds into a running shot, or nil before and after one.
    var runningAt: Double?
    /// When the weight or volume target ended this profile's last shot.
    var expectedEnd: Double?
    /// "Stops at 36 g".
    var stopLabel: String?

    /// A stage running out does not end the shot: the weight or volume
    /// target does. A shot whose target the machine cannot see runs on past
    /// its last stage (a research note that is not in the public release).
    static func stopLabel(_ target: ProfileRecord.Target) -> String {
        switch target {
        case .weight(let grams): "Stops at \(grams) g"
        case .volume(let millilitres): "Stops at \(millilitres) ml pumped"
        }
    }
}

struct BrewChart<Footer: View>: View {
    let samples: [PlottedSample]
    let scaleSamples: [PlottedScaleSample]
    let plan: CurvePlan
    /// False for a manual run from the machine's M button: the profile's
    /// target does not apply to it (owner).
    let showsTarget: Bool
    let comparison: ComparisonShot?
    @Binding var showsComparison: Bool
    let ceiling: Double
    let elapsed: Double?
    let showsClamp: Bool
    /// The stage timeline under the chart; nil leaves it out.
    var stages: StageTimeline? = nil
    @ViewBuilder let footer: () -> Footer

    /// The plot area, so the timeline under the chart lines up with its axis.
    @State private var plotFrame: CGRect = .zero


    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            chart
            if let stages, showsTarget, !plan.isEmpty {
                StageRibbon(
                    plan: plan, runningAt: stages.runningAt, expectedEnd: stages.expectedEnd,
                    domain: timeDomain, plotMinX: plotFrame.minX, plotWidth: plotFrame.width)
            }
            HStack {
                // One line at any width. A phone cannot fit the whole
                // key, and squeezed, it wrapped a letter at a time and took the
                // chart's height; there it scrolls sideways instead.
                ViewThatFits(in: .horizontal) {
                    legend
                    ScrollView(.horizontal, showsIndicators: false) { legend }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer()
        }
        .card(padding: Theme.Spacing.page, radius: Theme.Radius.panel)
    }

    /// The plan plus 10 s, because a weight shot holds its last stage until the
    /// cup is full, then wide enough for the comparison and the shot so far.
    /// Without a target, a minute: an axis that grows as the shot does makes
    /// the early seconds jump around.
    private var timeDomain: ClosedRange<Double> {
        let shown = showsComparison ? comparison?.duration ?? 0 : 0
        let planned = showsTarget && !plan.isEmpty ? plan.stagesEnd + 10 : 60
        let ends = [planned, shown, (elapsed ?? 0) + 5]
        return 0...(ends.max() ?? 60)
    }

    private var chart: some View {
        Chart {
            // Each stage tinted by what it holds, green for pressure and blue
            // for flow, to match its block in the timeline below.
            ForEach(showsTarget ? plan.stageSegments : []) { segment in
                RectangleMark(
                    xStart: .value("Start", segment.start), xEnd: .value("End", segment.end),
                    yStart: .value("Floor", 0), yEnd: .value("Top", ceiling))
                .foregroundStyle((segment.pressure != nil ? Color.green : .blue).opacity(0.05))
            }
            // Where the weight or volume target ended the last shot: what lies
            // beyond it is faded, because it rarely runs.
            if showsTarget, let stages, stages.runningAt == nil, let end = stages.expectedEnd,
                end < timeDomain.upperBound
            {
                RectangleMark(
                    xStart: .value("Stop", end), xEnd: .value("End", timeDomain.upperBound),
                    yStart: .value("Floor", 0), yEnd: .value("Top", ceiling))
                .foregroundStyle(Theme.cardBackground.opacity(0.6))
                RuleMark(x: .value("Stop", end))
                    .foregroundStyle(Color.primary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .annotation(position: .trailing, alignment: .topLeading, spacing: Theme.Spacing.tight) {
                        VStack(alignment: .leading, spacing: 0) {
                            if let label = stages.stopLabel {
                                Text(label).font(.caption.weight(.semibold))
                            }
                            Text(String(format: "%.0f s last time", end))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
            }
            if showsTarget {
                target(plan.lineGroups { $0.pressure }, name: "target-pressure", color: .green)
                // A pressure step's flow is a limit of 0 (none), not a target
                // of 0: drawn, it reads as "no flow" along the axis.
                target(
                    plan.lineGroups { $0.flow.flatMap { $0 > 0 ? $0 : nil } }, name: "target-flow",
                    color: .blue)
            }
            if showsComparison, let comparison {
                ForEach(comparison.pressure) { point in
                    LineMark(
                        x: .value("Time", point.time), y: .value("Pressure", point.value),
                        series: .value("Series", "last-pressure"))
                    .foregroundStyle(Color.gray.opacity(0.6))
                }
                ForEach(comparison.cupFlow) { point in
                    LineMark(
                        x: .value("Time", point.time), y: .value("In the cup", point.value),
                        series: .value("Series", "last-cup-flow"))
                    .foregroundStyle(Color.gray.opacity(0.4))
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [2, 3]))
                }
            }
            ShotTraces(
                samples: samples.map(\.sample),
                weights: scaleSamples.map { (time: $0.time, value: $0.weight) },
                ceiling: ceiling)
            // Where the shot is now: a line, not a box of numbers, which jitter
            // and repeat the tiles below (owner).
            if let now = stages?.runningAt {
                RuleMark(x: .value("Now", now))
                    .foregroundStyle(Color.primary.opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
            }
            if showsClamp {
                RuleMark(y: .value("Clamp", LitaTelemetry.clampCeiling))
                    .foregroundStyle(Theme.Role.uncertain)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .chartXScale(domain: timeDomain)
        .chartYScale(domain: 0...ceiling)
        .temperatureAxis(ceiling: ceiling)
        .chartXAxisLabel("seconds")
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear
                    .onAppear { plotFrame = proxy.plotFrame.map { geometry[$0] } ?? .zero }
                    .onChange(of: proxy.plotFrame.map { geometry[$0] } ?? .zero) { _, frame in
                        plotFrame = frame
                    }
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// One target series, broken where the plan has no value (a flow step has
    /// no pressure target), dashed so it never reads as a measurement.
    @ChartContentBuilder
    private func target(_ groups: [[CurvePlanPoint]], name: String, color: Color) -> some ChartContent {
        ForEach(Array(groups.enumerated()), id: \.offset) { group in
            ForEach(group.element) { point in
                LineMark(
                    x: .value("Time", point.time), y: .value("Target", point.value),
                    series: .value("Series", "\(name)-\(group.offset)"))
                .foregroundStyle(color.opacity(0.5))
                .lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 4]))
            }
        }
    }

    private var legend: some View {
        HStack(spacing: Theme.Spacing.page) {
            if showsTarget {
                swatch(.green.opacity(0.5), "Target pressure", dashed: true)
                swatch(.blue.opacity(0.5), "Target flow", dashed: true)
            }
            if !samples.isEmpty { ShotChartLegend() }
            if showsComparison, let comparison { swatch(.gray, comparison.label()) }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func swatch(_ color: Color, _ label: String, dashed: Bool = false) -> some View {
        HStack(spacing: Theme.Spacing.tight) {
            Capsule()
                .stroke(color, style: StrokeStyle(lineWidth: 3, dash: dashed ? [4, 3] : []))
                .frame(width: 14, height: 3)
            Text(label)
        }
    }
}

/// The derived lines every shot chart draws, and the running readouts show,
/// so a tile and its line never disagree.
enum ChartSeries {

    /// Pump flow, mL/s: the pumped-volume counter's rise over 2 s. Register 18,
    /// the machine's own flow, is whole mL/s and near-flat at espresso flows
    ///; it is used only when no volume was reported.
    static func pumpFlow(_ samples: [ShotSample]) -> [RateOfChange.Point] {
        let volume = samples.compactMap { sample in
            sample.pumpedVolumeMl.map { (time: sample.time, value: $0) }
        }
        guard volume.isEmpty else { return RateOfChange.rates(volume) }
        return samples.map { RateOfChange.Point(time: $0.time, rate: $0.flow) }
    }

    /// The latest pump flow, mL/s, for a live reading: the last point of
    /// ``pumpFlow(_:)``, so free run and the dashboard tile agree.
    static func latestPumpFlow(_ samples: [ShotSample]) -> Double? {
        pumpFlow(samples).last?.rate
    }

    /// Flow into the cup, g/s: the weight's rise over 2 s, from whichever scale
    /// recorded it.
    static func cupFlow(_ weights: [(time: Double, value: Double)]) -> [RateOfChange.Point] {
        RateOfChange.rates(weights)
    }

    /// The brew temperature the right-hand axis spans, °C.
    static let temperatureRange: ClosedRange<Double> = 85...100

    /// Brew temperature placed on the rate axis, which runs 0 to `ceiling`.
    static func plotted(temperature: Double, ceiling: Double) -> Double {
        let fraction =
            (temperature - temperatureRange.lowerBound)
            / (temperatureRange.upperBound - temperatureRange.lowerBound)
        return min(max(fraction, 0), 1) * ceiling
    }

    static func temperature(plotted y: Double, ceiling: Double) -> Double {
        temperatureRange.lowerBound
            + y / ceiling * (temperatureRange.upperBound - temperatureRange.lowerBound)
    }
}

/// A shot's measured lines, drawn the same way on every chart, in
/// Decent's Insight colours: pressure green, pump flow blue and the flow into
/// the cup brown, sharing one axis so they read against each other, and brew
/// temperature thin and red on the right-hand °C axis (``temperatureAxis``).
struct ShotTraces: ChartContent {
    let samples: [ShotSample]
    /// Weight over time, from whichever scale recorded it.
    let weights: [(time: Double, value: Double)]
    let ceiling: Double

    var body: some ChartContent {
        ForEach(Array(samples.filter { $0.brewTemperature > 0 }.enumerated()), id: \.offset) { item in
            LineMark(
                x: .value("Time", item.element.time),
                y: .value(
                    "Brew temperature",
                    ChartSeries.plotted(temperature: item.element.brewTemperature, ceiling: ceiling)),
                series: .value("Series", "temperature"))
            .foregroundStyle(Color.red.opacity(0.7))
            .lineStyle(StrokeStyle(lineWidth: 1))
        }
        ForEach(Array(samples.enumerated()), id: \.offset) { item in
            LineMark(
                x: .value("Time", item.element.time), y: .value("Pressure", item.element.pressure),
                series: .value("Series", "pressure"))
            .foregroundStyle(Color.green)
            .lineStyle(StrokeStyle(lineWidth: 3))
        }
        ForEach(Array(ChartSeries.pumpFlow(samples).enumerated()), id: \.offset) { item in
            LineMark(
                x: .value("Time", item.element.time), y: .value("Pump flow", item.element.rate),
                series: .value("Series", "pump-flow"))
            .foregroundStyle(Color.blue)
            .lineStyle(StrokeStyle(lineWidth: 2))
        }
        ForEach(Array(ChartSeries.cupFlow(weights).enumerated()), id: \.offset) { item in
            LineMark(
                x: .value("Time", item.element.time), y: .value("In the cup", item.element.rate),
                series: .value("Series", "cup-flow"))
            .foregroundStyle(Color.brown)
            .lineStyle(StrokeStyle(lineWidth: 2))
        }
    }
}

extension View {
    /// The rate axis on the left, and brew temperature in °C on the right,
    /// for a chart drawing ``ShotTraces`` over `0...ceiling`.
    func temperatureAxis(ceiling: Double) -> some View {
        chartYAxis {
            AxisMarks(position: .leading)
            AxisMarks(
                position: .trailing,
                values: stride(from: 85.0, through: 100, by: 5).map {
                    ChartSeries.plotted(temperature: $0, ceiling: ceiling)
                }
            ) { value in
                AxisTick()
                AxisValueLabel {
                    if let y = value.as(Double.self) {
                        Text("\(Int(ChartSeries.temperature(plotted: y, ceiling: ceiling).rounded()))°")
                            .foregroundStyle(Color.red.opacity(0.8))
                    }
                }
            }
        }
    }
}

/// The key for ``ShotTraces``.
struct ShotChartLegend: View {
    /// Where the cup's weight came from, when that is worth saying.
    var cupFlowSource: String? = nil

    var body: some View {
        HStack(spacing: Theme.Spacing.page) {
            swatch(.green, "Pressure (bar)")
            swatch(.blue, "Pump flow (ml/s)")
            swatch(.brown, "In the cup (g/s" + (cupFlowSource.map { ", \($0)" } ?? "") + ")")
            swatch(.red.opacity(0.7), "Brew temp (°C, right)")
        }
    }

    private func swatch(_ color: Color, _ label: String) -> some View {
        HStack(spacing: Theme.Spacing.tight) {
            Capsule().fill(color).frame(width: 14, height: 3)
            Text(label)
        }
    }
}
