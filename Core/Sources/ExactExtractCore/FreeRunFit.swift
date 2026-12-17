/// A free run as stages a profile can replay.
///
/// A free run is a setpoint the operator moved by hand. A profile is a list of
/// stages, each a target held for whole seconds (the firmware multiplies stage
/// time by 1000, the mode-2 frame investigation), at most ``BrewCurveLayout/maxStages`` of them in one
/// slot. So the trace is averaged over each second of the run and the
/// seconds are grouped into the fewest holds that stay within ``tolerance`` of
/// it, at the run's priority, in mode 1 (mode 2 is refused).
///
/// ### What is kept, and what is left out
///
/// * **The lead-in at 0 is kept**, as a 0 stage of ``leadIn`` whole
///   seconds, so a replay's later stages begin when the original's did. A run
///   starts at 0 because the session sends `[0, 0]` first, but the pump ran
///   through that stretch in the original too. Dropping it made a replay run
///   as early as the stretch was long. A wait under half a second is not
///   worth a stage of its own.
/// * **The wind-down to 0 is left out.** A profiled run holds its last stage
///   until the weight or volume target (`TheHoldAfterTheLastStage`), so a last
///   stage of 0 could pump nothing and never reach its target. The stages end
///   where the slider last went back to 0.
///
/// A pause the operator held at 0 in between is kept as a 0 stage too, the
/// same request the run made. What the machine does in a 0 stage is
/// (unverified): checked against the firmware it still calls `actuator_on(2)`, and a
/// stage's wait does not turn the pump off either, so neither is a known pump
/// stop. That a 0 stage pumps the way a live 0 setpoint did is (unverified)
/// until a replay is compared against its original.
///
/// The flow unit of a stage is the open the curve-encoding decode question. A free run's flow is
/// ml/s ×10 (`LITA-058B-SCALE-X10`); that a stage's ×10 flow is the same unit
/// is (unverified) until a replay is compared against its original.
public struct FreeRunFit: Sendable, Equatable {

    /// The run's priority, which every stage holds.
    public let priority: FreeRunPriority

    /// The stages, in order.
    public let stages: [BrewStage]

    /// The run's clock, in seconds, at which the first stage begins: 0 when the
    /// stages open with the lead-in, else where the slider first left 0.
    public let startsAt: Double

    /// Whole seconds the stages open at 0, for the stretch the slider sat there
    /// before its first move. 0 when that was under half a second.
    public let leadIn: Int

    /// The largest difference, in bar or ml/s, between a stage and the run's
    /// setpoint averaged over any second it covers.
    public let worstError: Double

    /// How far a stage may sit from any second of the run it covers, in bar or
    /// ml/s, before the run needs another stage. The fader steps in 0.1, and
    /// the machine follows the setpoint about a second behind it, so finer than
    /// this is detail nobody steered for.
    public static let defaultTolerance = 0.3

    /// Fit `trace`, or `nil` if the run never left 0.
    ///
    /// A run still on has no end, so it is fitted to its last point.
    public init?(
        trace: FreeRunTrace, tolerance: Double = defaultTolerance,
        maxStages: Int = BrewCurveLayout.maxStages
    ) {
        // The stages run from the slider first leaving 0 to it last going back
        // to 0, timed from those moments rather than from whole seconds of the
        // clock: a wind-down that fell mid-second would otherwise leave that
        // second's fraction of the old value as the last stage, and the last
        // stage is the one held until the target.
        guard maxStages > 0,
            let firstLive = trace.points.firstIndex(where: { Self.tenths($0.value) > 0 }),
            let lastLive = trace.points.lastIndex(where: { Self.tenths($0.value) > 0 })
        else { return nil }
        let start = trace.points[firstLive].clock
        let runEnd = trace.endClock ?? trace.points.last?.clock ?? start
        let end =
            lastLive + 1 < trace.points.count
            ? min(trace.points[lastLive + 1].clock, runEnd) : runEnd
        let seconds = Int((end - start).rounded())
        guard seconds > 0 else { return nil }
        // One value per second, at the 0.1 the stage registers carry.
        let perSecond = (0..<seconds).map { second in
            let from = start + Double(second)
            return Self.tenths(trace.mean(from: from, to: min(from + 1, end)))
        }
        guard let first = perSecond.firstIndex(where: { $0 > 0 }),
            let last = perSecond.lastIndex(where: { $0 > 0 })
        else { return nil }
        let run = Array(perSecond[first...last])

        // The run began at clock 0 with the slider at 0, so the stretch before
        // its first move is a 0 stage ahead of the rest. It takes
        // stage slots out of the same budget; if it would take them all, the
        // run's own moves matter more and it is left off. It lasts until the
        // run's first stage, not the slider's first touch: a nudge too brief
        // to round above 0 is no stage, so its seconds belong to the wait.
        var leadIn = Int(max(start + Double(first), 0).rounded())
        var leadStages = Self.holds(seconds: leadIn, value: 0, priority: trace.priority)
        if leadStages.count >= maxStages {
            leadIn = 0
            leadStages = []
        }

        let segments = Self.fewestHolds(
            run, tolerance: tolerance, maxStages: maxStages - leadStages.count)
        var stages = leadStages
        var worst = 0.0
        for segment in segments {
            let value = Self.tenths(run[segment].reduce(0, +) / Double(segment.count))
            worst = max(worst, run[segment].map { abs($0 - value) }.max() ?? 0)
            stages += Self.holds(seconds: segment.count, value: value, priority: trace.priority)
        }
        self.priority = trace.priority
        self.stages = stages
        self.leadIn = leadIn
        self.startsAt = leadIn > 0 ? 0 : start + Double(first)
        // Both sides are in tenths, so this only clears floating-point noise.
        self.worstError = Self.tenths(worst)
    }

