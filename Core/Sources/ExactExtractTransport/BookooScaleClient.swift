import ExactExtractCore
import Foundation

/// Talks to a Bookoo Themis / Themis Ultra scale over any ``PeripheralLink``.
///
/// The sibling of ``LitaClient``, and the payoff for the transport seam: the
/// scale speaks nothing like Modbus, yet needs no new transport code — only a
/// ``BLEDeviceProfile`` value and this codec. That is despresso's
/// `abstract_comm` + per-device-driver split, and it is why a one-person
/// third-party app is viable.
///
/// ### Not gated like the machine
///
/// ``SafetyPolicy`` deliberately does not apply here. It exists because the Lita
/// has heated boilers under pressure; a scale has a load cell and a buzzer.
/// Applying the machine's ceremony to `tare` would be cargo-culting a
/// constraint, and confirmation fatigue makes real gates less effective. Two
/// commands are worth care all the same, and are called out on
/// ``BookooCommand``: `calibrate` overwrites the scale's calibration, and
/// `shutdown` turns it off.
///
/// ### Reporting is unsolicited
///
/// Confirmed on hardware: the scale streams `03 0B` at roughly 10 Hz
/// as soon as you subscribe. There is **no enable command** and nothing to poll,
/// so unlike ``LitaSession`` there is no reporting-enable step here.
public actor BookooScaleClient {

    public let link: any PeripheralLink

    private let messages_ = EventBroadcaster<BookooMessage>()
    private var pump: Task<Void, Never>?

    /// The most recent weight report, or `nil` before the first one arrives.
    public private(set) var latest: BookooWeightReport?

    /// When the last report arrived, by our clock.
    public private(set) var lastReportAt: Date?

    /// Frames that failed to decode, most recent last, bounded.
    ///
    /// Surfaced rather than dropped for the same reason the Lita side does it:
    /// on real hardware an unrecognised frame is the first sign the protocol
    /// map is wrong, and a scale whose firmware has moved on should be visible.
    public private(set) var recentDecodeFailures: [[UInt8]] = []
    public static let decodeFailureLimit = 8

    public init(link: any PeripheralLink = CoreBluetoothCentral(profile: .bookooScale)) {
        self.link = link
    }

    /// Every decoded message, in arrival order.
    public func messages() -> AsyncStream<BookooMessage> {
        messages_.stream()
    }

    /// Subscribe to the notification stream. Call before ``connect()`` so the
    /// first frame is not missed — the scale starts talking immediately.
    public func start() async {
        guard pump == nil else { return }
        // The scale has a single notify characteristic, so `replies()` is
        // everything it says — but going through the reply channel rather than
        // the raw stream keeps this correct if that ever stops being true.
        let stream = await link.replies()
        pump = Task { [weak self] in
            for await frame in stream {
                await self?.ingest(frame)
            }
        }
    }

    public func stop() async {
        pump?.cancel()
        pump = nil
        messages_.finish()
    }

    public func connect() async throws {
        try await link.connect()
    }

    public func disconnect() async {
        await link.disconnect()
    }

    /// Send a command frame.
    ///
    /// Fire-and-forget by design. There is no acknowledgement *characteristic*
    /// — `FF12` advertises notify and has never used it across three runs — and
    /// for almost every command there is no reply at all: a `tare` is confirmed
    /// by the next weight report reading zero, which is the report-driven
    /// principle applied here too. We do not mark the scale tared because we
    /// asked it to be.
    ///
    /// - Note: ``BookooCommand/setDoseWeight(grams:)`` is the one exception.
    ///   It draws a `03 0F` powder frame on the *same* notify characteristic,
    ///   echoing the value applied — a distinct message type, not an ack. That
    ///   arrives through ``messages()`` like anything else; ``ScaleDoseTracker``
    ///   is what correlates it.
    public func send(_ command: BookooCommand) async throws {
        try await link.write(command.frame)
    }

    private func ingest(_ frame: [UInt8]) {
        do {
            let message = try BookooDecoder.decode(frame)
            if case .weight(let report) = message {
                latest = report
                lastReportAt = Date()
            }
            messages_.publish(message)
        } catch {
            recentDecodeFailures.append(frame)
            let overflow = recentDecodeFailures.count - Self.decodeFailureLimit
            if overflow > 0 { recentDecodeFailures.removeFirst(overflow) }
        }
    }
}
