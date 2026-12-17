import ExactExtractTransport
import Foundation
import Testing

@testable import ExactExtract

/// The attention-timing decision extracted from `DashboardModel`. It
/// takes an injectable `now`, so every case here is deterministic — no sleeps.
@Suite("Link health monitor", .serialized)
@MainActor
struct LinkHealthMonitorTests {

    @Test("A ready, live link needs no attention")
    func readyAndLiveIsFine() {
        let m = LinkHealthMonitor()
        m.refresh(machineLink: .ready, machineLive: true, scaleLink: .ready, scaleLive: true)
        #expect(!m.machineNeedsAttention)
        #expect(!m.scaleNeedsAttention)
    }

    @Test("A ready but silent link needs attention — the stop-at-weight-killing state")
    func readyButSilentNeedsAttention() {
        let m = LinkHealthMonitor()
        m.refresh(machineLink: .ready, machineLive: false, scaleLink: .ready, scaleLive: true)
        #expect(m.machineNeedsAttention)
        #expect(!m.scaleNeedsAttention, "the scale is independent and was live")
    }

    @Test("A non-ready link is granted a grace window before it warrants a Retry")
    func gracePeriodBeforeAttention() {
        let m = LinkHealthMonitor()
        let t0 = Date()
        m.refresh(machineLink: .scanning, machineLive: false, scaleLink: .ready, scaleLive: true, now: t0)
        #expect(!m.machineNeedsAttention, "inside the grace window, this is a link doing its job")

        let later = t0.addingTimeInterval(LinkHealthMonitor.attentionGrace + 0.1)
        m.refresh(machineLink: .scanning, machineLive: false, scaleLink: .ready, scaleLive: true, now: later)
        #expect(m.machineNeedsAttention, "grace elapsed with no connection")
    }

    @Test(".failed skips the grace wait — it is terminal until something retries")
    func failedNeedsAttentionImmediately() {
        let m = LinkHealthMonitor()
        m.refresh(machineLink: .failed(.timedOut), machineLive: false, scaleLink: .ready, scaleLive: true)
        #expect(m.machineNeedsAttention)
    }

    @Test("Returning to ready clears attention")
    func recoveryClearsAttention() {
        let m = LinkHealthMonitor()
        let t0 = Date()
        m.refresh(machineLink: .failed(.timedOut), machineLive: false, scaleLink: .ready, scaleLive: true, now: t0)
        #expect(m.machineNeedsAttention)

        m.refresh(machineLink: .ready, machineLive: true, scaleLink: .ready, scaleLive: true, now: t0.addingTimeInterval(1))
        #expect(!m.machineNeedsAttention)
    }

    @Test("A retry restarts the grace clock rather than re-offering on the next tick")
    func retryResetsTheClock() {
        let m = LinkHealthMonitor()
        let t0 = Date()
        // Degraded long enough to need attention.
        m.refresh(machineLink: .connecting, machineLive: false, scaleLink: .ready, scaleLive: true, now: t0)
        let past = t0.addingTimeInterval(LinkHealthMonitor.attentionGrace + 1)
        m.refresh(machineLink: .connecting, machineLive: false, scaleLink: .ready, scaleLive: true, now: past)
        #expect(m.machineNeedsAttention)

        // The operator hits Retry: the clock restarts, so the very next tick
        // (still .connecting) is inside a fresh grace window, not attention.
        m.machineRetried(now: past)
        #expect(!m.machineNeedsAttention)
        m.refresh(machineLink: .connecting, machineLive: false, scaleLink: .ready, scaleLive: true,
                  now: past.addingTimeInterval(0.5))
        #expect(!m.machineNeedsAttention, "the retry's fresh grace window has not elapsed")
    }
}
