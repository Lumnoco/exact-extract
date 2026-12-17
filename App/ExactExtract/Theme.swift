import SwiftUI

/// The app's visual vocabulary.
///
/// None of this is new design. Every value here was already in use, inline, in
/// two to eight places — the review that prompted this file found the *usage*
/// remarkably consistent and only the *encoding* missing. So this is a
/// transcription, not a redesign, and a view that stops matching it is the thing
/// that has drifted.
///
/// The one deliberate change is ``card(_:)``. Cards used to be
/// `.background(.background, in: RoundedRectangle(...))`, and `.background`
/// resolves to `systemBackground` — pure black in dark mode, identical to the
/// `systemGroupedBackground` behind them. So every card boundary vanished in
/// dark, flattening the whole layout, and with it the machine/scale separation
/// the dashboard argues hardest for. `secondarySystemGroupedBackground` is the
/// correct semantic partner and keeps one step of elevation in both schemes.
/// Dark mode is the 6am use case; it is not the place to lose the layout.
enum Theme {

    /// The widest the dashboard column is allowed to get.
    ///
    /// The app ships for iPad and had no adaptation at all, which on a 13-inch
    /// screen did not leave elegant margins — it *stretched*. A reading tile
    /// ran the better part of 730 points with "93.2 °C" clinging to its left
    /// edge, and STOP became a 1400-point bar. Neither is more readable for
    /// being bigger; a value you have to track your eye across a foot of glass
    /// to read is worse at arm's length, which is the distance this app is used
    /// at.
    ///
    /// So the column is capped and centred, and the width that *is* available
    /// goes into more tile columns rather than wider tiles — see the adaptive
    /// grid in ``MachineReadings``. This number is a readable measure, not a
    /// device size: nothing branches on iPad here, so a Split View window or a
    /// large iPhone in landscape gets the same treatment for the same reason.
    static let contentMaxWidth: CGFloat = 1000


    /// Spacing steps. The set the app already used, named.
    enum Spacing {
        static let hairline: CGFloat = 2
        static let tight: CGFloat = 4
        static let snug: CGFloat = 6
        static let small: CGFloat = 8
        static let medium: CGFloat = 10
        static let card: CGFloat = 12
        static let section: CGFloat = 14
        static let page: CGFloat = 16
    }

    /// Corner radii, by the size of the thing being rounded.
    ///
    /// Four steps far enough apart to tell apart, each about a quarter of the
    /// height of what it rounds, so nothing short turns into a pill. A tile
    /// sits ``Spacing/small`` inside a panel, and panel minus that inset is the
    /// tile's radius, so the corners nest evenly.
    enum Radius {
        static let chip: CGFloat = 6
        /// A standard or small system button, 28 to 40 points tall.
        static let button: CGFloat = 8
        static let control: CGFloat = 10
        static let tile: CGFloat = 12
        static let panel: CGFloat = 20
    }

    /// Semantic colour roles.
    ///
    /// These map to *states*, not to decoration, which is why they are worth
    /// naming: `Theme.Role.uncertain` survives a redesign and `.orange` does
    /// not. Reach for a literal colour only for something genuinely outside
    /// this vocabulary, and if that happens twice, it belongs here instead.
    enum Role {
        /// We are not sure this number is right — unconfirmed units,
        /// uncalibrated derivations, values resting on an unverified guess.
        static let uncertain = Color.orange
        /// The machine is telling you something, or we are refusing to act.
        static let danger = Color.red
        /// Reports are arriving, or the device agreed to what we asked.
        static let live = Color.green
        /// Connecting, or connected but silent — real states, neither good nor bad.
        static let transitional = Color.yellow
    }

    /// The page ground. Cards sit on this; see ``card(_:)``.
    static let pageBackground = Color(.systemGroupedBackground)

    /// The surface of a card sitting on ``pageBackground``.
    static let cardBackground = Color(.secondarySystemGroupedBackground)

    /// A tile inside a card: one step up from ``cardBackground`` in both
    /// schemes. ``pageBackground`` here made every tile a black hole in a grey
    /// card in dark mode.
    static let tileBackground = Color(.tertiarySystemGroupedBackground)
}

extension View {

    /// A card on the page ground: padded, rounded, and — unlike what this
    /// replaced — still visibly a card in dark mode.
    func card(
        padding: CGFloat = Theme.Spacing.card,
        radius: CGFloat = Theme.Radius.tile
    ) -> some View {
        self
            .padding(padding)
            .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: radius))
    }

    /// How we know a number, or that we don't.
    ///
    /// These notes are the app's best idea — they say out loud which readings
    /// rest on a guess. They were rendered in `.tertiary`, which is below
    /// comfortable contrast in a kitchen with glare and on a phone held at
    /// arm's length. `.secondary` costs nothing and keeps them readable, which
    /// is the entire point of writing them.
    func provenanceNote() -> some View {
        self
            .font(.caption2)
            .foregroundStyle(.secondary)
    }
}
