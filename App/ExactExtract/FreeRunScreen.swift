import Charts
import ExactExtractCore
import ExactExtractTransport
import SwiftUI

/// Free run, full screen: a shot steered live from one tall slider.
///
/// Owner's call, 2026-10-03: a slider in a popover gave about 3 mm per bar,
/// too coarse to steer a shot with. So a run gets the whole screen: chart and
/// readouts on the left, the setpoint fader the full height of the right edge.
/// STOP sits where Start was for as long as a run is on, because this cover
/// hides the dashboard's own STOP, and closing is refused until the run ends.
struct FreeRunScreen: View {
    @Bindable var model: DashboardModel
    /// Where a finished run is saved as a profile.
    let library: ProfileLibrary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSize
    /// A run ended while this screen was up, so the shot's samples are that
    /// run's: what Save reads its pumped volume and weight from.
    @State private var sawRunEnd = false
    @State private var saving: FreeRunDraft?

    private var compact: Bool { verticalSize == .compact }

    var body: some View {
        let run = model.freeRun
        // The dashboard's design language: cards on the page
        // ground, readings as tiles, the fader in a panel of its own.
        let gap = compact ? Theme.Spacing.small : Theme.Spacing.card
        HStack(spacing: gap) {
            VStack(alignment: .leading, spacing: gap) {
                header(run)
                readouts(run)
                FreeRunChart(
                    samples: model.samples.map(\.sample),
                    weights: model.scaleSamples.map { (time: $0.time, value: $0.weight) },
                    trace: run.lastTrace, isRunning: run.isRunning,
                    clock: model.state.telemetry?.elapsedTime, ceiling: model.chartCeiling)
                .frame(maxHeight: .infinity)
                action(run)
                if let denial = model.lastDenial {
                    Text(denial).font(.callout).foregroundStyle(.red)
                }
            }
            SetpointFader(
                value: run.value,
                measured: measured(run),
                priority: run.priority,
                isEnabled: run.canAdjust,
                change: { run.move(to: $0) },
                release: { Task { await run.released() } })
            .card(padding: compact ? Theme.Spacing.small : Theme.Spacing.page, radius: Theme.Radius.panel)
            .frame(width: compact ? 150 : 200)
        }
        .padding(compact ? Theme.Spacing.small : Theme.Spacing.page)
        .background(Theme.pageBackground)
        // A full-screen cover does not take the dashboard's button shape with
        // it, so it is set again here: rounded rectangles, never capsules.
        .buttonBorderShape(.roundedRectangle(radius: Theme.Radius.button))
        .interactiveDismissDisabled(run.isRunning)
        .onChange(of: run.isRunning) { _, running in sawRunEnd = !running }
        // Saved once is enough: the button goes until the next run ends.
        .sheet(item: $saving) { SaveFreeRunSheet(library: library, draft: $0) { sawRunEnd = false } }
    }

    /// The run that just ended, as a profile to save, or `nil`.
    private func draft(_ run: FreeRunController) -> FreeRunDraft? {
        guard sawRunEnd else { return nil }
        let last = model.samples.last?.sample
        let weight = model.weightComesFromMachine ? last?.weight : model.scaleSamples.last?.weight
        return FreeRunDraft(
            trace: run.lastTrace, pumpedMl: last?.pumpedVolumeMl, weight: weight,
            name: "Free run " + Date().formatted(date: .abbreviated, time: .shortened))
    }

    private func measured(_ run: FreeRunController) -> Double? {
        run.priority == .pressure ? model.state.telemetry?.pressure : pumpFlow(run)
    }

    /// Pump flow, mL/s. During a run it is the pumped-volume rise, as the
    /// dashboard tile shows it: the machine's own flow register is whole mL/s,
    /// so it reads 1 at a real 1.7. Between runs the samples are the
    /// last run's, so the live register (0 with the pump off) is the true one.
    private func pumpFlow(_ run: FreeRunController) -> Double? {
        guard let telemetry = model.state.telemetry else { return nil }
        guard run.isRunning else { return telemetry.flow }
        return ChartSeries.latestPumpFlow(model.samples.map(\.sample)) ?? telemetry.flow
    }

