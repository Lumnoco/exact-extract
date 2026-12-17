import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractStore
@testable import ExactExtractTransport

/// The backgrounding net from the data-loss net.
///
/// moved archiving from `.shotEnded` to `clearShotView()` — right, and
/// it left an extraction the operator paused and walked away from unwritten
/// until they came back to press Reset. `DashboardModel.stop()` archives as a
/// backstop and nothing calls it, so a swipe-away or a jetsam between the stop
/// and the Reset lost the shot.
///
/// These drive `archiveOpenExtractionBeforeSuspension()` — the method
/// `DashboardView`'s `scenePhase` hook calls, not a copy of its logic — and
/// assert both halves of the contract: the row lands, *and* nothing on screen
/// moves, because Reset is still the only thing that ends an extraction.
///
/// Counts were compared against a value captured immediately beforehand,
/// because the shot store was a single file shared by every suite in this
/// target — so an absolute count was not this test's to predict.
///
/// ⚠️ **That is fixed and the relative comparisons are kept anyway.**
/// They are the honest assertion for "backgrounding archived *this* shot", and
/// rewriting them to absolutes would couple each one to how many shots the rest
/// of the suite happens to pull. What the isolation buys is
/// ``anIsolatedModelStartsWithAnEmptyArchive`` below: the assertion that could
/// not be written before.
@Suite("Extraction persistence at backgrounding", .serialized)
@MainActor
struct ExtractionPersistenceTests {

    /// Stepped on a ``ManualClock``: the demo moves only when the test
    /// ticks it.
    private func runningModel() async throws -> (DashboardModel, ManualClock) {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        try await ExactExtractTests_runningModel(model, clock)
        return (model, clock)
    }

    private func stopAndSettle(_ model: DashboardModel, _ clock: ManualClock) async throws {
        try await ExactExtractTests_stopAndSettle(model, clock)
    }

