import ExactExtractCore
import ExactExtractStore
import Foundation
import Testing

@testable import ExactExtract

/// Isolated stores for the app tests.
///
/// ### Why this file exists
///
/// `DashboardModel.init` defaults all three of its preference stores to the
/// shared singletons, and those read the **standard `UserDefaults`**. The test
/// host runs under the app's own bundle identifier, so "standard" means the same
/// domain the app itself writes — and a bare `DashboardModel()` in a test
/// therefore inherits whatever happens to be on the simulator.
///
/// That is not theoretical. A `connection.scaleSource` written by hand to
/// screenshot the relay UI failed two unrelated tests on the next run, in
/// `ClearShotViewTests` and `ExtractionPersistenceTests`, both on
/// `!model.samples.isEmpty`. It looked exactly like the test de-flake work parallel-execution
/// flake and wanted a completely different fix. A test that depends on invisible
/// machine state is not a test: it passes, then fails, then passes, with no code
/// change in between, and in CI it will pass indefinitely on fresh simulators and
/// fail the first time one is reused.
///
/// So: **app tests build their models through `isolatedModel()`**, never through
/// `DashboardModel()`. `tools/check_test_isolation.py` enforces that, because a
/// convention nobody checks is a convention that decays.
///
/// ### What is still shared
///
/// The shot archive. `ShotStoreCoordinator` opens `ShotStore.defaultURL()` with
/// no injection point, so every test writes to one SQLite file that survives
/// between runs. It has not bitten because the assertions here are deliberately
/// *relative* (`> before`, `== archived`) rather than absolute — the first test
/// to assert `savedShotCount == 1` will discover it. Tracked separately.

