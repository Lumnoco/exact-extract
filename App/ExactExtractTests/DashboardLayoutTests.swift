import CoreGraphics
import Testing

@testable import ExactExtract

/// Which of the dashboard's three layouts a canvas gets. Pure size
/// rules, so no model is built. The sizes are landscape points, with and
/// without the side safe areas, because the screenshot harness and a real
/// phone do not measure the same width.
@Suite("Dashboard layout")
struct DashboardLayoutTests {

    @Test(
        "A landscape phone gets the compact columns",
        arguments: [
            CGSize(width: 956, height: 440),  // 16/17 Pro Max, the owner's phone
            CGSize(width: 832, height: 419),  // the same, inside its safe area
            CGSize(width: 874, height: 402),  // 17 Pro
            CGSize(width: 667, height: 375),  // SE
        ])
    func phone(_ size: CGSize) {
        #expect(DashboardView.prefersCompactColumns(size))
    }

    /// The iPad layout, and the portrait single column, are not taken over.
    @Test(
        "An iPad or a portrait canvas does not",
        arguments: [
            CGSize(width: 1376, height: 1032),  // iPad Pro 13-inch, the primary device
            CGSize(width: 1133, height: 744),  // iPad mini, the shortest landscape iPad
            CGSize(width: 440, height: 956),  // a phone in portrait
            CGSize(width: 1032, height: 1376),  // an iPad in portrait
            CGSize(width: 560, height: 400),  // too narrow for a chart beside the action card
        ])
    func notPhone(_ size: CGSize) {
        #expect(!DashboardView.prefersCompactColumns(size))
    }

    /// The iPad's own rule is unchanged: the 13-inch still gets its columns.
    @Test func iPadKeepsItsColumns() {
        #expect(DashboardView.prefersColumns(CGSize(width: 1376, height: 1032)))
        #expect(!DashboardView.prefersCompactColumns(CGSize(width: 1376, height: 1032)))
    }
}
