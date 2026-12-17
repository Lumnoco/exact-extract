import Foundation
import os

/// A clock that moves only when a test moves it.
///
/// The demo drivers, the session's poll and the link-health ticker all wait on
/// an injected `any Clock<Duration>`. Handed one of these, a simulated 30 s shot
/// plays out as fast as the actors can hop between each other, and nothing in it
/// depends on how busy the Mac is: the wall clock is simply not consulted.
///
/// ### `advance(by:)` waits for the sleepers to finish what they woke for
///
/// Moving the time and returning would be the usual manual clock, and it is not
/// enough here. A woken driver still has an iteration to run — read the write
/// log, move the registers, emit a report — and a test that read the machine
/// right after `advance` would be reading it mid-tick, which is the same
/// "assertion taken at a moment not guaranteed to have arrived" this exists to
/// remove. So `advance` wakes **one sleeper at a time, in deadline
/// order, and waits until that task is asleep again** before waking the next.
/// Two consequences worth knowing:
///
/// * Ticks are deterministic. The machine driver always finishes tick *n*
///   before the scale driver starts it, as long as they went to sleep in that
///   order. Two sleepers due at the same instant fire in the order they last
///   went to sleep.
/// * A woken task that never sleeps on this clock again hangs `advance`. The
///   loops here all end by being cancelled, so stop a model **between** advances,
///   not during one.
///
/// What it cannot see is work that happens *after* a driver goes back to sleep:
/// a report the driver emitted is still on its way through the session's
/// streams to the model. Tests step with ``tickUntil(_:_:_:describe:limit:sourceLocation:)``,
/// which keeps ticking until the model shows the thing, rather than assuming one
/// tick was enough.
final class ManualClock: Clock, @unchecked Sendable {

    struct Instant: InstantProtocol {
        var offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct Sleeper {
        let id: Int
        let task: Int
        let deadline: Instant
        let continuation: CheckedContinuation<Void, Error>
    }

    private enum Outcome { case cancelled, due, asleep }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [Sleeper] = []
        var nextID = 0
        /// Tasks `advance` has woken that have not yet gone back to sleep.
        var awake: Set<Int> = []
        var settled: [CheckedContinuation<Void, Never>] = []
        var arrivals: [(id: Int, count: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .nanoseconds(1) }

    /// How many tasks are asleep on this clock right now.
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    // MARK: Clock

    func sleep(until deadline: Instant, tolerance: Duration? = nil) async throws {
        let task = Self.currentTask()
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let (outcome, wake, arrived) = state.withLock {
                    state -> (Outcome, [CheckedContinuation<Void, Never>],
                        [CheckedContinuation<Bool, Never>]) in
                    var wake: [CheckedContinuation<Void, Never>] = []
                    var arrived: [CheckedContinuation<Bool, Never>] = []
                    // Back at rest, whichever way this call ends: the iteration
                    // `advance` woke this task for is over.
                    state.awake.remove(task)
                    if state.awake.isEmpty {
                        wake += state.settled
                        state.settled = []
                    }
                    if Task.isCancelled { return (.cancelled, wake, arrived) }
                    if deadline <= state.now { return (.due, wake, arrived) }
                    state.sleepers.append(
                        Sleeper(id: id, task: task, deadline: deadline, continuation: continuation))
                    let count = state.sleepers.count
                    arrived = state.arrivals.filter { count >= $0.count }.map(\.continuation)
                    state.arrivals.removeAll { count >= $0.count }
                    return (.asleep, wake, arrived)
                }
                wake.forEach { $0.resume() }
                arrived.forEach { $0.resume(returning: true) }
                switch outcome {
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .due: continuation.resume()
                case .asleep: break
                }
            }
        } onCancel: {
            let sleeper = state.withLock { state -> Sleeper? in
                guard let index = state.sleepers.firstIndex(where: { $0.id == id }) else {
                    return nil
                }
                return state.sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    // MARK: Stepping

    /// Move time forward by `duration`, running every sleeper that comes due on
    /// the way, one at a time, each to the point where it sleeps again.
    func advance(by duration: Duration) async {
        let target = state.withLock { $0.now.advanced(by: duration) }
        while true {
            let due = state.withLock { state -> Sleeper? in
                let candidates = state.sleepers.enumerated().filter { $0.element.deadline <= target }
                // `min(by:)` keeps the first of equals, and `sleepers` is in the
                // order tasks went to sleep.
                guard
                    let next = candidates.min(by: { $0.element.deadline < $1.element.deadline })
                else { return nil }
                let sleeper = state.sleepers.remove(at: next.offset)
                if sleeper.deadline > state.now { state.now = sleeper.deadline }
                state.awake.insert(sleeper.task)
                return sleeper
            }
            guard let due else { break }
            due.continuation.resume()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let done = state.withLock { state -> Bool in
                    if state.awake.isEmpty { return true }
                    state.settled.append(continuation)
                    return false
                }
                if done { continuation.resume() }
            }
        }
        state.withLock { if $0.now < target { $0.now = target } }
    }

    /// Return once at least `count` tasks are asleep on this clock, or `false`
    /// if none arrived within `timeout`.
    ///
    /// A started driver registers its first sleep on a task of its own, so a
    /// test that advances straight after `start()` can beat it and wake nobody.
    /// This waits for the thing itself rather than for some amount of time.
    ///
    /// The timeout is real time and exists only so a model that was never
    /// started fails the test instead of hanging it; a healthy start
    /// arrives in milliseconds. Callers say what was missing, see ``tick(_:_:)``.
    @discardableResult
    func untilSleeping(_ count: Int = 1, timeout: Duration = .seconds(30)) async -> Bool {
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.giveUpWaiting(id)
        }
        let reached = await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            let ready = state.withLock { state -> Bool in
                if state.sleepers.count >= count { return true }
                state.arrivals.append((id, count, continuation))
                return false
            }
            if ready { continuation.resume(returning: true) }
        }
        timer.cancel()
        return reached
    }

    /// Whoever removes an arrival resumes it, so it is resumed exactly once.
    private func giveUpWaiting(_ id: Int) {
        let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            guard let index = state.arrivals.firstIndex(where: { $0.id == id }) else { return nil }
            return state.arrivals.remove(at: index).continuation
        }
        continuation?.resume(returning: false)
    }

    private static func currentTask() -> Int {
        withUnsafeCurrentTask { $0?.hashValue ?? 0 }
    }
}
