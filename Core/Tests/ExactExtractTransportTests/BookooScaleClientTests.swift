import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(2),
    _ condition: @Sendable () async -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock().now + timeout
    while ContinuousClock().now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("timed out waiting for: \(description)", sourceLocation: sourceLocation)
}

private func connectedClient() async throws -> (BookooScaleClient, SimulatedBookooScale) {
    let scale = SimulatedBookooScale()
    let client = BookooScaleClient(link: scale)
    await client.start()
    try await client.connect()
    return (client, scale)
}

@Suite("Bookoo scale client")
struct BookooScaleClientTests {

    @Test("The same transport serves a device that speaks nothing like Modbus")
    func reusesTheTransportSeam() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        await scale.setWeight(18.5, flow: 2.1)
        await scale.emitWeightReport()

        await waitUntil("a report arrived") { await client.latest != nil }
        // No new transport code — only a profile value and a codec. That is the
        // whole argument for the PeripheralLink seam.
        #expect(await client.latest?.weight == 18.5)
        #expect(await client.latest?.flowRate == 2.1)
        #expect(await client.link.profile.name == "Bookoo scale")
    }

    @Test("No enable command is needed; the scale talks as soon as you subscribe")
    func reportingNeedsNoEnable() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        await scale.emitWeightReport()

        // Confirmed on hardware in the CoreBluetooth hardware validation: ~10 Hz immediately on subscribe,
        // with nothing written first. Unlike the Lita there is no reporting
        // enable step and nothing to poll.
        await waitUntil("a report arrived") { await client.latest != nil }
        #expect(await scale.commandLog.isEmpty)
    }

    @Test("Tare zeroes the weight, and it is the report that proves it")
    func tareIsConfirmedByReport() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        await scale.setWeight(36.2)
        await scale.emitWeightReport()
        await waitUntil("initial weight") { await client.latest?.weight == 36.2 }

        try await client.send(.tare)

        // The command itself proves nothing — the same report-driven principle
        // as the machine. The scale reading zero is what makes it true.
        await waitUntil("the scale zeroed") { await scale.currentWeight == 0 }
        await scale.emitWeightReport()
        await waitUntil("zero reported") { await client.latest?.weight == 0 }
        #expect(await scale.commandLog.first == BookooCommand.tare.frame)
    }

    @Test("Tare-and-start zeroes the weight and starts the timer together")
    func tareAndStart() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }
        await scale.setWeight(12)

        try await client.send(.tareAndStartTimer)

        // One command rather than two, so the tare and the clock cannot drift
        // apart — which is why the vendor documents it as the recommended way
        // to open a shot.
        await waitUntil("timer running") { await scale.isTimerRunning }
        #expect(await scale.currentWeight == 0)
    }

    @Test("The timer advances and is reported in seconds")
    func timerReporting() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        try await client.send(.startTimer)
        await waitUntil("running") { await scale.isTimerRunning }
        await scale.advanceTimer(milliseconds: 27_500)
        await scale.emitWeightReport()

        await waitUntil("timer reported") {
            await (client.latest?.isTimerRunning ?? false)
        }
        let seconds = await client.latest?.elapsedSeconds ?? 0
        #expect(abs(seconds - 27.5) < 1e-9)
    }

    @Test("Stopping the timer leaves the elapsed time in place")
    func stopTimerKeepsElapsed() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        try await client.send(.startTimer)
        await waitUntil("running") { await scale.isTimerRunning }
        await scale.advanceTimer(milliseconds: 5_000)
        try await client.send(.stopTimer)
        await waitUntil("stopped") { await !scale.isTimerRunning }

        await scale.emitWeightReport()
        // Reset is a separate command; stopping must not silently zero the
        // number someone is reading off the screen.
        await waitUntil("elapsed retained") {
            await (client.latest?.elapsedSeconds ?? 0) == 5
        }
    }

    @Test("Auto-mode events reach the message stream")
    func autoModeEvents() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        let stream = await client.messages()
        var iterator = stream.makeAsyncIterator()
        await scale.emitAutoMode(state: 0x01)

        let message = await iterator.next()
        guard case .autoMode(let state, _, _) = message else {
            Issue.record("expected an auto-mode message, got \(String(describing: message))")
            return
        }
        #expect(state == .started)
    }

    @Test("A corrupt frame is recorded, not decoded and not fatal")
    func corruptFrameIsRecorded() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        await scale.injectNotification([0x03, 0x0B, 0xFF, 0xFF])

        await waitUntil("failure recorded") {
            await !client.recentDecodeFailures.isEmpty
        }
        // It must not become a weight reading, and it must not stop the client.
        #expect(await client.latest == nil)

        await scale.setWeight(5)
        await scale.emitWeightReport()
        await waitUntil("still working") { await client.latest?.weight == 5 }
    }

    @Test("A command the scale cannot checksum is ignored, as on hardware")
    func badChecksumIgnored() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }
        await scale.setWeight(20)

        var corrupt = BookooCommand.tare.frame
        corrupt[5] ^= 0xFF
        try await client.link.write(corrupt)

        // A real device drops it silently; the simulator reproduces that so a
        // checksum bug shows up as "nothing happened" rather than passing.
        #expect(await scale.currentWeight == 20)
        #expect(await scale.commandLog.count == 1)
    }

    @Test("Decode failures are bounded")
    func failureHistoryIsBounded() async throws {
        let (client, scale) = try await connectedClient()
        defer { Task { await client.stop() } }

        for byte in UInt8(0)..<20 {
            await scale.injectNotification([0x03, 0x0B, byte])
        }

        await waitUntil("history filled") {
            await client.recentDecodeFailures.count
                == BookooScaleClient.decodeFailureLimit
        }
        // A scale spewing garbage must not grow this without bound.
        #expect(
            await client.recentDecodeFailures.count == BookooScaleClient.decodeFailureLimit)
    }

    @Test("Writing while disconnected fails rather than silently dropping")
    func writeRequiresConnection() async throws {
        let scale = SimulatedBookooScale()
        let client = BookooScaleClient(link: scale)
        await client.start()
        defer { Task { await client.stop() } }

        await #expect(throws: LinkError.notConnected) {
            try await client.send(.tare)
        }
    }
}
