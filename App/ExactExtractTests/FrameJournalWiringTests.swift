import Foundation
import Testing

@testable import ExactExtract

/// The H1 finding: ``FrameJournal`` — the instrument built for first contact with
/// real hardware — was only ever constructed in tests, so nothing in the app
/// could turn it on. These assert the wiring that fixes it: the model
/// attaches a journal to the live session when the setting is on, records the
/// traffic, and can hand the capture back as text.
///
/// Each store is isolated to its own `UserDefaults` suite for the same reason the
/// other app-preference suites are: they persist, app tests run in parallel, and
/// a shared backing store would let one test's toggle change what another reads.
@MainActor
private func journalDiagnostics(enabled: Bool) -> DiagnosticsPreferences {
    let d = isolatedDiagnostics()
    d.frameJournalEnabled = enabled
    return d
}

@Suite("Frame journal wiring", .serialized)
@MainActor
struct FrameJournalWiringTests {

    /// A both-simulated model whose journal switch starts in the given position.
    private func model(journal enabled: Bool, clock: ManualClock) -> DashboardModel {
        isolatedModel(diagnostics: journalDiagnostics(enabled: enabled), clock: clock)
    }

    /// Poll the export until the session has put at least one frame through the
    /// journal, the bounded-wait way the other model tests drive the simulator:
    /// `start()` connects the stand-in and starts polling, whose first read goes
    /// out at once, but the queue drains on its own task, so the
    /// arrival is not synchronous with `start()` returning.
    private func requireJournalExport(_ m: DashboardModel, _ clock: ManualClock) async throws
        -> String
    {
        // Stepped on a ``ManualClock``: the bound is a count of ticks.
        var text: String?
        var ticks = 0
        while text == nil, ticks < 300 {
            text = await m.exportFrameJournal()
            if text == nil {
                await tick(clock)
                ticks += 1
            }
        }
        return try #require(text, "the journal recorded nothing in \(ticks) ticks")
    }

    @Test("Off by default, there is nothing to attach and nothing to export")
    func offByDefault() async {
        let clock = ManualClock()
        let m = model(journal: false, clock: clock)
        await m.start()
        // Drive it, so "even a driven session" is what is exercised.
        await tick(clock, 5)
        // No journal was ever attached, so even a driven session exports nil —
        // which is what lets Settings say "nothing to export yet" rather than
        // handing over an empty file.
        #expect(await m.exportFrameJournal() == nil)
    }

    @Test("Enabled, a running session records frames the export can hand off")
    func recordsWhenEnabled() async throws {
        let clock = ManualClock()
        let m = model(journal: true, clock: clock)
        await m.start()
        let text = try await requireJournalExport(m, clock)
        #expect(text.contains("Exact Extract frame journal"))
        // The first poll is an outbound frame; its presence is what proves the
        // journal was recording before first contact, not after.
        #expect(text.contains("outbound"))
    }

    @Test("Enabled, the session is also written to a file")
    func writesToDisk() async throws {
        let diagnostics = isolatedDiagnostics()
        diagnostics.frameJournalEnabled = true
        let clock = ManualClock()
        let m = isolatedModel(diagnostics: diagnostics, clock: clock)
        await m.start()
        _ = try await requireJournalExport(m, clock)
        let names = try FileManager.default.contentsOfDirectory(
            atPath: diagnostics.journalDirectory.path)
        #expect(names.contains { $0.hasPrefix("frame-journal-") }, "\(names)")
        await m.stop()
        try? FileManager.default.removeItem(at: diagnostics.journalDirectory)
    }

    @Test("A started session polls the telemetry block rather than waiting to be told")
    func pollsTelemetryBlock() async throws {
        // . First contact with the real machine (2026-09-26 iPad
        // journal) showed the app send the enable write, get it echoed, then
        // nothing: no read ever went out and the machine never pushed a report.
        // The vendor app polls FC03 0x057C every ~500 ms; so must we. The demo
        // machine pushes on its own, which is why no test noticed.
        let clock = ManualClock()
        let m = model(journal: true, clock: clock)
        await m.start()
        let read = "0103057C0016"  // FC03, 22 registers @ 0x057C
        var text = ""
        for _ in 0..<50 where !text.contains(read) {
            text = await m.exportFrameJournal() ?? ""
            if !text.contains(read) { await tick(clock) }
        }
        #expect(text.contains(read), "no telemetry read in 5 s of ticks; journal:\n\(text)")
    }
}

/// The persisted switch behind the Settings toggle.
@Suite("Diagnostics preferences", .serialized)
@MainActor
struct DiagnosticsPreferencesTests {

    @Test("The frame journal is off until it is turned on")
    func defaultsOff() {
        let d = isolatedDiagnostics()
        #expect(!d.frameJournalEnabled)
    }

    @Test("The choice persists across instances of the same store")
    func persists() {
        let defaults = isolatedDefaults("diagnostics")
        DiagnosticsPreferences(defaults: defaults).frameJournalEnabled = true
        #expect(DiagnosticsPreferences(defaults: defaults).frameJournalEnabled)
    }
}
