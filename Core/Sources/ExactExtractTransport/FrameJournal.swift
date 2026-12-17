import Foundation
import OSLog

/// A bounded record of every frame that crossed the link, and what we made of it.
///
/// ## Why this exists
///
/// Before this, `LitaClient`'s reply loop ended in `catch { continue }` and
/// `LitaSession.handle(frame:)` only recorded a frame that failed *both* its
/// checks. So a bad CRC, a truncated frame, a frame split across two
/// notifications, and a perfectly valid frame of an unexpected shape were all
/// indistinguishable from silence — and the caller's only symptom was
/// `LinkError.timedOut`.
///
/// On first contact with a machine whose protocol we inferred from the official
/// app, "it timed out" is the least informative answer available, and it was the
/// only one the transport could give. `BLEProbe` already had a proper frame
/// recorder, but the probe is a macOS binary and the phone is what stands next
/// to the machine.
///
/// ## What it is not
///
/// It changes nothing about what goes on the wire, and nothing about which frame
/// satisfies a request. Recording is a side effect; the control flow above it is
/// untouched. A journal that altered matching behaviour would be a worse
/// instrument than none, because the bug it was meant to observe would move.
///
/// ## Bounds
///
/// A shot is 25–40 s at 2–5 Hz plus command traffic, so a few hundred entries
/// covers one comfortably. The ring evicts oldest-first and never grows, because
/// this runs on a phone that may be left connected for hours.
public actor FrameJournal {

    /// What the transport concluded about one frame.
    ///
    /// The distinctions matter for different reasons, so they are not collapsed:
    /// `crcFailed` points at the radio or at framing, `registerCountMismatch`
    /// points at reply correlation, `unsolicited` is normal traffic
    /// that must not be read as an error, and `parseFailed` is the bucket that
    /// says our decoder and the machine disagree — which is the one worth
    /// waking up for.
    public enum Outcome: String, Sendable, Hashable, CaseIterable {
        /// Sent by us.
        case outbound
        /// Parsed, and it answered the request that was outstanding.
        case matchedRequest
        /// Parsed and valid, but nothing was waiting for it. Telemetry reports
        /// and FF55 heartbeats live here; this is the normal steady state.
        case unsolicited
        /// Failed the CRC check.
        case crcFailed
        /// Ended before its own declared length.
        case shortRead
        /// Right function code, wrong register count — see the reply-correlation fix.
        case registerCountMismatch
        /// Decoded far enough to fail somewhere else.
        case parseFailed
        /// A Modbus exception response. An answer, not a failure of ours.
        case exceptionResponse
    }

    public struct Entry: Sendable, Hashable {
        public let timestamp: Date
        /// Which characteristic it arrived on, or was written to. The Lita
        /// notifies on two and only one answers Modbus, so a frame
        /// without its source is half a clue.
        public let characteristic: String
        public let bytes: [UInt8]
        public let outcome: Outcome
        /// The error text, when there was one. Free-form on purpose: this is
        /// for a human reading an export, not for branching on.
        public let detail: String?

        public init(
            timestamp: Date,
            characteristic: String,
            bytes: [UInt8],
            outcome: Outcome,
            detail: String? = nil
        ) {
            self.timestamp = timestamp
            self.characteristic = characteristic
            self.bytes = bytes
            self.outcome = outcome
            self.detail = detail
        }

        public var hex: String {
            bytes.map { String(format: "%02X", $0) }.joined()
        }
    }

    /// Entries retained in memory.
    ///
    /// 600 was two shots' worth when the machine pushed its reports. Once the
    /// app had to poll, two reads and two replies every 500 ms, it
    /// was ~80 s, and a bench event had to be exported before it scrolled out
    ///. 20,000 is ~40 minutes at that rate, about 2 MB. The whole
    /// session goes to disk as well when a ``Sink`` is attached.
    public static let defaultCapacity = 20_000

    /// Receives every entry as the line ``export(now:)`` would print for it.
    public typealias Sink = @Sendable (String) -> Void

    private let capacity: Int
    private let sink: Sink?
    /// Milliseconds, not seconds: two presses "in the same second"
    /// are exactly what a bench log has to be able to order.
    private let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private var entries: [Entry] = []
    private var evicted = 0
    private let log = Logger(subsystem: ExactExtractLog.subsystem, category: "journal")

    public init(capacity: Int = FrameJournal.defaultCapacity, sink: Sink? = nil) {
        self.capacity = max(1, capacity)
        self.sink = sink
        entries.reserveCapacity(self.capacity)
    }

    public func record(
        _ bytes: [UInt8],
        characteristic: String,
        outcome: Outcome,
        detail: String? = nil,
        at timestamp: Date = Date()
    ) {
        let entry = Entry(
            timestamp: timestamp, characteristic: characteristic, bytes: bytes,
            outcome: outcome, detail: detail)
        entries.append(entry)
        sink?(line(for: entry))
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
            evicted += 1
        }

        // Anything that is not ordinary traffic goes to the system log too, so
        // it is visible in Console.app during a hardware session without
        // exporting anything.
        switch outcome {
        case .outbound, .matchedRequest, .unsolicited:
            log.debug("\(entry.outcome.rawValue, privacy: .public) \(entry.hex, privacy: .public)")
        case .crcFailed, .shortRead, .registerCountMismatch, .parseFailed, .exceptionResponse:
            log.warning(
                """
                \(entry.outcome.rawValue, privacy: .public) on \
                \(entry.characteristic, privacy: .public): \
                \(entry.hex, privacy: .public) \
                \(entry.detail ?? "", privacy: .public)
                """)
        }
    }

    public var all: [Entry] { entries }

    /// How many entries fell off the back. Non-zero means the export is a
    /// window, not the whole session — which the export says out loud.
    public var evictionCount: Int { evicted }

    public func count(of outcome: Outcome) -> Int {
        entries.filter { $0.outcome == outcome }.count
    }

    public func clear() {
        entries.removeAll(keepingCapacity: true)
        evicted = 0
    }

    /// A plain-text dump, newest last, for handing to a human or attaching to a
    /// findings document.
    ///
    /// Deliberately not JSON: the reader of this is someone standing next to a
    /// machine trying to work out why a read timed out, and hex plus an outcome
    /// per line is what that person needs.
    public func export(now: Date = Date()) -> String {
        var lines: [String] = [
            "# Exact Extract frame journal",
            "# exported \(stamp.string(from: now))",
            "# \(entries.count) entries retained, \(evicted) evicted",
        ]
        if evicted > 0 {
            lines.append("# WARNING: entries were evicted — this is a window, not the whole session")
        }
        for outcome in Outcome.allCases where count(of: outcome) > 0 {
            lines.append("#   \(outcome.rawValue): \(count(of: outcome))")
        }
        lines.append("")
        lines.append(contentsOf: entries.map(line(for:)))
        return lines.joined(separator: "\n")
    }

    /// One entry as a line: time, outcome, characteristic, hex, detail.
    private func line(for entry: Entry) -> String {
        var line = "\(stamp.string(from: entry.timestamp))  "
        line += entry.outcome.rawValue.padding(toLength: 22, withPad: " ", startingAt: 0)
        line += "  \(entry.characteristic)  \(entry.hex)"
        if let detail = entry.detail, !detail.isEmpty { line += "  — \(detail)" }
        return line
    }
}

/// One place for the logging subsystem string, so categories cannot drift apart.
public enum ExactExtractLog {
    public static let subsystem = "com.lumnoco.exactextract"

    public static let link = Logger(subsystem: subsystem, category: "link")
    public static let client = Logger(subsystem: subsystem, category: "client")
    public static let session = Logger(subsystem: subsystem, category: "session")
    public static let queue = Logger(subsystem: subsystem, category: "queue")
    public static let safety = Logger(subsystem: subsystem, category: "safety")
}
