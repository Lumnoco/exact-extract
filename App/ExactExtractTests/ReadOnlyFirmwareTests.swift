import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// on a release no write of ours was tested against, the dashboard
/// shows readings, says why, and sends nothing.
@Suite("Readings only on untested firmware", .serialized)
@MainActor
struct ReadOnlyFirmwareTests {

    @Test("An untested release says why, and a Start writes nothing")
    func untestedReleaseIsReadOnly() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        let machine = try #require(model.simulatedMachine)
        await machine.setRegister(LitaRegister.firmwareVersion, to: 216)
        await model.start()
        try await tickUntil(
            clock, model.state.firmwareBuild != nil, "the release was never read")

        let notice = try #require(model.readOnlyFirmwareNotice)
        #expect(notice.contains("firmware 216"))
        #expect(notice.contains("will not send commands"))
        #expect(notice.contains("Stop still works"))

        await model.confirmAction(address: LitaCoil.make)
        let started = await model.startShot(
            with: SlotRecipe(
                name: "Plain", brewByWeight: false, water: 40,
                stages: [BrewStage(time: 25, bar: 9, priority: .pressure)]))
        #expect(!started)
        #expect(
            model.lastDenial
                == SafetyDenial.firmwareUntested(FirmwareBuild(version: 216)).operatorMessage)
        // Reads only: no coil write, register write or upload reached it.
        let writes = await machine.writeLog.filter { $0.count > 1 && [0x05, 0x06, 0x10].contains($0[1]) }
        #expect(writes.isEmpty)
    }

    @Test("The demo machine reports a tested release and shows no notice")
    func demoMachineIsNotReadOnly() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await model.start()
        try await tickUntil(
            clock, model.state.firmwareBuild != nil, "the release was never read")
        #expect(model.state.firmwareBuild?.isTestedForControl == true)
        #expect(model.readOnlyFirmwareNotice == nil)
    }
}
