import SwiftUI
import Testing

@testable import ExactExtract

/// The idle-timer policy. No model involved: the rule is a pure function.
@Suite("Keep screen awake")
@MainActor
struct KeepAwakeTests {

    @Test("Awake in the foreground, asleep-able in background, and a running shot always holds it")
    func policy() {
        #expect(DashboardView.keepsScreenAwake(running: false, phase: .active))
        #expect(!DashboardView.keepsScreenAwake(running: false, phase: .background))
        #expect(!DashboardView.keepsScreenAwake(running: false, phase: .inactive))
        #expect(DashboardView.keepsScreenAwake(running: true, phase: .inactive))
        #expect(DashboardView.keepsScreenAwake(running: true, phase: .active))
    }
}