/// A `UserDefaults` suite that starts empty and belongs to exactly one caller.
///
/// The persistent domain is removed on creation rather than trusted to be
/// absent: a suite name that collided, or a file left by an earlier run, would
/// otherwise seed the test with values it never set — which is the precise bug
/// this file exists to prevent, reintroduced one level down.
func isolatedDefaults(_ label: String, _ name: String = UUID().uuidString) -> UserDefaults {
    let suite = "exact-extract.test.\(label).\(name)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

@MainActor
func isolatedConnection(_ name: String = UUID().uuidString) -> ConnectionPreferences {
    ConnectionPreferences(defaults: isolatedDefaults("connection", name))
}

@MainActor
func isolatedDiagnostics(_ name: String = UUID().uuidString) -> DiagnosticsPreferences {
    DiagnosticsPreferences(
        defaults: isolatedDefaults("diagnostics", name),
        journalDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("journals-\(name)", isDirectory: true))
}

/// A `DashboardModel` that reads none of the simulator's state.
///
/// The default for every app test. Pass a store only when the test is *about*
/// that store — `ConnectionPreferencesTests` does, because the connection choice
/// is its subject.
///
/// - Parameter clock: `nil` runs on real time, as the app does. Pass a
///   ``ManualClock`` to step the demo by hand with ``tickUntil(_:_:_:describe:limit:sourceLocation:)``
///   — and then **nothing moves until the test advances it**.
@MainActor
func isolatedModel(
    connection: ConnectionPreferences? = nil,
    diagnostics: DiagnosticsPreferences? = nil,
    shotStoreLocation: ShotStore.Location = .memory,
    syncCredentials: SyncCredentialStore? = nil,
    syncTransport: SyncCoordinator.TransportFactory? = nil,
    clock: (any Clock<Duration>)? = nil
) -> DashboardModel {
    // Unpaired and offline unless a test is about sync: the real
    // Keychain belongs to the host app, and the default server is the Pi.
    DashboardModel(
        connection: connection ?? isolatedConnection(),
        diagnostics: diagnostics ?? isolatedDiagnostics(),
        shotStoreLocation: shotStoreLocation,
        syncCredentials: syncCredentials ?? InMemorySyncCredentialStore(),
        syncTransport: syncTransport ?? { _ in OfflineSyncTransport() },
        clock: clock ?? ContinuousClock())
}

/// Start `model` and wait for the machine's firmware release, the way a person
/// waits for the first reading before tapping anything: every write but a
/// stop is refused until the release is read.
@MainActor
func startReadingRelease(
    _ model: DashboardModel, sourceLocation: SourceLocation = #_sourceLocation
) async {
    await model.start()
    try? await waitUntil(
        model.state.firmwareBuild != nil, "the firmware release was never read",
        sourceLocation: sourceLocation)
}

/// ``startReadingRelease(_:sourceLocation:)`` for a model on a ``ManualClock``.
/// The demo reads nothing until the clock moves, so this steps the
/// clock until the release is read instead of waiting on the wall clock.
@MainActor
func startReadingRelease(
    _ model: DashboardModel, clock: ManualClock,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    await model.start()
    try? await tickUntil(
        clock, model.state.firmwareBuild != nil, "the firmware release was never read",
        sourceLocation: sourceLocation)
}

// MARK: - Waiting for a demo-driven pipeline

/// Poll until `condition` holds, and **say what was true instead** if it never
/// does.
///
/// ⚠️ **Prefer ``tickUntil(_:_:_:describe:limit:realTimePerTick:sourceLocation:)``
/// on a model built with a ``ManualClock``**. This polls the
/// wall clock, so it is only right for a wait that is *about* real time: the
/// hot-water, clean and free-run suites wait out grace windows that
/// `DashboardModel` and `FreeRunController` measure with `Date()`, and there is
/// no clock to step there yet. Every other suite stepped its demo by hand after
/// the app suite failed whenever the Mac was busy.
///
/// The pipeline it drives — session → command queue → simulated peripheral →
/// demo actor → reducer → recorder, all `@MainActor` — advances on a 100 ms
/// timer. Those waits were hand-rolled `while` loops, and the three copies had
/// drifted: different bounds, and two of them asserted with no message at all.
///
/// The message is the reason this exists rather than the deduplication. A
/// flake in `ClearShotViewTests` reported exactly
/// `Expectation failed: model.isExtractionPaused` and nothing else, and
/// `isExtractionPaused` is a conjunction of three things — the shot not
/// running, samples present, and no terminus reached. Which of the three was
/// wrong is the entire diagnosis, it was not recorded, and the investigation
/// stalled there for want of one line. A timeout that cannot say what it saw
/// buys a re-run and no knowledge.
///
/// So `describe` is evaluated **at the moment of failure**, not up front: it is
/// for dumping the state that would explain the timeout, and on the overwhelming
/// majority of calls — the ones that pass — it never runs at all.
///
/// - Parameters:
///   - condition: re-evaluated every 100 ms.
///   - message: what the caller was waiting for, in words.
///   - describe: the state to report if it never arrived.
///   - limit: how many 100 ms polls to allow. The default 300 is 30 s, which is
///     far longer than this pipeline has ever legitimately taken (a full run of
///     all 22 suites is ~28 s) — a bound this generous failing is evidence of a
///     stall, not of being impatient.
@MainActor
func waitUntil(
    _ condition: @autoclosure () -> Bool,
    _ message: String,
    describe: @autoclosure () async -> String = "",
    limit: Int = 300,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    var waited = 0
    while !condition(), waited < limit {
        try? await Task.sleep(for: .milliseconds(100))
        waited += 1
    }
    // `async` so a description can ask the simulated peripheral something — the
    // shot-coil press count lives on an actor. Still only evaluated on failure.
    let state = await describe()
    try #require(
        condition(),
        Comment(
            rawValue: """
                \(message) — gave up after \(Double(waited) / 10) s\
                \(state.isEmpty ? "" : ". State: \(state)")
                """),
        sourceLocation: sourceLocation)
}

