import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

/// bean identity, dose, grind and the rating: the inputs and the
/// outcome that the archive had no way to record.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private let nominalRegisters: [UInt16] = [
    0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
    0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
]

private func sample(_ time: Double, weight: Double = 0) -> ShotSample {
    ShotSample(
        time: time, pressure: 9, flow: 2.1, weight: weight,
        brewTemperature: 93.2, registers: nominalRegisters)
}

private func scaleSample(_ time: Double, weight: Double) -> ScaleSample {
    ScaleSample(
        time: time, weight: weight, flowRate: 1.9,
        raw: [0x03, 0x0B, 0x00, 0x2B, 0x00, 0x00, 0x00])
}

private func shot(
    beanID: Int64? = nil,
    dose: Double? = nil,
    grind: GrindSetting = GrindSetting(),
    rating: ShotRating = ShotRating(),
    samples: [ShotSample] = [sample(1, weight: 2), sample(2, weight: 36)],
    scaleSamples: [ScaleSample] = []
) -> RecordedShot {
    RecordedShot(
        startedAt: t0, endedAt: t0.addingTimeInterval(30), flags: .litaLA,
        beanID: beanID, dose: dose, grind: grind, rating: rating,
        samples: samples, scaleSamples: scaleSamples)
}

// MARK: - The rating model

@Suite("ShotRating")
struct ShotRatingTests {

    @Test("An empty rating is the normal state and knows it")
    func emptyIsNormal() {
        #expect(ShotRating().isEmpty)
        #expect(!ShotRating(overall: 4).isEmpty)
        #expect(!ShotRating(acidity: 0).isEmpty)
    }

    @Test("Zero on an axis means 'this was right', not 'unrated'")
    func zeroIsNotAbsence() {
        // The whole design rests on this distinction: 0 is the optimum, so a
        // rating of 0 carries information and must survive everywhere an
        // unrated axis would be dropped.
        let rating = ShotRating(acidity: 0)
        #expect(!rating.isEmpty)
        #expect(rating.acidity == 0)
        #expect(rating.bitterness == nil)
    }

    @Test("A scalar-only rating is distinguishable from a rating with axes")
    func scalarOnly() {
        #expect(ShotRating(overall: 3).isScalarOnly)
        #expect(!ShotRating(overall: 3, acidity: 1).isScalarOnly)
        // No overall at all is not "scalar only" — there is no scalar.
        #expect(!ShotRating(acidity: 1).isScalarOnly)
        #expect(!ShotRating().isScalarOnly)
    }

    @Test("Out-of-range values are clamped, not rejected")
    func clamping() {
        let rating = ShotRating(overall: 99, acidity: -7, bitterness: 7)
        #expect(rating.overall == 5)
        #expect(rating.acidity == -2)
        #expect(rating.bitterness == 2)

        let low = ShotRating(overall: 0)
        #expect(low.overall == 1)
    }

    @Test("In-range values pass through untouched")
    func noClampingInRange() {
        let rating = ShotRating(overall: 3, acidity: -2, bitterness: 2, sweetness: 0, body: 1)
        #expect(rating.overall == 3)
        #expect(rating.acidity == -2)
        #expect(rating.bitterness == 2)
        #expect(rating.sweetness == 0)
        #expect(rating.body == 1)
    }

    @Test("The axis vector order is part of the contract")
    func axisOrder() {
        // A model trained on one ordering and fed another is silently wrong
        // rather than broken, so the order is pinned here.
        let rating = ShotRating(acidity: 1, bitterness: 2, sweetness: -1, body: 0)
        #expect(rating.axisVector == [1, 2, -1, 0])
    }

    @Test("Total deviation sums absolute values and ignores the overall score")
    func totalDeviation() {
        #expect(ShotRating(overall: 1, acidity: 2, bitterness: -2).totalDeviation == 4)
        // A shot that was right on every axis someone bothered to score.
        #expect(ShotRating(acidity: 0, body: 0).totalDeviation == 0)
        // No axes rated at all is not a deviation of zero.
        #expect(ShotRating(overall: 5).totalDeviation == nil)
        #expect(ShotRating().totalDeviation == nil)
    }
}

// MARK: - The grind model

@Suite("GrindSetting")
struct GrindSettingTests {

    @Test("A grind is empty only when neither half was recorded")
    func emptiness() {
        #expect(GrindSetting().isEmpty)
        #expect(GrindSetting(label: "").isEmpty)
        #expect(!GrindSetting(value: 12).isEmpty)
        #expect(!GrindSetting(label: "just past the mark").isEmpty)
    }

