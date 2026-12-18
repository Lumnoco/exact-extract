import ExactExtractCore
import ExactExtractTransport
import Foundation
import SwiftUI
import Testing
import UIKit

@testable import ExactExtract
@testable import ExactExtractStore

/// Takes the screenshots the iPad-layout work's acceptance is written in terms of.
///
/// ### Why this exists rather than a person pressing Cmd-S
///
/// Every acceptance criterion on the iPad-layout work is a screenshot — "portrait and
/// landscape, light and dark" — and **landscape could not be taken at all**.
/// That is the single reason the issue's remaining work sat parked:
///
/// * `xcrun simctl` has no rotate. It can set `ui appearance` and nothing else.
/// * Driving Simulator.app's own Cmd-← / Cmd-→ needs Accessibility permission
///   for whatever is sending the keystroke, and without it `osascript` fails
///   with "not allowed to send keystrokes".
/// * The simulator panel crash-looped on this toolchain (Xcode 27.0 beta).
///
/// * And **iPadOS 26 refuses to rotate programmatically anyway**:
///   `requestGeometryUpdate(.iOS(interfaceOrientations:))` returns
///   `UISceneErrorDomain Code=101`, "the current windowing mode does not allow
///   for programmatic changes to interface orientation".
///
/// So nothing is rotated. The app is laid out in a **window of the size in
/// question** instead, which needs no permission and no panel: the test target
/// is hosted by `ExactExtract.app` (`TEST_HOST`), so this is the real
/// application, the real `RootView`, and a real SwiftUI layout pass. Under
/// iPadOS 26's windowing an iPad app is resizable anyway, so a size is the
/// honest unit here — see ``capture(_:appearance:in:to:)``.
///
/// ### It is not part of the test suite
///
/// It asserts nothing about the app — it produces artefacts for a person to
/// look at — so it is off unless `EXACT_EXTRACT_SCREENSHOTS` is set. A "test"
/// that can only be judged by eye should not be able to fail a build, and
/// `tools/screenshots.sh` is the thing that runs it.
///
/// The flag only *enables* it; it carries no path. The test process is the app,
/// so the only place it may write is the app's own container, and that is where
/// it writes — `tools/screenshots.sh` reads them back out with
/// `simctl get_app_container`. Passing a path in would invite one that the
/// sandbox silently refuses.
///
/// ⚠️ **These are renders of a window, not framebuffer grabs.** Layout, type
/// size and colour are exactly what the app produced. What they cannot show is
/// anything drawn outside the app's own window — the status bar, the home
/// indicator, or a system alert sitting on top.
/// Whether capture was asked for. The suite is skipped entirely otherwise.
///
/// A free function rather than a static on ``ScreenshotHarness``: a `@Suite`
/// trait cannot refer to the type the macro is in the middle of expanding, and
/// the compiler says so with `circular reference resolving attached macro`.
private func screenshotCaptureRequested() -> Bool {
    ProcessInfo.processInfo.environment["EXACT_EXTRACT_SCREENSHOTS"] != nil
}

@Suite(
    "Screenshots",
    .serialized,
    .enabled(if: screenshotCaptureRequested(), "screenshot capture not requested")
)
@MainActor
struct ScreenshotHarness {

    /// Inside the app's container — see the note above. `Documents` because it
    /// is the one directory `simctl get_app_container … data` leads straight to.
    static var outputDirectory: URL {
        URL.documentsDirectory.appending(path: "screenshots", directoryHint: .isDirectory)
    }

    @Test("Capture every orientation and appearance")
    func captureAll() async throws {
        let directory = Self.outputDirectory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)

