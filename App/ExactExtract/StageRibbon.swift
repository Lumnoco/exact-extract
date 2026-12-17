import SwiftUI

// MARK: Layout

/// What the stage strip under the chart says about each block.
///
/// Split out of the view, like ``CurvePlan``, because the wording is the part
/// that can be wrong: which block is "now", which is "next", and which one the
/// weight target will cut off before it gets going.
struct StageRibbonBlock: Identifiable, Equatable {

    enum State: Equatable {
        /// Before a shot, or a block the running shot has not reached.
        case upcoming
        case done
        /// Running; `progress` is 0...1 through the block.
        case now(progress: Double)
        /// The first block after the running one.
        case next
    }

    let id: Int
    let kind: CurvePlanSegment.Kind
    let start: Double
    let end: Double
    let state: State
    /// The weight or volume target is expected to end the shot before most of
    /// this block runs, going by the profile's last shot.
    let likelyCutShort: Bool
    /// "8 bar", "2 ml/s?", "Wait".
    let title: String
    /// "10 s", "done", "5 s left", "likely cut short".
    let detail: String

    static func make(
        plan: CurvePlan, runningAt: Double?, expectedEnd: Double?
    ) -> [StageRibbonBlock] {
        let segments = plan.segments
        let nowIndex = runningAt.flatMap { time in
            segments.firstIndex { time >= $0.start && time < $0.end }
        }
        return segments.enumerated().map { index, segment in
            let state: State
            if let runningAt {
                if segment.end <= runningAt {
                    state = .done
                } else if index == nowIndex {
                    state = .now(progress: (runningAt - segment.start) / max(segment.duration, 0.001))
                } else if let nowIndex, index == nowIndex + 1 {
                    state = .next
                } else {
                    state = .upcoming
                }
            } else {
                state = .upcoming
            }
            // Under a quarter of the block before the cup is usually full: the
            // owner's real shots stop at 36 g around 50 s into a 72 s plan, so
            // the last stage barely starts.
            let cutShort = expectedEnd.map { ($0 - segment.start) / max(segment.duration, 0.001) < 0.25 } ?? false
            let title = segment.kind == .dwell ? "Wait" : Self.setpoint(segment)
            let length = String(format: "%.0f s", segment.duration)
            let detail: String
            switch state {
            case .done: detail = "done"
            case .now: detail = String(format: "%.0f s left", max(0, segment.end - (runningAt ?? 0)))
            case .next, .upcoming: detail = cutShort ? "likely cut short" : length
            }
            return StageRibbonBlock(
                id: segment.id, kind: segment.kind, start: segment.start, end: segment.end,
                state: state, likelyCutShort: cutShort && state != .done,
                title: title, detail: detail)
        }
    }

    /// The stage's target, without its number: the owner reads a stage by what
    /// it does, not where it sits. A flow-led stage keeps the "?" the
    /// step chips carried: the unit of a flow target is not confirmed.
    static func setpoint(_ segment: CurvePlanSegment) -> String {
        if let bar = segment.pressure { return format(bar) + " bar" }
        if let flow = segment.flow { return format(flow) + " ml/s?" }
        return "—"
    }

    private static func format(_ value: Double) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }
}

// MARK: View

/// The profile's stages as a timeline under the chart, each block as wide as
/// its stage and lined up with the chart's time axis. It replaces
/// the numbered chip row: the target and time say what a stage does, and the
/// blocks' widths say how long, which a row of chips could not.
struct StageRibbon: View {
    let plan: CurvePlan
    /// Seconds into a running shot, or nil.
    let runningAt: Double?
    /// When the target is expected to end the shot, from the last shot.
    let expectedEnd: Double?
    let domain: ClosedRange<Double>
    /// The chart's plot area, in this view's horizontal coordinates.
    let plotMinX: CGFloat
    let plotWidth: CGFloat

    static let height: CGFloat = 44

    var body: some View {
        let blocks = StageRibbonBlock.make(plan: plan, runningAt: runningAt, expectedEnd: expectedEnd)
        ZStack(alignment: .topLeading) {
            ForEach(blocks) { block in
                let minX = x(block.start)
                let width = max(0, x(block.end) - minX - 2)
                BlockView(block: block, width: width)
                    .frame(width: width, height: Self.height)
                    .offset(x: minX)
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Stages")
    }

    private func x(_ time: Double) -> CGFloat {
        let span = max(domain.upperBound - domain.lowerBound, 0.001)
        return plotMinX + CGFloat((time - domain.lowerBound) / span) * plotWidth
    }
}

private struct BlockView: View {
    let block: StageRibbonBlock
    let width: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.chip)
        ZStack(alignment: .leading) {
            if block.kind == .dwell {
                Hatch().stroke(Color.secondary.opacity(0.35), lineWidth: 1.5).clipShape(shape)
            } else {
                shape.fill(fill)
            }
            if case .now(let progress) = block.state {
                shape.fill(tint.opacity(0.3))
                    .frame(width: width * min(max(progress, 0), 1))
            }
            if block.state == .next {
                shape.strokeBorder(tint, lineWidth: 1.5)
            }
            label
                .padding(.horizontal, Theme.Spacing.small)
        }
        .opacity(block.likelyCutShort && block.state == .upcoming ? 0.45 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(block.title), \(block.detail)")
    }

    /// Two lines where they fit, the target alone where they do not, and
    /// nothing in a sliver: a one-second stage's details are in the editor.
    @ViewBuilder private var label: some View {
        if width >= 56 {
            VStack(alignment: .leading, spacing: 0) {
                Text(block.title).font(.caption.weight(.semibold))
                Text(block.detail).font(.caption2)
            }
            .foregroundStyle(textColor)
            .lineLimit(1)
        } else if width >= 26 {
            Text(block.title.components(separatedBy: " ").first ?? "")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(textColor)
                .lineLimit(1)
        }
    }

    /// Green for a pressure-led stage, blue for a flow-led one: the colours of
    /// the chart's target lines.
    private var tint: Color {
        if block.kind == .dwell { return .secondary }
        return block.title.hasSuffix("bar") ? .green : .blue
    }

    private var fill: Color {
        block.state == .done ? Color.secondary.opacity(0.12) : tint.opacity(0.16)
    }

    private var textColor: Color {
        switch block.state {
        case .done: .secondary
        case .now: .primary
        case .next, .upcoming: block.kind == .dwell ? .secondary : .primary
        }
    }
}

/// Diagonal hatching for a wait: present on the timeline, but not a target.
private struct Hatch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = -rect.height
        while x < rect.width {
            path.move(to: CGPoint(x: x, y: rect.height))
            path.addLine(to: CGPoint(x: x + rect.height, y: 0))
            x += 7
        }
        return path
    }
}