    @Test("A numeric setting and a label can both be present")
    func bothHalves() {
        // Not redundancy: only the number can be fitted against, and
        // only the label survives changing grinders.
        let grind = GrindSetting(value: 2.5, label: "2.5 turns")
        #expect(grind.value == 2.5)
        #expect(grind.label == "2.5 turns")
    }
}

// MARK: - The bean model

@Suite("BeanRecord")
struct BeanRecordTests {

    @Test("Roast level raw values are the stored contract and must not move")
    func roastLevelRawValues() {
        // A stored `2` must keep meaning `medium` forever.
        #expect(RoastLevel.light.rawValue == 0)
        #expect(RoastLevel.mediumLight.rawValue == 1)
        #expect(RoastLevel.medium.rawValue == 2)
        #expect(RoastLevel.mediumDark.rawValue == 3)
        #expect(RoastLevel.dark.rawValue == 4)
        #expect(RoastLevel.allCases.count == 5)
    }

    @Test("Roast level normalizes to 0...1 the way the vendor's roastIndex does")
    func roastLevelNormalization() {
        // `roastIndex / 4`, per a tool that is not in the public release §3 — so our input space
        // and theirs are comparable.
        #expect(RoastLevel.light.normalized == 0)
        #expect(RoastLevel.dark.normalized == 1)
        #expect(RoastLevel.medium.normalized == 0.5)
    }

    @Test("Days off roast counts whole days")
    func daysOffRoast() {
        let roasted = Date(timeIntervalSince1970: 1_700_000_000)
        let bean = BeanRecord(name: "Guji", roastedOn: roasted)
        #expect(bean.daysOffRoast(at: roasted.addingTimeInterval(86_400 * 9)) == 9)
        // Part of a day is not a day.
        #expect(bean.daysOffRoast(at: roasted.addingTimeInterval(86_400 * 2 + 3600)) == 2)
    }

    @Test("A future roast date is user error, not a negative rest time")
    func futureRoastDate() {
        let roasted = Date(timeIntervalSince1970: 1_700_000_000)
        let bean = BeanRecord(name: "Guji", roastedOn: roasted)
        #expect(bean.daysOffRoast(at: roasted.addingTimeInterval(-86_400 * 3)) == 0)
    }

    @Test("No roast date means no answer, not zero days")
    func missingRoastDate() {
        #expect(BeanRecord(name: "Guji").daysOffRoast() == nil)
    }

    @Test("The time of day a roast was recorded does not change the answer")
    func timeOfDayIsIrrelevant() {
        // Counting elapsed 24-hour periods instead of calendar days makes the
        // answer depend on the clock — and on daylight saving, where an
        // interval is 23 or 25 hours long and a 12-day-old bag reports 11.
        // A roast date is a date; both ends collapse to the start of their day.
        let calendar = Calendar(identifier: .gregorian)
        let day = calendar.startOfDay(for: t0)

        let morning = BeanRecord(name: "a", roastedOn: day.addingTimeInterval(3600))
        let evening = BeanRecord(name: "b", roastedOn: day.addingTimeInterval(23 * 3600))
        let later = calendar.date(byAdding: .day, value: 12, to: day)!

        #expect(morning.daysOffRoast(at: later) == 12)
        #expect(evening.daysOffRoast(at: later) == 12)
    }

    @Test("A bag roasted and pulled on the same day is zero days off roast")
    func sameDay() {
        let calendar = Calendar(identifier: .gregorian)
        let day = calendar.startOfDay(for: t0)
        let bean = BeanRecord(name: "a", roastedOn: day.addingTimeInterval(3600))
        #expect(bean.daysOffRoast(at: day.addingTimeInterval(20 * 3600)) == 0)
    }
}

// MARK: - Timestamps

@Suite("ISO-8601 handling")
struct ISO8601Tests {

    @Test("A timestamp without fractional seconds is still accepted")
    func acceptsWholeSeconds() {
        // `ISO8601DateFormatter` treats `.withFractionalSeconds` as a
        // requirement, not a permission, so a formatter that writes `…:20.000Z`
        // rejects `…:20Z`. Almost nothing anyone else writes has the fraction,
        // and an export nobody else can hand back is not really the user's.
        let date = ISO8601.date("2023-11-14T22:13:20Z")
        #expect(date?.timeIntervalSince1970 == 1_700_000_000)
    }

