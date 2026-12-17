import Charts
import ExactExtractCore
import SwiftUI

// MARK: - Geometry

extension LostCurveField {

    /// The stage whose pressure target this loss destroyed, if it is that kind.
    var suppressedPressureStage: Int? {
        if case .pressureTarget(let index) = self { return index }
        return nil
    }

    /// The stage whose flow target this loss destroyed, if it is that kind.
    ///
    /// Deliberately not matching ``LostCurveField/perStageFlow``: that one says
    /// the per-stage values were replaced by the recipe-level flow, which *is*
    /// sent. A stage still has a flow target in that case; it just is not the
    /// one typed into its own row.
    var suppressedFlowStage: Int? {
        if case .flowTarget(let index) = self { return index }
        return nil
    }
}

/// One drawn interval of a recipe, in cumulative seconds from the start.
///
/// Split out of the view because the arithmetic is the part that can be wrong.
/// Cumulative time and the dwell gaps are the two things this whole chart exists
/// to show, and neither is obvious from a stage list — so they are computed by a
/// value type with no SwiftUI in it, and the view only draws what it is handed.
struct CurvePlanSegment: Identifiable, Equatable {

    enum Kind: Equatable {

        /// The stage is running and holding a target.
        case stage

        /// 等待时间 — the machine has exited the stage on time and is waiting
        /// before the next one starts.
        case dwell
    }

    let id: Int

    /// The stage this interval belongs to. A dwell belongs to the stage it
    /// follows, which is where the `awaitTime` that produced it was authored.
    let stageIndex: Int

    let kind: Kind
    let start: Double
    let end: Double

    /// The pressure target held across this interval.
    ///
    /// `nil` both for dwells and for variable-pressure stages, and for exactly
    /// the same reason in each case: **there is no value to draw**. A
    /// variable-pressure stage carries no bar register at all, and nobody has
    /// established what the machine holds during a wait. Optional rather than
    /// zero so neither can be mistaken for a measured 0 bar.
    let pressure: Double?

    /// The flow target held across this interval. `nil` during a dwell, for the
    /// same reason ``pressure`` is.
    let flow: Double?

    /// Which contiguous run of stages this belongs to.
    ///
    /// A dwell interrupts the drawn line, so each run is charted as its own
    /// series and the line genuinely breaks across the gap rather than sloping
    /// through it. Sloping through would assert an interpolation nobody has
    /// observed.
    let run: Int

    var duration: Double { end - start }
}

/// One plotted point of one series. See ``CurvePlan/lineGroups(_:)``.
struct CurvePlanPoint: Identifiable, Equatable {
    let id: Int
    let time: Double
    let value: Double
}

/// An authored recipe laid out on a cumulative time axis.
struct CurvePlan: Equatable {

    let segments: [CurvePlanSegment]

    /// Where the last stage stops. **Not** when the recipe ends — see
    /// ``CurvePlanChart`` on why those are different things.
    var stagesEnd: Double { segments.last?.end ?? 0 }

    var isEmpty: Bool { segments.isEmpty }

    var stageSegments: [CurvePlanSegment] { segments.filter { $0.kind == .stage } }

    var dwellSegments: [CurvePlanSegment] { segments.filter { $0.kind == .dwell } }

