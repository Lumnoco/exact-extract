import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

/// a shot keeps the machine's settings blocks and firmware release as
/// last read before it, raw, each with its read time.
@Suite("Machine configuration per shot")
struct MachineConfigurationStoreTests {

    private static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    /// Distinct, recognisable words, so a swapped column cannot pass.
    private static let configuration = MachineConfiguration(
        mainBlock: (0..<42).map { UInt16($0 + 1) },
        mainBlockReadAt: t0.addingTimeInterval(-60),
        settingsBlock: (0..<64).map { UInt16(1000 + $0) },
        settingsBlockReadAt: t0.addingTimeInterval(-59),
        firmwareVersion: 215,
        firmwareVersionReadAt: t0.addingTimeInterval(-58))

    private static func shot(_ configuration: MachineConfiguration?) -> RecordedShot {
        RecordedShot(
            startedAt: t0, endedAt: t0.addingTimeInterval(30),
            flags: .litaLA, machineConfiguration: configuration, samples: [])
    }

    @Test("Each part and its read time round-trip through the store")
    func roundTrip() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(Self.shot(Self.configuration))
        #expect(try await store.shot(id: id)?.machineConfiguration == Self.configuration)
    }

    @Test("A shot with nothing read stores none, and a partial read stays partial")
    func absentAndPartial() async throws {
        let store = try ShotStore(.memory)
        let none = try await store.save(Self.shot(nil))
        #expect(try await store.shot(id: none)?.machineConfiguration == nil)

        // The release answered and neither block did, e.g. a drop mid-read.
        let firmwareOnly = MachineConfiguration(
            firmwareVersion: 215, firmwareVersionReadAt: Self.t0)
        let partial = try await store.save(Self.shot(firmwareOnly))
        #expect(try await store.shot(id: partial)?.machineConfiguration == firmwareOnly)
    }

    @Test("A v10 database migrates with no configuration on its shots")
    func migration() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let oldID = try await {
            let store = try ShotStore(.file(url))
            return try await store.save(Self.shot(nil))
        }()
        try SchemaFixture.windBack(url, to: 10)

        let store = try ShotStore(.file(url))
        #expect(try await store.shot(id: oldID)?.machineConfiguration == nil)
        // The new columns work on the migrated file.
        let fresh = try await store.save(Self.shot(Self.configuration))
        #expect(try await store.shot(id: fresh)?.machineConfiguration == Self.configuration)
    }

    @Test("A note or rating edit leaves the configuration alone")
    func updatesLeaveItAlone() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(Self.shot(Self.configuration))
        try await store.setNote("sour", for: id)
        try await store.setRating(ShotRating(overall: 3), for: id)
        #expect(try await store.shot(id: id)?.machineConfiguration == Self.configuration)
    }

    @Test("The JSON export carries the configuration, and reads it back")
    func export() throws {
        let data = try ShotExport.json(Self.shot(Self.configuration))
        #expect(String(decoding: data, as: UTF8.self).contains("\"machine_configuration\""))
        #expect(try ShotExport.decodeJSON(data).machineConfiguration == Self.configuration)

        let bare = try ShotExport.json(Self.shot(nil))
        #expect(!String(decoding: bare, as: UTF8.self).contains("machine_configuration"))
        #expect(try ShotExport.decodeJSON(bare).machineConfiguration == nil)
    }
}
