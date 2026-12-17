import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

private func telemetry(elapsed: Double?, pressure: Double = 9, weight: Double = 0)
    -> LitaTelemetry
{
    LitaTelemetry(
        elapsedTime: elapsed, warningNumber: 0, steamTemperature: 123.4,
        brewTemperature: 93.2, pressure: pressure, targetPressure: min(pressure, 12),
        pumpedVolumeMl: 0, pumpActiveTime: 0, scaleWeightWholeGrams: Int(weight), weight: weight,
        targetVolumeMl: 0, targetWeightGrams: 0, flow: 2.1,
        scaleFlow: 1.8, waterLevel: 320, waterTemperature: 92.5, registers: [])
}

/// Drive state and recorder together, the way `LitaSession` does, so the
/// recorder is always tested against states the reducer actually produces.
private struct Rig {
    var state = MachineState()
    var recorder = ShotRecorder(sampleLimit: 600)

    init(sampleLimit: Int = 600) {
        recorder = ShotRecorder(sampleLimit: sampleLimit)
        feed(.linkStateChanged(.ready))
        // One priming report, because the reducer's first telemetry sample can
        // only ever establish a baseline: register 1 holds the last
        // shot's duration indefinitely, so a single sample cannot distinguish a
        // running clock from a frozen one. A real client is several reports into
        // the stream before anything interesting happens; the rig should be too.
        feed(.telemetryReported(telemetry(elapsed: nil)))
    }

    /// `at` is the clock the *reducer* is given, not one the recorder reads —
    /// it has none. Passing it explicitly is what makes a three-minute pause
    /// testable: the segment boundaries are the reducer's
    /// `observedStart` and `lastElapsedAt`, so a test that wants a gap has to
    /// supply the wall time on both sides of it.
    mutating func feed(_ event: MachineEvent, at now: Date = Date()) {
        let derived = MachineReducer.reduce(&state, event, at: now)
        recorder.observe(event, state: state)
        for event in derived { recorder.observe(event, state: state) }
    }

    mutating func report(
        _ elapsed: Double?, pressure: Double = 9, weight: Double = 0, at now: Date = Date()
    ) {
        feed(
            .telemetryReported(telemetry(elapsed: elapsed, pressure: pressure, weight: weight)),
            at: now)
    }

    mutating func scale(_ elapsed: Double, weight: Double, flow: Double = 1.8) {
        recorder.observe(scale: weightReport(elapsed: elapsed, weight: weight, flow: flow))
    }
}

/// A weight report as the scale sends them. `elapsed` is the scale's own timer.
private func weightReport(elapsed: Double, weight: Double, flow: Double = 1.8)
    -> BookooWeightReport
{
    BookooWeightReport(
        elapsed: .milliseconds(Int(elapsed * 1000)),
        unit: .grams,
        weight: weight,
        flowRate: flow,
        batteryPercent: 80,
        standby: .seconds(300),
        buzzerLevel: 3,
        flowSmoothing: true,
        raw: [0x03, 0x0B, UInt8(clamping: Int(elapsed))])
}

@Suite("Shot recorder")
struct ShotRecorderTests {

    @Test("Samples accumulate only while the machine reports a running shot")
    func accumulatesDuringShot() {
        var rig = Rig()

        rig.report(nil)  // idle — nothing to plot
        #expect(rig.recorder.samples.isEmpty)

        rig.report(1.0, weight: 1)
        rig.report(2.0, weight: 3)
        #expect(rig.recorder.samples.count == 2)
        #expect(rig.recorder.samples.map(\.time) == [1.0, 2.0])
        #expect(rig.recorder.wallClockDuration == 2.0)
    }

    /// A resume continues the extraction rather than replacing it.
    ///
    /// This used to assert the opposite — that a new shot cleared the previous
    /// one's series — which is right about the *machine* and wrong about the
    /// operator. Stopping mid-shot to check something and starting again is one
    /// extraction, and clearing here threw away everything before the pause.
    @Test("A resumed shot continues the series on a monotonic clock")
    func resumeContinuesTheSeries() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(25.0)
        rig.report(nil)  // the operator stops mid-shot

        // The samples survive the end of the segment so the graph stays up…
        #expect(rig.recorder.samples.count == 2)
        #expect(rig.recorder.segmentCount == 1)

