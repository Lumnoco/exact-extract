import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// . Hot water against the demo machine, which models it on the vendor
/// capture of 2026-09-29: `0x065F ← 1` sets status coil `0x00BC` and runs the
/// shot clock until `← 0`, or until it ends itself.
@Suite("Hot water", .serialized)
@MainActor
struct HotWaterTests {

    private func startedHotWater() async throws -> DashboardModel {
        let model = isolatedModel()
        await startReadingRelease(model)
        await model.confirmAction(address: LitaRegister.hotWaterToggle)
        await model.startHotWater()
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(model.state.isHotWaterRunning, "the machine reports hot water running")
        return model
    }

    /// Every coil write the app has sent: FC05, whatever the address.
    private func coilWrites(_ model: DashboardModel) async -> Int {
        guard let machine = model.simulatedMachine else { return -1 }
        return await machine.writeLog.filter { $0.count >= 2 && $0[1] == 0x05 }.count
    }

    @Test("Hot water runs the shot clock, and is never a shot")
    func notAShot() async throws {
        let model = try await startedHotWater()
        // Several reports of a moving clock.
        try? await Task.sleep(for: .milliseconds(800))
        #expect(!model.state.shot.isRunning)
        await model.stopHotWater()
        try await waitUntil(!model.state.isHotWaterRunning, "hot water off")
        // Past the stall window, where a shot taken from the clock would end.
        try? await Task.sleep(for: .milliseconds(2500))
        await model.clearShotView()
        #expect(model.savedShotCount == 0, "hot water was filed as a shot")
    }

    @Test("A tap while it runs stops it")
    func tapStops() async throws {
        let model = try await startedHotWater()
        #expect(model.isHotWaterRunning)
        await model.stopHotWater()
        try await waitUntil(!model.isHotWaterRunning, "the button goes back to Hot water")
    }

    /// The model counts hot water as running for 3 s after it asks, before the
    /// machine can say so. Every other test here acts inside that window, so
    /// none of them could tell whether the machine's own report is being read.
    @Test("Past the start grace, it still reads as running and offers a stop")
    func stillRunningPastGrace() async throws {
        let model = try await startedHotWater()
        try? await Task.sleep(for: .milliseconds(3500))
        #expect(model.state.isHotWaterRunning, "the machine stopped reporting hot water")
        #expect(model.isHotWaterRunning, "the button went back to Hot water while it ran")
    }

    @Test("STOP past the start grace stops it and reports success")
    func stopPastGrace() async throws {
        let model = try await startedHotWater()
        try? await Task.sleep(for: .milliseconds(3500))
        await model.emergencyStop()
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(!model.state.isHotWaterRunning, "STOP turns hot water off")
    }

    @Test("STOP during hot water stops it, presses no coil, and reports success")
    func stopEndsIt() async throws {
        let model = try await startedHotWater()
        let before = await coilWrites(model)
        await model.emergencyStop()
        #expect(model.lastDenial == nil, "\(model.lastDenial ?? "")")
        try await waitUntil(!model.state.isHotWaterRunning, "STOP turns hot water off")
        #expect(await coilWrites(model) == before, "STOP pressed a coil during hot water")
    }
}
