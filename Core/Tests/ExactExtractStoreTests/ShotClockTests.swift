import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private let nominalRegisters: [UInt16] = [
    0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
    0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
]

/// A machine sample carrying both machine clocks and the pump volume.
private func sample(
    _ time: Double, pumpActive: Double?, weight: Double = 0, water: Double? = nil
) -> ShotSample {
    ShotSample(
        time: time, pressure: 9, flow: 2.1, weight: weight, brewTemperature: 93.2,
        pumpActiveTime: pumpActive, pumpedVolumeMl: water, registers: nominalRegisters)
}

private func scaleSample(_ time: Double, weight: Double) -> ScaleSample {
    ScaleSample(
        time: time, weight: weight, flowRate: 1.9,
        raw: [0x03, 0x0B, 0x00, 0x2B, 0x00, 0x00, 0x00])
}

/// A shot with a 12 s dwell: 30 s on the wall, 18 s of pump.
private func dwellShot(scaleSamples: [ScaleSample] = []) -> RecordedShot {
    RecordedShot(
        startedAt: t0, endedAt: t0.addingTimeInterval(30), flags: .litaLA,
        samples: [
            sample(10, pumpActive: 10, weight: 2),
            sample(30, pumpActive: 18, weight: 36),
        ],
        scaleSamples: scaleSamples)
}

/// A scale series where the puck yields at 8 s and the shot runs to 38 s —
/// 30 s of extraction.
private let yieldingSeries: [ScaleSample] =
    [scaleSample(0, weight: 0), scaleSample(4, weight: 0.05)]
    + [scaleSample(8, weight: 0.4), scaleSample(9, weight: 0.9), scaleSample(10, weight: 1.8)]
    + [scaleSample(38, weight: 36.2)]

@Suite("The three shot clocks")
struct ShotClockTests {

    @Test("The three clocks are three different numbers, and each is named")
    func clocksDisagree() {
        let shot = dwellShot(scaleSamples: yieldingSeries).resolved()

        // Wall-clock includes pre-infusion and every inter-stage dwell.
        #expect(shot.wallClockDuration == 30)
        // Pump-active excludes the dwell — the difference is exactly the wait.
        #expect(shot.pumpActiveDuration == 18)
        // The recipe clock runs from first drop to the last scale reading.
        #expect(shot.firstDropScaleTime == 8)
        #expect(shot.extractionDuration == 30)
    }

    @Test("Pre-infusion is not charged against the recipe clock")
    func preInfusionIsNotCharged() {
        // The point of the whole change: a shot whose puck took 8 s to yield
        // did not extract for 38 s, and a planner told it did would start the
        // extraction already in a deficit it can never recover.
        let shot = dwellShot(scaleSamples: yieldingSeries).resolved()

        #expect(shot.extractionDuration != shot.scaleSamples.last?.time)
        #expect(shot.extractionDuration == 30)
    }

    @Test("A shot with no scale keeps both machine clocks and no recipe clock")
    func noScaleKeepsMachineClocks() {
        // The reason the first-drop instant is stored rather than the axis
        // re-based: this configuration is normal, not degraded.
        let shot = dwellShot().resolved()

        #expect(shot.wallClockDuration == 30)
        #expect(shot.pumpActiveDuration == 18)
        #expect(shot.firstDropScaleTime == nil)
        #expect(shot.extractionDuration == nil)
    }

    @Test("A scale that never sees the puck yield reports no extraction time")
    func neverYieldedHasNoRecipeClock() {
        let shot = dwellShot(
            scaleSamples: [scaleSample(0, weight: 0), scaleSample(5, weight: 0.05)]
        ).resolved()

        #expect(shot.firstDropScaleTime == nil)
        #expect(shot.extractionDuration == nil)
    }

    @Test("resolved() does not overwrite an instant the shot already carries")
    func resolvedKeepsAnExplicitInstant() {
        // A shot loaded from the archive must keep the instant it was saved
        // with. Re-deriving would silently restate old shots under today's
        // threshold, which is what storing the instant exists to prevent.
        var shot = dwellShot(scaleSamples: yieldingSeries)
        shot.firstDropScaleTime = 4

        #expect(shot.resolved().firstDropScaleTime == 4)
    }

