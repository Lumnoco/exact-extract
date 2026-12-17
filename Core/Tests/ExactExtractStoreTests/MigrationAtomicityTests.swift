import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

/// . An upgrade that stops partway must leave a store the next launch
/// can open. A step that throws stands in for the app being killed: either
/// way the step's transaction never commits, and what matters is whether the
/// version on disk still agrees with the columns on disk.
@Suite("Migration atomicity")
struct MigrationAtomicityTests {

    @Test("An upgrade interrupted after some steps reopens and finishes")
    func interruptedUpgradeReopens() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let id = try await {
            let store = try ShotStore(.file(url))
            let sample = ShotSample(
                time: 1, pressure: 9, flow: 2, weight: 1, brewTemperature: 93,
                registers: [UInt16](repeating: 0, count: 22))
            return try await store.save(
                RecordedShot(
                    startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    endedAt: Date(timeIntervalSince1970: 1_700_000_030),
                    flags: .litaLA, samples: [sample]))
        }()
        try SchemaFixture.windBack(url, to: 10)

        // Make the v12 step fail: its column is already there. The v11 step
        // before it succeeds, so this is an upgrade that stopped between steps.
        do {
            let raw = try SQLiteDatabase(.file(url))
            defer { raw.close() }
            try raw.execute("ALTER TABLE shot ADD COLUMN is_manual_run INTEGER NOT NULL DEFAULT 0")
        }
        #expect(throws: (any Error).self) { try ShotStore(.file(url)) }

        // Whatever committed must be recorded as committed: the version on
        // disk is the last step that completed, not the one the run began at.
        let version = try {
            let raw = try SQLiteDatabase(.file(url))
            defer { raw.close() }
            let version = try raw.withStatement("PRAGMA user_version") { statement in
                _ = try statement.step()
                return Int32(statement.int64(0))
            }
            try raw.execute("ALTER TABLE shot DROP COLUMN is_manual_run")
            return version
        }()
        #expect(version == 11, "the v11 step committed, so the store must say 11")

        // The next launch picks up where the last one stopped.
        let store = try ShotStore(.file(url))
        #expect(try await store.shot(id: id) != nil)
    }
}
