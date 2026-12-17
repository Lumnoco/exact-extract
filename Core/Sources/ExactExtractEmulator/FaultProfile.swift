import ExactExtractCore
import Foundation

/// The ways an emulated device is allowed to misbehave.
///
/// . A link that always answers, always answers correctly, and never
/// drops is not the link the app will meet. The bugs this layer exists to catch
/// are the ones that only appear when it does not: The stranded-command fix was a mid-flight
/// disconnect stranding queued commands that then replayed on reconnect —
/// including `writeCoil(0x0096, on: true)`, which starts a shot. That bug was
/// found by reading, not by testing, because nothing could produce the
/// conditions.
///
/// Every fault is drawn from a ``SeededRandom``, so a failure replays from its
/// seed. ``FaultProfile/none`` is the default everywhere: a test opts in.
///
/// - Note: ``responseLatency`` is **real** time, not scenario time. Everything
///   else here is deterministic; a latency is a `Task.sleep` and behaves like
///   one. Keep it small in tests, or the suite pays for it.
public struct FaultProfile: Sendable, Equatable {

    /// Probability that an outbound notification is silently discarded.
    ///
    /// Models a lost ATT notification. Notifications are unacknowledged at the
    /// protocol level, so a real one that is lost is simply never mentioned
    /// again — which is why a client that waits forever for a reply is a bug
    /// this can find.
    public var notificationDropProbability: Double

    /// Probability that an outbound frame's trailing checksum byte is corrupted.
    ///
    /// Corrupts the *checksum*, not the payload, so the frame stays structurally
    /// well-formed and the only thing that can reject it is a checksum test.
    /// A client that does not verify one will accept the frame and this fault
    /// will look like it does nothing — which is the finding.
    public var checksumCorruptionProbability: Double

    /// Probability that a well-formed request is answered with a Modbus
    /// exception rather than the real reply.
    ///
    /// The code used is ``ModbusExceptionCode/serverDeviceBusy``, the one a
    /// device sends when it is alive and cannot answer right now — the case a
    /// client should retry rather than surface as a protocol failure.
    public var exceptionResponseProbability: Double

    /// Delay inserted before each response. Real time.
    public var responseLatency: Duration

    /// Scenario time, in seconds, at which the link drops itself.
    ///
    /// `nil` means never. The drop is a radio failure, not a hangup —
    /// `.failed(.disconnected(_))`, the same thing `CoreBluetoothCentral`
    /// reports from `didDisconnectPeripheral`.
    public var dropAtSeconds: Double?

    /// ATT payload ceiling to report, so `ModbusChunker` behaviour can be
    /// exercised at a hostile MTU.
    ///
    /// Defaults to **197**, measured on the real Lita (Run 00) — the
    /// usable payload of its negotiated 200-byte ATT MTU. At 197 a 167-register
    /// curve slot takes two FC10 frames, so the default exercises chunking
    /// rather than hiding it.
    public var maximumWriteLength: Int

    /// Nothing goes wrong. The default.
    public static let none = FaultProfile()

    public init(
        notificationDropProbability: Double = 0,
        checksumCorruptionProbability: Double = 0,
        exceptionResponseProbability: Double = 0,
        responseLatency: Duration = .zero,
        dropAtSeconds: Double? = nil,
        maximumWriteLength: Int = 197
    ) {
        self.notificationDropProbability = notificationDropProbability
        self.checksumCorruptionProbability = checksumCorruptionProbability
        self.exceptionResponseProbability = exceptionResponseProbability
        self.responseLatency = responseLatency
        self.dropAtSeconds = dropAtSeconds
        self.maximumWriteLength = maximumWriteLength
    }

    /// True when this profile can never change anything, so the emulator can
    /// skip the machinery entirely and stay bit-identical to a clean run.
    public var isInert: Bool {
        notificationDropProbability <= 0 && checksumCorruptionProbability <= 0
            && exceptionResponseProbability <= 0 && responseLatency == .zero
            && dropAtSeconds == nil
    }
}

/// Applies a ``FaultProfile``, holding the random state.
///
/// Separate from the profile because the profile is a description and this is a
/// running thing with a position in a random sequence. Draws are counted so a
/// test can assert a fault path was actually reached rather than assuming a
/// probability fired.
public struct FaultEngine: Sendable {

    public let profile: FaultProfile
    private var random: SeededRandom

    /// How many frames have been dropped, corrupted, or turned into exceptions.
    public private(set) var dropped = 0
    public private(set) var corrupted = 0
    public private(set) var exceptions = 0

    public init(profile: FaultProfile = .none, seed: UInt64 = 0) {
        self.profile = profile
        self.random = SeededRandom(seed: seed)
    }

    /// Whether this outbound frame should vanish.
    public mutating func shouldDropNotification() -> Bool {
        guard random.chance(profile.notificationDropProbability) else { return false }
        dropped += 1
        return true
    }

    /// Whether this request should be answered `serverDeviceBusy`.
    public mutating func shouldFailWithException() -> Bool {
        guard random.chance(profile.exceptionResponseProbability) else { return false }
        exceptions += 1
        return true
    }

    /// Possibly corrupt a frame's trailing checksum byte.
    ///
    /// Adds one to the last byte rather than randomising it, because a random
    /// byte is the correct one 1 time in 256 and an intermittently-passing
    /// corruption test is worse than none.
    public mutating func corrupting(_ frame: [UInt8]) -> [UInt8] {
        guard !frame.isEmpty, random.chance(profile.checksumCorruptionProbability) else {
            return frame
        }
        corrupted += 1
        var corrupt = frame
        corrupt[corrupt.count - 1] = corrupt[corrupt.count - 1] &+ 1
        return corrupt
    }
}
