import Foundation
import Testing

@testable import ExactExtract
@testable import ExactExtractCore
@testable import ExactExtractStore
@testable import ExactExtractTransport

/// Start files the curve it sent with the shot, whether or not a
/// profile was armed, because the saved profile row is not what ran.
@Suite("The curve a shot ran is filed with it", .serialized)
@MainActor
struct ShotCurveAsRunTests {

    private static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    private static func recipe(_ name: String, bar: Double = 9) -> SlotRecipe {
        SlotRecipe(
            name: name, brewByWeight: false, water: 40,
            stages: [BrewStage(time: 25, bar: bar, priority: .pressure)])
    }

    @Test("A no-profile annotation fills the curve and nothing else")
    func noProfileAnnotationCarriesTheCurve() {
        var annotation = ShotAnnotation(at: Self.t0)
        annotation.curve = Self.recipe("Unsaved")

        var shot = RecordedShot(startedAt: Self.t0.addingTimeInterval(2), flags: .litaLA, samples: [])
        annotation.apply(to: &shot)
        #expect(shot.curveAsRun == Self.recipe("Unsaved"))
        #expect(shot.profileID == nil)
        #expect(shot.beanID == nil)
        #expect(shot.dose == nil)
        #expect(shot.grind.isEmpty)

        var late = RecordedShot(
            startedAt: Self.t0.addingTimeInterval(ShotAnnotation.window + 1), flags: .litaLA,
            samples: [])
        annotation.apply(to: &late)
        #expect(late.curveAsRun == nil, "a later shot is not the one Start began")
    }

    @Test("The run still on screen at Start neither spends nor takes Start's label")
    func previousRunLeavesTheLabel() async throws {
        // The previous run is filed when the next one opens, after Start. At
        // 108 s it spent the label on hardware; at 30 s it would also take it.
        for previousBegan in [-108.0, -30.0] {
            let coordinator = ShotStoreCoordinator(location: .memory)
            await coordinator.open()
            let store = try #require(coordinator.store)
            var annotation = ShotAnnotation(at: Self.t0)
            annotation.curve = Self.recipe("Started")
            coordinator.expectShot(annotation)

            await coordinator.save(
                RecordedShot(
                    startedAt: Self.t0.addingTimeInterval(previousBegan), flags: .litaLA, samples: []))
            await coordinator.save(
                RecordedShot(startedAt: Self.t0.addingTimeInterval(0.2), flags: .litaLA, samples: []))

            var filed: [RecordedShot] = []
            for summary in try await store.summaries() {
                filed.append(try #require(try await store.shot(id: summary.id)))
            }
            filed.sort { $0.startedAt < $1.startedAt }
            #expect(filed.count == 2)
            #expect(filed.first?.curveAsRun == nil, "the run from \(previousBegan) s is not Start's")
            #expect(filed.last?.curveAsRun == Self.recipe("Started"), "after a run from \(previousBegan) s")
            #expect(coordinator.pendingAnnotations.isEmpty, "spent by the shot it labelled")
        }
    }

    @Test("Back-to-back shots each keep their own label when the first is filed by the second Start")
    func backToBackShotsKeepTheirLabels() async throws {
        // As on the phone 2026-11-09: the first shot stays on screen until the
        // second Start, so the second label arrives before the first is filed.
        let coordinator = ShotStoreCoordinator(location: .memory)
        await coordinator.open()
        let store = try #require(coordinator.store)
        let secondStart = Self.t0.addingTimeInterval(143)
        var first = ShotAnnotation(at: Self.t0)
        first.curve = Self.recipe("First")
        var second = ShotAnnotation(at: secondStart)
        second.curve = Self.recipe("Second")

        coordinator.expectShot(first)
        coordinator.expectShot(second)
        await coordinator.save(
            RecordedShot(startedAt: Self.t0.addingTimeInterval(1), flags: .litaLA, samples: []))
        await coordinator.save(
            RecordedShot(startedAt: secondStart.addingTimeInterval(1), flags: .litaLA, samples: []))

        var filed: [RecordedShot] = []
        for summary in try await store.summaries() {
            filed.append(try #require(try await store.shot(id: summary.id)))
        }
        filed.sort { $0.startedAt < $1.startedAt }
        #expect(filed.map(\.curveAsRun) == [Self.recipe("First"), Self.recipe("Second")])
        #expect(coordinator.pendingAnnotations.isEmpty, "each spent by its own shot")
    }

    @Test("A Start whose shot never came is dropped once a later shot passes it")
    func unclaimedLabelIsDropped() async throws {
        let coordinator = ShotStoreCoordinator(location: .memory)
        await coordinator.open()
        coordinator.expectShot(ShotAnnotation(at: Self.t0))
        await coordinator.save(
            RecordedShot(
                startedAt: Self.t0.addingTimeInterval(ShotAnnotation.window + 30), flags: .litaLA,
                samples: []))
        #expect(coordinator.pendingAnnotations.isEmpty)
    }

    @Test("A shot that already carries a curve keeps it")
    func existingCurveIsNotOverwritten() {
        var annotation = ShotAnnotation(at: Self.t0)
        annotation.curve = Self.recipe("Annotated")

        var shot = RecordedShot(
            startedAt: Self.t0, flags: .litaLA, curveAsRun: Self.recipe("Own", bar: 6), samples: [])
        annotation.apply(to: &shot)
        #expect(shot.curveAsRun == Self.recipe("Own", bar: 6))
    }

    @Test("Start files the curve with the saved shot even with no profile armed")
    func startFilesTheCurveWithNoProfile() async throws {
        let clock = ManualClock()
        let model = isolatedModel(clock: clock)
        await startReadingRelease(model, clock: clock)
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)

        let ran = Self.recipe("Unsaved")
        let started = await model.startShot(with: ran)
        try #require(started, "Start was refused: \(model.lastDenial ?? "nil")")
        // A trace is waited for too, not just `isRunning`. The recorder keeps a
        // report only while the model's state, as it stands when the model
        // handles that report, still says a shot is running; a shot ended the
        // moment it was seen to start can have been handled after it ended and
        // leave no trace to file. Read from `ShotRecorder.observe`
        // and seen as this very symptom under load; not isolated by experiment.
        try await tickUntil(
            clock, model.state.shot.isRunning && !model.samples.isEmpty, "the shot is running",
            describe: await shotAndPressDiagnostic(model))

        // Stop it, let it settle, and file it the way backgrounding would.
        let machine = try #require(model.simulatedMachine)
        try await machine.write(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true))
        try await tickUntilShotEnded(clock, model, "the machine never stopped")
        model.archiveOpenExtractionBeforeSuspension()
        await model.pendingBackgroundArchive?.value

        let store = try #require(model.store, "store: \(model.storeError ?? "nil")")
        let summary = try #require(try await store.summaries().first)
        let shot = try #require(try await store.shot(id: summary.id))
        #expect(shot.curveAsRun == ran)
        #expect(shot.profileID == nil, "no profile was armed")
    }
}