    @Test("A timestamp with fractional seconds is accepted")
    func acceptsFractionalSeconds() {
        #expect(ISO8601.date("2023-11-14T22:13:20.000Z")?.timeIntervalSince1970
            == 1_700_000_000)
    }

    @Test("What we write is what we can read back")
    func roundTrips() {
        let written = ISO8601.string(t0)
        // Sub-second precision is kept on the way out — shot timing is
        // sub-second and truncating it would lose real data.
        #expect(written.contains("."))
        #expect(ISO8601.date(written)?.timeIntervalSince1970 == t0.timeIntervalSince1970)
    }

    @Test("Nonsense is still rejected")
    func rejectsGarbage() {
        #expect(ISO8601.date("last Tuesday") == nil)
        #expect(ISO8601.date("") == nil)
    }
}

// MARK: - Bean storage

@Suite("Bean storage")
struct BeanStorageTests {

    @Test("A bean round-trips through the store")
    func roundTrip() async throws {
        let store = try ShotStore(.memory)
        let roasted = Date(timeIntervalSince1970: 1_699_000_000)
        let id = try await store.save(
            BeanRecord(
                name: "Ethiopia Guji", roaster: "Sey", origin: "Guji",
                process: "Washed", roastLevel: .mediumLight, roastedOn: roasted,
                notes: "peach"))

        let loaded = try await store.bean(id: id)
        #expect(loaded?.name == "Ethiopia Guji")
        #expect(loaded?.roaster == "Sey")
        #expect(loaded?.origin == "Guji")
        #expect(loaded?.process == "Washed")
        #expect(loaded?.roastLevel == .mediumLight)
        #expect(loaded?.roastedOn?.timeIntervalSince1970 == roasted.timeIntervalSince1970)
        #expect(loaded?.notes == "peach")
    }

    @Test("A bean with only a name is valid")
    func nameOnly() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(BeanRecord(name: "the bag on the counter"))
        let loaded = try await store.bean(id: id)
        #expect(loaded?.name == "the bag on the counter")
        #expect(loaded?.roastLevel == nil)
        #expect(loaded?.roastedOn == nil)
    }

    @Test("Saving a bean that already has an id updates it in place")
    func updateInPlace() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(BeanRecord(name: "Guji", roaster: "Sey"))

        var loaded = try #require(try await store.bean(id: id))
        loaded.roaster = "Tim Wendelboe"
        loaded.roastLevel = .light
        let sameID = try await store.save(loaded)

        #expect(sameID == id)
        #expect(try await store.beanCount() == 1)
        #expect(try await store.bean(id: id)?.roaster == "Tim Wendelboe")
        #expect(try await store.bean(id: id)?.roastLevel == .light)
    }

    @Test("The library lists most recently added first")
    func libraryOrder() async throws {
        let store = try ShotStore(.memory)
        try await store.save(BeanRecord(name: "older", createdAt: t0))
        try await store.save(
            BeanRecord(name: "newer", createdAt: t0.addingTimeInterval(3600)))

        #expect(try await store.beans().map(\.name) == ["newer", "older"])
    }

    @Test("An unknown bean id reads as nil rather than throwing")
    func unknownBean() async throws {
        let store = try ShotStore(.memory)
        #expect(try await store.bean(id: 999) == nil)
    }

    @Test("Deleting a bean keeps the shots pulled from it")
    func deletingABeanKeepsShots() async throws {
        // Cascading would be the wrong default: finishing a bag is routine, and
        // must not silently take a month of history with it.
        let store = try ShotStore(.memory)
        let beanID = try await store.save(BeanRecord(name: "Guji"))
        let shotID = try await store.save(shot(beanID: beanID, dose: 18))

        try await store.deleteBean(id: beanID)

        let loaded = try await store.shot(id: shotID)
        #expect(loaded != nil)
        #expect(loaded?.beanID == nil)
        // The measurement survives; only the attribution is lost.
        #expect(loaded?.dose == 18)
        #expect(loaded?.samples.count == 2)
    }

    @Test("deleteAll clears shots but keeps the bean library")
    func deleteAllKeepsBeans() async throws {
        let store = try ShotStore(.memory)
        try await store.save(BeanRecord(name: "Guji"))
        try await store.save(shot(scaleSamples: [scaleSample(1, weight: 4)]))

        try await store.deleteAll()

        #expect(try await store.shotCount() == 0)
        // Beans are reference data the user typed, not shot data.
        #expect(try await store.beanCount() == 1)
    }

    @Test("deleteAllBeans clears the library but keeps the shots")
    func deleteAllBeans() async throws {
        let store = try ShotStore(.memory)
        let beanID = try await store.save(BeanRecord(name: "Guji"))
        let shotID = try await store.save(shot(beanID: beanID))

        try await store.deleteAllBeans()

        #expect(try await store.beanCount() == 0)
        #expect(try await store.shotCount() == 1)
        #expect(try await store.shot(id: shotID)?.beanID == nil)
    }
}

