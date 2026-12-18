import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// Which of ``MachineReducer``'s two shot-end branches the demo machine
/// actually takes.
///
/// ### Why this suite exists at all
///
/// The reducer can end a shot two ways. One is
/// ``MachineReducer/elapsedStallTimeout``: the reported elapsed time stops
/// changing for two seconds. The other is the machine ceasing to report a time
/// at all — the branch whose own comment in `MachineReducer.applyShotClock`
/// says it "has never been observed and is kept because nothing rules it out".
///
/// On the real Lita only the first can ever fire. Register 1 does not zero when
/// a shot ends; it freezes at the final duration and reports that indefinitely,
/// measured three independent times in
/// a research note that is not in the public release — a freshly-woken idle
/// machine reporting `12` across reads a minute apart, a finished manual shot
/// frozen at `51` for eighty seconds, and a hardware capture's profiled shot freezing at
/// `6.7` while the pressure was still falling. That is the phantom-shot fix, and it is the
/// entire reason the reducer is movement-based rather than presence-based.
///
/// ``DemoMachineDriver`` used to write a plain `0` to register 1 the moment the
/// pump stopped, which is the one thing hardware provably does not do. Every
/// shot ever pulled in the simulator therefore ended through the never-observed
/// branch, instantly, and the branch that runs on the actual machine was never
/// exercised by anything except a unit test of the reducer in isolation.
///
/// ### Why "the shot still ends" is not the test
///
/// It ended before this change too — sooner, in fact. A test that only waits
/// for `!isRunning` passes identically against both drivers and would have let
/// this regress the day after it was fixed. Each test below asserts something
/// that is *only* true of the stall path.
@Suite("A demo shot ends the way a real one does", .serialized)
@MainActor
struct ShotEndPathTests {

    /// Start a shot on the demo machine and let it run long enough that the
    /// duration it freezes at is unambiguously more than a rounding artefact.
    ///
    /// A second, rather than the first running report: register 1 is tenths, so
    /// a shot stopped in its first tick freezes at `0.1` and a test asserting
    /// "the held duration is positive" would be reading the tick, not the hold.
    ///
    /// Stepped on a ``ManualClock``. The stall timeout itself is real
    /// time (the reducer reads `Date()`), so waiting for the end spreads its
    /// ticks over real time; see ``stopAndTimeTheEnd(_:_:)``.
    private func runningModel() async throws -> (DashboardModel, ManualClock) {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        try await tickUntil(
            clock, (model.state.shot.elapsed ?? 0) >= 1, "the demo machine never started a shot",
            describe: shotDiagnostic(model))
        try #require(model.state.shot.isRunning, "the demo machine never started a shot")
        return (model, clock)
    }

    /// Wait for the shot to be over, and report how long that took from the
    /// moment the stop was sent.
    private func stopAndTimeTheEnd(
        _ model: DashboardModel, _ clock: ManualClock
    ) async throws -> TimeInterval {
        let pressedAt = Date()
        await model.emergencyStop()
        try await tickUntil(
            clock, !model.state.shot.isRunning, "the shot never ended",
            describe: shotDiagnostic(model), realTimePerTick: .milliseconds(25))
        return Date().timeIntervalSince(pressedAt)
    }

    /// The register-level fact, asserted at the register level.
    ///
    /// This is the machine's side of the contract: a Lita that has finished a
    /// shot is still reporting that shot's duration. If this fails, the driver
    /// has gone back to zeroing register 1 and every assertion below it is
    /// testing a machine nobody owns.
    @Test("A stopped machine goes on reporting the finished shot's duration")
    func registerOneHoldsAfterTheShot() async throws {
        let (model, clock) = try await runningModel()
        _ = try await stopAndTimeTheEnd(model, clock)

        let held = try #require(
            model.state.telemetry?.elapsedTime,
            """
            the idle demo machine reported no shot time at all. Register 1 was \
            zeroed, which is exactly what the phantom-shot fix measured hardware not doing.
            """)
        #expect(held > 0)