        // …and the machine's clock restarting does not reset the axis: the new
        // segment is offset by where the last one finished, so 0.5 s into
        // segment two is 25.5 s into the extraction.
        rig.report(0.5)
        #expect(rig.recorder.samples.count == 3)
        #expect(rig.recorder.samples.map(\.time) == [1.0, 25.0, 25.5])
        #expect(rig.recorder.segmentCount == 2)
        #expect(
            rig.recorder.wallClockDuration == 25.5,
            "a paused extraction must not report only its last segment")
    }

    /// Only the operator ends an extraction. Two full stop/start cycles stay
    /// one series with one monotonic axis.
    @Test("Several pauses stay one extraction until the series is cleared")
    func severalPausesStayOneExtraction() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(10.0)
        rig.report(nil)
        rig.report(0.5)
        rig.report(4.0)
        rig.report(nil)
        rig.report(0.25)

        #expect(rig.recorder.samples.map(\.time) == [1.0, 10.0, 10.5, 14.0, 14.25])
        #expect(rig.recorder.segmentCount == 3)

        rig.recorder.clearSeries()
        #expect(rig.recorder.samples.isEmpty)
        #expect(rig.recorder.segmentCount == 0)

        // And the axis starts over, rather than carrying the old offset.
        rig.report(2.0)
        #expect(rig.recorder.samples.map(\.time) == [2.0])
    }

    /// The offset is not applied to an ordinary shot, which is the case that
    /// has to stay byte-identical: every archived shot before the paused-extraction work is one
    /// segment, and the axis had better still mean what those rows say it does.
    @Test("An uninterrupted shot is unchanged")
    func uninterruptedShotIsUnchanged() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(2.0)
        rig.report(3.0)
        #expect(rig.recorder.samples.map(\.time) == [1.0, 2.0, 3.0])
        #expect(rig.recorder.segmentCount == 1)
    }

    // MARK: Segment boundaries

    @Test("An uninterrupted shot records one segment, starting the axis at zero")
    func oneSegmentForAnOrdinaryShot() {
        let clock = Date()
        var rig = Rig()
        rig.report(1.0, at: clock)
        rig.report(2.0, at: clock.addingTimeInterval(1))

        #expect(rig.recorder.segments.count == 1)
        #expect(rig.recorder.segments.first?.startedAt == clock)
        #expect(rig.recorder.segments.first?.endedAt == clock.addingTimeInterval(1))
        // The axis and the register agree for a shot pulled in one go, which is
        // the case that must stay identical to every row already archived.
        #expect(rig.recorder.segments.first?.axisOffset == 0)
    }

    /// The whole point of the table. The offset axis is the sum of the
    /// segments, so these two extractions produce identical `samples`; only the
    /// boundaries tell them apart.
    @Test("A three-minute pause and a three-second pause are told apart")
    func pauseDurationSurvives() {
        func pause(seconds: Double) -> ShotRecorder {
            let clock = Date()
            var rig = Rig()
            rig.report(1.0, at: clock)
            rig.report(25.0, at: clock.addingTimeInterval(24))
            rig.report(nil, at: clock.addingTimeInterval(25))
            rig.report(0.5, at: clock.addingTimeInterval(25 + seconds))
            return rig.recorder
        }

        let brief = pause(seconds: 3)
        let long = pause(seconds: 180)

        // Identical series, by construction: the axis carries the offset, not
        // the gap.
        #expect(brief.samples.map(\.time) == long.samples.map(\.time))

        // The gap is the second segment's start minus the first one's end. The
        // first segment ended when its clock last *moved*, at +24, not when the
        // machine stopped reporting at +25 — so the pause is one second longer
        // than the stop-to-start interval, and that second is real: nothing was
        // pouring during it.
        func gap(_ recorder: ShotRecorder) -> Double? {
            guard let first = recorder.segments.first, let end = first.endedAt,
                let second = recorder.segments.dropFirst().first
            else { return nil }
            return second.startedAt.timeIntervalSince(end)
        }
        #expect(gap(brief) == 4)
        #expect(gap(long) == 181)
    }

    @Test("A resumed segment records where it joins the axis")
    func segmentCarriesItsAxisOffset() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(25.0)
        rig.report(nil)
        rig.report(0.5)

        #expect(rig.recorder.segments.count == 2)
        // Which is where the last segment finished — the number that turns the
        // machine's restarted register 1 back into a monotonic axis, kept so the
        // two lists can never be re-joined wrongly.
        #expect(rig.recorder.segments.last?.axisOffset == 25.0)
        #expect(rig.recorder.samples.last?.time == 25.5)
    }

    /// A stopped machine goes on serving the finished shot's duration — register
    /// 1 froze at `51` for eighty seconds after one shot ended. Those
    /// repeats must not be charged to the segment.
    @Test("A segment ends when its clock last moved, not at the last report")
    func segmentEndIgnoresRepeatedReadings() {
        let clock = Date()
        var rig = Rig()
        rig.report(1.0, at: clock)
        rig.report(2.0, at: clock.addingTimeInterval(1))

        // The same elapsed value again, a second later: the machine is still
        // reporting, but the shot's clock has stopped.
        rig.report(2.0, at: clock.addingTimeInterval(2))

        #expect(rig.recorder.segments.first?.endedAt == clock.addingTimeInterval(1))
    }

    @Test("Three presses are three segments, in order")
    func severalSegments() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(10.0)
        rig.report(nil)
        rig.report(0.5)
        rig.report(4.0)
        rig.report(nil)
        rig.report(0.25)

        #expect(rig.recorder.segments.map(\.axisOffset) == [0, 10, 14])
        #expect(rig.recorder.segments.count == rig.recorder.segmentCount)
        // Ordered, and each one closed before the next opens — the property the
        // store's gap arithmetic depends on.
        let starts = rig.recorder.segments.map(\.startedAt)
        #expect(starts == starts.sorted())
        #expect(rig.recorder.segments.dropLast().allSatisfy { $0.endedAt != nil })
    }

    @Test("Clearing the series forgets the segments too")
    func clearForgetsSegments() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(nil)
        rig.report(0.5)
        #expect(rig.recorder.segments.count == 2)

        rig.recorder.clearSeries()
        #expect(rig.recorder.segments.isEmpty)

        // And the next press opens a first segment rather than resuming a filed
        // extraction — the segments carry the shot identity the recorder
        // compares against.
        rig.report(2.0)
        #expect(rig.recorder.segments.count == 1)
        #expect(rig.recorder.segments.first?.axisOffset == 0)
    }

    @Test("A dropped link discards the segments with the series")
    func disconnectClearsSegments() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(nil)
        rig.report(0.5)

        rig.feed(.linkStateChanged(.failed(.disconnected("radio"))))

        // A total spanning a stretch we could not watch is a number we are not
        // entitled to, and that includes the pauses inside it.
        #expect(rig.recorder.segments.isEmpty)
        #expect(rig.recorder.segmentCount == 0)
    }

    @Test("Trimming the sample cap does not trim the segments")
    func capDoesNotDropSegments() {
        var rig = Rig(sampleLimit: 3)
        rig.report(1.0)
        rig.report(2.0)
        rig.report(nil)
        for step in 1...5 { rig.report(Double(step) / 10) }

        // The cap exists to bound a machine reporting a stuck shot time. A
        // segment costs three numbers and needs a physical press, so the first
        // segment's boundary survives even after its samples have gone.
        #expect(rig.recorder.samples.count == 3)
        #expect(rig.recorder.segments.count == 2)
        #expect(rig.recorder.segments.first?.axisOffset == 0)
    }

    @Test("A shot's own first sample survives the shotStarted it derives")
    func firstSampleIsNotEatenByItsOwnDerivedEvent() {
        var rig = Rig()

        rig.report(0.1)

        // The reducer publishes cause before effect, so the first report of a
        // shot arrives *before* the `.shotStarted` it derives. A recorder that
        // cleared on `.shotStarted` would drop this sample every single time —
        // which is exactly what the first draft of this type did.
        #expect(rig.recorder.samples.map(\.time) == [0.1])
    }

    @Test("Feeding the derived events again changes nothing")
    func derivedEventsAreIdempotent() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(2.0)
        let before = rig.recorder

        for event in [MachineEvent.shotStarted, .reportingBecameLive, .shotEnded(duration: 2)] {
            rig.recorder.observe(event, state: rig.state)
        }

        #expect(rig.recorder == before)
    }

    @Test("A dropped link discards the series rather than splicing across the gap")
    func disconnectClears() {
        var rig = Rig()
        rig.report(1.0)
        rig.report(2.0)

        rig.feed(.linkStateChanged(.failed(.disconnected("radio"))))

        // Keeping these would let a reconnect append later samples onto an
        // earlier stretch and draw one continuous curve over a hole.
        #expect(rig.recorder.samples.isEmpty)
    }

    @Test("The sample cap drops the oldest, never the newest")
    func capDropsOldest() {
        var rig = Rig(sampleLimit: 5)
        for step in 1...9 {
            rig.report(Double(step))
        }

        #expect(rig.recorder.samples.count == 5)
        #expect(rig.recorder.samples.map(\.time) == [5, 6, 7, 8, 9])
    }

    @Test("Peak pressure is the maximum over the shot, not the latest reading")
    func peakPressure() {
        var rig = Rig()
        rig.report(1.0, pressure: 4)
        rig.report(2.0, pressure: 9.4)
        rig.report(3.0, pressure: 6)

        #expect(rig.recorder.peakPressure == 9.4)
    }

    @Test("A command that succeeded contributes nothing to the series")
    func commandsAreNotSamples() {
        var rig = Rig()
        rig.report(1.0)

        rig.feed(
            .commandCompleted(
                CommandOutcome(
                    id: UUID(), operation: .writeCoil(address: LitaCoil.make, on: true),
                    attempts: 1,
                    result: .succeeded(.coilWritten(address: LitaCoil.make, on: true)))))

        #expect(rig.recorder.samples.count == 1)
    }

    // MARK: The scale series

    @Test("The scale series records on the scale's own timer, not the machine's")
    func scaleSeriesUsesScaleClock() {
        var rig = Rig()
        rig.feed(.linkStateChanged(.ready))
        rig.report(1.0)
        rig.scale(0.5, weight: 2.0)
        rig.scale(1.5, weight: 9.4)

        #expect(rig.recorder.scaleSamples.map(\.time) == [0.5, 1.5])
        #expect(rig.recorder.scaleSamples.map(\.weight) == [2.0, 9.4])
        // The two series stay separate: the machine reported one sample, the
        // scale two, and neither was padded to match the other.
        #expect(rig.recorder.samples.count == 1)
        #expect(rig.recorder.finalScaleWeight == 9.4)
    }

    @Test("A scale sitting idle with its timer stopped records nothing")
    func idleScaleIsNotAShot() {
        var rig = Rig()
        // A scale on the counter reports weight continuously. Charting that
        // would draw a flat line through every gap between shots.
        rig.recorder.observe(scale: weightReport(elapsed: 0, weight: 18.0))

        #expect(rig.recorder.scaleSamples.isEmpty)
    }

    @Test("A restarted timer starts a new series rather than doubling back")
    func timerRestartStartsNewSeries() {
        var rig = Rig()
        rig.scale(1.0, weight: 5)
        rig.scale(2.0, weight: 12)
        // `tareAndStartTimer` at the top of the next shot.
        rig.scale(0.4, weight: 0.1)

        #expect(rig.recorder.scaleSamples.map(\.time) == [0.4])
    }

    /// The scale keeps pouring into the same cup across a pause.
    ///
    /// This too used to assert the opposite. The cup is not emptied when the
    /// operator stops to look at something, so the mass in it is still this
    /// extraction's yield — and `DashboardModel` no longer re-tares on a
    /// resume, which is what keeps the scale's own timer monotonic and stops
    /// `observe(scale:)` treating the resume as a restart.
    @Test("A resumed shot keeps the scale series")
    func resumeKeepsScaleSeries() {
        var rig = Rig()
        rig.report(1.0)
        rig.scale(1.0, weight: 6)
        rig.report(nil)  // the operator stops

        rig.report(0.5)  // and starts again
        rig.scale(2.0, weight: 11)

        #expect(
            rig.recorder.scaleSamples.map(\.weight) == [6, 11],
            "the cup was not emptied by the pause")
        #expect(rig.recorder.samples.map(\.time) == [1.0, 1.5])
    }

    @Test("The scale link dropping clears its series, without touching the machine's")
    func scaleLinkDropClearsOnlyItsOwnSeries() {
        var rig = Rig()
        rig.report(1.0)
        rig.scale(1.0, weight: 6)

        rig.recorder.clearScaleSeries()

        // Keeping samples across a scale dropout would splice two disjoint
        // stretches into one continuous-looking curve — the same rule the
        // machine series follows, applied to the link the event stream cannot
        // see.
        #expect(rig.recorder.scaleSamples.isEmpty)
        #expect(rig.recorder.samples.count == 1)
    }

    @Test("The scale series is bounded by the same sample limit")
    func scaleSeriesIsBounded() {
        var rig = Rig(sampleLimit: 3)
        for step in 1...5 { rig.scale(Double(step), weight: Double(step)) }

        #expect(rig.recorder.scaleSamples.map(\.time) == [3, 4, 5])
    }

    @Test("An empty recorder reports no wall-clock duration and no peak")
    func emptyRecorder() {
        let recorder = ShotRecorder()
        #expect(recorder.wallClockDuration == nil)
        #expect(recorder.peakPressure == nil)
        #expect(recorder.samples.isEmpty)
    }
}

