// The model's one UIKit dependency. It is called synchronously from
// ``DashboardModel/archiveOpenExtractionBeforeSuspension()``, which the tests
// drive, and must stay on that path rather than move into the view's
// scene-phase hook: there, the line that decides whether an extraction survives
// a swipe-away would be the one line no test can reach. That is precisely how
// shipped an `emergencyStop()` that pressed three wrong coils.
import UIKit

/// Runs one piece of work under a `UIApplication` background-task assertion
///, extracted from ``DashboardModel``.
///
/// ## What iOS actually promises here
///
/// Very little, which is why this is more than a `Task { }`.
///
/// `.background` is delivered while the app is still running, but the app
/// may be suspended as soon as that turn of the run loop drains. Work
/// merely *scheduled* from the callback — an `await` that hops off the main
/// actor and expects to come back — is not guaranteed to resume. And the
/// archive write can genuinely block: ``ShotStore`` is an actor over SQLite
/// with `PRAGMA busy_timeout = 5000`, so a contended write waits up to five
/// seconds, which is at or past the informal budget for a background
/// transition.
///
/// A background-task assertion is the only supported way to be given runtime
/// past the callback *and* to be told — through the expiration handler — that
/// suspension is coming anyway. It buys tens of seconds rather than a promise,
/// and that is enough by a wide margin for one row.
///
/// Two details are load-bearing:
///
/// - The assertion is taken **synchronously**, in ``run(named:_:)``, before
///   the `Task` is created. Taken after the first `await` it may already be
///   too late, which would leave the write unprotected in precisely the case
///   it exists to protect.
/// - It is ended on **both** paths, exactly once. An assertion left
///   outstanding is not a leak that shows up in Instruments; it is the
///   watchdog terminating the app with `0x8badf00d`.
@MainActor
final class BackgroundArchiveCover {

    /// The work started by the most recent ``run(named:_:)``, or `nil` if
    /// there has been none. Exposed so a test can await the *same* work the
    /// scene-phase hook starts rather than a re-implementation of it.
    private(set) var pending: Task<Void, Never>?

    /// The outstanding assertion, or `.invalid` when none is.
    private var assertion: UIBackgroundTaskIdentifier = .invalid

    /// Take an assertion now and run `work` under it.
    ///
    /// Does nothing while an earlier run is still covered: a second assertion
    /// taken then would orphan the first identifier.
    func run(named name: String, _ work: @escaping @MainActor () async -> Void) {
        guard assertion == .invalid else { return }

        assertion = UIApplication.shared.beginBackgroundTask(withName: name) {
            // Delivered on the main thread when the system is about to reclaim
            // the time regardless. There is nothing to salvage — a SQLite write
            // in flight is not interruptible and the store's own WAL is what
            // protects the file — so the only job here is to end the assertion
            // before the watchdog does it for us.
            //
            // `self` strongly, deliberately. UIKit holds this closure only
            // until the assertion ends, and a weak capture would trade a
            // bounded extra reference for the one outcome that actually kills
            // the app: an assertion nobody is left alive to end.
            MainActor.assumeIsolated { self.end() }
        }

        // Strongly for the same reason: the work is bounded, and this is what
        // ends the assertion on the normal path.
        pending = Task {
            await work()
            self.end()
        }
    }

    /// End the outstanding assertion, at most once.
    ///
    /// Idempotent because it has two callers that race: the work finishing
    /// normally and the expiration handler firing. Ending the same identifier
    /// twice is a UIKit misuse, and never ending it is a termination.
    private func end() {
        guard assertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(assertion)
        assertion = .invalid
    }
}
