import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractTransport

/// . A weight shot only ends by itself when the machine can see the
/// scale, which is only when the Bookoo is linked to the machine. On the iPad's
/// own link the machine weighs nothing and the shot runs away.
///
/// The model is never started here, so any Start that gets past the topology
/// guard is refused by the gate instead ("Control is switched off"); the tests
/// tell the two refusals apart by their text.
@Suite("Weight shots need the machine to see the scale", .serialized)
@MainActor
struct WeightShotTopologyTests {

    private func model(
        _ source: ConnectionPreferences.ScaleSource, clock: ManualClock? = nil
    ) -> DashboardModel {
        let connection = isolatedConnection()
        connection.scaleSource = source
        return isolatedModel(connection: connection, clock: clock)
    }

    private static let stage = BrewStage(time: 25, bar: 9, priority: .pressure)
    private static let byWeight = SlotRecipe(brewByWeight: true, weight: 36, stages: [stage])
    private static let byVolume = SlotRecipe(brewByWeight: false, water: 40, stages: [stage])

    @Test("Own link and a weight target: refused, and it says why")
    func ownLinkWeightShotIsRefused() async {
        let model = model(.ownLink)
        await model.startShot(with: Self.byWeight)
        #expect(model.lastDenial == StartShotGate.Refusal.scaleNotVisibleToMachine.message)
    }

    @Test("Relay and a weight target, or own link and a volume target: not refused for this")
    func otherCombinationsPassTheGuard() async {
        for (source, recipe) in [
            (ConnectionPreferences.ScaleSource.machineRelay, Self.byWeight),
            (.ownLink, Self.byVolume),
            (.machineRelay, Self.byVolume),
        ] {
            let model = model(source)
            await model.startShot(with: recipe)
            #expect(
                model.lastDenial != StartShotGate.Refusal.scaleNotVisibleToMachine.message,
                "\(source) with brewByWeight=\(recipe.brewByWeight)")
        }
    }

    // MARK: The scale-link check, the Bookoo's link as the machine reports it

    @Test("Relay mode: a weight shot needs the machine to report the Bookoo linked")
    func relayWeightShotNeedsALinkedBookoo() {
        let weight = { (status: AccessoryLink.Status) in
            StartShotGate.refusal(brewByWeight: true, weightComesFromMachine: true, scale: status)
        }
        #expect(weight(.linked) == nil)
        #expect(weight(.unlinked) == .bookooNotLinked)
        #expect(weight(.unknown) == .bookooLinkUnknown)
        #expect(
            StartShotGate.refusal(brewByWeight: false, weightComesFromMachine: true, scale: .unlinked)
                == nil, "a volume shot ends on pumped volume, whatever the scale")
    }

    /// Stepped on a ``ManualClock``: the demo machine, the poll and
    /// the link-health ticker only move when this test ticks them, so nothing
    /// here waits on the wall clock.
    @Test("A Bookoo disconnect during an app-started weight shot stops it")
    func scaleLostMidShotStopsTheShot() async throws {
        let clock = ManualClock()
        let model = model(.machineRelay, clock: clock)
        await startReadingRelease(model, clock: clock)
        try await tickUntil(
            clock, model.state.accessories.scale.isLinked, "the simulator lists the Bookoo")
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)

        await model.startShot(with: Self.byWeight)
        try await tickUntil(
            clock, model.state.shot.isRunning, "the weight shot is running",
            describe: await shotAndPressDiagnostic(model))
        let pressesBefore = await shotCoilPresses(model)

        let machine = try #require(model.simulatedMachine)
        await machine.emitEventFrame(
            Self.bytes("ff55ffff880012424f4f4b4f4f5f53435f5520313233343536b4"))

        try await tickUntil(
            clock, model.lastDenial?.hasPrefix(StartShotGate.scaleLostMidShot) == true,
            "the model said why it stopped", describe: model.lastDenial ?? "nil")
        // `lastDenial` is set once the stop has been handed to the queue, which
        // is not the same as the press having reached the machine. Wait for the
        // press, then for a further stretch of simulated time in which a second
        // one would show.
        for _ in 0..<50 {
            if await shotCoilPresses(model) > pressesBefore { break }
            await clock.advance(by: .milliseconds(100))
            for _ in 0..<10 { await Task.yield() }
        }
        for _ in 0..<20 {
            await clock.advance(by: .milliseconds(100))
            for _ in 0..<10 { await Task.yield() }
        }
        #expect(await shotCoilPresses(model) == pressesBefore + 1, "exactly one stop press")
    }

    private static func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    @Test("A never-connected model refuses a relay weight shot as unknown, not as linked")
    func unconnectedModelRefusesAsUnknown() async {
        let model = model(.machineRelay)
        await model.startShot(with: Self.byWeight)
        #expect(model.lastDenial == StartShotGate.Refusal.bookooLinkUnknown.message)
    }
}