// MARK: - Clearing at the end of a shot

/// `clearSeries()` exists so the dashboard can return to a resting state when a
/// shot ends. The recorder otherwise holds a finished trace until the next shot
/// displaces it, which left the live screen showing a shot that was over with
/// no way back short of pulling another one.
@Suite("Shot recorder — clearing")
struct ShotRecorderClearingTests {

    @Test("clearSeries drops both series")
    func clearsBoth() {
        var rig = Rig()
        rig.report(1)
        rig.report(2)
        rig.report(3)
        rig.scale(1, weight: 4)
        #expect(!rig.recorder.samples.isEmpty)
        #expect(!rig.recorder.scaleSamples.isEmpty)

        rig.recorder.clearSeries()
        #expect(rig.recorder.samples.isEmpty)
        #expect(rig.recorder.scaleSamples.isEmpty)
    }

    /// The point of resetting `currentShot`: without it the next report looks
    /// like a continuation of the cleared shot, so the recorder skips the
    /// `removeAll` that starts a fresh series and the two stretches splice.
    @Test("Reports after a clear start a fresh series rather than continuing")
    func nextShotIsFresh() {
        var rig = Rig()
        rig.report(1)
        rig.report(2)
        rig.recorder.clearSeries()

        // Same shot identity as before the clear — the case that would splice.
        rig.report(3)
        #expect(rig.recorder.samples.count == 1)
        #expect(rig.recorder.samples.first?.time == 3)
    }
}