    /// The issue in one test: pull a shot, stop, walk away, app backgrounds.
    /// Before the data-loss net that extraction existed only in memory.
    @Test("Backgrounding archives an extraction the operator left paused")
    func backgroundingArchivesAPausedExtraction() async throws {
        let (model, clock) = try await runningModel()
        try await stopAndSettle(model, clock)

        try #require(model.isExtractionPaused, "a stop is a pause — the extraction is open")
        let before = model.savedShotCount
        #expect(before == 0, "nothing should have been filed before the operator ended it")

        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value

        #expect(
            model.savedShotCount > before,
            """
            an open extraction was lost at backgrounding. \
            storeError=\(model.storeError ?? "nil"), \
            store=\(model.store == nil ? "nil" : "open"), samples=\(model.samples.count)
            """)
    }

    /// Bench 2026-09-27: a water shot that stopped itself at 36.8 g was left on
    /// screen, the app was closed for another session, and the shot was never
    /// filed. The net covered only a *paused* extraction; a finished one waited
    /// for Reset or the next Start, and closing the app came first.
    /// filing a shot asks for a sync, and the shot is what goes up.
    /// The archive itself is awaited; the sync is not.
    @Test("A filed shot is pushed to the paired sync server")
    func filedShotSyncs() async throws {
        let clock = ManualClock()
        let server = RecordingSyncServer()
        let model = isolatedModel(
            syncCredentials: InMemorySyncCredentialStore(.test),
            syncTransport: { _ in server }, clock: clock)
        try await ExactExtractTests_runningModel(model, clock)
        let machine = try #require(model.simulatedMachine)
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        try await tickUntilShotEnded(clock, model, "the machine never stopped")
        #expect(await server.puts.isEmpty, "nothing was filed yet, so nothing to push")

        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value
        try #require(model.savedShotCount == 1)
        try await waitFor { await server.puts.count == 1 }
        let put = try #require(await server.puts.first)
        let body = try #require(put.body)
        let doc = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(doc["type"] as? String == "shot")
    }

    @Test("Backgrounding archives a shot that finished on its own")
    func backgroundingArchivesACompletedExtraction() async throws {
        let (model, clock) = try await runningModel()
        // The machine ends it, as a profile or a weight target does.
        let machine = try #require(model.simulatedMachine)
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        try await tickUntilShotEnded(clock, model, "the machine never stopped")
        try #require(model.isExtractionComplete, "a shot that ended itself is complete")

        let before = model.savedShotCount
        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value
        #expect(model.savedShotCount == before + 1, "a finished shot was lost at backgrounding")

        // And not twice: a second backgrounding, or the next Start, finds it filed.
        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value
        #expect(model.savedShotCount == before + 1)
    }

    /// The net must not become a second boundary. The operator who backgrounds
    /// the app and comes straight back has to find the extraction where they
    /// left it — trace up, totals intact, Reset still offered — or the data-loss net has
    /// undone the thing the paused-extraction work was for.
    @Test("Archiving on backgrounding does not end the extraction")
    func archivingLeavesTheExtractionOpen() async throws {
        let (model, clock) = try await runningModel()
        try await stopAndSettle(model, clock)

        let samplesBefore = model.samples.count
        let weightBefore = model.displayedWeight
        let pumpTimeBefore = model.displayedPumpActiveTime

        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value

        #expect(
            model.samples.count >= samplesBefore,
            "the net wiped the trace; only Reset ends an extraction")
        #expect(model.canClearShotView, "Reset must still be offered")
        #expect(model.isExtractionPaused, "the extraction is still open")
        #expect(model.displayedWeight == weightBefore, "the extraction's totals were reset")
        #expect(
            model.displayedPumpActiveTime == pumpTimeBefore,
            "the extraction's totals were reset")
    }

    /// And the Reset that eventually arrives must not file the same extraction
    /// a second time. `persistFinishedShot` nulls the observed start when it
    /// writes, which is the guard that already lets `stop()` safely follow
    /// `clearShotView()`; this asserts the net inherits it.
    @Test("Reset after a backgrounded archive does not file the extraction twice")
    func resetAfterBackgroundingDoesNotDuplicate() async throws {
        let (model, clock) = try await runningModel()
        try await stopAndSettle(model, clock)

        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value
        let archived = model.savedShotCount
        try #require(
            archived > 0,
            Comment(
                rawValue: "nothing was archived, so there is no duplicate to catch. "
                    + shotDiagnostic(model)))

        await model.clearShotView()
        #expect(
            model.savedShotCount == archived,
            "the extraction was filed twice — once by the net and again by Reset")
        #expect(model.samples.isEmpty, "Reset still clears the trace")
        #expect(!model.isExtractionPaused, "Reset still ends the extraction")

        // Nor a third time on teardown, where `stop()` runs the same backstop.
        let afterReset = model.savedShotCount
        await model.stop()
        #expect(model.savedShotCount == afterReset, "teardown filed it again")
    }

    /// Backgrounding **mid-shot** must archive nothing, and this is the test
    /// that says why. Archiving there would null the extraction's observed
    /// start while the shot ran on; `.shotStarted` only restamps a start that
    /// is `nil`, so the Reset that eventually ended the extraction would
    /// decline and the rest of it would vanish silently — a truncation on the
    /// path the operator takes every single day, bought for a rare swipe-away
    /// whose data is partial anyway.
    @Test("Backgrounding mid-shot archives nothing and leaves Reset able to")
    func midShotBackgroundingIsInert() async throws {
        let (model, clock) = try await runningModel()
        try #require(model.state.shot.isRunning, "this test needs a shot in progress")

        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value
        #expect(
            model.savedShotCount == 0,
            "a shot still in progress was filed as a finished extraction")
        #expect(model.state.shot.isRunning, "the net must not touch a running shot")

        // The important half: the extraction can still be archived afterwards.
        try await stopAndSettle(model, clock)
        await model.clearShotView()
        #expect(
            model.savedShotCount > 0,
            """
            the mid-shot call left the extraction unarchivable. \
            storeError=\(model.storeError ?? "nil"), \
            store=\(model.store == nil ? "nil" : "open")
            """)
    }

    /// Backgrounding an idle dashboard with nothing pulled must be silent — no
    /// empty row, and no background-task assertion taken and left outstanding,
    /// which is how an app earns an `0x8badf00d`.
    @Test("Backgrounding with no extraction open does nothing at all")
    func backgroundingWhileIdleIsSilent() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        defer { Task { await model.stop() } }

        try #require(!model.isExtractionPaused, "nothing should be open on a fresh model")

        model.archiveOpenExtractionBeforeSuspension()
        #expect(
            model.pendingBackgroundArchive == nil,
            "an idle backgrounding started work, and took an assertion to cover it")
        #expect(model.savedShotCount == 0, "an empty extraction was filed")
    }
}

/// A model with a live trace on the dashboard, pulled through the control path
/// the buttons use rather than by poking the recorder — the point of the app
/// test target is to assert on what the app actually does.
@MainActor
private func ExactExtractTests_runningModel(
    _ model: DashboardModel, _ clock: ManualClock
) async throws {
    await startReadingRelease(model, clock: clock)
    await model.setControlEnabled(true)
    await model.confirmAction(address: LitaCoil.make)
    await model.send(.pressCoil(address: LitaCoil.make))

    try await tickUntil(
        clock, !model.samples.isEmpty, "the machine never produced a trace",
        describe: await shotAndPressDiagnostic(model))
    // ...and wait for the shot to be *running*, not merely for a sample to
    // exist (found by the diagnostic this helper now prints).
    //
    // A sample can land before the reducer has emitted `.shotStarted`, and
    // `.shotStarted` sets `operatorPressedStop = false`. So a test that stopped
    // the shot in that window had its operator-stop flag wiped by the late
    // start, `.shotEnded` then computed `extractionReachedTerminus =
    // !operatorPressedStop = true`, and the extraction read as **completed**
    // rather than paused — for a shot the test had explicitly stopped.
    //
    // The failure looked like this, and said so without anyone having to guess:
    //
    //     terminus=true paused=false complete=true lastEvent=shot ended at 0.2s
    //
    // Waiting for `isRunning` narrows the window — the reducer sets the phase
    // and emits `.shotStarted` together, so once this is true that event has
    // been handled.
    //
    // ⚠️ **It does not close it.** The same signature recurred after this
    // change, on a fresh `xcodebuild test` rather than a warm re-run:
    //
    //     terminus=true paused=false complete=true lastEvent=shot ended at 0.1s
    //
    // `extractionReachedTerminus` is `!operatorPressedStop` at `.shotEnded`, so
    // the flag `emergencyStop()` sets was false again by the time the shot
    // ended. Something clears it inside that window and this wait is not it.
    // Kept because waiting for a shot to be running before stopping it is right
    // regardless, and because a narrower window makes the next failure rarer —
    // not because it fixes the race. See the test de-flake work.
    try await tickUntil(
        clock, model.state.shot.isRunning, "the shot never started",
        describe: await shotAndPressDiagnostic(model))
}