        // And it holds it — the freeze lasted eighty seconds on hardware, so a
        // second of idle reports here is a very weak version of the same claim.
        // Weak is fine: a value that decays a second later is the failure this
        // is looking for, and it is invisible to any assertion taken once.
        await tick(clock, 10)
        #expect(
            model.state.telemetry?.elapsedTime == held,
            "the held shot time drifted while the machine sat idle")
    }

    /// **The discriminator.** Which branch ran, read off the state itself
    /// rather than off a clock.
    ///
    /// The two branches leave visibly different state behind, and deliberately
    /// so. The nil branch assigns `state.shot.elapsed = reported`, so it ends a
    /// shot with `elapsed == nil`. The stall branch explicitly does *not* clear
    /// `elapsed` — its comment says why: the machine goes on reporting the
    /// finished duration, and forgetting it here would make the very next
    /// report look like a change and start a phantom shot.
    ///
    /// So a finished shot with a non-nil `elapsed` can only have come out of
    /// the stall timeout. No timing, no sleeping, no tolerance.
    @Test("The shot ended through the stall timeout, not a vanished clock")
    func shotEndsThroughTheStallTimeout() async throws {
        let (model, clock) = try await runningModel()
        _ = try await stopAndTimeTheEnd(model, clock)

        #expect(model.state.shot.phase == .idle)
        #expect(
            model.state.shot.elapsed != nil,
            """
            the shot ended with no elapsed time, which only the \
            `reported == nil` branch does — the branch the real machine has \
            never been observed taking.
            """)
        #expect((model.state.shot.elapsed ?? 0) > 0)
    }

    /// And the delay is real, which is the part an operator actually sees.
    ///
    /// On hardware the shot bar stays pinned and the timer holds for two
    /// seconds after the pump has audibly stopped, because the app cannot know
    /// the machine stopped until the clock has failed to move for that long.
    /// Nobody had ever seen that in the simulator; now it happens there too.
    ///
    /// Asserted as a lower bound only. The demo goes idle on the tick after the
    /// press lands, so the reducer's last-advance timestamp can sit up to one
    /// 100 ms tick either side of the press, and the wait is polled at 100 ms —
    /// hence the half-second of slack. An *upper* bound is not asserted at all:
    /// this suite shares a simulator with every other test target and a delay
    /// that grows under load is scheduling, not behaviour. The `#require` in
    /// ``stopAndTimeTheEnd(_:)`` is the only ceiling, and it is 15 s.
    @Test("The timer holds for the stall timeout after the machine stops")
    func theEndIsDelayedByTheStallTimeout() async throws {
        let (model, clock) = try await runningModel()
        let delay = try await stopAndTimeTheEnd(model, clock)

        #expect(
            delay >= MachineReducer.elapsedStallTimeout - 0.5,
            """
            the shot ended \(String(format: "%.2f", delay)) s after the stop, \
            faster than the \(MachineReducer.elapsedStallTimeout) s stall \
            timeout allows. Something ended it early — on hardware nothing can.
            """)
    }

    /// The other end of the same behaviour, and the reason holding is not
    /// enough on its own.
    ///
    /// Holding register 1 forever would be just as unfaithful as zeroing it,
    /// and worse for the app: a value that never moves again describes a
    /// machine that can never start another shot, because a start *is* the
    /// movement. A hardware capture watched register 1 "reset to `0.5` at the
    /// start", so the second shot must come back low rather than resume the
    /// first one's number — which is what the reducer reads as a start, a
    /// decrease being movement as much as an increase.
    ///
    /// Note what this pins and what it does not. It asserts the *reported*
    /// clock restarts, which is the machine-visible fact; it does not reach in
    /// and check the driver's `held` tuple, whose `elapsed` reset is
    /// unobservable in isolation because the brewing branch publishes the live
    /// clock on the same tick.
    @Test("A new shot resets the held clock rather than continuing it")
    func brewStartResetsTheHeldClock() async throws {
        let (model, clock) = try await runningModel()
        _ = try await stopAndTimeTheEnd(model, clock)
        let heldFromFirstShot = try #require(model.state.shot.elapsed)

        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        try await tickUntil(
            clock, model.state.shot.isRunning, "the second shot never started",
            describe: shotDiagnostic(model))

        #expect(
            (model.state.shot.elapsed ?? .infinity) < heldFromFirstShot,
            """
            the second shot picked up from \
            \(String(format: "%.1f", heldFromFirstShot)) s instead of \
            restarting the clock.
            """)
    }
}
