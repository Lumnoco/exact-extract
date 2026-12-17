import ExactExtractTransport
import Foundation

/// The frame journal's switch on a live session, extracted
/// from ``DashboardModel``.
///
/// Owns the persisted on/off and the journal currently attached to the
/// session. The journal is held here so an export does not have to reach back
/// through the actor for it, and so a detach can drop the reference.
@MainActor
final class FrameJournalSwitch {

    private let session: LitaSession

    /// Where the switch is remembered. Injectable for the same reason the
    /// other stores are — parallel app-test suites must not share one (see
    /// ``DiagnosticsPreferences``).
    private let diagnostics: DiagnosticsPreferences

    /// `nil` whenever journaling is off — the session then behaves exactly as
    /// it would with no journal at all.
    private var journal: FrameJournal?

    init(session: LitaSession, diagnostics: DiagnosticsPreferences) {
        self.session = session
        self.diagnostics = diagnostics
    }

    /// Whether the journal is recording. Mirrors the persisted switch so the
    /// Settings toggle can show its current position.
    var isEnabled: Bool { diagnostics.frameJournalEnabled }

    /// Attach a journal if the persisted switch is on.
    func attachIfEnabled() async {
        if diagnostics.frameJournalEnabled {
            await apply(enabled: true)
        }
    }

    /// Turn the journal on or off on the running session.
    ///
    /// Takes effect immediately — the journal attaches to (or detaches from)
    /// the live ``LitaSession`` rather than waiting for a reconnect — so an
    /// operator who realises mid-session that they want a capture can start one
    /// without tearing the link down.
    func setEnabled(_ enabled: Bool) async {
        guard enabled != diagnostics.frameJournalEnabled else { return }
        diagnostics.frameJournalEnabled = enabled
        await apply(enabled: enabled)
    }

    /// Attach a fresh journal, or detach the current one. Enabling always starts
    /// a new journal: a capture is a session, and carrying stale frames from a
    /// previous enable into a new one would make the export lie about when it
    /// began.
    private func apply(enabled: Bool) async {
        if enabled {
            // Also to disk, one file per session. A journal that
            // cannot open its file still records in memory.
            let journal = FrameJournal(
                sink: (try? FrameJournalFile(directory: diagnostics.journalDirectory))?.sink)
            self.journal = journal
            await session.attach(journal: journal)
        } else {
            self.journal = nil
            await session.attach(journal: nil)
        }
    }

    /// The journal as text, ready to hand to the share sheet, or `nil` when
    /// journaling is off or nothing has been recorded yet.
    func export() async -> String? {
        guard let journal else { return nil }
        let text = await journal.export()
        // An export with only its header and no entries is not worth a share
        // sheet — treat it as "nothing to export" so the UI can say so.
        return await journal.all.isEmpty ? nil : text
    }
}
