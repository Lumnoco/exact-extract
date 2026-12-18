import ExactExtractCore
import SwiftUI

// MARK: Parts

/// The grind as a dial, not a stepper: the grinder has no nudge, it
/// is set on a dial, and moves are usually 5–10 µm. Drag the ruler; the
/// VoiceOver adjust action moves 5.
struct GrindDial: View {
    @Binding var microns: Int
    /// The profile's grind, so the offset reads as "−5 µm from profile".
    let reference: Int?
    var range: ClosedRange<Int> = 0...600
    /// The number and its offset above the ruler. The recipe card's tile
    /// already shows both, and repeating them would make the card taller than
    /// the action card beside it.
    var showsReadout = true
    /// Smaller numbers over a shorter ruler, for the landscape phone's column
    ///.
    var compact = false

    var body: some View {
        VStack(spacing: Theme.Spacing.tight) {
            if showsReadout { readout }
            ruler
        }
    }

    private var readout: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("\(microns) µm")
                .font(.system(compact ? .title3 : .largeTitle, design: .rounded).weight(.semibold).monospacedDigit())
                .contentTransition(.numericText())
            Spacer()
            if let reference {
                Text(offset(from: reference))
                    .font((compact ? Font.caption : .subheadline).monospacedDigit())
                    .foregroundStyle(microns == reference ? .secondary : Color.accentColor)
            }
        }
    }

    private func offset(from reference: Int) -> String {
        let delta = microns - reference
        if delta == 0 { return "the profile's grind" }
        return (delta > 0 ? "+\(delta)" : "−\(-delta)") + " µm from profile"
    }

    private var ruler: some View {
        RulerDial(
            value: Binding(get: { Double(microns) }, set: { microns = Int($0.rounded()) }),
            scale: .grind,
            range: Double(range.lowerBound)...Double(range.upperBound),
            label: "Grind", unit: "micrometres", height: compact ? 40 : 48)
    }
}

/// A value set by dragging a ruler. Grind, dose and yield all set this way,
/// one interaction for the whole card, because the grinder has no
/// nudge, it is set on a dial. Drag the ruler; the VoiceOver adjust action moves
/// one medium tick.
///
/// The value is held as a whole number of ticks while dragging, so 0.1 g steps
/// never drift into 18.299999.
struct RulerDial: View {
    @Binding var value: Double
    let scale: Scale
    let range: ClosedRange<Double>
    let label: String
    /// Spoken after the value, e.g. "grams".
    let unit: String
    var height: CGFloat = 48

    /// How one quantity maps onto the ruler.
    struct Scale {
        /// The value of one tick.
        let step: Double
        /// Ticks between medium ticks, which is also the VoiceOver step.
        let mediumEvery: Int
        /// Ticks between labelled ticks.
        let labelEvery: Int
        /// Width of one tick, points.
        let pointsPerTick: CGFloat
        let labelFormat: String

        /// 1 µm a tick, labelled every 10: moves are usually 5–10 µm.
        static let grind = Scale(
            step: 1, mediumEvery: 5, labelEvery: 10, pointsPerTick: 7, labelFormat: "%.0f")
        /// 0.1 g a tick, labelled every gram.
        static let dose = Scale(
            step: 0.1, mediumEvery: 5, labelEvery: 10, pointsPerTick: 10, labelFormat: "%.0f")
        /// 10 rpm a tick, labelled every 100.
        static let speed = Scale(
            step: 10, mediumEvery: 5, labelEvery: 10, pointsPerTick: 9, labelFormat: "%.0f")
        /// 1 g (or ml) a tick, labelled every 10.
        static let yield = Scale(
            step: 1, mediumEvery: 5, labelEvery: 10, pointsPerTick: 9, labelFormat: "%.0f")
    }

    @State private var dragStart: Int?

    private var ticks: Int { Int((value / scale.step).rounded()) }
    private var tickRange: ClosedRange<Int> {
        Int((range.lowerBound / scale.step).rounded())...Int((range.upperBound / scale.step).rounded())
    }

    var body: some View {
        Canvas { context, size in
            let middle = size.width / 2
            let halfSpan = Int(size.width / scale.pointsPerTick / 2) + 1
            for offset in -halfSpan...halfSpan {
                let tick = ticks + offset
                guard tickRange.contains(tick) else { continue }
                let x = middle + CGFloat(offset) * scale.pointsPerTick
                let major = tick % scale.labelEvery == 0
                let medium = tick % scale.mediumEvery == 0
                let height: CGFloat = major ? 22 : medium ? 15 : 8
                var line = Path()
                line.move(to: CGPoint(x: x, y: size.height - height))
                line.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(line, with: .style(.secondary), lineWidth: major ? 2 : 1)
                // Labels near the ends would be cut in half by the edge.
                if major, x > 12, x < size.width - 12 {
                    context.draw(
                        Text(String(format: scale.labelFormat, Double(tick) * scale.step))
                            .font(.caption2).foregroundStyle(.secondary),
                        at: CGPoint(x: x, y: 7))
                }
            }
            var needle = Path()
            needle.move(to: CGPoint(x: middle, y: 14))
            needle.addLine(to: CGPoint(x: middle, y: size.height))
            context.stroke(needle, with: .color(.accentColor), lineWidth: 3)
        }
        .frame(height: height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { drag in
                    let start = dragStart ?? ticks
                    dragStart = start
                    let moved = Int((-drag.translation.width / scale.pointsPerTick).rounded())
                    set(ticks: start + moved)
                }
                .onEnded { _ in dragStart = nil }
        )
        .sensoryFeedback(.selection, trigger: ticks)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(String(format: "%g", value) + " " + unit)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: set(ticks: ticks + scale.mediumEvery)
            case .decrement: set(ticks: ticks - scale.mediumEvery)
            @unknown default: break
            }
        }
    }

    private func set(ticks new: Int) {
        let clamped = min(max(new, tickRange.lowerBound), tickRange.upperBound)
        value = Double(clamped) * scale.step
    }
}

/// What the Milo reports now, or that it is not there.
struct MiloStatusLine: View {
    let milo: MiloHeartbeat?

    var body: some View {
        Text(milo.map { "Milo now \($0.gapMicrons) µm · \($0.speed) rpm" } ?? "Milo not connected")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

/// Moves the burrs. The one Milo write the safety policy allows, and only
/// through FF55; see ``MiloGrindAction`` for why a match sends nothing.
struct SetOnMiloButton: View {
    @Bindable var model: DashboardModel
    let microns: Int
    let rpm: Int?
    /// Says why there is no button, for a card too short for its own
    /// ``MiloStatusLine``.
    var explainsAbsence = false

    var body: some View {
        let action = MiloGrindAction.evaluate(microns: microns, rpm: rpm, milo: model.state.milo)
        switch action {
        case .send(let microns, let rpm):
            Button("Set on Milo") {
                Task { await model.send(.ff55(FF55.miloLinkedGrind(microns: microns, rpm: rpm))) }
            }
            .buttonStyle(.borderedProminent)
        case .alreadySet:
            Label("Milo is set", systemImage: "checkmark.circle")
                .font(.subheadline)
                .foregroundStyle(Theme.Role.live)
        case .notReporting:
            // Otherwise ``MiloStatusLine`` above already says so.
            if explainsAbsence { MiloStatusLine(milo: model.state.milo) }
        default:
            Text(action.caption).font(.caption).foregroundStyle(.secondary)
        }
    }
}
