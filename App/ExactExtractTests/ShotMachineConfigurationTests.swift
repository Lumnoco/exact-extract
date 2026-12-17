import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractStore
@testable import ExactExtractTransport

/// a shot is filed with the machine's settings blocks and firmware
/// release as the session last read them before it started.
@Suite("A shot is filed with the machine's configuration", .serialized)
@MainActor
struct ShotMachineConfigurationTests {

    @Test("The configuration read before a shot is saved with it")
    func shotCarriesTheConfiguration() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await model.start()
        // Polling's first round reads all three.
        try await tickUntil(
            clock,
            model.state.settings != nil && model.state.settingsBlock != nil
                && model.state.firmwareBuild != nil,
            "the configuration was never read")
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)

        // A volume target: the demo machine has no scale linked, so a weight
        // shot is refused before anything is sent.
        let started = await model.startShot(
            with: SlotRecipe(
                name: "Plain", brewByWeight: false, water: 40,
                stages: [BrewStage(time: 25, bar: 9, priority: .pressure)]))
        try #require(started, "Start was refused: \(model.lastDenial ?? "nil")")
        // A trace is waited for too, not just `isRunning`. The recorder keeps a
        // report only while the model's state, as it stands when the model
        // handles that report, still says a shot is running; a shot ended the
        // moment it was seen to start can have been handled after it ended and
        // leave no trace to file. Read from `ShotRecorder.observe`
        // and seen as this very symptom under load; not isolated by experiment.
        try await tickUntil(
            clock, model.state.shot.isRunning && !model.samples.isEmpty, "the shot is running",
            describe: await shotAndPressDiagnostic(model))

        let machine = try #require(model.simulatedMachine)
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        try await tickUntilShotEnded(clock, model, "the machine never stopped")
        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value

        let store = try #require(model.store, "store: \(model.storeError ?? "nil")")
        let summary = try #require(try await store.summaries().first)
        let shot = try #require(try await store.shot(id: summary.id))
        let configuration = try #require(shot.machineConfiguration)
        #expect(configuration.mainBlock == SimulatedLitaPeripheral.benchMainBlock)
        #expect(configuration.settingsBlock == SimulatedLitaPeripheral.benchSettingsBlock)
        #expect(configuration.firmwareVersion == FirmwareBuild.measuredOnOurMachine.version)
        #expect(configuration.mainBlockReadAt != nil)
        #expect(configuration.settingsBlockReadAt != nil)
        #expect(configuration.firmwareVersionReadAt != nil)
    }
}
