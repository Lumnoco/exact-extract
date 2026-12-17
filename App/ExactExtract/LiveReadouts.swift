import ExactExtractStore
import SwiftUI

// MARK: Running

/// While a shot runs, the lower card is its live numbers, large (owner,
/// ): pressure against the stage's target, pump flow, flow into the
/// cup, and brew temperature, in one row. Which stage is running and
/// its time left are in the timeline under the chart. The flows are the
/// chart's own lines' latest values (``ChartSeries``), so a tile and its line
/// never disagree.
struct LiveReadouts: View {
    @Bindable var model: DashboardModel
    let plan: CurvePlan
    let origin: RunOrigin?
    /// A landscape phone's two-by-two beside the chart.
    var compact = false

    var body: some View {
        let telemetry = model.state.telemetry
        let pressure = ReadoutTile(
            label: "Pressure", value: telemetry.map { String(format: "%.1f", $0.pressure) }, unit: "bar",
            detail: targetPressure(at: model.displayedElapsed).map { String(format: "target %g", $0) },
            compact: compact)
        let pumpFlow = ReadoutTile(
            label: "Pump flow",
            value: ChartSeries.pumpFlow(model.samples.map(\.sample)).last.map {
                String(format: "%.1f", $0.rate)
            },
            unit: "ml/s", compact: compact)
        let cupFlow = ReadoutTile(
            label: "In the cup",
            value: ChartSeries.cupFlow(model.scaleSamples.map { (time: $0.time, value: $0.weight) }).last.map {
                String(format: "%.1f", $0.rate)
            },
            unit: "g/s", compact: compact)
        let brew = ReadoutTile(
            label: "Brew temp", value: telemetry.map { String(format: "%.1f", $0.brewTemperature) },
            unit: "°C", compact: compact)
        Grid(horizontalSpacing: Theme.Spacing.small, verticalSpacing: Theme.Spacing.small) {
            if compact {
                GridRow { pressure; pumpFlow }
                GridRow { cupFlow; brew }
            } else {
                GridRow { pressure; pumpFlow; cupFlow; brew }
            }
        }
    }

    /// The running stage's pressure target, if it has one and the run follows
    /// the profile. A wait or a flow-led stage has none to compare against.
    private func targetPressure(at elapsed: Double?) -> Double? {
        guard origin?.followsProfile ?? true, let elapsed else { return nil }
        return plan.segments.first { elapsed >= $0.start && elapsed < $0.end }?.pressure
    }
}

/// One live number, large, with its unit.
struct ReadoutTile: View {
    let label: String
    let value: String?
    let unit: String
    /// A quiet line under the number: "target 7".
    var detail: String? = nil
    /// Smaller type and padding, for a landscape phone.
    var compact = false
    /// The number's colour. Free run's setpoint is green for pressure and
    /// blue for flow, as its line on the chart is.
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.hairline) {
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.tight) {
                // One row of four on the iPad leaves each tile tall: the number
                // fills it, read from across the kitchen.
                Text(value ?? "—")
                    .font(
                        compact
                            ? .system(.title2, design: .rounded).weight(.semibold).monospacedDigit()
                            : .system(size: 60, weight: .semibold, design: .rounded).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                    .foregroundStyle(tint)
                if !unit.isEmpty {
                    Text(unit).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(compact ? Theme.Spacing.small : Theme.Spacing.card)
        .background(Theme.tileBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.tile))
        .accessibilityElement(children: .combine)
    }
}