    /// Lay a recipe out in cumulative seconds.
    ///
    /// Three rules, all of them the encoder's rather than ours:
    ///
    /// * A direct-extraction recipe has **no stages on the wire** — one
    ///   flow-only record replaces the whole list — so it lays out to nothing
    ///   rather than to the stages still sitting in the struct.
    /// * A stage's flow is its own only when `variableSpeed` is set. Otherwise
    ///   every stage is sent the recipe-level flow, and drawing the per-stage
    ///   values would be drawing numbers that never leave the phone.
    /// * **The final stage's wait produces no dwell.** The vendor encoder forces
    ///   it to zero, so a plan never ends on a gap. This is the one place the
    ///   chart silently declines to draw an authored value, and
    ///   ``CurvePlanChart`` says so out loud when the author has set one.
    ///
    /// `lost` is the decoder's own list of destroyed fields, and a target named
    /// in it is drawn as **absent rather than as zero**. That distinction is the
    /// whole point: a pressure-priority stage sends a flow register of 0, but it
    /// is not a stage that holds flow at zero — it is a stage with no flow
    /// target at all, and a line resting on the axis would be a different lie
    /// from the one we were avoiding. Passing `[]` gives the authored shape, with
    /// nothing suppressed.
    ///
    /// - Note: the list is the decoder's, not a restatement of the encoder's
    ///   rules, so it inherits the decoder's blind spot — in variable-pressure
    ///   mode the encoder suppresses a flow target that the decoder does not
    ///   report, and such a stage draws a flow line at 0 instead of no line. The
    ///   value is still the wire's own, so the chart is not claiming the
    ///   authored figure arrives; it is only less articulate about why. Restating
    ///   the encoder's rule here to patch it would trade a small imprecision for
    ///   exactly the duplicated-logic drift this screen is built to avoid.
    static func make(from recipe: SlotRecipe, suppressing lost: [LostCurveField] = []) -> CurvePlan {
        guard !recipe.directExtraction else { return CurvePlan(segments: []) }

        // `== true` and not `!= false`: the property is a three-state optional
        // where `nil` means "this mode has no stages at all".
        let carriesPressure = recipe.mode.stageCarriesPressure == true
        let lostPressure = Set(lost.compactMap(\.suppressedPressureStage))
        let lostFlow = Set(lost.compactMap(\.suppressedFlowStage))

        var segments: [CurvePlanSegment] = []
        var cursor = 0.0
        var run = 0

        for (index, stage) in recipe.stages.enumerated() {
            let isLast = index == recipe.stages.count - 1
            let end = cursor + Double(stage.time)
            segments.append(
                CurvePlanSegment(
                    id: segments.count,
                    stageIndex: index,
                    kind: .stage,
                    start: cursor,
                    end: end,
                    pressure: carriesPressure && !lostPressure.contains(index) ? stage.bar : nil,
                    flow: lostFlow.contains(index)
                        ? nil : (recipe.variableSpeed ? stage.flow : recipe.flow),
                    run: run))
            cursor = end

            guard !isLast, stage.awaitTime > 0 else { continue }
            let dwellEnd = cursor + Double(stage.awaitTime)
            segments.append(
                CurvePlanSegment(
                    id: segments.count,
                    stageIndex: index,
                    kind: .dwell,
                    start: cursor,
                    end: dwellEnd,
                    pressure: nil,
                    flow: nil,
                    run: run))
            cursor = dwellEnd
            run += 1
        }

        return CurvePlan(segments: segments)
    }

    /// Contiguous stretches over which one series actually holds a value.
    ///
    /// A line has to break in **two** situations, and only grouping by ``run``
    /// catches one of them. It breaks at a dwell, because nobody knows what the
    /// machine holds during a wait. It also breaks wherever the series has no
    /// value at all — a stage that does not target flow is a *hole* in the flow
    /// line, not a point to interpolate through — and a stage like that sitting
    /// between two that do target flow would otherwise be drawn straight across,
    /// asserting a target the recipe does not contain. That is the same class of
    /// quiet lie the round trip exists to prevent, so it is prevented here too.
    ///
    /// Two points per stage, at its start and its end, give the flat hold; the
    /// shared x at an adjacent boundary gives the vertical step for free.
    func lineGroups(_ value: (CurvePlanSegment) -> Double?) -> [[CurvePlanPoint]] {
        var groups: [[CurvePlanPoint]] = []
        var current: [CurvePlanPoint] = []
        var previous: CurvePlanSegment?

        func flush() {
            if !current.isEmpty { groups.append(current) }
            current = []
        }

        for segment in stageSegments {
            guard let value = value(segment) else {
                // A hole in this series, whatever the run says.
                flush()
                previous = nil
                continue
            }
            if let previous, previous.run != segment.run { flush() }
            current.append(CurvePlanPoint(id: current.count, time: segment.start, value: value))
            current.append(CurvePlanPoint(id: current.count, time: segment.end, value: value))
            previous = segment
        }
        flush()
        return groups
    }

    /// The stage whose interval covers `time`, for a tap on the chart.
    ///
    /// A dwell resolves to the stage it follows, so tapping a gap selects the
    /// stage whose `awaitTime` opened it — which is the row you would want to
    /// edit. The end of an interval is exclusive so a boundary belongs to
    /// exactly one segment; the very last instant is clamped in so a tap on the
    /// right edge is not dead.
    func stageIndex(atTime time: Double) -> Int? {
        if let hit = segments.first(where: { time >= $0.start && time < $0.end }) {
            return hit.stageIndex
        }
        if let last = segments.last, time >= last.end, time <= last.end { return last.stageIndex }
        return nil
    }