/// Step `clock` until `condition` holds, and say what was true instead if it
/// never does. The stepped counterpart of ``waitUntil(_:_:describe:limit:sourceLocation:)``
/// for a model built with ``isolatedModel(connection:diagnostics:shotStoreLocation:clock:)``
/// on a ``ManualClock``.
///
/// No wall clock is consulted. Each round advances the clock one demo tick
/// (100 ms of *simulated* time), which runs the machine and scale drivers and
/// the poll to completion (see ``ManualClock``), then lets the streams carry
/// what they emitted to the model. That last hop is not something the clock can
/// wait for, so a condition that is not true yet just costs another tick; it
/// never costs real time. Assert on what the model shows once it shows it, not
/// on the tick it happened at.
///
/// - Parameters:
///   - limit: how many ticks to allow. 600 is a minute of simulated time, twice
///     the longest thing the demo does, so running out is a stall, not a slow
///     machine.
///   - realTimePerTick: leave `nil`. Only a wait for a shot to **end** needs it
///     (see ``tickUntilShotEnded(_:_:_:limit:sourceLocation:)``): that end is
///     called by `MachineReducer.elapsedStallTimeout`, which reads the wall
///     clock, so the ticks have to be spread over real time for it to elapse.
///     The bound stays a count of ticks, so a slow Mac makes the wait slower and
///     never makes it give up sooner.
@MainActor
func tickUntil(
    _ clock: ManualClock,
    _ condition: @autoclosure () -> Bool,
    _ message: String,
    describe: @autoclosure () async -> String = "",
    limit: Int = 600,
    realTimePerTick: Duration? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    // The first sleeps are registered by tasks `model.start()` spawned.
    try #require(
        await clock.untilSleeping(),
        "nothing is asleep on the manual clock: was the model started?",
        sourceLocation: sourceLocation)
    var ticks = 0
    while !condition(), ticks < limit {
        await clock.advance(by: .milliseconds(100))
        if let realTimePerTick { try? await Task.sleep(for: realTimePerTick) }
        for _ in 0..<10 { await Task.yield() }
        ticks += 1
    }
    let state = await describe()
    try #require(
        condition(),
        Comment(
            rawValue: """
                \(message) — gave up after \(Double(ticks) / 10) s of simulated time\
                \(state.isEmpty ? "" : ". State: \(state)")
                """),
        sourceLocation: sourceLocation)
}

/// Run `ticks` demo ticks (100 ms of simulated time each) on `clock`, with no
/// condition: for the places a test used to `Task.sleep` "to let a few more
/// reports land" and now says how many it means.
@MainActor
func tick(
    _ clock: ManualClock, _ ticks: Int = 1, sourceLocation: SourceLocation = #_sourceLocation
) async {
    guard await clock.untilSleeping() else {
        Issue.record(
            "nothing is asleep on the manual clock: was the model started?",
            sourceLocation: sourceLocation)
        return
    }
    for _ in 0..<ticks {
        await clock.advance(by: .milliseconds(100))
        for _ in 0..<10 { await Task.yield() }
    }
}

/// Hold still for `window` of **real** time while ticking the demo, for the
/// checks that something does *not* happen: a second press, a duplicate write
///.
///
/// Those used to `Task.sleep` 300–800 ms, then `tick(clock, 3)` once the demo
/// was stepped. A duplicate does not come from the
/// demo's ticks: it comes from the write path's own timers (the command queue's
/// retry backoff, 250 ms then 500 ms; the write rate limiter, 120 ms) and a
/// drain task, none of which the clock drives. A window shorter than those
/// reads the count before the thing it is looking for could arrive, and a test
/// that cannot fail checks nothing. With a duplicate press injected 250 ms late,
/// a three-tick window missed it in 1 run of 5 ("one press") and 5 of 5
/// ("an emergency stop"); this window caught it every time (2 of 2). The default is a
/// second: it covers the whole retry schedule (the last retry goes out 750 ms
/// after the first attempt).
///
/// Slower Macs lengthen the ticks, never the window.
@MainActor
func tickQuietWindow(
    _ clock: ManualClock, _ window: Duration = .seconds(1),
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    guard await clock.untilSleeping() else {
        Issue.record(
            "nothing is asleep on the manual clock: was the model started?",
            sourceLocation: sourceLocation)
        return
    }
    let deadline = ContinuousClock.now.advanced(by: window)
    while ContinuousClock.now < deadline {
        await clock.advance(by: .milliseconds(100))
        try? await Task.sleep(for: .milliseconds(25))
        for _ in 0..<10 { await Task.yield() }
    }
}

/// Whether the model has handled the end of a shot — `.shotEnded`, which is what
/// sets whether the extraction finished or paused — rather than merely whether
/// the session's state says the shot stopped.
///
/// `state` is refreshed from the session on every event, so `!state.shot.isRunning`
/// is true one event before `.shotEnded` is handled (see `DashboardModel.apply`),
/// and `extractionReachedTerminus`, `isExtractionPaused` and the rest are set by
/// the handling. The tests used to cover that gap with a `Task.sleep` of 300–600
/// ms, which is a guess about how fast the Mac is.
@MainActor
func shotEndHandled(_ model: DashboardModel) -> Bool {
    guard let event = model.lastEventDescription else { return false }
    return event.hasPrefix("shot ended") || event.hasPrefix("shot paused")
        || event == "M-button run filed"
}

