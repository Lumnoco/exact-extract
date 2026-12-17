import Foundation
import Testing

@testable import ExactExtractCore
@testable import ExactExtractTransport

/// . The journal exists so that a hardware session produces evidence
/// rather than a bare `timedOut`, so these pin the two properties that matter:
/// it records the things that used to vanish, and it cannot grow without bound
/// on a phone left connected for hours.
@Suite("Frame journal")
struct FrameJournalTests {

    @Test("A discarded frame is recorded with its outcome and its error text")
    func recordsDiscards() async {
        let journal = FrameJournal()
        await journal.record(
            [0x01, 0x03, 0x00], characteristic: "reply", outcome: .crcFailed,
            detail: "crcMismatch(expected: 1, actual: 2)")

        let entries = await journal.all
        #expect(entries.count == 1)
        #expect(entries[0].outcome == .crcFailed)
        #expect(entries[0].hex == "010300")
        #expect(entries[0].detail?.contains("crcMismatch") == true)
    }

    /// The distinction this pins is the whole point: before the logging work an
    /// unsolicited telemetry report and a corrupt frame were both simply
    /// absent, and "the machine is chatting normally" was indistinguishable
    /// from "the machine is talking and we cannot read it".
    @Test("Normal traffic and failures are distinguishable after the fact")
    func distinguishesTrafficFromFailure() async {
        let journal = FrameJournal()
        await journal.record([0x01], characteristic: "reply", outcome: .unsolicited)
        await journal.record([0x02], characteristic: "reply", outcome: .unsolicited)
        await journal.record([0x03], characteristic: "reply", outcome: .parseFailed)

        #expect(await journal.count(of: .unsolicited) == 2)
        #expect(await journal.count(of: .parseFailed) == 1)
        #expect(await journal.count(of: .crcFailed) == 0)
    }

    @Test("The ring evicts oldest-first and never exceeds its capacity")
    func ringEvicts() async {
        let journal = FrameJournal(capacity: 3)
        for byte: UInt8 in 1...5 {
            await journal.record([byte], characteristic: "reply", outcome: .unsolicited)
        }

        let entries = await journal.all
        #expect(entries.count == 3)
        #expect(entries.map(\.bytes) == [[3], [4], [5]])
        #expect(await journal.evictionCount > 0)
    }

    /// An export that silently omits half a session is worse than no export,
    /// because the reader draws conclusions from the gap.
    @Test("An export that lost entries says so")
    func exportAdmitsEviction() async {
        let journal = FrameJournal(capacity: 2)
        for byte: UInt8 in 1...4 {
            await journal.record([byte], characteristic: "reply", outcome: .unsolicited)
        }

        let text = await journal.export()
        #expect(text.contains("WARNING"))
        #expect(text.contains("evicted"))

        let clean = FrameJournal(capacity: 10)
        await clean.record([0x01], characteristic: "reply", outcome: .unsolicited)
        #expect(await clean.export().contains("WARNING") == false)
    }

    @Test("Capacity is never zero, however it is asked for")
    func capacityFloor() async {
        let journal = FrameJournal(capacity: 0)
        await journal.record([0x01], characteristic: "reply", outcome: .unsolicited)
        #expect(await journal.all.count == 1)
    }

    /// The journal has to be recording on *both* sides before the first frame
    /// crosses, or the frames worth having on first contact are the ones it
    /// misses. `attach` is `async` for exactly this reason — an earlier
    /// `didSet` that spawned a `Task` returned before the client knew.
    @Test("Attaching a journal reaches the client before attach returns")
    func attachIsSynchronousEnough() async throws {
        let machine = SimulatedLitaPeripheral()
        let session = LitaSession(link: machine)
        let journal = FrameJournal()

        await session.attach(journal: journal)
        try await session.connect()
        _ = try? await session.client.readRegisters(
            address: LitaRegister.telemetryBlock,
            quantity: LitaRegister.telemetryBlockCount)
        await session.stop()

        // The write is recorded by the client, not the session, so a non-empty
        // outbound count proves the client got the journal.
        #expect(await journal.count(of: .outbound) >= 1)
    }

    // MARK: Classification

    /// The buckets are chosen for what they point at during a hardware
    /// session: CRC blames the radio or framing, a short frame blames
    /// fragmentation, and the rest is our decoder disagreeing with
    /// the machine.
    @Test("Decoder errors map to the bucket that points at their cause")
    func classifiesErrors() {
        #expect(
            LitaClient.outcome(for: ModbusError.crcMismatch(expected: 1, actual: 2)) == .crcFailed)
        #expect(
            LitaClient.outcome(for: ModbusError.frameTooShort(minimum: 5, actual: 2)) == .shortRead)
        #expect(
            LitaClient.outcome(for: ModbusError.byteCountMismatch(declared: 4, actual: 2))
                == .shortRead)
        #expect(
            LitaClient.outcome(for: ModbusError.unexpectedFunctionCode(expected: 3, actual: 6))
                == .parseFailed)
        #expect(LitaClient.outcome(for: LinkError.timedOut) == .parseFailed)
    }
}

// MARK: - On disk

@Suite("Frame journal on disk")
struct FrameJournalFileTests {

    /// A fresh directory per test; removed only after every assertion.
    private func directory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("journal-\(UUID().uuidString)")
    }

    @Test("Every entry reaches the file, with millisecond timestamps")
    func entriesReachTheFile() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try FrameJournalFile(directory: dir)
        let journal = FrameJournal(capacity: 2, sink: file.sink)
        for byte: UInt8 in [1, 2, 3] {
            await journal.record([byte], characteristic: "write", outcome: .outbound)
        }
        file.flush()
        let text = try String(contentsOf: file.url, encoding: .utf8)
        // The ring kept two; the file kept all three.
        for hex in ["  01", "  02", "  03"] { #expect(text.contains("write" + hex)) }
        #expect(await journal.all.count == 2)
        #expect(text.range(of: #"T\d\d:\d\d:\d\d\.\d{3}Z  outbound"#, options: .regularExpression) != nil)
    }

    @Test("Only the newest files are kept")
    func oldFilesArePruned() throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        for minute in 0..<4 {
            _ = try FrameJournalFile(
                directory: dir, keep: 2, now: start.addingTimeInterval(Double(minute) * 60))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names.count == 2)
        #expect(names.last?.contains("T") == true)
    }

    @Test("The default window is long enough for a bench session")
    func defaultCapacityIsMinutesNotSeconds() {
        // ~8 entries a second while polling: 600 was ~80 s.
        #expect(FrameJournal.defaultCapacity >= 8 * 60 * 30)
    }
}