    /// The running interval of one stage, for the selection highlight.
    func stageSegment(_ index: Int) -> CurvePlanSegment? {
        segments.first { $0.kind == .stage && $0.stageIndex == index }
    }

    /// The tallest value any line reaches, for the y domain.
    var peak: Double {
        segments.reduce(0) { max($0, max($1.pressure ?? 0, $1.flow ?? 0)) }
    }

    /// Whether two plans draw the same pressure line.
    ///
    /// Used to decide whether the authored plan needs a ghost line at all. Exact
    /// comparison is fine and deliberate: both sides came through the same `/ 10`
    /// register scaling, so a value either survived the round trip unchanged or
    /// was zeroed — there is no near-miss to tolerate.
    func pressureMatches(_ other: CurvePlan) -> Bool {
        segments.map(\.pressure) == other.segments.map(\.pressure)
    }

    /// Whether two plans draw the same flow line. See ``pressureMatches(_:)``.
    func flowMatches(_ other: CurvePlan) -> Bool {
        segments.map(\.flow) == other.segments.map(\.flow)
    }

    /// Whether the two plans put their stage boundaries in the same places.
    func timingMatches(_ other: CurvePlan) -> Bool {
        segments.map { [$0.start, $0.end] } == other.segments.map { [$0.start, $0.end] }
    }
}

// MARK: - Chart

/// The authored profile, drawn.
///
/// The editor's model of a recipe was a list of numbers and the user's model was
/// a curve, and the two never met. This is the meeting point: pressure and flow
/// against **cumulative** time, in the blue/teal language `ShotChart` already
/// uses for recorded shots.
///
/// It is deliberately not `ShotChart` and deliberately does not share code with
/// it. That chart plots samples a machine actually produced. This one plots a
/// plan nobody has run — on this project's own terms, the difference between a
/// measurement and an intention is the distinction most worth keeping, so the
/// two views state it by being two views.
///
/// ## What it will not pretend
///
/// The chart is built from the recipe **as it comes back off the wire** — the
/// encode-then-decode round trip, the same mechanism the "Lost on the wire"
/// section uses — and not from the recipe as authored. Where the two differ, the
/// authored shape is drawn as a dashed ghost alongside the solid transmitted one
/// rather than in place of it. So a flow target that a pressure-priority stage
/// zeroes on the wire draws as the zero it will actually be, with the number the
/// user typed shown beside it as the thing that is being thrown away.
///
/// When the recipe does not encode at all, there is no wire truth to plot; the
/// chart then draws the authored plan and says plainly that it could not be
/// checked.
///
/// ## Why the exit target is a rule at the end of the stages
///
/// The recipe-wide exit is a **volume or a weight**, not a time, and it cannot
/// honestly be placed on a time axis. Integrating the flow targets to guess when
/// 36 mL arrives would be wrong twice over: the flow unit is unresolved (mL/s vs
/// mL/min, the curve-encoding decode), and a pressure-priority stage sends a flow register of zero
/// while still, physically, producing flow. So the rule marks where the stages
/// run out and says what the recipe actually stops on — which is the useful
/// fact anyway, because the two are independent and nothing else on the screen
/// says so.
struct CurvePlanChart: View {

    /// The recipe as the user typed it.
    let authored: SlotRecipe

    /// The same recipe after a round trip through the codec, or `nil` if it does
    /// not currently encode.
    let transmitted: SlotRecipe?

    /// The decoder's own list of what the round trip destroyed, so a suppressed
    /// target can be drawn as absent rather than as a zero.
    let lost: [LostCurveField]

    /// The selected stage, shared with the stage rows below.
    @Binding var selection: Int?

    /// Called when the user picks a segment in the chart, so the form can scroll
    /// its row into view. Separate from `selection` on purpose: a selection made
    /// *by* a row must not make the form scroll under the finger that made it.
    var onSelectFromChart: (Int) -> Void = { _ in }

    private var authoredPlan: CurvePlan { CurvePlan.make(from: authored) }

    private var wirePlan: CurvePlan? {
        transmitted.map { CurvePlan.make(from: $0, suppressing: lost) }
    }

    /// The plan the solid lines draw: the wire's, whenever there is one.
    private var drawnPlan: CurvePlan { wirePlan ?? authoredPlan }

    /// Never narrower than the dashboard's and `ShotChart`'s own 0...12, so an
    /// ordinary profile has the proportions it will have when it is recorded.
    private var yDomainMax: Double {
        max(12, max(authoredPlan.peak, drawnPlan.peak) * 1.15)
    }