// MARK: - Weight relayed through the machine

/// A telemetry report carrying a relayed scale reading, with control over the
/// two fields this path reads that the shared helper above fixes.
private func relayed(
    elapsed: Double?, weight: Double, scaleFlow: Double? = 1.8
) -> LitaTelemetry {
    LitaTelemetry(
        elapsedTime: elapsed, warningNumber: 0, steamTemperature: 123.4,
        brewTemperature: 93.2, pressure: 9, targetPressure: 9,
        pumpedVolumeMl: 0, pumpActiveTime: 0, scaleWeightWholeGrams: Int(weight),
        weight: weight, targetVolumeMl: 0, targetWeightGrams: 0,
        flow: 2.1, scaleFlow: scaleFlow, waterLevel: 320,
        waterTemperature: 92.5, registers: [])
}

/// The scale bound to the machine as an accessory, relayed through telemetry.
///
/// This is the configuration the owner actually runs, and the one where the
/// app's own Bookoo link cannot work at all: a peripheral does not advertise
/// while it is connected to something else, so a scan finds nothing even with
/// the scale powered on in the same room (Run 09 §3a).
@Suite("ShotRecorder — weight relayed through the machine")
struct RelayedWeightTests {

    @Test("A relayed reading is recorded while a shot is running")
    func recordsWhileRunning() {
        var recorder = ShotRecorder(sampleLimit: 600)
        recorder.observe(relayedWeight: relayed(elapsed: 3.4, weight: 12.4), shotIsRunning: true)
        #expect(recorder.scaleSamples.count == 1)
        #expect(recorder.scaleSamples[0].time == 3.4)
        #expect(recorder.scaleSamples[0].weight == 12.4)
        #expect(recorder.scaleSamples[0].flowRate == 1.8)
    }