// MARK: - Shot storage

@Suite("Shot preparation and rating storage")
struct ShotPreparationStorageTests {

    @Test("Preparation and rating round-trip with the shot")
    func roundTrip() async throws {
        let store = try ShotStore(.memory)
        let beanID = try await store.save(BeanRecord(name: "Guji"))
        let id = try await store.save(
            shot(
                beanID: beanID, dose: 18.2,
                grind: GrindSetting(value: 4.5, label: "4.5 on the collar"),
                rating: ShotRating(
                    overall: 4, acidity: 1, bitterness: -1, sweetness: 0, body: 0)))

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.beanID == beanID)
        #expect(loaded.dose == 18.2)
        #expect(loaded.grind.value == 4.5)
        #expect(loaded.grind.label == "4.5 on the collar")
        #expect(loaded.rating.overall == 4)
        #expect(loaded.rating.acidity == 1)
        #expect(loaded.rating.bitterness == -1)
        // A stored 0 must come back as 0, not nil.
        #expect(loaded.rating.sweetness == 0)
        #expect(loaded.rating.body == 0)
    }

    @Test("An unprepared, unrated shot stores and reads back as empty")
    func emptyIsStorable() async throws {
        // The normal case. A schema that made this awkward would just mean
        // fewer shots recorded.
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.beanID == nil)
        #expect(loaded.dose == nil)
        #expect(loaded.grind.isEmpty)
        #expect(loaded.rating.isEmpty)
    }

    @Test("setRating attaches a rating after the fact")
    func setRating() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot())

        try await store.setRating(ShotRating(overall: 5, acidity: 0), for: id)

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.rating.overall == 5)
        #expect(loaded.rating.acidity == 0)
        // Untouched axes stay unrated rather than defaulting to 0.
        #expect(loaded.rating.body == nil)
    }

    @Test("setRating with an empty rating clears a mis-tap")
    func clearRating() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot(rating: ShotRating(overall: 2, body: 2)))

        try await store.setRating(ShotRating(), for: id)

        #expect(try await store.shot(id: id)?.rating.isEmpty == true)
    }

    @Test("setPreparation attaches inputs after the fact")
    func setPreparation() async throws {
        // The machine can start a shot before anyone has told the app which bag
        // they just ground.
        let store = try ShotStore(.memory)
        let beanID = try await store.save(BeanRecord(name: "Guji"))
        let id = try await store.save(shot())

        try await store.setPreparation(
            beanID: beanID, dose: 19, grind: GrindSetting(value: 3), for: id)

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.beanID == beanID)
        #expect(loaded.dose == 19)
        #expect(loaded.grind.value == 3)
    }

    @Test("Summaries carry the bean name, dose and overall score")
    func summaries() async throws {
        let store = try ShotStore(.memory)
        let beanID = try await store.save(BeanRecord(name: "Ethiopia Guji"))
        try await store.save(
            shot(beanID: beanID, dose: 18, rating: ShotRating(overall: 4)))

        let summary = try #require(try await store.summaries().first)
        #expect(summary.beanID == beanID)
        // Denormalized, so a history list renders without a query per row.
        #expect(summary.beanName == "Ethiopia Guji")
        #expect(summary.dose == 18)
        #expect(summary.ratingOverall == 4)
    }

    @Test("A summary for a shot with no bean carries no name")
    func summaryWithoutBean() async throws {
        let store = try ShotStore(.memory)
        try await store.save(shot())

        let summary = try #require(try await store.summaries().first)
        #expect(summary.beanID == nil)
        #expect(summary.beanName == nil)
        #expect(summary.ratingOverall == nil)
    }

    @Test("A summary loses the bean name once the bean is deleted")
    func summaryAfterBeanDeleted() async throws {
        let store = try ShotStore(.memory)
        let beanID = try await store.save(BeanRecord(name: "Guji"))
        try await store.save(shot(beanID: beanID))

        try await store.deleteBean(id: beanID)

        let summary = try #require(try await store.summaries().first)
        #expect(summary.beanName == nil)
        #expect(summary.beanID == nil)
    }

    @Test("Ratings are clamped on the way in, so nothing out of range is stored")
    func storedRatingsAreClamped() async throws {
        let store = try ShotStore(.memory)
        let id = try await store.save(shot(rating: ShotRating(overall: 42, body: -9)))

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.rating.overall == 5)
        #expect(loaded.rating.body == -2)
    }
}