    private func header(_ run: FreeRunController) -> some View {
        HStack(spacing: Theme.Spacing.card) {
            Button("Close") { dismiss() }
                .buttonStyle(.bordered)
                .disabled(run.isRunning)
                .accessibilityHint("Closes free run. Not available while a run is on.")
            Text("Free run").font(.title2.weight(.semibold))
            Picker(
                "Hold steady",
                selection: Binding(get: { run.priority }, set: { run.setPriority($0) })
            ) {
                ForEach(FreeRunPriority.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 260)
            .disabled(run.isRunning)
            Spacer(minLength: 0)
            clock(run)
        }
        .padding(.horizontal, compact ? Theme.Spacing.card : Theme.Spacing.page)
        .padding(.vertical, compact ? Theme.Spacing.tight : Theme.Spacing.small)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
    }

    /// The machine's own shot clock against the 60 s at which it ends a free
    /// run (`LITA-FREE-MODE-ENDS-AT-60S`). Before a run the clock still holds
    /// the last one's, so it is not shown.
    private func clock(_ run: FreeRunController) -> some View {
        let seconds = run.isRunning ? model.state.telemetry?.elapsedTime ?? 0 : nil
        return VStack(alignment: .trailing, spacing: Theme.Spacing.tight) {
            Text(seconds.map { String(format: "%.0f s / 60 s", $0) } ?? "Ready")
                .font(.title3.monospacedDigit())
            ProgressView(value: min((seconds ?? 0) / 60, 1))
                .frame(width: 140)
                .tint(.indigo)
        }
    }

    private func readouts(_ run: FreeRunController) -> some View {
        let telemetry = model.state.telemetry
        return HStack(spacing: Theme.Spacing.small) {
            ReadoutTile(
                label: "Setpoint", value: String(format: "%.1f", run.value), unit: run.priority.unit,
                compact: compact, tint: run.priority == .flow ? .blue : .green)
            ReadoutTile(
                label: "Pressure", value: telemetry.map { String(format: "%.1f", $0.pressure) }, unit: "bar",
                compact: compact)
            ReadoutTile(
                label: "Pump flow", value: pumpFlow(run).map { String(format: "%.1f", $0) }, unit: "ml/s",
                compact: compact)
            ReadoutTile(
                label: "In the cup", value: model.currentWeight.map { String(format: "%.1f", $0) }, unit: "g",
                compact: compact)
        }
        .fixedSize(horizontal: false, vertical: true)
        .card(padding: Theme.Spacing.small, radius: Theme.Radius.panel)
    }

    @ViewBuilder
    private func action(_ run: FreeRunController) -> some View {
        let height: CGFloat = compact ? 52 : 76
        if run.isRunning {
            Button {
                Task { await model.emergencyStop() }
            } label: {
                Text("STOP")
                    .font(.title2.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: height)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        } else {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                HStack(spacing: Theme.Spacing.small) {
                    HoldToConfirmButton(
                        title: "Hold to start",
                        systemImage: "play.fill",
                        tint: .indigo,
                        minHeight: height,
                        confirm: { await model.confirmAction(address: LitaCoil.freeMode) },
                        send: { await run.start() })
                    .disabled(model.state.shot.isRunning)
                    if let draft = draft(run) {
                        Button {
                            saving = draft
                        } label: {
                            Text("Save as profile")
                                .font(.title3.weight(.semibold))
                                .frame(minHeight: height)
                        }
                        .buttonStyle(.bordered)
                        .tint(.indigo)
                    }
                }
                Text("A run starts at 0. Drag the slider up to build \(run.priority.title.lowercased()); "
                    + "the machine ends it at 60 s.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The measured run against the setpoint the operator held, on the machine's
/// 60 s. The setpoint is drawn as the target is on the dashboard: dashed, green
/// for pressure and blue for flow.
struct FreeRunChart: View {
    let samples: [ShotSample]
    let weights: [(time: Double, value: Double)]
    let trace: FreeRunTrace?
    let isRunning: Bool
    let clock: Double?
    let ceiling: Double

    /// The trace as steps, held out to now while the run is on.
    private var steps: [FreeRunTrace.Point] {
        guard var points = trace?.points, let last = points.last else { return [] }
        if isRunning, let clock, clock > last.clock {
            points.append(.init(clock: clock, value: last.value))
        }
        return points
    }

    private var setpointColor: Color { trace?.priority == .flow ? .blue : .green }

    var body: some View {
        Chart {
            ShotTraces(samples: samples, weights: weights, ceiling: ceiling)
            ForEach(Array(steps.enumerated()), id: \.offset) { item in
                LineMark(
                    x: .value("Time", item.element.clock),
                    y: .value("Setpoint", item.element.value),
                    series: .value("Series", "setpoint"))
                .interpolationMethod(.stepEnd)
                .foregroundStyle(setpointColor.opacity(0.6))
                .lineStyle(StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
            }
        }
        .chartXScale(domain: 0...max(60, (clock ?? 0) + 2))
        .chartYScale(domain: 0...ceiling)
        .temperatureAxis(ceiling: ceiling)
        .chartXAxisLabel("seconds")
        .card(padding: Theme.Spacing.card, radius: Theme.Radius.panel)
    }
}

/// A full-height fader for the free-run setpoint, 0 at the bottom.
///
/// **Relative, like a mixing-desk fader**: a drag moves the value by how far
/// the finger travels, from wherever it was. Touching the track never jumps it,
/// so a tap near the top cannot send 12 bar. A line marks where the machine
/// actually is, which lags the setpoint by about a second.
struct SetpointFader: View {
    let value: Double
    let measured: Double?
    let priority: FreeRunPriority
    let isEnabled: Bool
    let change: (Double) -> Void
    let release: () -> Void

    @State private var dragStart: Double?
    private let full = FreeRunPriority.fullScale
    private var tint: Color { priority == .flow ? .blue : .green }

    var body: some View {
        VStack(spacing: Theme.Spacing.small) {
            VStack(spacing: 0) {
                Text(String(format: "%.1f", value))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                Text(priority.unit).font(.subheadline).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                let height = geo.size.height
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: Theme.Radius.tile).fill(Theme.tileBackground)
                    RoundedRectangle(cornerRadius: Theme.Radius.tile)
                        .fill(tint.opacity(0.35))
                        .frame(height: height * value / full)
                    ticks(height: height)
                    if let measured {
                        Capsule()
                            .fill(Color.primary)
                            .frame(height: 3)
                            .padding(.horizontal, Theme.Spacing.small)
                            .offset(y: -height * min(max(measured, 0), full) / full)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
                .gesture(drag(height: height), including: isEnabled ? .all : .none)
            }
        }
        .opacity(isEnabled ? 1 : 0.5)
        .sensoryFeedback(.selection, trigger: Int(value))
        .accessibilityElement()
        .accessibilityLabel("Free run \(priority.title.lowercased()) setpoint")
        .accessibilityValue(String(format: "%.1f %@", value, priority.unit))
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            switch direction {
            case .increment: change(min(value + 0.5, full))
            case .decrement: change(max(value - 0.5, 0))
            @unknown default: return
            }
            release()
        }
    }

    private func ticks(height: CGFloat) -> some View {
        ForEach(0...Int(full), id: \.self) { mark in
            HStack(spacing: Theme.Spacing.tight) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.6))
                    .frame(width: mark % 3 == 0 ? 22 : 10, height: 1)
                if mark % 3 == 0 {
                    Text("\(mark)").font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, Theme.Spacing.small)
            .frame(height: 16)
            .offset(y: 8 - height * CGFloat(mark) / full)
        }
        .accessibilityHidden(true)
    }

    private func drag(height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { gesture in
                let start = dragStart ?? value
                if dragStart == nil { dragStart = start }
                let moved = start - gesture.translation.height / max(height, 1) * full
                change(min(max((moved * 10).rounded() / 10, 0), full))
            }
            .onEnded { _ in
                dragStart = nil
                release()
            }
    }
}
