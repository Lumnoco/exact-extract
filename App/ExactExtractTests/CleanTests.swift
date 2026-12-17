import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// . Clean against the demo machine, which models it on the vendor
/// capture of 2026-09-30: a `0x009B` press sets status coil `0x00BB` and runs
/// the shot clock for the machine's own settings, or until a second press.
@Suite("Clean", .serialized)
@MainActor
struct CleanTests {

    private func startedClean() async throws -> DashboardModel {
        let model = isolatedModel()
        await startReadingRelease(model)
        await model.confirmAction(address: LitaCoil.cleanB)
        await model.startClean()
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(model.state.isCleanRunning, "the machine reports a clean running")
        return model
    }

    @Test("A clean runs the shot clock, and is never a shot")
    func notAShot() async throws {
        let model = try await startedClean()
        try? await Task.sleep(for: .milliseconds(800))
        #expect(!model.state.shot.isRunning)
        await model.stopClean()
        try await waitUntil(!model.state.isCleanRunning, "clean off")
        // Past the stall window, where a shot taken from the clock would end.
        try? await Task.sleep(for: .milliseconds(2500))
        await model.clearShotView()
        #expect(model.savedShotCount == 0, "the clean was filed as a shot")
    }

    /// Past the model's 3 s start grace, so it is the machine's own report and
    /// the gate's STOP bypass that decide, not the model's guess.
    @Test("A tap stops it with no hold, past the start grace")
    func tapStops() async throws {
        let model = try await startedClean()
        try? await Task.sleep(for: .milliseconds(3500))
        #expect(model.isCleanRunning)
        await model.stopClean()
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(!model.isCleanRunning, "the clean stopped")
    }

    @Test("STOP stops a clean: it presses the clean coil")
    func stopStopsClean() async throws {
        let model = try await startedClean()
        try? await Task.sleep(for: .milliseconds(3500))
        await model.emergencyStop()
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(!model.state.isCleanRunning, "the clean stopped")
    }

    @Test("Starting a clean needs its hold")
    func startNeedsHold() async throws {
        let model = isolatedModel()
        await startReadingRelease(model)
        await model.startClean()
        #expect(model.lastDenial != nil)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(!model.state.isCleanRunning)
    }

    @Test("Clean settings save to the machine and read back")
    func cleanSettingsSave() async throws {
        let model = isolatedModel()
        await startReadingRelease(model)
        await model.machineSettings.refresh()
        try await waitUntil(model.state.settings != nil, "the settings were read")
        #expect(model.state.settings?.cleanCount == 3)

        await model.machineSettings.save([LitaRegister.cleanCount: 2])
        #expect(model.machineSettings.problem == nil, "\(model.machineSettings.problem ?? "")")
        try await waitUntil(model.state.settings?.cleanCount == 2, "read back")
    }

    @Test("A temperature saves only with its hold, and a refusal says which")
    func temperatureNeedsHold() async throws {
        let model = isolatedModel()
        await startReadingRelease(model)
        await model.machineSettings.refresh()
        try await waitUntil(model.state.settings != nil, "the settings were read")

        await model.machineSettings.save([LitaRegister.brewSetpoint: 93])
        let problem = try #require(model.machineSettings.problem)
        #expect(problem.contains("Brew temperature"))
        #expect(model.state.settings?.brewSetpoint == 95)

        await model.machineSettings.confirm([LitaRegister.brewSetpoint])
        await model.machineSettings.save([LitaRegister.brewSetpoint: 93])
        #expect(model.machineSettings.problem == nil, "\(model.machineSettings.problem ?? "")")
        try await waitUntil(model.state.settings?.brewSetpoint == 93, "read back")
    }
}