/// Stop, and wait for the *machine* to report that it stopped. The reducer
/// never infers a stop from the press, so neither does this.
@MainActor
private func ExactExtractTests_stopAndSettle(
    _ model: DashboardModel, _ clock: ManualClock
) async throws {
    await model.emergencyStop()
    try await tickUntilShotEnded(clock, model, "the machine never reported the stop")
    // And settle the *derived* state, not just the machine's.
    //
    // "Settle" used to mean only `!isRunning`, and that is a **proxy** for what
    // every caller then does. `archiveOpenExtractionBeforeSuspension()` opens
    // with `guard isExtractionPaused else { return }` — so if the extraction has
    // not yet read as paused it archives *nothing*, silently, and the test that
    // follows fails on `archived > 0` having never exercised the thing it is
    // named for. That is a flake caught in a five-run loop for the test de-flake work, and the
    // failure said only "nothing was archived".
    //
    // `isExtractionPaused` lags `!isRunning` because they are set in different
    // places: the shot phase comes off the reducer's state, and
    // `extractionReachedTerminus` from the app's own handling of the
    // `.shotEnded` the reducer derived. Waiting on the first and acting on the
    // second is the wall-clock race this issue is about.
    try await tickUntil(
        clock, model.isExtractionPaused, "the stop never settled into a paused extraction",
        describe: await shotAndPressDiagnostic(model))
}

/// The isolation itself.
///
/// Every app test used to open the **real on-device archive**, because
/// `ShotStoreCoordinator` always opened `ShotStore.defaultURL()`. Rows outlived
/// the suite that wrote them and the next suite counted them.
///
/// ⚠️ **The first version of this suite did not catch that.** It opened two
/// models and asserted both counts were zero — true of a shared store too, as
/// long as nothing has written to it yet. A test for isolation has to write
/// through one model and look through the other.
///
/// ⚠️ **Two ways of checking that this test has teeth were tried and
/// abandoned, and both hung rather than failed.** Repointing `isolatedModel()`
/// at a shared file puts all twenty-two suites on one SQLite file in parallel,
/// and the store waits up to five seconds on a busy lock — minutes of
/// contention, no useful signal. A positive control that handed two *live*
/// models the same file deadlocked the same way, because the first model's
/// store is still open when the second one opens it.
///
/// What the teeth-check ended up being: mutate `ShotStoreCoordinator` to ignore
/// its injected location and run **this suite alone** against a clean derived
/// data path. That fails in 2.5 seconds. Recorded here because the two obvious
/// routes both look like a broken test rather than a caught bug, and someone
/// will try them again.
///
/// ⚠️ Note *where* it fails under that mutation: at the `#require` that the
/// first model filed its shot, not at the final `#expect`. With the coordinator
/// forced onto the real on-device path the store does not come up in the test
/// environment at all, so `persistFinishedShot` declines and the count never
/// reaches one. The bug is caught either way, but the failure names the wrong
/// symptom, so do not read that message as "archiving is broken".
@Suite("Shot archive isolation", .serialized)
@MainActor
struct ShotArchiveIsolationTests {

    /// File a shot through the model and return the model that filed it.
    private func modelWithAnArchivedShot(
        _ model: DashboardModel, _ clock: ManualClock
    ) async throws {
        try await ExactExtractTests_runningModel(model, clock)
        try await ExactExtractTests_stopAndSettle(model, clock)
        model.archiveOpenExtractionBeforeSuspension()
        try await tickUntil(clock, model.savedShotCount >= 1, "the shot was not filed")
        try #require(model.savedShotCount == 1, "the shot was not filed")
    }

    @Test("A shot filed by one model is invisible to the next")
    func oneModelsShotDoesNotLeakIntoAnother() async throws {
        let firstClock = ManualClock()
        try await modelWithAnArchivedShot(isolatedModel(clock: firstClock), firstClock)

        let secondClock = ManualClock()
        let second = isolatedModel(clock: secondClock)
        await startReadingRelease(second, clock: secondClock)
        #expect(second.savedShotCount == 0,
                "a second model must not see the first model's archive")
    }

}
