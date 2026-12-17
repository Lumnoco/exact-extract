import ExactExtractCore
import ExactExtractTransport
import Testing

@testable import ExactExtractEmulator

/// Faults are only useful if they replay. Every test here fixes a seed, and the
/// determinism test is the one holding the rest up.
@Suite("Fault injection")
struct FaultInjectionTests {

    @Test("The same seed produces the same sequence")
    func seededDrawsAreReproducible() {
        // Without this, a test that fails once and passes on rerun trains you to
        // hit rerun, which is worse than having no fault injection at all.
        var first = SeededRandom(seed: 42)
        var second = SeededRandom(seed: 42)
        var third = SeededRandom(seed: 43)
        let a = (0..<32).map { _ in first.next() }
        let b = (0..<32).map { _ in second.next() }
        let c = (0..<32).map { _ in third.next() }
        #expect(a == b)
        #expect(a != c)
    }

    @Test("Probability zero never fires and probability one always does")
    func probabilityEdges() {
        var random = SeededRandom(seed: 7)
        #expect((0..<200).allSatisfy { _ in random.chance(0) == false })
        #expect((0..<200).allSatisfy { _ in random.chance(1) })
    }

    @Test("A draw stays inside the unit interval")
    func unitIntervalIsBounded() {
        var random = SeededRandom(seed: 99)
        for _ in 0..<2000 {
            let value = random.unitInterval()
            #expect(value >= 0 && value < 1)
        }
    }

    @Test("A profile with nothing set reports itself inert")
    func inertProfile() {
        #expect(FaultProfile.none.isInert)
        #expect(FaultProfile(notificationDropProbability: 0.1).isInert == false)
        #expect(FaultProfile(dropAtSeconds: 5).isInert == false)
    }

    // MARK: - Through the machine

    @Test("Certain drop swallows every reply, and the write still lands")
    func dropsSwallowReplies() async throws {
        // The ugly case, and the one worth reproducing: the command arrived and
        // took effect, and the client was told nothing.
        let machine = EmulatedLita(
            scenario: trivialScenario(),
            faults: FaultProfile(notificationDropProbability: 1))
        try await machine.connect()
        let frames = FrameCollector(await machine.notifications())

        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        try? await Task.sleep(for: .milliseconds(50))

        #expect(await frames.count == 0)
        #expect(await machine.coil(LitaCoil.make))
        #expect(await machine.shot == .brewing(startedAt: 0))
        #expect(await machine.faultCounts.dropped > 0)
    }

    @Test("Corruption breaks the CRC without breaking the framing")
    func corruptionBreaksTheChecksumOnly() async throws {
        // The frame stays structurally well-formed, so the *only* thing that can
        // reject it is a checksum test. A client that skips one will accept this
        // frame — which is the finding.
        let machine = EmulatedLita(
            scenario: trivialScenario(),
            faults: FaultProfile(checksumCorruptionProbability: 1))
        try await machine.connect()
        let frames = FrameCollector(await machine.notifications())

        try await machine.write(hex("0103057C00160510"))
        let reply = try await frames.first(
            where: FrameCollector.onReplyChannel, describedAs: "a corrupted reply")

        // 1 slave + 1 function + 1 byte count + 44 data + 2 CRC, matching the
        // `qty22_nominal` golden frame's length exactly.
        #expect(reply.bytes.count == 49)
        #expect(CRC16Modbus.isValid(frame: reply.bytes) == false)
        #expect(throws: (any Error).self) {
            try LitaTelemetryDecoder.decode(frame: reply.bytes, flags: .litaLA)
        }
    }

    @Test("A busy device answers with an exception after applying the write")
    func exceptionAfterApplying() async throws {
        let machine = EmulatedLita(
            scenario: trivialScenario(),
            faults: FaultProfile(exceptionResponseProbability: 1))
        try await machine.connect()
        let frames = FrameCollector(await machine.notifications())

        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        let reply = try await frames.first(
            where: FrameCollector.onReplyChannel, describedAs: "an exception reply")

        #expect(throws: (any Error).self) {
            _ = try ModbusDecoder.parseResponse(reply.bytes, expecting: .writeSingleCoil)
        }
        #expect(reply.bytes[1] == ModbusFunctionCode.writeSingleCoil.rawValue | 0x80)
        // The shot started anyway. That is the point.
        #expect(await machine.shot == .brewing(startedAt: 0))
    }

    @Test("A scheduled drop fires once, at its time, as a radio failure")
    func scheduledDrop() async throws {
        let machine = EmulatedLita(
            scenario: trivialScenario(), faults: FaultProfile(dropAtSeconds: 5))
        try await machine.connect()

        await machine.advance(to: 4.9)
        #expect(await machine.state() == .ready)

        await machine.advance(to: 5.1)
        guard case .failed(.disconnected(let reason)) = await machine.state() else {
            Issue.record("expected a radio failure, got \(await machine.state())")
            return
        }
        #expect(reason?.contains("5.0") == true)
    }

    @Test("A hostile MTU is reported and enforced")
    func mtuSqueeze() async throws {
        // So `ModbusChunker` behaviour can be exercised at a realistic — or
        // deliberately unrealistic — ATT payload limit.
        let machine = EmulatedLita(
            scenario: trivialScenario(), faults: FaultProfile(maximumWriteLength: 23))
        try await machine.connect()
        #expect(await machine.maximumWriteLength() == 23)
        await #expect(throws: LinkError.payloadTooLarge(bytes: 24, maximum: 23)) {
            try await machine.write([UInt8](repeating: 1, count: 24))
        }
    }

    @Test("A partial drop rate replays identically from its seed")
    func partialDropIsReproducible() async throws {
        func run(seed: UInt64) async throws -> Int {
            let machine = EmulatedLita(
                scenario: trivialScenario(),
                faults: FaultProfile(notificationDropProbability: 0.5),
                seed: seed)
            try await machine.connect()
            for _ in 0..<40 { await machine.emitTelemetryReport() }
            return await machine.faultCounts.dropped
        }
        let first = try await run(seed: 2026)
        let second = try await run(seed: 2026)
        #expect(first == second)
        // And it actually did something, so the assertion above is not vacuous.
        #expect(first > 0)
    }
}
