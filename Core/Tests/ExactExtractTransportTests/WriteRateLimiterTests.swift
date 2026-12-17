import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// Collects whatever survives the throttle.
private actor Collector {
    private(set) var commands: [QueuedCommand] = []

    func record(_ command: QueuedCommand) { commands.append(command) }

    var operations: [LitaOperation] { commands.map(\.operation) }
    var count: Int { commands.count }
}

/// Long enough that a burst reliably lands inside one window on a loaded CI
/// machine, short enough that the suite stays fast.
///
/// ⚠️ It said exactly that at 60 ms, and a real CI runner disproved it — six
/// `await`s spanned the window, so values the test expected to be coalesced
/// were sent as separate bursts. The number is now 250 ms, which is roughly
/// three orders of magnitude more than the actor hops it has to contain, and
/// the comment above is only true because a machine checked it.
///
/// These tests are still wall-clock dependent, which is the real weakness. The
/// robust fix is to inject a `Clock` into `WriteRateLimiter` and drive it, and
/// that is what to do if this ever flakes again rather than raising the number
/// a second time.
private let window = Duration.milliseconds(250)

private func limiter(_ collector: Collector) -> WriteRateLimiter {
    WriteRateLimiter(interval: window) { command in
        await collector.record(command)
    }
}

/// Wait out one throttle window with margin, so a trailing flush has fired.
private func settle() async {
    try? await Task.sleep(for: window * 4)
}

@Suite("UI write throttle")
struct WriteRateLimiterTests {

    @Test("The first write of a burst goes straight through")
    func leadingEdgeIsImmediate() async {
        let collector = Collector()
        let limiter = limiter(collector)

        await limiter.send(.writeRegister(address: 0x05B3, value: 1), key: "pressure")

        // No waiting: a single deliberate tweak must not be delayed by the
        // throttle interval.
        #expect(await collector.operations == [.writeRegister(address: 0x05B3, value: 1)])
    }

    @Test("A burst sends the first value and the last, and nothing in between")
    func trailingEdgeSendsTheFinalValue() async {
        let collector = Collector()
        let limiter = limiter(collector)

        for value in UInt16(1)...UInt16(6) {
            await limiter.send(.writeRegister(address: 0x05B3, value: value), key: "pressure")
        }
        await settle()

        // Leading 1, trailing 6. The four values in between were true for a few
        // milliseconds each and the machine has no use for them.
        #expect(
            await collector.operations == [
                .writeRegister(address: 0x05B3, value: 1),
                .writeRegister(address: 0x05B3, value: 6),
            ])
    }

    @Test("A continuously dragged control still sends, rather than deferring forever")
    func flushDeadlineIsNotPushedBack() async {
        let collector = Collector()
        let limiter = limiter(collector)

        // Keep sending across several windows. Rescheduling the flush on
        // every change would starve the machine of updates for as long as the
        // drag lasted; the deadline is set once per window instead.
        //
        // Six windows rather than three: the assertion below needs a correct
        // implementation to comfortably clear a threshold that a broken one
        // cannot reach, and at three windows the two were only one flush
        // apart — which is a coin toss on a loaded runner, and lost.
        let deadline = ContinuousClock().now + window * 6
        var value: UInt16 = 0
        while ContinuousClock().now < deadline {
            value += 1
            await limiter.send(.writeRegister(address: 0x05B3, value: value), key: "pressure")
            try? await Task.sleep(for: .milliseconds(5))
        }
        await settle()

        // A limiter that pushed its deadline back on every change would send
        // exactly two: the leading value and the final flush. Three or more
        // means it kept flushing mid-drag, which is the property under test.
        // A correct implementation sends about six here, so the gap between
        // pass and fail is wide rather than marginal.
        #expect(await collector.count >= 3)
        // Whatever else was sent, the final value the user chose did arrive.
        #expect(
            await collector.operations.last == .writeRegister(address: 0x05B3, value: value))
    }

    @Test("Flushing on release sends the pending value at once")
    func explicitFlush() async {
        let collector = Collector()
        let limiter = limiter(collector)

        await limiter.send(.writeRegister(address: 0x05B3, value: 1), key: "pressure")
        await limiter.send(.writeRegister(address: 0x05B3, value: 9), key: "pressure")
        #expect(await limiter.hasPendingWrite(key: "pressure"))

        await limiter.flush(key: "pressure")

        #expect(await collector.count == 2)
        #expect(await collector.operations.last == .writeRegister(address: 0x05B3, value: 9))
        #expect(!(await limiter.hasPendingWrite(key: "pressure")))
    }

    @Test("Throttling is per key, so one slider does not delay another")
    func keysAreIndependent() async {
        let collector = Collector()
        let limiter = limiter(collector)

        await limiter.send(.writeRegister(address: 0x05B3, value: 1), key: "pressure")
        await limiter.send(.writeRegister(address: 0x0183, value: 930), key: "temperature")

        #expect(await collector.count == 2)
    }

    @Test("Cancelling drops the pending value rather than delivering it later")
    func cancelAllDropsTrailingWrites() async {
        let collector = Collector()
        let limiter = limiter(collector)

        await limiter.send(.writeRegister(address: 0x05B3, value: 1), key: "pressure")
        await limiter.send(.writeRegister(address: 0x05B3, value: 9), key: "pressure")

        await limiter.cancelAll()
        await settle()

        // On a disconnect, a value chosen against a machine we can no longer see
        // must not be delivered to whatever we connect to next.
        #expect(await collector.count == 1)
        #expect(!(await limiter.hasPendingWrite(key: "pressure")))
    }

    @Test("After cancelling, the first write to the next machine is not throttled")
    func cancelAllClearsTheLeadingEdgeClock() async {
        let collector = Collector()
        let limiter = limiter(collector)

        // A write goes out — this stamps `lastSent` for the key.
        await limiter.send(.writeRegister(address: 0x05B3, value: 1), key: "pressure")
        #expect(await collector.count == 1)

        // The link drops and comes back inside one throttle window (a fast
        // reconnect). Without clearing `lastSent`, the next write would land
        // inside the window and be deferred as a trailing value rather than sent.
        await limiter.cancelAll()
        await limiter.send(.writeRegister(address: 0x05B3, value: 2), key: "pressure")

        // No `settle()`: a correct leading edge submits synchronously, so the
        // second write is already through. A limiter that kept `lastSent` would
        // still be sitting at one here.
        #expect(await collector.count == 2)
        #expect(await collector.operations.last == .writeRegister(address: 0x05B3, value: 2))
    }

    @Test("The throttle key is carried through as the queue's coalescing key")
    func keyIsPropagated() async {
        let collector = Collector()
        let limiter = limiter(collector)

        await limiter.send(.writeRegister(address: 0x05B3, value: 1), key: "pressure", vital: true)

        let command = await collector.commands.first
        // Belt and braces: anything that slips past the throttle and is still
        // sitting in the queue gets superseded there too.
        #expect(command?.coalescingKey == "pressure")
        #expect(command?.isVital == true)
    }
}