// MARK: - Brew ratio

@Suite("Brew ratio")
struct BrewRatioTests {

    @Test("The ratio prefers the scale's weight over the machine's")
    func prefersScale() {
        // The Bookoo is the one hardware-validated protocol in the project; the
        // machine's tweight is decoded with flags that are still unverified,
        // where a wrong guess is a clean 10x error.
        let subject = shot(
            dose: 18,
            samples: [sample(1, weight: 99)],
            scaleSamples: [scaleSample(1, weight: 36)])
        #expect(subject.brewRatio == 2.0)
    }

    @Test("With no scale the machine's weight is used")
    func fallsBackToMachine() {
        let subject = shot(dose: 18, samples: [sample(1, weight: 36)])
        #expect(subject.brewRatio == 2.0)
    }

    @Test("No dose means no ratio")
    func needsADose() {
        #expect(shot(samples: [sample(1, weight: 36)]).brewRatio == nil)
    }

    @Test("A zero dose is not a divide by zero")
    func zeroDose() {
        #expect(shot(dose: 0, samples: [sample(1, weight: 36)]).brewRatio == nil)
    }

    @Test("No output weight anywhere means no ratio")
    func needsAYield() {
        #expect(shot(dose: 18, samples: []).brewRatio == nil)
    }
}

// MARK: - Migration

@Suite("Schema v3 migration")
struct SchemaV3MigrationTests {

    @Test("A v2 database migrates to v3 and keeps the shots it already had")
    func migratesFromV2() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // Build the file, wind it back to the state a pre-the bean, dose and rating schema install is
        // in, and leave a shot in it — migrating an empty database proves much
        // less than migrating one with data.
        _ = try ShotStore(.file(url))
        try SchemaFixture.windBack(url, to: 2)

        let raw = try SQLiteDatabase(.file(url))
        try raw.execute(
            """
            INSERT INTO shot (started_at, note, flag_fast_time, flag_fast_speed,
                              flag_has_scale, flag_cleaning)
            VALUES (1700000000, 'from v2', 0, 0, 0, 0)
            """)
        raw.close()

        let store = try ShotStore(.file(url))

        // The old shot survived, and reads back with the new fields empty.
        let summaries = try await store.summaries()
        #expect(summaries.count == 1)
        #expect(summaries.first?.note == "from v2")
        #expect(summaries.first?.beanName == nil)
        let old = try #require(try await store.shot(id: summaries[0].id))
        #expect(old.rating.isEmpty)
        #expect(old.grind.isEmpty)

        // And the new tables work.
        let beanID = try await store.save(BeanRecord(name: "Guji"))
        let newID = try await store.save(
            shot(beanID: beanID, dose: 18, rating: ShotRating(overall: 5)))
        #expect(try await store.shot(id: newID)?.rating.overall == 5)
    }

    @Test("A v1 database migrates all the way to v3")
    func migratesFromV1() async throws {
        let url = SchemaFixture.temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        _ = try ShotStore(.file(url))
        try SchemaFixture.windBack(url, to: 1)

        // Both migration steps run in order, neither edited to accommodate the
        // other — that is the whole reason they are separately guarded.
        let store = try ShotStore(.file(url))
        let beanID = try await store.save(BeanRecord(name: "Guji"))
        let id = try await store.save(
            shot(
                beanID: beanID, dose: 18, rating: ShotRating(overall: 3),
                scaleSamples: [scaleSample(1, weight: 36)]))

        let loaded = try #require(try await store.shot(id: id))
        #expect(loaded.scaleSamples.count == 1)
        #expect(loaded.rating.overall == 3)
        #expect(loaded.beanID == beanID)
    }
}

// MARK: - Export

@Suite("Exporting preparation and rating")
struct PreparationExportTests {

