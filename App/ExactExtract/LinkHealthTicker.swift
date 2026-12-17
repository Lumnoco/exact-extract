import Foundation

/// Calls the model's link-health refresh every half second until stopped.
///
/// Its own type for two reasons. The ticker's wait is one of the model's timers
/// that a test steps by hand, so the clock they share lives here and
/// the model hands it on to the demo drivers and the session from its `init`.
/// And a `Task` plus a clock is a responsibility, which `DashboardModel`'s
/// stored-property ceiling (`tools/check_model_size.py`) asks to be extracted
/// rather than added.
@MainActor
final class LinkHealthTicker {
    private let clock: any Clock<Duration>
    private var task: Task<Void, Never>?

    init(clock: any Clock<Duration>) {
        self.clock = clock
    }

    /// Start calling `refresh`. Does nothing if already started.
    func start(_ refresh: @escaping @MainActor () -> Void) {
        guard task == nil else { return }
        let clock = clock
        task = Task {
            while !Task.isCancelled {
                try? await clock.sleep(for: .milliseconds(500))
                refresh()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