    /// Seconds from the first stage's start to the last stage's end.
    public var duration: Int { stages.reduce(0) { $0 + $1.time } }

    /// The stages as steps on the run's clock, for drawing over the trace:
    /// each stage's value from where it starts, and the last value again where
    /// the stages end.
    public var steps: [FreeRunTrace.Point] {
        var clock = startsAt
        var points: [FreeRunTrace.Point] = []
        for stage in stages {
            points.append(.init(clock: clock, value: value(of: stage)))
            clock += Double(stage.time)
        }
        if let last = points.last { points.append(.init(clock: clock, value: last.value)) }
        return points
    }

    /// The recipe that replays this fit, ending on `water` ml pumped, or on
    /// `weight` g in the cup when `byWeight` is set and there is a weight.
    ///
    /// Each stage carries its own target (`variableSpeed`), which a flow run
    /// needs: otherwise every stage would get the recipe-level flow.
    public func recipe(name: String, water: Int, weight: Int?, byWeight: Bool) -> SlotRecipe {
        SlotRecipe(
            name: name, slot: .key1, mode: .constantPressure,
            brewByWeight: byWeight && (weight ?? 0) > 0, variableSpeed: true,
            directExtraction: false, water: water, weight: weight ?? 0, stages: stages)
    }

    private func value(of stage: BrewStage) -> Double {
        priority == .pressure ? stage.bar : stage.flow
    }

    /// `seconds` held at `value`. A hold longer than the 16-bit millisecond
    /// slot wraps, so it goes in as consecutive stages of the same
    /// value. None for 0 seconds.
    private static func holds(
        seconds: Int, value: Double, priority: FreeRunPriority
    ) -> [BrewStage] {
        var stages: [BrewStage] = []
        var remaining = seconds
        while remaining > 0 {
            let time = min(remaining, CurveLimits.time.upperBound)
            stages.append(stage(seconds: time, value: value, priority: priority))
            remaining -= time
        }
        return stages
    }

    private static func stage(seconds: Int, value: Double, priority: FreeRunPriority) -> BrewStage {
        switch priority {
        case .pressure: BrewStage(time: seconds, bar: value, priority: .pressure)
        case .flow: BrewStage(time: seconds, flow: value, priority: .flow)
        }
    }

    private static func tenths(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    /// Split `values` into the fewest runs of consecutive seconds, at most
    /// `maxStages`, whose rounded means are all within `tolerance` of every
    /// second they cover. For each count, the split with the least squared
    /// error, found exactly: a free run is at most a minute, so this is a few
    /// thousand steps.
    static func fewestHolds(_ values: [Double], tolerance: Double, maxStages: Int) -> [Range<Int>] {
        let count = values.count
        var sum = [0.0], squares = [0.0]
        for value in values {
            sum.append(sum.last! + value)
            squares.append(squares.last! + value * value)
        }
        func cost(_ start: Int, _ end: Int) -> Double {
            let total = sum[end] - sum[start]
            return squares[end] - squares[start] - total * total / Double(end - start)
        }
        let limit = min(maxStages, count)
        // best[k][end]: least error splitting values[0..<end] into k runs;
        // from[k][end]: where the last of those runs starts.
        var best = [[Double]](repeating: [Double](repeating: .infinity, count: count + 1), count: limit + 1)
        var from = [[Int]](repeating: [Int](repeating: 0, count: count + 1), count: limit + 1)
        best[0][0] = 0
        var chosen: [Range<Int>] = [0..<count]
        for runs in 1...limit {
            for end in runs...count {
                for start in (runs - 1)..<end where best[runs - 1][start] < .infinity {
                    let candidate = best[runs - 1][start] + cost(start, end)
                    if candidate < best[runs][end] {
                        best[runs][end] = candidate
                        from[runs][end] = start
                    }
                }
            }
            var split: [Range<Int>] = []
            var end = count
            for k in stride(from: runs, through: 1, by: -1) {
                let start = from[k][end]
                split.insert(start..<end, at: 0)
                end = start
            }
            chosen = split
            let fits = split.allSatisfy { range in
                let mean = tenths(values[range].reduce(0, +) / Double(range.count))
                return values[range].allSatisfy { abs($0 - mean) <= tolerance + 1e-9 }
            }
            if fits { break }
        }
        return chosen
    }
}
