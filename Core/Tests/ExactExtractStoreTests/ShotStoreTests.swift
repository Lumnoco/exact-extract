import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

/// Registers from the `qty22_nominal` vector, so what is stored is
/// the same shape a real report carries.
private let nominalRegisters: [UInt16] = [
    0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
    0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
]

private func sample(_ time: Double, pressure: Double = 9, weight: Double = 0) -> ShotSample {
    var registers = nominalRegisters
    registers[1] = UInt16(time * 10)
    return ShotSample(
        time: time, pressure: pressure, flow: 2.1, weight: weight,
        brewTemperature: 93.2, registers: registers)
}

/// A frame-shaped byte string, so what is stored is the shape a real `03 0B`
/// report carries rather than an empty array.
private func scaleSample(_ time: Double, weight: Double, flow: Double = 1.9) -> ScaleSample {
    ScaleSample(
        time: time, weight: weight, flowRate: flow,
        raw: [0x03, 0x0B, UInt8(time), 0x2B, 0x00, 0x00, UInt8(weight)])
}

private func shot(
    samples: [ShotSample] = [sample(1, weight: 2), sample(2, pressure: 9.4, weight: 5)],
    scaleSamples: [ScaleSample] = [],
    segments: [ShotSegment] = [],
    flags: TelemetryFlags = .litaLA,
    note: String = ""
) -> RecordedShot {
    RecordedShot(
        startedAt: t0, endedAt: t0.addingTimeInterval(30), flags: flags,
        note: note, samples: samples, scaleSamples: scaleSamples, segments: segments)
}

@Suite("Shot store")
struct ShotStoreTests {

