import Foundation

@testable import ExactExtractEmulator

/// Parse a hex string into bytes. Whitespace ignored, so vectors can be pasted
/// straight from `tests/vectors/` or `docs/`.
func hex(_ string: String) -> [UInt8] {
    let digits = string.filter { !$0.isWhitespace }
    precondition(digits.count % 2 == 0, "hex string must have an even number of digits")
    return stride(from: 0, to: digits.count, by: 2).map { offset in
        let start = digits.index(digits.startIndex, offsetBy: offset)
        let end = digits.index(start, offsetBy: 2)
        guard let byte = UInt8(digits[start..<end], radix: 16) else {
            preconditionFailure("invalid hex digits in \(digits[start..<end])")
        }
        return byte
    }
}

func hexString(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789ABCDEF")
    return bytes.map { byte in
        String([digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]])
    }.joined(separator: " ")
}

/// The repository root, found from this file's own path.
///
/// The scenario under `scenarios/` is a real deliverable, not a fixture, so the
/// tests read the shipped file rather than a copy: a scenario that stops loading
/// should fail the suite, not sit broken next to a test that passes against its
/// own private duplicate.
let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // ExactExtractEmulatorTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // Core
    .deletingLastPathComponent()  // repo root

/// A minimal two-keyframe scenario for tests that do not care about shape.
func trivialScenario(
    provenance: ScenarioProvenance = .fabricated,
    grindSeconds: Double = 8
) -> Scenario {
    var idle = MachineSample()
    idle.brewTemperature = 93
    var hot = MachineSample()
    hot.brewTemperature = 93
    hot.pressure = 9
    hot.flow = 2
    hot.weight = 36
    return Scenario(
        name: "test",
        provenance: provenance,
        basis: "Invented for a unit test. Not evidence.",
        idle: Timeline(keyframes: [Keyframe(t: 0, machine: idle)]),
        brew: Timeline(keyframes: [
            Keyframe(t: 0, machine: idle, scale: ScaleSample(weight: 0, flow: 0)),
            Keyframe(t: 10, machine: hot, scale: ScaleSample(weight: 36, flow: 2)),
        ]),
        grindSeconds: grindSeconds)
}

/// The shipped `scenarios/single-shot.json`.
func shippedScenario() throws -> Scenario {
    try ScenarioLoader.load(
        contentsOf: repositoryRoot.appending(path: "scenarios/single-shot.json"))
}

import ExactExtractTransport
import Testing

/// Drains a notification stream into an array a test can wait on.
///
/// Deliberately polls with a deadline rather than `await`ing the stream's next
/// element. A test that awaits an element which never arrives *hangs*, and a
/// hung suite burns the whole harness timeout while saying nothing about what
/// broke — that has cost real time on this project before, which is why
/// `OutcomeLog` exists in the transport tests. This fails with a message
/// instead.
actor FrameCollector {

    private var frames: [InboundFrame] = []
    /// `nonisolated(unsafe)` so `deinit` can cancel it. Written once in `init`
    /// and read once in `deinit`, which never overlap.
    private nonisolated(unsafe) var task: Task<Void, Never>?

    init(_ stream: AsyncStream<InboundFrame>) {
        task = Task { [weak self] in
            for await frame in stream {
                await self?.append(frame)
            }
        }
    }

    deinit { task?.cancel() }

    private func append(_ frame: InboundFrame) { frames.append(frame) }

    var all: [InboundFrame] { frames }
    var count: Int { frames.count }

    struct TimedOut: Error, CustomStringConvertible {
        let waitingFor: String
        let seen: Int
        var description: String {
            "timed out waiting for \(waitingFor); \(seen) frame(s) arrived"
        }
    }

    /// The first frame to arrive, filtered by `predicate`.
    func first(
        where predicate: @Sendable (InboundFrame) -> Bool = { _ in true },
        timeout: Duration = .seconds(2),
        describedAs description: String = "a frame"
    ) async throws -> InboundFrame {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let match = frames.first(where: predicate) { return match }
            try? await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut(waitingFor: description, seen: frames.count)
    }

    /// Wait until at least `target` frames matching `predicate` have arrived.
    @discardableResult
    func waitForCount(
        _ target: Int,
        where predicate: @Sendable (InboundFrame) -> Bool = { _ in true },
        timeout: Duration = .seconds(2)
    ) async throws -> [InboundFrame] {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let matching = frames.filter(predicate)
            if matching.count >= target { return matching }
            try? await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut(waitingFor: "\(target) frames", seen: frames.filter(predicate).count)
    }

    /// Frames carried on the Modbus reply characteristic.
    static let onReplyChannel: @Sendable (InboundFrame) -> Bool = { frame in
        frame.source == BLEDeviceProfile.lita.replyCharacteristicUUID
    }

    /// Frames carried on the FF55 event characteristic.
    static let onEventChannel: @Sendable (InboundFrame) -> Bool = { frame in
        frame.source == BLEDeviceProfile.litaEventCharacteristicUUID
    }
}