/// Step `clock` until the shot has ended **and** the model has handled the end
///.
///
/// This is the one wait that still touches real time. A shot ends when the
/// machine's shot clock has not moved for `MachineReducer.elapsedStallTimeout`
/// (2 s), and the reducer measures that with `Date()`, not with the injected
/// clock (left it alone). So the ticks are spread 25 ms of real time
/// apart: about 80 of them cover the stall. What this removes is the failure
/// mode, not the 2 s: the bound is a count of ticks, a slow Mac cannot make it
/// give up early, and nothing is read until the model has handled the end.
@MainActor
func tickUntilShotEnded(
    _ clock: ManualClock,
    _ model: DashboardModel,
    _ message: String,
    limit: Int = 600,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await tickUntil(
        clock, !model.state.shot.isRunning && shotEndHandled(model), message,
        describe: await shotAndPressDiagnostic(model), limit: limit,
        realTimePerTick: .milliseconds(25), sourceLocation: sourceLocation)
}

/// The state that explains a stalled shot-pipeline wait.
///
/// Spelled out field by field rather than dumping the model, because the
/// conditions these suites wait on are conjunctions and the useful thing is
/// which conjunct is wrong. `isExtractionPaused`, the one that timed out in the
/// wild, is `!isRunning && !samples.isEmpty && !extractionReachedTerminus` —
/// three facts, and the failure named none of them.
///
/// A free function rather than a property on `DashboardModel`: this exists for
/// test failure messages, and the production type should not grow surface to
/// serve them.
@MainActor
func shotDiagnostic(_ model: DashboardModel) -> String {
    """
    phase=\(model.state.shot.phase) isRunning=\(model.state.shot.isRunning) \
    elapsed=\(model.state.shot.elapsed.map { String(format: "%.1f", $0) } ?? "nil") \
    samples=\(model.samples.count) terminus=\(model.extractionReachedTerminus) \
    paused=\(model.isExtractionPaused) complete=\(model.isExtractionComplete) \
    saved=\(model.savedShotCount) lastEvent=\(model.lastEventDescription ?? "nil") \
    storeError=\(model.storeError ?? "nil")
    """
}

/// ``shotAndPressDiagnostic(_:)`` plus the status coils as the model holds them.
///
/// For the waits that need a status report *taken during the shot*: the model
/// only trusts coils stamped after the shot's start (`currentStatusCoils`), so
/// "no report arrived" can mean none was read, or one was read and judged older
/// than the start.
@MainActor
func statusDiagnostic(_ model: DashboardModel) async -> String {
    let state = model.state
    return """
        \(await shotAndPressDiagnostic(model)) \
        statusCoils=\(state.statusCoils.map { String(describing: $0) } ?? "nil") \
        statusAt=\(state.statusCoilsAt.map { String(describing: $0) } ?? "nil") \
        observedStart=\(state.shot.observedStart.map { String(describing: $0) } ?? "nil") \
        current=\(state.currentStatusCoils.map { String(describing: $0) } ?? "nil")
        """
}

/// How many shot-coil **presses** actually reached the simulated machine.
///
/// Added for the test de-flake work, and it is the number the state dump could not supply. The
/// demo driver toggles on every `FF00` to `0x0096`, so the *parity* of this
/// count is what decides whether the machine ends up brewing or idle. A test
/// that pressed twice and sees three here has had a third press injected from
/// somewhere — and `emergencyStop()` sends its press as a **vital** command,
/// which the queue retries on a transient failure.
///
/// An odd count where the test expected even means the shot **restarted** after
/// the stop, which is what `elapsed=0.1 lastEvent="shot ended at 0.1s"` after a
/// 19-sample run looks like from the outside.
@MainActor
func shotCoilPresses(_ model: DashboardModel) async -> Int {
    guard let machine = model.simulatedMachine else { return -1 }
    let press = Array(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true).prefix(6))
    return await machine.writeLog
        .filter { $0.count >= 6 && Array($0.prefix(6)) == press }
        .count
}

/// ``shotDiagnostic(_:)`` plus the press count, for the waits where the parity
/// of the presses is the thing in question.
@MainActor
func shotAndPressDiagnostic(_ model: DashboardModel) async -> String {
    "\(shotDiagnostic(model)) coilPresses=\(await shotCoilPresses(model))"
}