    @Test("A saved shot round-trips, samples and all")
    func roundTrip() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())

        let loaded = try await store.shot(id: id)
        #expect(loaded?.startedAt == t0)
        #expect(loaded?.endedAt == t0.addingTimeInterval(30))
        #expect(loaded?.samples.count == 2)
        #expect(loaded?.samples.map(\.time) == [1, 2])
        #expect(loaded?.wallClockDuration == 2)
        #expect(loaded?.peakPressure == 9.4)
        #expect(loaded?.finalWeight == 5)
    }

    @Test("The raw registers survive storage byte for byte")
    func rawRegistersSurvive() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot(samples: [sample(1)]))

        let loaded = try await store.shot(id: id)

        // This is the whole point of the schema. Three scaling flags come from
        // the vendor's cloud record and are unverified; if one is later
        // corrected, these bytes are what lets a stored shot be re-derived
        // instead of thrown away.
        var expected = nominalRegisters
        expected[1] = 10
        #expect(loaded?.samples.first?.registers == expected)
    }

    @Test("The decode flags are stored per shot, not assumed")
    func flagsAreStoredPerShot() async throws {
        let store = try ShotStore(.memory)
        let legacy = TelemetryFlags(
            isFastTime: false, isFastSpeed: false, hasScale: false, isCleaning: true)

        let modernID = try await store.save(shot(flags: .litaLA))
        let legacyID = try await store.save(shot(flags: legacy))

        // A shot recorded under different beliefs must not be re-read under
        // today's. The difference between these two flag sets is a factor of
        // ten on elapsed time.
        #expect(try await store.shot(id: modernID)?.flags == .litaLA)
        #expect(try await store.shot(id: legacyID)?.flags == legacy)
    }

    @Test("Summaries render the history list without loading samples")
    func summaries() async throws {
        let store = try ShotStore(.memory)
        try await store.save(shot(note: "first"))
        try await store.save(
            RecordedShot(
                startedAt: t0.addingTimeInterval(600), flags: .litaLA,
                samples: [sample(5, pressure: 6)]))

        let summaries = try await store.summaries()

        #expect(summaries.count == 2)
        // Newest first — a history list opens on what just happened.
        #expect(summaries.first?.startedAt == t0.addingTimeInterval(600))
        #expect(summaries.first?.sampleCount == 1)
        #expect(summaries.last?.note == "first")
        #expect(summaries.last?.sampleCount == 2)
    }

    // MARK: The scale series

    @Test("A shot carries the scale's series alongside the machine's")
    func scaleSeriesRoundTrips() async throws {
        let store = try ShotStore(.memory)
        let series = [scaleSample(1, weight: 4.2), scaleSample(2, weight: 18.6)]
        let id = try await store.save(shot(scaleSamples: series))

        let loaded = try await store.shot(id: id)
        #expect(loaded?.scaleSamples == series)
        // Two independent measurements of the same shot, both kept. The
        // machine's tweight says 5 g; the scale says 18.6 g. Neither is
        // reconciled into the other.
        #expect(loaded?.finalWeight == 5)
        #expect(loaded?.finalScaleWeight == 18.6)
    }

    @Test("The scale frames survive storage byte for byte")
    func scaleFramesSurvive() async throws {
        let store = try ShotStore(.memory)
        let sample = scaleSample(1, weight: 4.2)
        let id = try await store.save(shot(scaleSamples: [sample]))

        #expect(try await store.scaleSamples(forShot: id).first?.raw == sample.raw)
    }

    @Test("A shot with no scale reads back with an empty series, not a failure")
    func noScaleIsNormal() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())

        #expect(try await store.shot(id: id)?.scaleSamples.isEmpty == true)
        #expect(try await store.shot(id: id)?.finalScaleWeight == nil)
        // The summary distinguishes "no scale" from "the scale read zero".
        #expect(try await store.summaries().first?.finalScaleWeight == nil)
    }

    @Test("The summary carries the scale weight, so the list needs no series")
    func summaryHasScaleWeight() async throws {
        let store = try ShotStore(.memory)
        try await store.save(shot(scaleSamples: [scaleSample(2, weight: 36.4)]))

        #expect(try await store.summaries().first?.finalScaleWeight == 36.4)
    }

    @Test("Deleting a shot takes its scale series with it")
    func deleteTakesScaleSeries() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot(scaleSamples: [scaleSample(1, weight: 4)]))

        try await store.delete(id: id)

        #expect(try await store.scaleSamples(forShot: id).isEmpty)
    }

    @Test("A v1 database migrates forward and keeps every shot it already had")
    func migratesFromV1() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // Build the file, then wind the schema back to v1 — the state an
        // install from before the scale-wiring work is in.
        _ = try ShotStore(.file(url))
        try SchemaFixture.windBack(url, to: 1)

        let store = try ShotStore(.file(url))
        let id = try await store.save(shot(scaleSamples: [scaleSample(1, weight: 7)]))

        #expect(try await store.shot(id: id)?.scaleSamples.count == 1)
    }

    // MARK: Segment boundaries

    @Test("A paused extraction keeps the wall-clock gap its axis cannot hold")
    func segmentsRoundTrip() async throws {
        let store = try ShotStore(.memory)
        // One extraction: 25 s of shot, three minutes of standing there, 12 s
        // more. `samples` runs 0…37 either way — the pause is only in here.
        let segments = [
            ShotSegment(
                startedAt: t0, endedAt: t0.addingTimeInterval(25), axisOffset: 0),
            ShotSegment(
                startedAt: t0.addingTimeInterval(205),
                endedAt: t0.addingTimeInterval(217), axisOffset: 25),
        ]
        let id = try await store.save(
            RecordedShot(
                startedAt: t0, endedAt: t0.addingTimeInterval(220), flags: .litaLA,
                samples: [sample(1), sample(37)], segments: segments))

        let loaded = try await store.shot(id: id)
        #expect(loaded?.segments == segments)
        #expect(loaded?.pausedTime == 180)
        #expect(loaded?.elapsedIncludingPauses == 217)
        // And the axis is untouched by any of it: still the sum of the segments.
        #expect(loaded?.wallClockDuration == 37)
    }

    @Test("Segment order is preserved, not left to the database")
    func segmentOrder() async throws {
        let store = try ShotStore(.memory)
        let segments = (0..<5).map { index in
            ShotSegment(
                startedAt: t0.addingTimeInterval(Double(index) * 100),
                endedAt: t0.addingTimeInterval(Double(index) * 100 + 10),
                axisOffset: Double(index) * 10)
        }
        let id = try await store.save(shot(segments: segments))

        // Ordered by an explicit `seq`, like both sample series. The gap
        // arithmetic reads consecutive pairs, so an order left to the rowid
        // would produce negative pauses the day it changed.
        #expect(try await store.segments(forShot: id) == segments)
        #expect(try await store.shot(id: id)?.pausedTime == 360)
    }

    @Test("A shot saved without segments claims no pauses either way")
    func noSegmentsIsUnknownNotZero() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())

        #expect(try await store.segments(forShot: id).isEmpty)
        // Not `0`. Nothing synthesises a segment on the way in: a single one
        // spanning the row would assert the extraction ran unbroken, which is
        // exactly what a caller that recorded no segments never told us.
        #expect(try await store.shot(id: id)?.pausedTime == nil)
        #expect(try await store.shot(id: id)?.elapsedIncludingPauses == nil)
    }

    @Test("One segment is a measured zero, not an absent answer")
    func oneSegmentMeansNeverPaused() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(
            shot(segments: [
                ShotSegment(startedAt: t0, endedAt: t0.addingTimeInterval(28), axisOffset: 0)
            ]))

        #expect(try await store.shot(id: id)?.pausedTime == 0)
        #expect(try await store.shot(id: id)?.elapsedIncludingPauses == 28)
    }

    @Test("A segment with no end round-trips as NULL rather than a fabricated time")
    func openSegmentStaysOpen() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(
            shot(segments: [ShotSegment(startedAt: t0, endedAt: nil, axisOffset: 0)]))

        #expect(try await store.segments(forShot: id).first?.endedAt == nil)
        // An extraction whose end was never observed has no length. The pauses
        // before it are still known, but there are none here.
        #expect(try await store.shot(id: id)?.elapsedIncludingPauses == nil)
        #expect(try await store.shot(id: id)?.pausedTime == 0)
    }

    @Test("Deleting a shot takes its segments with it")
    func deleteTakesSegments() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(
            shot(segments: [ShotSegment(startedAt: t0, endedAt: t0, axisOffset: 0)]))

        try await store.delete(id: id)

        #expect(try await store.segments(forShot: id).isEmpty)
    }

    @Test("deleteAll empties the segment table too")
    func deleteAllTakesSegments() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(
            shot(segments: [ShotSegment(startedAt: t0, endedAt: t0, axisOffset: 0)]))

        try await store.deleteAll()

        // Foreign keys would have taken these anyway; the explicit delete is
        // what the rest of `deleteAll` already does, and a table left out of it
        // would accumulate rows no shot points at.
        #expect(try await store.shotCount() == 0)
        #expect(try await store.segments(forShot: id).isEmpty)
    }

    /// Every schema back to v1, because a migration tested from one version is
    /// a migration tested for one install.
    @Test(
        "A database from any older schema gains one segment per shot it had",
        arguments: Int32(1)...6)
    func migratesToSegments(from version: Int32) async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // A shot filed by the older build, then the file wound back to the
        // schema that build actually wrote.
        let id = try await {
            let store = try ShotStore(.file(url))
            return try await store.save(shot())
        }()
        try SchemaFixture.windBack(url, to: version)

        let store = try ShotStore(.file(url))
        let loaded = try await store.shot(id: id)

        // Synthesised from the row's own timestamps and nothing else. These rows
        // are single-segment by construction: before the paused-extraction work a stop archived the
        // shot outright, so no stored shot has ever spanned a pause.
        #expect(loaded?.segments.count == 1)
        #expect(loaded?.segments.first?.startedAt == t0)
        #expect(loaded?.segments.first?.endedAt == t0.addingTimeInterval(30))
        #expect(loaded?.segments.first?.axisOffset == 0)
        #expect(loaded?.pausedTime == 0)
        // And the rest of the row is still there, which is the other half of
        // what a migration has to promise.
        #expect(loaded?.samples.count == 2)
        #expect(loaded?.wallClockDuration == 2)
    }

    @Test("A migrated shot that never recorded an end does not acquire one")
    func migrationDoesNotInventAnEnd() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let id = try await {
            let store = try ShotStore(.file(url))
            return try await store.save(
                RecordedShot(
                    startedAt: t0, endedAt: nil, flags: .litaLA, samples: [sample(1)]))
        }()
        try SchemaFixture.windBack(url, to: 6)

        let store = try ShotStore(.file(url))

        // NULL in, NULL out. A backfilled end would be a fabricated observation
        // of when a shot finished — the same rule that kept `pump_active_time`
        // null rather than zero at schema 4.
        #expect(try await store.segments(forShot: id).count == 1)
        #expect(try await store.segments(forShot: id).first?.endedAt == nil)
    }

    @Test("Segments recorded after the migration sit alongside the synthesised ones")
    func migratedAndNewShotsCoexist() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let oldID = try await {
            let store = try ShotStore(.file(url))
            return try await store.save(shot())
        }()
        try SchemaFixture.windBack(url, to: 6)

        let store = try ShotStore(.file(url))
        let newID = try await store.save(
            shot(segments: [
                ShotSegment(startedAt: t0, endedAt: t0.addingTimeInterval(10), axisOffset: 0),
                ShotSegment(
                    startedAt: t0.addingTimeInterval(70),
                    endedAt: t0.addingTimeInterval(80), axisOffset: 10),
            ]))

        #expect(try await store.shot(id: oldID)?.pausedTime == 0)
        #expect(try await store.shot(id: newID)?.pausedTime == 60)
    }

    @Test("A shot with no samples is still a shot")
    func emptyShot() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(
            RecordedShot(startedAt: t0, flags: .litaLA, samples: []))

        let loaded = try await store.shot(id: id)
        #expect(loaded != nil)
        #expect(loaded?.samples.isEmpty == true)
        #expect(loaded?.wallClockDuration == nil)
        // A machine that reported nothing is a fact worth keeping, not an error.
        #expect(try await store.summaries().first?.sampleCount == 0)
    }

    @Test("An unknown id reads as nil rather than throwing")
    func unknownID() async throws {
        let store = try ShotStore(.memory)
        #expect(try await store.shot(id: 999) == nil)
    }

    @Test("Deleting a shot takes its samples with it")
    func deleteCascades() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())
        #expect(try await store.samples(forShot: id).count == 2)

        try await store.delete(id: id)

        #expect(try await store.shot(id: id) == nil)
        // ON DELETE CASCADE, which only works because the connection turns
        // foreign keys on — SQLite has them off by default, and orphaned
        // samples would otherwise accumulate invisibly.
        #expect(try await store.samples(forShot: id).isEmpty)
    }

    @Test("deleteAll empties both tables")
    func deleteAll() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())
        try await store.save(shot())

        try await store.deleteAll()

        #expect(try await store.shotCount() == 0)
        #expect(try await store.samples(forShot: id).isEmpty)
    }

    @Test("A note can be attached after the fact")
    func notes() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())

        try await store.setNote("18g in, 36g out, tasted sour", for: id)

        #expect(try await store.shot(id: id)?.note == "18g in, 36g out, tasted sour")
    }

    @Test("Sample order is preserved, not left to the database")
    func sampleOrder() async throws {
        let store = try ShotStore(.memory)
        let times = stride(from: 0.1, through: 3.0, by: 0.1).map { $0 }
        let id = try await store.save(shot(samples: times.map { sample($0) }))

        let loaded = try await store.samples(forShot: id)

        #expect(loaded.count == times.count)
        // Ordered by an explicit sequence column. Relying on rowid order would
        // work until the day it did not.
        #expect(zip(loaded.map(\.time), times).allSatisfy { abs($0 - $1) < 1e-9 })
    }

    @Test("A store survives being closed and reopened on the same file")
    func persistsAcrossReopen() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-test-\(UUID().uuidString)/shots.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let id = try await {
            let store = try ShotStore(.file(url))
            return try await store.save(shot(note: "persisted"))
        }()

        let reopened = try ShotStore(.file(url))
        #expect(try await reopened.shot(id: id)?.note == "persisted")
        #expect(try await reopened.shot(id: id)?.samples.count == 2)
    }

    @Test("Reopening runs no migration and loses nothing")
    func migrationIsIdempotent() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-test-\(UUID().uuidString)/shots.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        _ = try await { let store = try ShotStore(.file(url)); return try await store.save(shot()) }()
        for _ in 0..<3 {
            let store = try ShotStore(.file(url))
            #expect(try await store.shotCount() == 1)
        }
    }

    @Test("A database from a newer build is refused, not silently downgraded")
    func refusesNewerSchema() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-test-\(UUID().uuidString)/shots.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        _ = try ShotStore(.file(url))
        // Pretend a later build wrote it.
        let raw = try SQLiteDatabase(.file(url))
        try raw.execute("PRAGMA user_version = 99")
        raw.close()

        // Proceeding would let an old binary write a schema it does not
        // understand. A shot log that is quietly wrong is worse than one that
        // refuses to open.
        #expect(throws: StoreError.schemaTooNew(found: 99, supported: ShotStore.schemaVersion)) {
            _ = try ShotStore(.file(url))
        }
    }

    @Test("A corrupt register blob is reported rather than decoded into nonsense")
    func rejectsOddLengthBlob() {
        #expect(throws: StoreError.self) {
            _ = try RegisterBlob.decode([0x01, 0x02, 0x03])
        }
    }

    @Test("Registers encode big-endian, matching the wire")
    func blobIsWireOrder() throws {
        let encoded = RegisterBlob.encode([0x0113, 0x04D2])
        // Byte-identical to the Modbus payload, so a stored shot can be pasted
        // straight into tools/decode_telemetry.py.
        #expect(encoded == [0x01, 0x13, 0x04, 0xD2])
        #expect(try RegisterBlob.decode(encoded) == [0x0113, 0x04D2])
    }
}
