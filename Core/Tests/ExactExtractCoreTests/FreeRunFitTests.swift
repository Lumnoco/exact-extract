import Testing

@testable import ExactExtractCore

/// A free run as stages a profile can replay.
@Suite("Free run fit")
struct FreeRunFitTests {

    private func trace(
        _ points: [(Double, Double)], end: Double?, priority: FreeRunPriority = .pressure
    ) -> FreeRunTrace {
        FreeRunTrace(
            priority: priority, points: points.map { .init(clock: $0.0, value: $0.1) },
            endClock: end)
    }

    @Test("A held setpoint is one stage, after the slider's wait at 0")
    func oneHold() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 0), (2, 9)], end: 30)))
        #expect(fit.stages == [
            BrewStage(time: 2, bar: 0, priority: .pressure),
            BrewStage(time: 28, bar: 9, priority: .pressure),
        ])
        #expect(fit.leadIn == 2)
        #expect(fit.startsAt == 0)
        #expect(fit.worstError == 0)
    }

    @Test("A wait at 0 under half a second is not a stage, and the stages start at the move")
    func shortWaitIsNotAStage() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 0), (0.4, 6)], end: 10)))
        #expect(fit.stages == [BrewStage(time: 10, bar: 6, priority: .pressure)])
        #expect(fit.leadIn == 0)
        #expect(fit.startsAt == 0.4)
    }

    @Test("The lead-in takes a stage slot, and is left off rather than cost the run its own")
    func leadInSharesTheStageBudget() throws {
        let points = [(0.0, 0.0), (2, 4), (6, 8)]
        let two = try #require(FreeRunFit(trace: trace(points, end: 12), maxStages: 2))
        #expect(two.stages.count == 2 && two.leadIn == 2)
        #expect(two.stages.first == BrewStage(time: 2, bar: 0, priority: .pressure))
        let one = try #require(FreeRunFit(trace: trace(points, end: 12), maxStages: 1))
        #expect(one.stages.count == 1 && one.leadIn == 0)
        #expect(one.startsAt == 2)
    }

    @Test("The slider's leading 0 is kept, so a replay's first ask lands when the original's did")
    func leadingZeroIsKept() throws {
        // Free run 92 as it was saved on 2026-10-12: the slider sat at 0 for
        // 1.7 s with the pump running, and the fit used to start the stages at
        // 2.2 bar, so the replay (shots 94 and 95) ran about 2 s ahead.
        let fit = try #require(
            FreeRunFit(
                trace: trace(
                    [
                        (0, 0), (1.7, 2.2), (2.3, 2.8), (3.3, 2.9), (5.3, 3.5), (7, 4),
                        (9, 1.3), (9.6, 1.1),
                    ], end: 13.2)))
        // A replay's own clock starts at 0: where each stage begins on it.
        var clock = 0
        var asks: [(clock: Int, bar: Double)] = []
        for stage in fit.stages {
            asks.append((clock, stage.bar))
            clock += stage.time
        }
        let firstAsk = try #require(asks.first { $0.bar > 0 })
        #expect(abs(Double(firstAsk.clock) - 1.7) <= 0.5, "starts at \(firstAsk.clock) s, not 1.7 s")
        #expect(fit.stages.first == BrewStage(time: 2, bar: 0, priority: .pressure))
        #expect(fit.startsAt == 0)
    }

    @Test("A move mid-second averages that second")
    func partialSecond() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 0), (1, 4), (2.5, 6)], end: 10)))
        #expect(fit.stages.map(\.time) == [1, 1, 1, 7])
        #expect(fit.stages.map(\.bar) == [0, 4, 5, 6])
        #expect(fit.startsAt == 0)
    }

    @Test("The stages after the lead-in are timed from the first move, even mid-second")
    func liveStagesStartAtTheFirstMove() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 0), (1.5, 6)], end: 10)))
        #expect(fit.stages == [
            BrewStage(time: 2, bar: 0, priority: .pressure),
            BrewStage(time: 9, bar: 6, priority: .pressure),
        ])
    }

    @Test("A wind-down mid-second leaves no low fraction as the last stage, the one held to the target")
    func windDownMidSecond() throws {
        // The screenshot case: 6 bar until 31.3 s, then 0. Averaging whole
        // clock seconds gave a last stage of 1.8 bar.
        for (down, seconds) in [(31.3, 30), (31.6, 31)] {
            let fit = try #require(FreeRunFit(trace: trace([(0, 0), (1, 6), (down, 0)], end: 33)))
            #expect(fit.stages == [
                BrewStage(time: 1, bar: 0, priority: .pressure),
                BrewStage(time: seconds, bar: 6, priority: .pressure),
            ])
        }
    }

    @Test("The wind-down to 0 is left off, so the last stage still pumps")
    func windDown() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 0), (1, 9), (20, 0)], end: 25)))
        #expect(fit.stages == [
            BrewStage(time: 1, bar: 0, priority: .pressure),
            BrewStage(time: 19, bar: 9, priority: .pressure),
        ])
        #expect(fit.stages.last.map { $0.bar > 0 } == true)
    }

    @Test("A nudge too brief to make a stage still counts toward the lead-in, so the replay is not early")
    func briefNudgeBeforeTheMove() throws {
        // The slider touched 0.3 bar for 0.1 s at 2 s, back to 0, then 8 bar
        // at 5 s. The nudge rounds to 0, so it is no stage of its own, but the
        // wait before the 8 bar ask still has to last the full 5 s.
        let fit = try #require(
            FreeRunFit(trace: trace([(0, 0), (2, 0.3), (2.1, 0), (5, 8)], end: 15)))
        var clock = 0
        var firstAsk: Int?
        for stage in fit.stages {
            if stage.bar > 0, firstAsk == nil { firstAsk = clock }
            clock += stage.time
        }
        let ask = try #require(firstAsk)
        #expect(abs(Double(ask) - 5) <= 0.5, "the 8 bar ask starts at \(ask) s, not 5 s")
    }

    @Test("A pause at 0 between two holds is kept as a 0 stage")
    func pause() throws {
        let fit = try #require(
            FreeRunFit(trace: trace([(0, 0), (1, 9), (10, 0), (15, 9)], end: 25)))
        #expect(fit.stages.map(\.time) == [1, 9, 5, 10])
        #expect(fit.stages.map(\.bar) == [0, 9, 0, 9])
    }

    @Test("A flow run holds flow, at priority 1, with bar 0")
    func flowRun() throws {
        let fit = try #require(
            FreeRunFit(trace: trace([(0, 0), (1, 2.5), (6, 4)], end: 16, priority: .flow)))
        #expect(fit.stages == [
            BrewStage(time: 1, flow: 0, priority: .flow),
            BrewStage(time: 5, flow: 2.5, priority: .flow),
            BrewStage(time: 10, flow: 4, priority: .flow),
        ])
    }

    @Test("Small wobbles inside the tolerance do not cost a stage")
    func wobble() throws {
        let fit = try #require(
            FreeRunFit(trace: trace([(0, 0), (1, 8.9), (5, 9.1), (9, 9.0)], end: 20)))
        #expect(fit.stages == [
            BrewStage(time: 1, bar: 0, priority: .pressure),
            BrewStage(time: 19, bar: 9, priority: .pressure),
        ])
        #expect(fit.worstError <= FreeRunFit.defaultTolerance)
    }

    @Test("A run with more detail than a slot holds gets 18 stages and says how far off")
    func tooMuchDetail() throws {
        // Up to 12 bar and back down to 1 at a bar a second, the fader moved
        // every quarter second: no two seconds sit within the tolerance of one
        // value, so 24 seconds would need 24 stages.
        let points = (0...92).map { index -> (Double, Double) in
            let clock = Double(index) / 4
            return (clock, clock <= 12 ? clock : 24 - clock)
        }
        let fit = try #require(FreeRunFit(trace: trace(points, end: 24)))
        #expect(fit.stages.count == BrewCurveLayout.maxStages)
        #expect(fit.duration == 24)
        #expect(fit.worstError > FreeRunFit.defaultTolerance)
        #expect(fit.worstError < 1)
    }

    @Test("A ramp takes no more stages than the tolerance needs")
    func fewest() throws {
        // 0 → 3 bar over 6 s, then held: a 0.3 bar tolerance needs a stage per
        // ~0.6 bar of ramp, not one per second.
        let points = (0...24).map { (Double($0) / 4, Double($0) / 8) } + [(6.25, 3)]
        let fit = try #require(FreeRunFit(trace: trace(points, end: 20)))
        #expect(fit.stages.count < 7)
        #expect(fit.worstError <= FreeRunFit.defaultTolerance)
        #expect(fit.duration == 20)
    }

    @Test("A hold past 65 s goes in as two stages, since longer wraps")
    func longHold() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 5)], end: 70)))
        #expect(fit.stages.map(\.time) == [65, 5])
        #expect(fit.stages.allSatisfy { $0.bar == 5 })
    }

    @Test("A run that never left 0, or never ran, has no fit")
    func nothingToFit() {
        #expect(FreeRunFit(trace: trace([(0, 0)], end: 30)) == nil)
        #expect(FreeRunFit(trace: trace([], end: nil)) == nil)
        #expect(FreeRunFit(trace: trace([(0, 9)], end: 0.2)) == nil)
    }

    @Test("A run still on is fitted to its last point")
    func runStillOn() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 0), (1, 6), (8, 6)], end: nil)))
        #expect(fit.stages == [
            BrewStage(time: 1, bar: 0, priority: .pressure),
            BrewStage(time: 7, bar: 6, priority: .pressure),
        ])
    }

    @Test("Steps start where the stages start and end where they end")
    func steps() throws {
        let fit = try #require(
            FreeRunFit(trace: trace([(0, 0), (2, 4), (6, 8)], end: 12)))
        #expect(fit.steps == [
            .init(clock: 0, value: 0), .init(clock: 2, value: 4), .init(clock: 6, value: 8),
            .init(clock: 12, value: 8),
        ])
    }

    @Test("The recipe keeps both targets and encodes; weight only with a weight")
    func recipe() throws {
        let fit = try #require(FreeRunFit(trace: trace([(0, 0), (1, 9)], end: 25)))
        let byVolume = fit.recipe(name: "Free", water: 52, weight: 36, byWeight: false)
        #expect(byVolume.water == 52 && byVolume.weight == 36 && !byVolume.brewByWeight)
        #expect(byVolume.mode == .constantPressure && byVolume.variableSpeed)
        #expect(try !BrewCurveEncoder.encode(byVolume).isEmpty)
        let byWeight = fit.recipe(name: "Free", water: 52, weight: 36, byWeight: true)
        #expect(byWeight.brewByWeight)
        #expect(try !BrewCurveEncoder.encode(byWeight).isEmpty)
        let noScale = fit.recipe(name: "Free", water: 52, weight: nil, byWeight: true)
        #expect(!noScale.brewByWeight && noScale.weight == 0)
    }

    @Test("A trace's mean weights each value by how long it held")
    func mean() {
        let run = trace([(0, 0), (1, 4), (1.5, 8)], end: 3)
        #expect(run.mean(from: 1, to: 2) == 6)
        #expect(run.mean(from: 0, to: 1) == 0)
        #expect(run.value(at: 1.2) == 4)
    }
}
