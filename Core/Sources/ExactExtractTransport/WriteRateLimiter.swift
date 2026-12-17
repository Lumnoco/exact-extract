import Foundation

/// Throttles bursts of writes that come from a UI control being dragged.
///
/// de1app's `binary.tcl` carries the warning plainly: the GUI freezes if a BLE
/// write is sent on every slider change. Two things fix that, and both matter:
///
/// * **Leading edge** — the first change in a burst goes immediately, so a
///   deliberate single tweak is not delayed by the throttle interval.
/// * **Trailing edge** — the *last* value of a burst is always sent, after the
///   interval. Dropping it is the bug that leaves the machine one step behind
///   where the user let go of the slider.
///
/// Values in between are discarded, never queued: the machine has no use for a
/// pressure target that was true for 8 ms.
///
/// Throttling is per key, so dragging a pressure slider does not delay a
/// temperature write. The key is passed straight through as the command's
/// ``QueuedCommand/coalescingKey``, which means anything that slips past the
/// throttle and is still sitting in the queue is superseded there too — the two
/// mechanisms cover each other.
public actor WriteRateLimiter {

    /// Minimum spacing between two writes sharing a key.
    public let interval: Duration

    private let submit: @Sendable (QueuedCommand) async -> Void

    private struct KeyState {
        var lastSent: ContinuousClock.Instant?
        var trailing: QueuedCommand?
        var timer: Task<Void, Never>?
    }

    private var keys: [String: KeyState] = [:]
    private let clock = ContinuousClock()

    /// - Parameters:
    ///   - interval: minimum spacing per key. 120 ms is roughly one write per
    ///     two display frames — fast enough to feel live, slow enough that a
    ///     BLE link keeps up.
    ///   - submit: where a write that survives the throttle goes. Wired to
    ///     ``CommandQueue/submit(_:)-(QueuedCommand)`` in ``LitaSession``; a test
    ///     substitutes a collector.
    public init(
        interval: Duration = .milliseconds(120),
        submit: @escaping @Sendable (QueuedCommand) async -> Void
    ) {
        self.interval = interval
        self.submit = submit
    }

    /// Offer a write. It is sent now, sent later, or replaced by a newer one.
    public func send(_ operation: LitaOperation, key: String, vital: Bool = false) async {
        await send(QueuedCommand(operation: operation, isVital: vital, coalescingKey: key), key: key)
    }

    /// Offer a command already built, so one the gate authorized keeps its
    /// ``QueuedCommand/authorization`` and is re-checked before the write
    ///. A command without one passes the queue unchecked.
    public func send(_ command: QueuedCommand, key: String) async {
        var entry = keys[key] ?? KeyState()

        let now = clock.now
        if let last = entry.lastSent, now - last < interval {
            // Inside the window: remember it as the trailing value and make sure
            // a flush is scheduled. An already-scheduled flush will pick this up
            // — rescheduling would push the deadline back on every change and a
            // continuously-dragged slider would then never send anything.
            entry.trailing = command
            if entry.timer == nil {
                let delay = interval - (now - last)
                entry.timer = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    await self?.flush(key: key)
                }
            }
            keys[key] = entry
            return
        }

        entry.lastSent = now
        entry.trailing = nil
        keys[key] = entry
        await submit(command)
    }

    /// Send the pending trailing value for `key`, if any, right now.
    public func flush(key: String) async {
        guard var entry = keys[key] else { return }
        entry.timer = nil
        guard let command = entry.trailing else {
            keys[key] = entry
            return
        }
        entry.trailing = nil
        entry.lastSent = clock.now
        keys[key] = entry
        await submit(command)
    }

    /// Forget everything: pending trailing values, scheduled flushes, and the
    /// per-key send history.
    ///
    /// Used on disconnect. A value the user chose against a machine we can no
    /// longer see must not be delivered to whatever we connect to next — that is
    /// the trailing drop. But `lastSent` has to go too: it is the clock
    /// the leading edge is measured against, and a stale one carried across a
    /// reconnect would throttle the *first* write to the next machine, deferring
    /// a deliberate single tweak by up to a full window for no reason. After a
    /// drop there is no history worth keeping, so the whole table is cleared and
    /// the next write per key starts fresh as a leading edge.
    public func cancelAll() {
        for entry in keys.values {
            entry.timer?.cancel()
        }
        keys.removeAll()
    }

    /// Whether a trailing write is waiting for `key`. For tests.
    public func hasPendingWrite(key: String) -> Bool {
        keys[key]?.trailing != nil
    }
}
