import SwiftUI

/// Start above STOP, the same size, and Resume and Reset half-width under
/// STOP: all four one height, and the card exactly three buttons tall. Resume
/// and Reset stay on screen, greyed out until they apply (owner, 2026-09-27).
///
/// **STOP is in this card in every state**, outside any scroll view: it is the
/// one control with a deadline on it, and a panic control is never
/// taken away. While a shot runs, STOP grows into Start's place. Start keeps its hold (owner, 2026-09-27): one touch on
/// an iPad lying on the machine must not start a shot.
struct ActionCard: View {
    @Bindable var model: DashboardModel
    let library: ProfileLibrary
    let shotCurve: CurveEditorModel
    let phase: ShotPhase
    /// A landscape phone's: three of the iPad's buttons are over
    /// half its height.
    var compact = false

    /// Big enough for a wet thumb at the machine.
    static let buttonHeight: CGFloat = 64
    /// Still above the 44-point touch minimum with margin to spare.
    static let compactButtonHeight: CGFloat = 52

    var body: some View {
        let height = compact ? Self.compactButtonHeight : Self.buttonHeight
        let spacing = compact ? Theme.Spacing.small : Theme.Spacing.card
        VStack(spacing: spacing) {
            // While a shot runs, Start has nothing to do and STOP takes its
            // place as well, twice the height (owner). The card keeps
            // its size, so nothing else on the screen moves.
            if phase != .running {
                StartShotButton(
                    model: model, shotCurve: shotCurve, library: library,
                    title: phase == .done ? "Start next" : "Start", height: height)
            }
            StopControl(
                model: model, buttonHeight: height, alwaysShowShotActions: true,
                spacing: spacing, stopHeight: phase == .running ? height * 2 + spacing : nil)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .card(padding: compact ? Theme.Spacing.card : Theme.Spacing.page, radius: Theme.Radius.panel)
    }
}
