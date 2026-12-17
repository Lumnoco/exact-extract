import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private func run(at offset: TimeInterval, manual: Bool) -> RecordedShot {
    let sample = ShotSample(
        time: 1, pressure: 7.5, flow: 0, weight: 0, brewTemperature: 93,
        registers: [UInt16](repeating: 0, count: 22))
    return RecordedShot(
        startedAt: t0.addingTimeInterval(offset), endedAt: t0.addingTimeInterval(offset + 3),
        flags: .litaLA, samples: [sample], isManualRun: manual)
}

/// . A run started at the machine's M button is filed, but tagged, and
/// the history list leaves it out unless it is asked for.
@Suite("M-button runs in the store")
struct ManualRunStoreTests {

    @Test("An M run is filed with its tag, and reads back with it")
    func roundTrip() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(run(at: 0, manual: true))
        let ordinary = try await store.save(run(at: 10, manual: false))

        #expect(try await store.shot(id: id)?.isManualRun == true)
        #expect(try await store.shot(id: ordinary)?.isManualRun == false)
        #expect(try await store.shotCount() == 2, "an M run is filed, not dropped")
    }

    @Test("The history list leaves M runs out unless asked, and then says which they are")
    func listing() async throws {
        let store = try ShotStore(.memory)
        _ = try await store.save(run(at: 0, manual: true))
        let shot = try await store.save(run(at: 10, manual: false))
        _ = try await store.save(run(at: 20, manual: true))

        #expect(try await store.summaries().map(\.id) == [shot])
        let everything = try await store.summaries(includeManualRuns: true)
        #expect(everything.count == 3)
        #expect(everything.map(\.isManualRun) == [true, false, true])
    }

    /// The column is new in schema 12. A shot filed by the build before it was
    /// filed as a shot, whatever started it, and still is.
    @Test("A database from before the tag reads every shot as an ordinary one")
    func migrates() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let id = try await {
            let store = try ShotStore(.file(url))
            return try await store.save(run(at: 0, manual: false))
        }()
        try SchemaFixture.windBack(url, to: 11)

        let store = try ShotStore(.file(url))
        #expect(try await store.shot(id: id)?.isManualRun == false)
        #expect(try await store.summaries().map(\.id) == [id])
    }

    @Test("The tag survives an export and an import, and an old export reads as a shot")
    func export() throws {
        let tagged = try ShotExport.decodeJSON(ShotExport.json(run(at: 0, manual: true)))
        #expect(tagged.isManualRun)

        let ordinary = try ShotExport.json(run(at: 0, manual: false))
        #expect(!(String(decoding: ordinary, as: UTF8.self).contains("is_manual_run")))
        #expect(try !ShotExport.decodeJSON(ordinary).isManualRun)

        #expect(ShotExport.csv(run(at: 0, manual: true)).contains("# manual_run,true"))
        #expect(!ShotExport.csv(run(at: 0, manual: false)).contains("manual_run"))
    }
}