    @Test("CSV carries the bean, dose, grind, ratio and rating")
    func csvHeaders() {
        let bean = BeanRecord(
            name: "Ethiopia Guji", roaster: "Sey", origin: "Guji",
            process: "Washed", roastLevel: .mediumLight,
            roastedOn: t0.addingTimeInterval(-86_400 * 12))
        let text = ShotExport.csv(
            shot(
                dose: 18, grind: GrindSetting(value: 4.5, label: "4.5"),
                rating: ShotRating(overall: 4, acidity: 1, body: 0),
                samples: [sample(1, weight: 36)]),
            bean: bean)

        #expect(text.contains("# dose_g,18"))
        #expect(text.contains("# brew_ratio,1:2"))
        #expect(text.contains("# grind_setting,4.5"))
        #expect(text.contains("# bean_name,Ethiopia Guji"))
        #expect(text.contains("# bean_roast_level,1 (Medium-Light)"))
        #expect(text.contains("# bean_days_off_roast,12"))
        #expect(text.contains("# rating_overall,4"))
        #expect(text.contains("# rating_acidity,1"))
        // A zero is a real score and must be emitted.
        #expect(text.contains("# rating_body,0"))
        // An unrated axis is not.
        #expect(!text.contains("# rating_sweetness"))
    }

    @Test("CSV omits the whole block when nothing was recorded")
    func csvOmitsEmpty() {
        let text = ShotExport.csv(shot())
        #expect(!text.contains("# dose_g"))
        #expect(!text.contains("# rating_overall"))
        #expect(!text.contains("# bean_name"))
    }

    @Test("CSV falls back to the bean id when the record was not supplied")
    func csvBeanIDFallback() {
        let text = ShotExport.csv(shot(beanID: 7))
        #expect(text.contains("# bean_id,7"))
    }

    @Test("CSV escapes a bean name containing a comma")
    func csvEscaping() {
        let text = ShotExport.csv(
            shot(beanID: 1), bean: BeanRecord(id: 1, name: "Guji, Lot 4"))
        #expect(text.contains("# bean_name,\"Guji, Lot 4\""))
    }

    @Test("JSON round-trips preparation, rating and the embedded bean")
    func jsonRoundTrip() throws {
        let bean = BeanRecord(
            id: 3, name: "Guji", roaster: "Sey", roastLevel: .light,
            roastedOn: t0.addingTimeInterval(-86_400 * 5))
        let original = shot(
            beanID: 3, dose: 18.2, grind: GrindSetting(value: 4.5, label: "4.5"),
            rating: ShotRating(overall: 4, acidity: 0, body: -1),
            samples: [sample(1, weight: 36)])

        let decoded = try ShotExport.decode(ShotExport.json(original, bean: bean))

        #expect(decoded.shot.beanID == 3)
        #expect(decoded.shot.dose == 18.2)
        #expect(decoded.shot.grind.value == 4.5)
        #expect(decoded.shot.grind.label == "4.5")
        #expect(decoded.shot.rating.overall == 4)
        #expect(decoded.shot.rating.acidity == 0)
        #expect(decoded.shot.rating.body == -1)
        #expect(decoded.shot.rating.bitterness == nil)
        #expect(decoded.bean?.name == "Guji")
        #expect(decoded.bean?.roaster == "Sey")
        #expect(decoded.bean?.roastLevel == .light)
        #expect(decoded.bean?.roastedOn?.timeIntervalSince1970
            == bean.roastedOn?.timeIntervalSince1970)
    }

    @Test("JSON writes the derived brew ratio for a human reader")
    func jsonCarriesRatio() throws {
        let data = try ShotExport.json(shot(dose: 18, samples: [sample(1, weight: 36)]))
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains("\"brew_ratio\" : 2"))
    }

    @Test("A v2 document still decodes, with the new fields empty")
    func decodesOlderDocuments() throws {
        // An export format that cannot read its own older files is a one-way
        // door — the exact reasoning that made scale_samples optional in v2.
        let json = """
            {
              "schema_version": 2,
              "started_at": "2023-11-14T22:13:20Z",
              "note": "from v2",
              "flags": {
                "is_fast_time": false, "is_fast_speed": false,
                "has_scale": false, "is_cleaning": false
              },
              "samples": []
            }
            """
        let decoded = try ShotExport.decode(Data(json.utf8))
        #expect(decoded.shot.note == "from v2")
        #expect(decoded.bean == nil)
        #expect(decoded.shot.rating.isEmpty)
        #expect(decoded.shot.grind.isEmpty)
        #expect(decoded.shot.dose == nil)
    }

    @Test("An unrated shot writes no rating object at all")
    func jsonOmitsEmptyRating() throws {
        let data = try ShotExport.json(shot())
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("\"rating\""))
    }
}
