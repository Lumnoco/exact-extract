import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// A shot's totals must outlive the shot, and go only when the operator says so
///.
///
/// ### These are extraction totals, not register reads
///
/// The tiles show what ``ExtractionTotals`` accumulated, never the raw
/// register, so they are right whether the machine holds its counters between
/// segments or zeroes them — which has never been measured. The resume case
/// below is the one that separates a real implementation from a register read:
/// the machine restarts its counters at the second segment, so anything that
/// simply mirrors them reports the second segment alone.
@Suite("Cumulative readings survive the end of a shot", .serialized)
@MainActor
struct CumulativeReadingsTests {

    /// Start a shot and let it run long enough that every cumulative register
    /// is unambiguously non-zero.
    ///
    /// Three seconds rather than the first sample: pump-on time is reported in
    /// whole seconds (register 13), so a shot stopped inside the first one
    /// would be indistinguishable from the zero this test exists to catch.
    ///
    /// Stepped on a ``ManualClock``: the demo moves only when the test
    /// ticks it, so no assertion here depends on how busy the Mac is.
    private func modelMidShot() async throws -> (DashboardModel, ManualClock) {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        try await tickUntil(
            clock, (model.state.telemetry?.pumpActiveTime ?? 0) >= 3,
            "the shot never ran for three seconds", describe: shotDiagnostic(model))
        try #require(
            model.state.shot.isRunning,
            "the machine never started — nothing to accumulate")
        try #require(
            (model.state.telemetry?.pumpedVolumeMl ?? 0) > 0,
            "the demo machine never reported a pumped volume")
        return (model, clock)
    }

    private func stop(_ model: DashboardModel, _ clock: ManualClock) async throws {
        await model.emergencyStop()
        // A stop is not observed the instant the pump stops: the demo machine
        // holds register 1 at the finished shot's duration exactly as hardware
        // does, so the shot ends through
        // `MachineReducer.elapsedStallTimeout` and that takes two more seconds
        // of real time. `tickUntilShotEnded` spreads its ticks over them.
        try await tickUntilShotEnded(clock, model, "the machine never reported the stop")
        // The stop leaves the machine idle and still reporting. Give it a few
        // more reports so the tiles are reading a settled idle machine rather
        // than the last frame of the shot.
        await tick(clock, 5)
    }

    /// The three cumulative tiles, stopped mid-shot.
    ///
    /// Asserted as "not zero, at least what we recorded, and unchanged while
    /// the machine sits idle" rather than against an exact figure. The totals
    /// are not required to equal the last *recorded sample*: the recorder only
    /// appends while a shot is running, while the accumulator deliberately
    /// watches the register through the idle period too — it has to, or the
    /// next segment's opening reads as a fresh baseline. Pinning an
    /// exact equality there would be asserting the demo driver's arithmetic,
    /// which is invented, instead of the behaviour the operator asked for.
    @Test("The cumulative tiles hold their totals through a pause")
    func totalsHoldThroughAPause() async throws {
        let (model, clock) = try await modelMidShot()
        let recordedVolume = try #require(model.samples.last?.sample.pumpedVolumeMl)
        let recordedPumpTime = try #require(model.samples.last?.sample.pumpActiveTime)
        try #require(recordedVolume > 0 && recordedPumpTime > 0)

        try await stop(model, clock)

        let volume = try #require(model.displayedPumpedVolumeMl)
        let pumpTime = try #require(model.displayedPumpActiveTime)
        let weight = try #require(model.displayedWeight)

        #expect(volume >= recordedVolume, "pump volume collapsed when the shot stopped")
        #expect(pumpTime >= recordedPumpTime, "pump time collapsed when the shot stopped")
        #expect(volume > 0)
        #expect(pumpTime > 0)
        #expect(weight > 0, "the machine's weight reading collapsed when the shot stopped")

        // And they stay put. A total that survives the stop and then decays a
        // second later is indistinguishable to the eye from one that never
        // held at all — this is the shape the first attempt at this shipped in.
        await tick(clock, 15)
        #expect(model.displayedPumpedVolumeMl == volume, "the total drifted while paused")
        #expect(model.displayedPumpActiveTime == pumpTime, "pump time drifted while paused")
        #expect(model.displayedWeight == weight, "weight drifted while paused")
        #expect(model.isExtractionPaused)
    }

    /// The other half of the operator's expectation: they go when *they* say so.
    ///
    /// After Reset there is no shot on the dashboard any more, so the tiles
    /// return to reporting the machine — which is idle, and zero. That is the
    /// correct reading of a machine that is not doing anything, and it is only
    /// correct because the operator asked for it.
    @Test("Reset is what clears the totals")
    func resetReleasesTheTotals() async throws {
        let (model, clock) = try await modelMidShot()
        try await stop(model, clock)
        try #require(model.canClearShotView)
        try #require((model.displayedPumpedVolumeMl ?? 0) > 0, "nothing was being held")

        await model.clearShotView()

        #expect((model.displayedPumpedVolumeMl ?? 0) == 0)
        #expect((model.displayedPumpActiveTime ?? 0) == 0)
        #expect((model.displayedWeight ?? 0) == 0)
        #expect(model.extractionSegments == 0)
        #expect(!model.isExtractionPaused)
    }

    /// **The case this whole change exists for.**
    ///
    /// An operator stops mid-shot to check something and starts again. That is
    /// one extraction, so the totals must carry across the pause rather than
    /// starting over — and the machine resets its own counters when the second
    /// segment begins, so carrying across is work the app has to do.
    @Test("Resuming continues the extraction's totals rather than starting over")
    func resumeAccumulates() async throws {
        let (model, clock) = try await modelMidShot()
        try await stop(model, clock)

        let atPause = try #require(model.displayedPumpedVolumeMl)
        let pumpTimeAtPause = try #require(model.displayedPumpActiveTime)
        try #require(atPause > 0)
        #expect(model.extractionSegments == 1)
        #expect(model.isExtractionPaused)

        // Start again. Same extraction, as far as the operator is concerned,
        // and they say so with Resume.
        model.armResume()
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        // `isRunning` is true one event before the model handles `.shotStarted`,
        // which counts the segment, so wait for the count as well.
        try await tickUntil(
            clock, model.state.shot.isRunning && model.extractionSegments >= 2,
            "the shot did not resume", describe: shotDiagnostic(model))
        #expect(model.extractionSegments == 2)

        // Let the second segment do some work.
        try await tickUntil(
            clock, (model.state.telemetry?.pumpActiveTime ?? 0) >= 2,
            "the second segment never ran for two seconds", describe: shotDiagnostic(model))

        #expect(
            (model.displayedPumpedVolumeMl ?? 0) > atPause,
            "the second segment's volume was added to the first, not substituted for it")
        #expect(
            (model.displayedPumpActiveTime ?? 0) > pumpTimeAtPause,
            "pump time restarted instead of continuing")
        // And the trace is one continuous series, not two overlaid.
        #expect(
            model.samples.map(\.time) == model.samples.map(\.time).sorted(),
            "the chart's axis went backwards across the resume")
    }

    /// While a shot is running the tiles show this extraction's totals, which
    /// for an unpaused shot track the machine's own registers.
    @Test("A running first segment tracks the machine")
    func runningShotTracksTheMachine() async throws {
        let (model, clock) = try await modelMidShot()

        #expect(model.extractionSegments == 1)
        // The model refreshes `state` from the session on each event, and adds a
        // report to the totals when it handles that event, so for the moment
        // between the two the totals can sit one report behind `state`. A tile
        // that tracks the machine catches up; one that does not (a stale
        // baseline, a segment's worth missing) never would. (Mechanism read
        // from `DashboardModel.apply`, not yet tested by experiment (unverified); what is
        // verified is that comparing the two at one arbitrary moment failed
        // under load, the injected-clock work.)
        try await tickUntil(
            clock,
            model.displayedPumpedVolumeMl == model.state.telemetry?.pumpedVolumeMl
                && model.displayedPumpActiveTime == model.state.telemetry?.pumpActiveTime,
            "the tiles never caught up with the machine",
            describe:
                "displayed volume=\(String(describing: model.displayedPumpedVolumeMl)) "
                + "machine volume=\(String(describing: model.state.telemetry?.pumpedVolumeMl)) "
                + "displayed pump time=\(String(describing: model.displayedPumpActiveTime)) "
                + "machine pump time=\(String(describing: model.state.telemetry?.pumpActiveTime))")
        #expect(model.extractionSegments == 1)
    }
}