    /// ⚠️ The load-bearing test on this path.
    ///
    /// The telemetry block **holds the previous shot's frozen values until a new
    /// shot starts** (Run 09 §3c: a capture opened still reading 12.3 s and
    /// 36.3 g from the shot before it). So a non-zero `elapsedTime` means "a
    /// shot happened", not "a shot is happening". Keying off the clock instead
    /// of the reducer's running flag would paste the last shot's final weight
    /// onto the front of every new series.
    @Test("A frozen reading from the last shot is not recorded")
    func ignoresFrozenTelemetryBetweenShots() {
        var recorder = ShotRecorder(sampleLimit: 600)
        // Exactly what Run 09 saw on opening a capture: the previous shot's
        // values, still being reported, with no shot running.
        recorder.observe(relayedWeight: relayed(elapsed: 12.3, weight: 36.3), shotIsRunning: false)
        #expect(recorder.scaleSamples.isEmpty)
    }

    @Test("A report with no shot clock is not recorded")
    func ignoresReportWithoutAClock() {
        var recorder = ShotRecorder(sampleLimit: 600)
        recorder.observe(relayedWeight: relayed(elapsed: nil, weight: 5), shotIsRunning: true)
        #expect(recorder.scaleSamples.isEmpty)
    }

    /// `scaleFlow` is `nil` during a clean because the vendor app stops updating
    /// it — the last value is stale, not current. Recording `0` says "no flow
    /// reading" rather than carrying a stale one forward into the series.
    @Test("A nil scale flow records as zero rather than carrying the last value")
    func nilScaleFlowRecordsAsZero() {
        var recorder = ShotRecorder(sampleLimit: 600)
        recorder.observe(
            relayedWeight: relayed(elapsed: 1.0, weight: 2.0, scaleFlow: 2.5), shotIsRunning: true)
        recorder.observe(
            relayedWeight: relayed(elapsed: 2.0, weight: 4.0, scaleFlow: nil), shotIsRunning: true)
        #expect(recorder.scaleSamples.map(\.flowRate) == [2.5, 0])
    }

