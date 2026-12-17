import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// The demo machine's starting state. The session polls before the
/// demo's first tick, so whatever the peripheral boots with is a real report;
/// a mid-shot default would hand the first shot a peak it never pumped.
///
/// The scaling-setting and flow-banner tests that lived here went with the
/// setting itself: both flags are settled for this machine.
@Suite("Demo machine boot state")
@MainActor
struct DemoMachineBootTests {

    @Test("The demo machine boots idle, not mid-shot")
    func demoMachineBootsIdle() async throws {
        let model = isolatedModel()
        let machine = try #require(model.simulatedMachine)
        let block = LitaRegister.telemetryBlock
        #expect(await machine.register(block + 1) == 0, "the shot clock")
        #expect(await machine.register(block + 7) == 0, "the pumped volume")
        #expect(await machine.register(block + 13) == 0, "the pump-on time")
        #expect(await machine.register(block + 18) == 0, "the flow")
    }
}
