import Foundation

/// The frame journal on disk: one file per app session.
///
/// The in-memory journal is a window, and a bench event had to be exported
/// from the iPad by hand before it scrolled out. This keeps the whole session,
/// line by line as ``FrameJournal`` formats it, where `tools/pull-journals.sh`
/// can copy it off the device with `devicectl`: no AirDrop, no race.
///
/// Writes go through one serial queue, so the journal's actor never waits on
/// the disk. Files are named by start time, so a name sort is a time sort, and
/// only the newest ``keep`` are kept.
public final class FrameJournalFile: @unchecked Sendable {

    public let url: URL
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "com.lumnoco.exactextract.journal-file")

    public init(directory: URL, keep: Int = 30, now: Date = Date()) throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US_POSIX")
        name.timeZone = TimeZone(identifier: "UTC")
        name.dateFormat = "yyyy-MM-dd'T'HHmmss.SSS'Z'"
        url = directory.appendingPathComponent("frame-journal-\(name.string(from: now)).txt")
        let header = "# Exact Extract frame journal, on disk\n"
            + "# started \(ISO8601DateFormatter().string(from: now))\n\n"
        guard files.createFile(atPath: url.path, contents: Data(header.utf8)) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        Self.prune(directory, keep: max(1, keep))
    }

    deinit { try? handle.close() }

    /// Append one line. Returns at once; the write happens on the queue.
    public func append(_ line: String) {
        queue.async { [handle] in
            try? handle.write(contentsOf: Data((line + "\n").utf8))
        }
    }

    /// For ``FrameJournal/init(capacity:sink:)``. Holds this file open for as
    /// long as the journal holds the sink.
    public var sink: FrameJournal.Sink {
        { [self] line in self.append(line) }
    }

    /// Wait for every queued line to reach the file.
    public func flush() {
        queue.sync { [handle] in try? handle.synchronize() }
    }

    static func prune(_ directory: URL, keep: Int) {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: directory.path) else { return }
        let journals = names.filter { $0.hasPrefix("frame-journal-") && $0.hasSuffix(".txt") }.sorted()
        for name in journals.dropLast(keep) {
            try? files.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