    /// The relay has no Bookoo frame to keep. Synthesising one would put bytes
    /// in the archive that no scale ever sent; the telemetry frame itself is
    /// already kept on the machine series' `registers`.
    @Test("A relayed sample carries no fabricated raw frame")
    func carriesNoFabricatedFrame() {
        var recorder = ShotRecorder(sampleLimit: 600)
        recorder.observe(relayedWeight: relayed(elapsed: 1.0, weight: 2.0), shotIsRunning: true)
        #expect(recorder.scaleSamples[0].raw.isEmpty)
    }

    @Test("A clock that goes backwards starts a new series")
    func backwardsClockRestartsTheSeries() {
        var recorder = ShotRecorder(sampleLimit: 600)
        recorder.observe(relayedWeight: relayed(elapsed: 5.0, weight: 20), shotIsRunning: true)
        recorder.observe(relayedWeight: relayed(elapsed: 6.0, weight: 24), shotIsRunning: true)
        recorder.observe(relayedWeight: relayed(elapsed: 0.5, weight: 1), shotIsRunning: true)
        #expect(recorder.scaleSamples.count == 1)
        #expect(recorder.scaleSamples[0].weight == 1)
    }

    /// Both sources share one append path, so they cannot disagree about the
    /// restart rule or the sample cap.
    @Test("The sample cap applies to relayed readings too")
    func capApplies() {
        var recorder = ShotRecorder(sampleLimit: 3)
        for step in 1...6 {
            recorder.observe(
                relayedWeight: relayed(elapsed: Double(step), weight: Double(step)),
                shotIsRunning: true)
        }
        #expect(recorder.scaleSamples.count == 3)
        #expect(recorder.scaleSamples.map(\.weight) == [4, 5, 6])
    }

    /// The measured shape of the owner's empty-basket shot (Run 09 §3b): weight
    /// begins registering at ~3.4 s and climbs to the 36 g terminus by ~12.3 s.
    @Test("A relayed shot records the series the machine actually produced")
    func recordsTheMeasuredShape() {
        var recorder = ShotRecorder(sampleLimit: 600)
        let measured: [(Double, Double)] = [
            (3.4, 0.0), (5.0, 4.2), (7.0, 13.2), (9.0, 24.6), (11.0, 33.1), (12.3, 36.3),
        ]
        for (elapsed, weight) in measured {
            recorder.observe(
                relayedWeight: relayed(elapsed: elapsed, weight: weight), shotIsRunning: true)
        }
        #expect(recorder.scaleSamples.count == 6)
        #expect(recorder.scaleSamples.last?.weight == 36.3)
        #expect(recorder.scaleSamples.map(\.time) == measured.map(\.0))
    }
}