    /// A few percent past the last stage, so the end rule is not drawn half
    /// outside the plot area and clipped against the frame.
    private var xDomainMax: Double {
        max(1, max(authoredPlan.stagesEnd, drawnPlan.stagesEnd)) * 1.04
    }

    private var pressureDiffers: Bool { !drawnPlan.pressureMatches(authoredPlan) }
    private var flowDiffers: Bool { !drawnPlan.flowMatches(authoredPlan) }
    private var timingDiffers: Bool { !drawnPlan.timingMatches(authoredPlan) }

    /// A wait the author set on the final stage, which no plan draws.
    private var discardedFinalWait: Int? {
        guard !authored.directExtraction, let last = authored.stages.last, last.awaitTime > 0
        else { return nil }
        return last.awaitTime
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            if authored.directExtraction {
                Text(
                    "Direct extraction sends one flow-only record instead of stages, so there is "
                        + "no curve to draw.")
                    .provenanceNote()
            } else if drawnPlan.isEmpty {
                Text("Add a stage and its shape will be drawn here.")
                    .provenanceNote()
            } else {
                chart
                legend
                notes
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilitySummary))
    }

    // MARK: Marks

    private var chart: some View {
        Chart {
            selectionHighlight
            dwellBands
            planLines(drawnPlan, dashed: false)
            if ghostIsDrawn { planLines(authoredPlan, dashed: true) }
            stagesEndRule
        }
        .chartYScale(domain: 0...yDomainMax)
        .chartXScale(domain: 0...xDomainMax)
        .chartXAxisLabel("seconds")
        .chartLegend(.hidden)
        .frame(height: 190)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        guard let anchor = proxy.plotFrame else { return }
                        let origin = geometry[anchor].origin
                        guard let time: Double = proxy.value(atX: location.x - origin.x),
                            let index = drawnPlan.stageIndex(atTime: time)
                        else { return }
                        selection = index
                        onSelectFromChart(index)
                    }
            }
        }
    }

    @ChartContentBuilder
    private var selectionHighlight: some ChartContent {
        if let selection, let segment = drawnPlan.stageSegment(selection) {
            RectangleMark(
                xStart: .value("From", segment.start),
                xEnd: .value("To", segment.end),
                yStart: .value("Bottom", 0),
                yEnd: .value("Top", yDomainMax)
            )
            .foregroundStyle(Color.accentColor.opacity(0.14))
        }
    }

    /// The dwells — the highest-value thing on this chart.
    ///
    /// A stage exits on time and the machine then *waits*, and that wait was
    /// previously a clause in a footer sentence. Here it is a band you cannot
    /// miss, with the lines broken across it because what the machine holds
    /// during a wait is not something this project knows.
    @ChartContentBuilder
    private var dwellBands: some ChartContent {
        ForEach(drawnPlan.dwellSegments) { dwell in
            RectangleMark(
                xStart: .value("From", dwell.start),
                xEnd: .value("To", dwell.end),
                yStart: .value("Bottom", 0),
                yEnd: .value("Top", yDomainMax)
            )
            .foregroundStyle(Theme.Role.transitional.opacity(0.22))
            .annotation(position: .top, alignment: .center, spacing: 0) {
                Text("wait")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Both series of one plan, as step-and-hold lines that break at every gap.
    ///
    /// Nothing is interpolated: a step at a stage boundary is a step because the
    /// two points share an x, and a wait or an unsent target is a break because
    /// the group ends there. Neither asserts a ramp the firmware may or may not
    /// perform.
    @ChartContentBuilder
    private func planLines(_ plan: CurvePlan, dashed: Bool) -> some ChartContent {
        series(plan.lineGroups { $0.pressure }, name: "Pressure", color: .blue, dashed: dashed)
        series(plan.lineGroups { $0.flow }, name: "Flow", color: .teal, dashed: dashed)
    }

    /// One series, drawn as one Swift Charts line per unbroken group.
    ///
    /// The group index is part of the series key, which is what actually makes
    /// the line break — marks sharing a key are joined, and marks in different
    /// keys are not.
    @ChartContentBuilder
    private func series(
        _ groups: [[CurvePlanPoint]], name: String, color: Color, dashed: Bool
    ) -> some ChartContent {
        ForEach(Array(groups.enumerated()), id: \.offset) { group in
            ForEach(group.element) { point in
                LineMark(
                    x: .value("Time", point.time),
                    y: .value(name, point.value),
                    series: .value("Series", "\(name)-\(dashed)-\(group.offset)")
                )
                .foregroundStyle(color)
                .opacity(dashed ? 0.5 : 1)
                .lineStyle(Self.stroke(dashed: dashed))
            }
        }
    }

    private static func stroke(dashed: Bool) -> StrokeStyle {
        StrokeStyle(lineWidth: dashed ? 1.5 : 2, dash: dashed ? [4, 3] : [])
    }

    private var stagesEndRule: some ChartContent {
        RuleMark(x: .value("Stages end", drawnPlan.stagesEnd))
            .foregroundStyle(Theme.Role.uncertain.opacity(0.7))
            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
    }

    // MARK: Legend and notes

    private var ghostIsDrawn: Bool {
        wirePlan != nil && (pressureDiffers || flowDiffers || timingDiffers)
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            HStack(spacing: Theme.Spacing.page) {
                swatch(color: .blue, label: "Pressure (bar)", dashed: false)
                swatch(color: .teal, label: "Flow (ml/s?)", dashed: false)
                HStack(spacing: Theme.Spacing.tight) {
                    Rectangle()
                        .fill(Theme.Role.transitional.opacity(0.35))
                        .frame(width: 12, height: 8)
                    Text("wait")
                }
            }
            // The selection highlight was the one shaded region with no legend
            // entry, so a selected stage read as an unexplained blue band —
            // and one that looks much like the `wait` band, which *is*
            // explained. Only shown when something is selected, so the legend
            // does not carry a key to a colour that is not on screen.
            if selection != nil {
                HStack(spacing: Theme.Spacing.tight) {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 12, height: 8)
                    Text("selected stage")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            if ghostIsDrawn {
                swatch(color: Color.secondary, label: "set, but not sent", dashed: true)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func swatch(color: Color, label: String, dashed: Bool) -> some View {
        HStack(spacing: Theme.Spacing.tight) {
            RoundedRectangle(cornerRadius: 1)
                .fill(color.opacity(dashed ? 0.5 : 1))
                .frame(width: 12, height: 2)
            Text(label)
        }
    }

    @ViewBuilder
    private var notes: some View {
        Text(
            "Stages end at \(Self.seconds(drawnPlan.stagesEnd)) (the dashed line). The recipe "
                + "itself \(authored.exitConditionSummary), which can come before or after that.")
            .provenanceNote()

        if wirePlan == nil {
            Label(
                "This curve can't be sent as it stands, so this is the shape as set, not as the "
                    + "machine would get it.",
                systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(Theme.Role.uncertain)
        } else if ghostIsDrawn {
            Label(
                "Dashed lines are values you set that the machine is not sent. Solid is what it "
                    + "gets.",
                systemImage: "arrow.down.left.arrow.up.right")
                .font(.caption2)
                .foregroundStyle(Theme.Role.uncertain)
        }

        if let discardedFinalWait {
            Text(
                "The \(discardedFinalWait) s wait on the last stage is not drawn: it is never "
                    + "sent, as in the vendor app.")
                .provenanceNote()
        }
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.0f s", value)
    }

    // MARK: Accessibility

    /// One spoken sentence per stage, because a wall of unlabelled line marks
    /// reads as noise — the same reasoning as `ShotChart`'s summary.
    private var accessibilitySummary: String {
        guard !drawnPlan.isEmpty else {
            return authored.directExtraction
                ? "Curve plan. Direct extraction sends no stages, so there is no curve."
                : "Curve plan. No stages yet."
        }
        var parts = ["Curve plan, pressure and flow over cumulative time."]
        for segment in drawnPlan.stageSegments {
            var line = "Stage \(segment.stageIndex + 1), \(Self.seconds(segment.duration))"
            if let pressure = segment.pressure {
                line += String(format: ", %.1f bar", pressure)
            }
            if let flow = segment.flow {
                line += String(format: ", flow %.1f", flow)
            }
            if let dwell = drawnPlan.dwellSegments.first(where: {
                $0.stageIndex == segment.stageIndex
            }) {
                line += ", then a wait of \(Self.seconds(dwell.duration))"
            }
            parts.append(line + ".")
        }
        parts.append(
            "Stages end at \(Self.seconds(drawnPlan.stagesEnd)). The recipe "
                + "\(authored.exitConditionSummary).")
        return parts.joined(separator: " ")
    }
}