        let scene = try #require(
            UIApplication.shared.connectedScenes.first as? UIWindowScene,
            "no window scene — is the test host the app?")
        let screen = try #require(scene.windows.first).bounds.size
        let shortSide = min(screen.width, screen.height)
        let longSide = max(screen.width, screen.height)

        for canvas in [
            Canvas(slug: "landscape", size: CGSize(width: longSide, height: shortSide)),
            Canvas(slug: "portrait", size: CGSize(width: shortSide, height: longSide)),
        ] {
            for appearance in [UIUserInterfaceStyle.light, .dark] {
                let name = "\(deviceSlug())-\(canvas.slug)-\(appearance.slug).png"
                try await capture(
                    canvas, appearance: appearance, in: scene,
                    to: directory.appendingPathComponent(name))
            }
        }

        // Settings with sync paired: one sync that worked, then one
        // that found no server, so the status line shows both halves.
        let synced = RecordingSyncServer()
        let paired = isolatedModel(
            syncCredentials: InMemorySyncCredentialStore(.test), syncTransport: { _ in synced })
        await paired.start()
        while let running = paired.sync.running { await running.value }
        await synced.setStatus(401)
        paired.sync.requestSync()
        while let running = paired.sync.running { await running.value }
        try await capture(
            Canvas(slug: "landscape-settings-sync", size: CGSize(width: longSide, height: shortSide)),
            appearance: .light, in: scene,
            to: directory.appendingPathComponent(
                "\(deviceSlug())-landscape-settings-sync-light.png"),
            content: AnyView(SettingsView(model: paired)), settle: .milliseconds(500))
        try await capture(
            Canvas(slug: "landscape-sync-pairing", size: CGSize(width: longSide, height: shortSide)),
            appearance: .dark, in: scene,
            to: directory.appendingPathComponent(
                "\(deviceSlug())-landscape-sync-pairing-dark.png"),
            content: AnyView(NavigationStack { SyncPairingView(sync: paired.sync) }),
            settle: .milliseconds(500))
        await paired.stop()

        // ...and again with a shot actually running, in landscape only.
        //
        // **This is the state the landscape layout exists for.** Idle is the
        // easy case: no chart, nothing moving, and the screen fits whatever you
        // do. A running shot is when someone is reading it from across the
        // kitchen, and it is also when the dashboard grows its largest element.
        // Judging the layout on the idle screenshot would be judging it on the
        // one case that was never in question.
        try await captureRunning(
            CGSize(width: longSide, height: shortSide), in: scene, to: directory)
        try await captureProfiles(
            CGSize(width: longSide, height: shortSide), in: scene, to: directory)
        try await captureDone(
            CGSize(width: longSide, height: shortSide), in: scene, to: directory)
        try await captureSelect(
            CGSize(width: longSide, height: shortSide), in: scene, to: directory)

        // The read-only notice: the demo machine reporting a release
        // the app was never tested on.
        let untested = isolatedModel()
        await untested.simulatedMachine?.setRegister(LitaRegister.firmwareVersion, to: 216)
        try await capture(
            Canvas(
                slug: "landscape-untested-firmware",
                size: CGSize(width: longSide, height: shortSide)),
            appearance: .light, in: scene,
            to: directory.appendingPathComponent(
                "\(deviceSlug())-landscape-untested-firmware-light.png"),
            content: AnyView(DashboardView(model: untested)))

        // The curve editor, whole, on both tabs. The weight-vs-volume target study removed a row from its
        // Advanced form and there was no way to look at the result: simulator
        // taps did not land, so neither the sheet nor the tab could be reached
        // by hand. A tall canvas makes the Form lay out every section.
        for advanced in [false, true] {
            let editor = CurveEditorModel()
            editor.showsAdvanced = advanced
            try await capture(
                Canvas(slug: "curve-editor", size: CGSize(width: longSide, height: 3000)),
                appearance: .light, in: scene,
                to: directory.appendingPathComponent(
                    "\(deviceSlug())-curve-editor-\(advanced ? "advanced" : "basic")-light.png"),
                content: AnyView(CurveEditorView(model: editor)), settle: .milliseconds(500))
        }

        // Variable pressure has no chart, registers or loss list, only a note
        // saying so; advanced is the tab that would have had them.
        var variablePressure = SlotRecipe.starter
        variablePressure.mode = .variablePressure
        let variableEditor = CurveEditorModel(recipe: variablePressure)
        variableEditor.showsAdvanced = true
        try await capture(
            Canvas(slug: "curve-editor", size: CGSize(width: longSide, height: 3000)),
            appearance: .light, in: scene,
            to: directory.appendingPathComponent(
                "\(deviceSlug())-curve-editor-variable-advanced-light.png"),
            content: AnyView(CurveEditorView(model: variableEditor)), settle: .milliseconds(500))

        // The Clean popover and the temperature settings:
        // a popover and a Settings section, neither reachable by a tap here.
        let machine = isolatedModel()
        await machine.start()
        await machine.machineSettings.refresh()
        let readDeadline = ContinuousClock().now + .seconds(5)
        while ContinuousClock().now < readDeadline, machine.state.settings == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(machine.state.settings != nil, "the demo machine's settings were not read")
        try await capture(
            Canvas(slug: "clean", size: CGSize(width: 360, height: 300)),
            appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-clean-light.png"),
            content: AnyView(CleanControls(model: machine).padding(Theme.Spacing.page)),
            settle: .milliseconds(500))
        try await capture(
            Canvas(slug: "temperatures", size: CGSize(width: 600, height: 260)),
            appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-temperatures-light.png"),
            content: AnyView(
                Form { Section("Boiler temperatures") { TemperatureSettings(model: machine) } }),
            settle: .milliseconds(500))

        try await captureFreeRun(
            CGSize(width: longSide, height: shortSide), in: scene, to: directory)
    }

    /// The full-screen free run idle and mid-run, and the landscape dashboard
    /// around a live run. The screen is a full-screen cover, which a
    /// window render of the dashboard cannot show, so it is photographed on its
    /// own at the device's size.
    private func captureFreeRun(
        _ size: CGSize, in scene: UIWindowScene, to directory: URL
    ) async throws {
        let idle = isolatedModel()
        await idle.start()
        try await capture(
            Canvas(slug: "free-run-idle", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-free-run-idle-light.png"),
            content: AnyView(
                FreeRunScreen(model: idle, library: ProfileLibrary(defaults: isolatedDefaults("free-run")))),
            settle: .milliseconds(500))
        await idle.stop()

        let model = isolatedModel()
        // Every write but a stop is refused until the firmware release is
        // read; pressing Make right after start() raced it.
        await startReadingRelease(model)
        defer { Task { await model.stop() } }
        await model.confirmAction(address: LitaCoil.freeMode)
        await model.freeRun.start()
        try #require(model.freeRun.isRunning, "free run did not start: \(model.lastDenial ?? "no denial")")
        await model.freeRun.valueChanged(6)
        await model.freeRun.released()
        let deadline = ContinuousClock().now + .seconds(20)
        while ContinuousClock().now < deadline,
            !((model.state.telemetry?.pressure ?? 0) > 4.5 && model.samples.count >= 30)
        {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(model.state.isFreeRunInProgress, "the demo machine never reported a free run")
        try await capture(
            Canvas(slug: "free-run-live", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-free-run-live-light.png"),
            content: AnyView(
                FreeRunScreen(model: model, library: ProfileLibrary(defaults: isolatedDefaults("free-run")))),
            settle: .milliseconds(300))
        // The save sheet, on a run as one is usually steered: eased up
        // to 9 bar, held, let down to 6, then wound down to 0 and ended.
        let ramp = (0...9).map { FreeRunTrace.Point(clock: 1.5 + Double($0) / 2, value: 3 + Double($0) * 2 / 3) }
        let held = FreeRunTrace(
            priority: .pressure,
            points: [.init(clock: 0, value: 0)] + ramp + [
                .init(clock: 18.4, value: 7.5), .init(clock: 24.9, value: 6),
                .init(clock: 31.3, value: 0),
            ],
            endClock: 33)
        let draft = try #require(
            FreeRunDraft(trace: held, pumpedMl: 58.4, weight: 36.6, name: "Free run, 9 to 6 bar"))
        try await capture(
            Canvas(slug: "free-run-save", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-free-run-save-light.png"),
            content: AnyView(
                SaveFreeRunSheet(
                    library: ProfileLibrary(defaults: isolatedDefaults("free-run-save")), draft: draft)),
            settle: .milliseconds(500))
        // Last: closing the dashboard's window stops the model.
        try await capture(
            Canvas(slug: "landscape-free-run", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-landscape-free-run-light.png"),
            content: AnyView(DashboardView(model: model)),
            settle: .milliseconds(800))
    }

    /// The profile screens and the dashboard's armed-profile card,
    /// on seeded data: a coffee with a roast date and two profiles, one armed.
    private func captureProfiles(
        _ size: CGSize, in scene: UIWindowScene, to directory: URL
    ) async throws {
        let model = isolatedModel()
        // Every write but a stop is refused until the firmware release is
        // read; pressing Make right after start() raced it.
        await startReadingRelease(model)
        let store = try #require(model.store, "the model's store did not open")
        let (library, armed) = try await seedPresets(in: store, defaults: "screenshot-profiles")

        try await capture(
            Canvas(slug: "profiles", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-profiles-light.png"),
            content: AnyView(ProfileLibraryView(library: library, currentRecipe: armed.recipe)),
            settle: .milliseconds(500))
        try await capture(
            Canvas(slug: "profile-editor", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-profile-editor-light.png"),
            content: AnyView(
                ProfileEditorView(editor: ProfileEditorModel(profile: armed), library: library)),
            settle: .milliseconds(500))
        // Last: closing the dashboard's window stops the model.
        try await capture(
            Canvas(slug: "landscape-armed", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-landscape-armed-light.png"),
            content: AnyView(DashboardView(model: model, library: library)),
            settle: .milliseconds(800))
    }

    /// A coffee with a roast date and two presets, one armed.
    private func seedPresets(
        in store: ShotStore, defaults: String
    ) async throws -> (ProfileLibrary, ProfileRecord) {
        let bean = try await store.save(
            BeanRecord(
                name: "Ethiopia Guji Hambela", roaster: "Square Mile",
                roastedOn: Date().addingTimeInterval(-9 * 86_400)))
        let morning = ProfileRecord(
            recipe: SlotRecipe(
                name: "Guji 1:2 bloom", brewByWeight: true, weight: 36,
                stages: [
                    BrewStage(time: 8, bar: 3, priority: .pressure),
                    BrewStage(time: 25, bar: 9, priority: .pressure),
                    BrewStage(time: 10, bar: 6, priority: .pressure),
                ]),
            beanID: bean, dose: 18, grind: GrindSetting(value: 180),
            grindRPM: 800, notes: "Sweet at 9 bar. Go finer if it runs under 25 s.")
        var longer = morning
        longer.name = "Guji 1:2.5 lungo"
        longer.recipe.weight = 45
        _ = try await store.save(longer)
        let armedID = try await store.save(morning)
        try await store.markProfileUsed(id: armedID)

        let library = ProfileLibrary(defaults: isolatedDefaults(defaults))
        await library.attach(store)
        let armed = try #require(library.profiles.first { $0.id == armedID })
        library.arm(armed)
        return (library, armed)
    }

    /// Select with a profile armed: the recipe card's tiles, the
    /// last shot on this profile, and the Milo line. Then the card alone with a
    /// tile open and an override pending, since simulator taps do not land and
    /// the open state could not be reached any other way.
    private func captureSelect(
        _ size: CGSize, in scene: UIWindowScene, to directory: URL
    ) async throws {
        let model = isolatedModel()
        // Every write but a stop is refused until the firmware release is
        // read; pressing Make right after start() raced it.
        await startReadingRelease(model)
        defer { Task { await model.stop() } }
        let store = try #require(model.store, "the model's store did not open")
        let (library, armed) = try await seedPresets(in: store, defaults: "screenshot-select")
        let yesterday = Date().addingTimeInterval(-86_400)
        var shot = RecordedShot(
            startedAt: yesterday, endedAt: yesterday.addingTimeInterval(27.4),
            flags: .litaLA, profileID: armed.id,
            samples: [ShotSample(time: 27.4, pressure: 9, flow: 2, weight: 36.2, brewTemperature: 93)])
        shot.grind = GrindSetting(value: 180)
        _ = try await store.save(shot)

        try await capture(
            Canvas(slug: "landscape-select", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-landscape-select-light.png"),
            content: AnyView(DashboardView(model: model, library: library)),
            settle: .milliseconds(800))

        // The clone sheet, with a second coffee to choose.
        _ = await library.addBean(
            BeanRecord(
                name: "Kenya Kiambu AA", roaster: "Tim Wendelboe",
                roastedOn: Date().addingTimeInterval(-3 * 86_400)))
        try await capture(
            Canvas(slug: "clone-sheet", size: CGSize(width: 700, height: 900)),
            appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-clone-sheet-light.png"),
            content: AnyView(CloneProfileSheet(profile: armed, library: library)),
            settle: .milliseconds(600))

        library.overrides = RecipeOverrides(grind: 176, rpm: 900, dose: 18.5, yield: 38)
        for tile in RecipeTile.allCases {
            try await capture(
                Canvas(slug: "recipe-\(tile.rawValue)", size: CGSize(width: 900, height: 330)),
                appearance: .light, in: scene,
                to: directory.appendingPathComponent(
                    "\(deviceSlug())-recipe-\(tile.rawValue)-open-light.png"),
                content: AnyView(
                    RecipeCard(model: model, library: library, lastShot: LastShotSummary(shot), open: tile)
                        .card(padding: Theme.Spacing.page, radius: Theme.Radius.panel)
                        .padding()),
                settle: .milliseconds(400))
        }
    }

    /// The done state with a profile armed: the stopped shot over
    /// the target, and the grinder card as the adjustment (dial, Set on Milo,
    /// Save). Yesterday's shot is in the store for the previous-shot toggle.
    ///
    /// Yesterday's shot is seeded into the store, not pulled: a weight shot
    /// needs a scale the demo machine may not see. This morning's is
    /// a real shot, started and stopped the way the running capture does it.
    private func captureDone(
        _ size: CGSize, in scene: UIWindowScene, to directory: URL
    ) async throws {
        let model = isolatedModel()
        // Every write but a stop is refused until the firmware release is
        // read; pressing Make right after start() raced it.
        await startReadingRelease(model)
        defer { Task { await model.stop() } }
        let store = try #require(model.store, "the model's store did not open")
        let (library, armed) = try await seedPresets(in: store, defaults: "screenshot-done")
        let yesterday = Date().addingTimeInterval(-86_400)
        let trace = stride(from: 0.0, through: 48.0, by: 0.5).map { t in
            ShotSample(
                time: t, pressure: t < 8 ? 3 : t < 33 ? 9 : 6, flow: t < 8 ? 1 : 2,
                weight: max(0, (t - 10) * 0.95), brewTemperature: 93)
        }
        let yesterdayShot = RecordedShot(
            startedAt: yesterday, endedAt: yesterday.addingTimeInterval(48),
            flags: .litaLA, profileID: armed.id, samples: trace)
        _ = try await store.save(yesterdayShot)

        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        let deadline = ContinuousClock().now + .seconds(20)
        while ContinuousClock().now < deadline,
            !(model.state.shot.isRunning && model.samples.count >= 30)
        {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(model.state.shot.isRunning, "the demo machine never started a shot")
        await model.emergencyStop()
        let stopDeadline = ContinuousClock().now + .seconds(10)
        while ContinuousClock().now < stopDeadline, !model.isExtractionPaused {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(model.isExtractionPaused, "STOP did not leave a finished shot on screen")
        try await capture(
            Canvas(slug: "landscape-done", size: size), appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-landscape-done-light.png"),
            content: AnyView(DashboardView(model: model, library: library)),
            settle: .milliseconds(800))

        // History's chart draws the same lines as the live one.
        try await capture(
            Canvas(slug: "shot-chart", size: CGSize(width: 900, height: 320)),
            appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-shot-chart-light.png"),
            content: AnyView(ShotChart(shot: yesterdayShot).padding()),
            settle: .milliseconds(400))
    }

    /// Drive a real shot, then photograph the dashboard while it runs.
    ///
    /// The shot is started through the **control path the buttons use** — the
    /// control switch, then a press on the shot coil —
    /// rather than by poking the recorder, for the same reason the app tests do
    /// it that way: a screenshot of a state the app cannot actually reach is
    /// worth nothing.
    ///
    /// Built through `isolatedModel()` like every other app test, and for a
    /// reason this file is the named precedent for: `tools/check_test_isolation.py`
    /// exists because *"a `connection.scaleSource` written by hand to take a
    /// screenshot once failed two unrelated tests on the next run"*. A bare
    /// `DashboardModel()` inherits whatever happens to be on the simulator, so
    /// screenshots taken that way are not reproducible either — the same
    /// command would produce a different picture on a different machine.
    private func captureRunning(
        _ size: CGSize, in scene: UIWindowScene, to directory: URL
    ) async throws {
        let model = isolatedModel()
        // Every write but a stop is refused until the firmware release is
        // read; pressing Make right after start() raced it.
        await startReadingRelease(model)
        defer { Task { await model.stop() } }

        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))

        // Wait for the machine to report a running shot, and then for the trace
        // to be worth photographing — a chart with two points in it says nothing
        // about whether the chart is big enough.
        let deadline = ContinuousClock().now + .seconds(20)
        while ContinuousClock().now < deadline,
            !(model.state.shot.isRunning && model.samples.count >= 60)
        {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(
            model.state.shot.isRunning,
            "the demo machine never started a shot — nothing to photograph")

        for appearance in [UIUserInterfaceStyle.light, .dark] {
            let name = "\(deviceSlug())-landscape-running-\(appearance.slug).png"
            try await capture(
                Canvas(slug: "landscape-running", size: size), appearance: appearance,
                in: scene, to: directory.appendingPathComponent(name),
                content: AnyView(DashboardView(model: model)),
                settle: .milliseconds(300))
        }

        // The paused shot is photographed separately, below: this model stops
        // when its capture window closes (`DashboardView.onDisappear`).
        let short = min(size.width, size.height)
        let long = max(size.width, size.height)
        for canvas in [
            Canvas(slug: "landscape-paused", size: CGSize(width: long, height: short)),
            Canvas(slug: "portrait-paused", size: CGSize(width: short, height: long)),
        ] {
            try await capturePaused(canvas, in: scene, to: directory)
        }
    }

    /// Run a shot, STOP it, and photograph the paused dashboard: the only state
    /// in which Resume and Reset appear.
    ///
    /// One model per picture. Each capture closes its window when done, which
    /// stops the model (`DashboardView.onDisappear`); a STOP sent after that
    /// reaches nothing, which is how the first draft of this failed.
    private func capturePaused(
        _ canvas: Canvas, in scene: UIWindowScene, to directory: URL
    ) async throws {
        let model = isolatedModel()
        // Every write but a stop is refused until the firmware release is
        // read; pressing Make right after start() raced it.
        await startReadingRelease(model)
        defer { Task { await model.stop() } }
        await model.setControlEnabled(true)
        await model.confirmAction(address: LitaCoil.make)
        await model.send(.pressCoil(address: LitaCoil.make))
        let deadline = ContinuousClock().now + .seconds(20)
        while ContinuousClock().now < deadline,
            !(model.state.shot.isRunning && model.samples.count >= 30)
        {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(model.state.shot.isRunning, "the demo machine never started a shot")
        await model.emergencyStop()
        let stopDeadline = ContinuousClock().now + .seconds(10)
        while ContinuousClock().now < stopDeadline, !model.isExtractionPaused {
            try await Task.sleep(for: .milliseconds(100))
        }
        try #require(
            model.isExtractionPaused,
            "STOP did not leave a paused shot: \(model.lastDenial ?? "no denial")")
        try await capture(
            canvas, appearance: .light, in: scene,
            to: directory.appendingPathComponent("\(deviceSlug())-\(canvas.slug)-light.png"),
            content: AnyView(DashboardView(model: model)),
            settle: .milliseconds(300))
    }

    /// A size to lay the app out at, and what to call the file.
    struct Canvas {
        let slug: String
        let size: CGSize
    }

    /// Lay the real `RootView` out at `canvas.size` in a window of its own, and
    /// photograph it.
    ///
    /// ### Why a window rather than rotating the device
    ///
    /// **iPadOS 26 refuses programmatic rotation.**
    /// `UIWindowScene.requestGeometryUpdate(.iOS(interfaceOrientations:))` comes
    /// back with `UISceneErrorDomain Code=101, "The current windowing mode does
    /// not allow for programmatic changes to interface orientation"` — a
    /// platform change, not something to work around with a longer wait.
    ///
    /// That refusal is also the argument for doing it this way. Under that same
    /// windowing mode an iPad app is a **resizable window**, so "landscape" is
    /// not a device state the app is placed into — it is a wide, short canvas
    /// the app must lay out well at, and the user can produce any other. Sizing
    /// a window is therefore a *more* faithful model of iPadOS 26 than rotating
    /// a device would have been, and it generalises to every size in between.
    ///
    /// ⚠️ **What this does not reproduce:** the window is not the one the user
    /// sees, so safe-area insets are the host window's, and nothing the system
    /// draws outside the app — status bar, home indicator — is in the picture.
    /// Trust it for layout, type and colour; not for chrome.
    ///
    /// The technique is checked rather than assumed: the portrait capture is
    /// taken at the device's own size, so it can be compared against a plain
    /// `xcrun simctl io … screenshot` of the same screen. If those two disagree,
    /// this is lying and the landscape one cannot be trusted either.
    private func capture(
        _ canvas: Canvas, appearance: UIUserInterfaceStyle,
        in scene: UIWindowScene, to url: URL,
        content: AnyView? = nil,
        settle: Duration = .milliseconds(1500)
    ) async throws {
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: canvas.size)
        window.overrideUserInterfaceStyle = appearance
        window.rootViewController = UIHostingController(
            rootView: content ?? AnyView(DashboardView(model: isolatedModel())))
        // Visible, not merely built: an offscreen window does not run SwiftUI's
        // `.task`, so the dashboard would be photographed before its model had
        // started and every reading would be a placeholder.
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        // The demo machine reports at 10 Hz and the dashboard draws what it is
        // told, so this is waiting for real telemetry to arrive rather than
        // padding for luck. Short of it, the tiles read as dashes. A caller that
        // has *already* driven the model into the state it wants passes a
        // shorter one — it only needs a layout pass, not a warm-up.
        try await Task.sleep(for: settle)
        window.layoutIfNeeded()

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let data = renderer.pngData { context in
            // `drawHierarchy` is the accurate one — it includes what the system
            // composites, which here means the material behind every card — but
            // it can only photograph what is on screen, and this window is
            // deliberately larger than the screen in one dimension. So: try it,
            // and fall back to the layer tree, which has no such limit.
            if !window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) {
                window.layer.render(in: context.cgContext)
            }
        }
        try data.write(to: url)
    }

    private func deviceSlug() -> String {
        UIDevice.current.name
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .lowercased()
    }
}

extension UIUserInterfaceStyle {
    fileprivate var slug: String {
        switch self {
        case .dark: "dark"
        default: "light"
        }
    }
}
