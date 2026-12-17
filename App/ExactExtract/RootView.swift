import SwiftUI

/// App root.
///
/// M1 is a read-only companion, so the dashboard is the whole app for now.
///
/// It owns the one thing above the dashboard: the ``ConnectionPreferences``
///. `DashboardModel` resolves its links from that choice *once*, at
/// construction, so switching between the simulator and the real radio has to
/// rebuild the model. Keying ``DashboardView`` on ``ConnectionPreferences/generation``
/// does exactly that — a change tears the old view (and its links) down and
/// builds a fresh one — while a plain relaunch would work too, because the
/// choice is persisted.
///
/// It also owns the decision the issue's title complained never got made:
/// whether the dashboard is allowed to appear at all yet.
/// ``FirstRunView`` covers the whole screen until
/// ``ConnectionPreferences/hasCompletedFirstRun`` is set, which happens
/// exactly once unless something explicitly clears it (nothing does today).
/// A relaunch after that reads the persisted flag and goes straight to the
/// dashboard, same as any other setting.
struct RootView: View {

    @State private var connection = ConnectionPreferences.shared

    var body: some View {
        DashboardView()
            // Rebuild the whole dashboard — and therefore its `DashboardModel`
            // and both links — when the connection choice changes. The settings
            // screen commits the choice to the same shared store on dismiss, so
            // reading `generation` here is what applies it.
            .id(connection.generation)
            .fullScreenCover(isPresented: isPresentingFirstRun) {
                FirstRunView()
            }
    }

    /// A binding rather than a plain `Bool` read, because
    /// `.fullScreenCover(isPresented:)` needs one — SwiftUI clears it itself
    /// when the cover is dismissed, and `FirstRunView` has already set
    /// `hasCompletedFirstRun` by then, so the `set` side is never actually
    /// exercised except by SwiftUI's own dismissal bookkeeping.
    private var isPresentingFirstRun: Binding<Bool> {
        Binding(
            get: { !connection.hasCompletedFirstRun },
            set: { isPresented in
                if !isPresented { connection.hasCompletedFirstRun = true }
            })
    }
}

#Preview {
    RootView()
}