    @Test("An archived sample with no pump-active time reports nil, not zero")
    func absentPumpTimeIsNotZero() {
        // Samples written before schema 4 were never given the value. A
        // backfilled 0 would read as "the pump never ran".
        let shot = RecordedShot(
            startedAt: t0, flags: .litaLA,
            samples: [sample(30, pumpActive: nil)])

        #expect(shot.wallClockDuration == 30)
        #expect(shot.pumpActiveDuration == nil)
    }

    // MARK: Round-tripping

    @Test("Both machine clocks and the first-drop instant survive the store")
    func clocksRoundTrip() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(dwellShot(scaleSamples: yieldingSeries))

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.wallClockDuration == 30)
        #expect(loaded.pumpActiveDuration == 18)
        #expect(loaded.firstDropScaleTime == 8)
        #expect(loaded.extractionDuration == 30)
    }

    @Test("save() derives the first-drop instant on the way in")
    func saveResolves() async throws {
        // The caller hands over a shot with the instant unset; the store is
        // what stamps it, so nothing downstream has to remember to.
        let store = try ShotStore(.memory)
        let shot = dwellShot(scaleSamples: yieldingSeries)
        #expect(shot.firstDropScaleTime == nil)

        let id = try await store.save(shot)

        #expect(try await store.shot(id: id)?.firstDropScaleTime == 8)
    }

    @Test("A per-sample pump-active time survives the store")
    func perSamplePumpTimeRoundTrips() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(dwellShot())

        let samples = try await store.samples(forShot: id)
        #expect(samples.map(\.pumpActiveTime) == [10, 18])
    }

    @Test("A nil pump-active time round-trips as nil, not as zero")
    func nilPumpTimeRoundTrips() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(
            RecordedShot(startedAt: t0, flags: .litaLA, samples: [sample(1, pumpActive: nil)]))

        #expect(try await store.samples(forShot: id).first?.pumpActiveTime == nil)
    }

    @Test("The summary carries the wall clock under its own name")
    func summaryNamesItsClock() async throws {
        let store = try ShotStore(.memory)
        try await store.save(dwellShot(scaleSamples: yieldingSeries))

        #expect(try await store.summaries().first?.wallClockDuration == 30)
    }
}

@Suite("Schema v4 migration")
struct SchemaV4MigrationTests {

    @Test("A v3 database migrates to v4 and keeps the shots it already had")
    func migratesFromV3() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // Write a shot under v3, then wind the schema back to it — the state an
        // install from before the shot-clock naming work is in.
        do {
            let store = try ShotStore(.file(url))
            _ = try await store.save(dwellShot(scaleSamples: yieldingSeries))
        }
        try SchemaFixture.windBack(url, to: 3)

        let store = try ShotStore(.file(url))
        let summary = try #require(try await store.summaries().first)

        // The renamed column kept its data across the rename.
        #expect(summary.wallClockDuration == 30)

        let loaded = try #require(try await store.shot(id: summary.id))
        #expect(loaded.samples.count == 2)
        #expect(loaded.scaleSamples.count == 6)
        // The columns v4 added are null for a row written before it, and null
        // is the honest answer — the raw registers are still there to
        // re-derive from.
        #expect(loaded.pumpActiveDuration == nil)
        #expect(loaded.firstDropScaleTime == nil)
        #expect(loaded.samples.allSatisfy { !$0.registers.isEmpty })
    }

    @Test("A v1 database migrates all the way to v4")
    func migratesFromV1() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        _ = try ShotStore(.file(url))
        try SchemaFixture.windBack(url, to: 1)

        let store = try ShotStore(.file(url))
        let id = try await store.save(dwellShot(scaleSamples: yieldingSeries))

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.pumpActiveDuration == 18)
        #expect(loaded.firstDropScaleTime == 8)
    }

    @Test("A shot saved after the migration gets the new columns filled in")
    func newShotsAfterMigrationAreComplete() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        _ = try ShotStore(.file(url))
        try SchemaFixture.windBack(url, to: 3)

        let store = try ShotStore(.file(url))
        let id = try await store.save(dwellShot(scaleSamples: yieldingSeries))

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.pumpActiveDuration == 18)
        #expect(loaded.firstDropScaleTime == 8)
        #expect(loaded.extractionDuration == 30)
    }
}
