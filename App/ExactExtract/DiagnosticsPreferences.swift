import Foundation
import Observation

/// Persistent on/off switches for the app's diagnostics.
///
/// ### Why this is its own store
///
/// The frame journal (``FrameJournal``) is the instrument built for
/// first contact with real hardware: it records every frame that crosses the
/// link and what the transport made of it. It shipped with no way to turn it on
/// — nothing in the app ever constructed one — so the app's best bring-up tool
/// was dark exactly when it was needed (the H1 finding).
///
/// This is deliberately **not** part of ``ConnectionPreferences``. That store
/// records *which link* to build, and changing it bumps a generation that tears
/// down and rebuilds the whole dashboard. The journal is attached and detached
/// on the **live** session (``LitaSession/attach(journal:)``), so toggling it
/// must not rebuild anything — a rebuild mid-session would drop the link whose
/// frames the operator just asked to start recording.
///
/// Backed by `UserDefaults`, injectable for the same reason the sibling stores
/// are: app test suites run in parallel, and a shared store would let one
/// suite's toggle change what another observes.
@MainActor
@Observable
final class DiagnosticsPreferences {

    /// The shared store, backed by the standard `UserDefaults`.
    static let shared = DiagnosticsPreferences()

    @ObservationIgnored private let defaults: UserDefaults

    /// Whether a ``FrameJournal`` is attached to the control session.
    ///
    /// Defaults to **off**: journaling is a bring-up instrument, not something
    /// every ordinary session needs paying for, and the ring buffer is only
    /// worth its keep when someone is standing next to the machine reading the
    /// export.
    var frameJournalEnabled: Bool {
        didSet {
            guard frameJournalEnabled != oldValue else { return }
            defaults.set(frameJournalEnabled, forKey: Key.frameJournal)
        }
    }

    /// Where each session's journal is written while journaling is on
    ///. `Documents/journals`, which `tools/pull-journals.sh` copies off
    /// the device. Injected so a test writes somewhere of its own.
    @ObservationIgnored let journalDirectory: URL

    init(defaults: UserDefaults = .standard, journalDirectory: URL? = nil) {
        self.defaults = defaults
        self.frameJournalEnabled = defaults.bool(forKey: Key.frameJournal)
        self.journalDirectory =
            journalDirectory
            ?? URL.documentsDirectory.appendingPathComponent("journals", isDirectory: true)
    }

    private enum Key {
        static let frameJournal = "diagnostics.frameJournal"
    }
}
