import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

@Suite("Pumped volume")
struct PumpedVolumeTests {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func sample(_ time: Double, water: Double?) -> ShotSample {
        ShotSample(
            time: time, pressure: 9, flow: 2, weight: 0, brewTemperature: 93,
            pumpActiveTime: time, pumpedVolumeMl: water,
            registers: Array(repeating: 0, count: 22))
    }

    private func shot(_ samples: [ShotSample]) -> RecordedShot {
        RecordedShot(startedAt: t0, flags: .litaLA, dose: 18, samples: samples)
    }

    @Test("Total water is the last sample's accumulated volume")
    func totalWaterIsTheLastReading() {
        // It is a running total on the machine, not a per-sample delta, so the
        // shot's figure is the final reading rather than a sum.
        let subject = shot([sample(10, water: 40), sample(30, water: 96)])

        #expect(subject.totalWaterMl == 96)
    }

    @Test("Total water is not yield, and the two are far apart")
    func waterIsNotYield() {
        // The whole reason this has its own name. A 36 g drink has ~100 mL
        // through the pump, because the grounds took the rest.
        let subject = RecordedShot(
            startedAt: t0, flags: .litaLA, dose: 18,
            samples: [sample(30, water: 104)],
            scaleSamples: [ScaleSample(time: 30, weight: 36, flowRate: 1.8)])

        #expect(subject.totalWaterMl == 104)
        #expect(subject.finalScaleWeight == 36)
        // The brew ratio uses the *yield*, never the water.
        #expect(subject.brewRatio == 2)
    }

    @Test("A shot archived before schema 6 reports nil, not zero")
    func absentIsNotZero() {
        // A backfilled 0 would read as "the pump moved no water", which is a
        // claim about the machine rather than about the archive.
        #expect(shot([sample(30, water: nil)]).totalWaterMl == nil)
    }

    @Test("Pumped volume survives the store, and nil stays nil")
    func roundTrips() async throws {
        let store = try ShotStore(.memory)
        let withWater = try await store.save(shot([sample(30, water: 96)]))
        let without = try await store.save(shot([sample(30, water: nil)]))

        #expect(try await store.shot(id: withWater)?.totalWaterMl == 96)
        #expect(try await store.shot(id: without)?.totalWaterMl == nil)
    }

    @Test("The feature vector carries it, on no time axis")
    func featureAndClock() {
        let features = ShotFeatures.extract(from: shot([sample(30, water: 96)]))

        #expect(features.totalWaterMl == 96)
        // A volume accumulated over a shot is still a volume: no clock.
        #expect(features.clock(for: .totalWaterMl) == .dimensionless)
    }

    @Test("A v5 database migrates to v6 and keeps its shots")
    func migratesFromV5() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        do {
            let store = try ShotStore(.file(url))
            _ = try await store.save(shot([sample(30, water: 96)]))
        }
        try SchemaFixture.windBack(url, to: 5)

        let store = try ShotStore(.file(url))
        let summary = try #require(try await store.summaries().first)
        let loaded = try #require(try await store.shot(id: summary.id))

        #expect(loaded.samples.count == 1)
        // Null for a row written before the column existed — and the raw
        // registers are still there to re-derive from.
        #expect(loaded.totalWaterMl == nil)
        #expect(loaded.samples.allSatisfy { $0.registers.count == 22 })
    }
}
