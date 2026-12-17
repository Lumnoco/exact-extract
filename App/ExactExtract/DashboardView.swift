import ExactExtractStore
import SwiftUI
import UIKit

/// The read-only telemetry dashboard (M1).
///
/// Everything here renders ``MachineState`` and nothing else. There are no
/// controls: M1 is a read-only companion, and a stray tap that starts a shot
/// while someone's hand is under the group is not a bug worth risking for a
/// milestone that does not need it. Control is M2, behind the safety gate in
///
/// One thing is *not* in the scroll view: ``ShotBar``, which pins to the bottom
/// while a shot is running. See that type for why.
struct DashboardView: View {

    @State private var model: DashboardModel
    @State private var showingHistory = false
    /// What Start shot runs. Here rather than on the model, which is
    /// at its stored-property ceiling (`tools/check_model_size.py`).
    @State private var shotCurve = CurveEditorModel()
    /// The saved profiles and the armed one. Arming loads the
    /// profile's curve into ``shotCurve``, which is still what Start uploads.
    @State private var library: ProfileLibrary
    @State private var showingProfiles = false
    @State private var editingProfile: ProfileEditorModel?
    @State private var showingSettings = false
    /// The previous shot on this profile, drawn grey: off unless asked for
    /// (owner).
    @State private var showsComparison = false
    /// How the run on screen was started, from the machine's run-status coils.
    /// Kept after the run ends, so the done state still knows a manual run
    /// from a profiled one.
    @State private var runOrigin: RunOrigin?
    /// The stage timeline's live position and where the profile's last shot
    /// stopped.
    private func stageTimeline(phase: ShotPhase) -> StageTimeline {
        StageTimeline(
            runningAt: phase == .running ? model.displayedElapsed : nil,
            expectedEnd: lastShot?.seconds,
            stopLabel: library.armed.map { StageTimeline.stopLabel($0.target) })
    }

    /// The armed preset's latest filed shot, drawn grey behind the live one.
    @State private var comparison: ComparisonShot?
    /// The same shot, summarised for the recipe card's last-shot line.
    @State private var lastShot: LastShotSummary?
    /// The profile being copied for another coffee.
    @State private var cloningProfile: ProfileRecord?

    /// Normally builds its own model; a caller may supply one instead.
    ///
    /// The app always takes the default — `RootView` rebuilds this view (and
    /// therefore the model, and therefore both links) when the connection
    /// choice changes, and that is the only lifecycle there is.
    ///
    /// The parameter exists for ``ScreenshotHarness``, which has to photograph
    /// this screen **mid-shot**: that is the state the landscape layout exists
    /// for, and a model this view built privately cannot be driven into it from
    /// outside. Same seam, and the same reasoning, as `isolatedModel()` in the
    /// app tests — a screen whose interesting states cannot be reached is a
    /// screen nobody can check.
    init(model: DashboardModel? = nil, library: ProfileLibrary? = nil) {
        _model = State(initialValue: model ?? DashboardModel())
        _library = State(initialValue: library ?? ProfileLibrary())
    }

    /// Load the armed profile's curve onto Start.
    private func loadArmedCurve() {
        if let armed = library.armed { shotCurve.recipe = armed.recipe }
    }

    /// Edit the armed profile, or, with none armed, save Start's curve as one.
    private func editArmedProfile() {
        if var armed = library.armed {
            // What is on Start, which may have been edited since arming.
            armed.recipe = shotCurve.recipe
            editingProfile = ProfileEditorModel(profile: armed)
        } else {
            editingProfile = ProfileEditorModel(newFrom: shotCurve.recipe)
        }
    }

    /// Watched only for the move to `.background`. An extraction is
    /// archived when the operator presses Reset, so one they paused and walked
    /// away from is still open when the app is swiped away or jetsammed — and
    /// nothing in this view ever tore the model down to catch it. See
    /// ``DashboardModel/archiveOpenExtractionBeforeSuspension()`` for what iOS
    /// does and does not promise about that transition.
    @Environment(\.scenePhase) private var scenePhase

    /// Idle-timer policy: awake in the foreground, and always during a shot.
    static func keepsScreenAwake(running: Bool, phase: ScenePhase) -> Bool {
        running || phase == .active
    }

    private var isRunning: Bool { model.state.shot.isRunning }

    var body: some View {
        // A `VStack`, not `.safeAreaInset`. The inset version reads better and
        // is wrong here in two ways: the scroll view keeps drawing underneath
        // the inset, so a live chart scrolled visibly through the strip below
        // the STOP button, and `.background(_:ignoresSafeAreaEdges:)` does not
        // expand inside inset content, so that strip could not be covered.
        // Stacking makes the scroll view genuinely shorter, which is also the
        // safer arrangement: page content cannot end up under the one control
        // with a deadline on it.
        GeometryReader { proxy in
            let compact = Self.prefersCompactColumns(proxy.size)
            let columned = compact || Self.prefersColumns(proxy.size)
            VStack(spacing: 0) {
                if compact {
                    compactColumns(in: proxy.size)
                } else if columned {
                    columns(in: proxy.size)
                } else {
                    singleColumn
                    // ``ShotBar`` is the **single column's** answer to the live-shot screen fix,
                    // and only its answer. That screen is one long scroll with
                    // STOP most of the way down it, so the bar exists to carry
                    // STOP — plus the four things being watched, the SIMULATED
                    // chip and a dropped link — somewhere they cannot scroll
                    // away.
                    //
                    // In two columns none of that is true. Nothing scrolls
                    // away: the clock, the readings and STOP are all held on
                    // screen by the layout itself, so every item on the bar is
                    // already visible a few inches above it. Owner, seeing it:
                    // *"having the stop button visible twice is not necessary —
                    // the card on the bottom is repeated data / buttons."* So
                    // the wide layout does not build one.
                    if isRunning { ShotBar(model: model) }
                }
            }
            // Carries whichever surface is at the bottom down through the home
            // indicator, so the screen has a floor in every state.
            .background(
                isRunning && !columned ? Theme.cardBackground : Theme.pageBackground,
                ignoresSafeAreaEdges: .bottom)
            // One button shape for the whole app: a rounded rectangle, never
            // the capsule iOS 26 defaults to. Set here, at the
            // dashboard's root, so its sheets and popovers inherit it too. The
            // radius is explicit because the system's own `.roundedRectangle`
            // still rounds a small button into a pill.
            .buttonBorderShape(.roundedRectangle(radius: Theme.Radius.button))
        }
        .animation(.snappy(duration: 0.2), value: isRunning)
        .task { await model.start() }
        // The store opens during `start()`; the library follows it.
        .task(id: model.store == nil) {
            // A replay's default target follows whether the machine can weigh
            //.
            library.weightShotRefusal = { [model] in model.weightShotRefusal }
            await library.attach(model.store)
            loadArmedCurve()
        }
        // The library reads its coffees once, when the store opens. A sync
        // that brought rows in has to make it read again, as History does,
        // or a newly paired device shows none until relaunch.
        .task(id: model.sync.pulledGeneration) {
            guard model.sync.pulledGeneration > 0 else { return }
            await library.reload()
        }
        // Hold the display awake whenever the app is in the foreground
        // (began as shot-only in). The dashboard is read from
        // across a bench, so a dim-and-lock mid-session loses the number. A
        // running shot still holds it regardless of phase. Backgrounding
        // restores the system default so other apps are unaffected.
        .onChange(of: [isRunning, scenePhase == .active], initial: true) { _, _ in
            UIApplication.shared.isIdleTimerDisabled = Self.keepsScreenAwake(running: isRunning, phase: scenePhase)
        }
        .onChange(of: model.state.latestStatusCoils) { _, coils in
            if let origin = RunOrigin.from(statusCoils: coils) { runOrigin = origin }
        }
        // A new run's origin is unknown until the coils report it, about one
        // poll; until then it is treated as the app's (target shown).
        .onChange(of: isRunning) { _, running in
            if running, RunOrigin.from(statusCoils: model.state.latestStatusCoils) == nil { runOrigin = nil }
        }
        .task(id: [library.armed?.id ?? -1, Int64(model.savedShotCount)]) {
            await loadComparison()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            // This view is only removed when the connection choice changes and
            // `RootView` rebuilds it. Tear the old links down first —
            // `stop()` disconnects both radios and archives any open extraction
            // — so the fresh model does not come up beside a still-live one.
            let model = model
            Task { await model.stop() }
        }
        // The data-loss net from the data-loss net, and nothing more — the model does not
        // clear anything here, so Reset is still what ends an extraction.
        //
        // Not `initial: true`: the phase is already `.active` at launch and
        // there is nothing open to save, so firing on the initial value would
        // only add a call that always declines.
        //
        // Called synchronously rather than from a `Task`, because the method's
        // first act is to take a background-task assertion and that has to
        // happen before the app can be suspended.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.archiveOpenExtractionBeforeSuspension() }
            // The foreground sync. Launch is covered by `start()`.
            if phase == .active { model.sync.requestSync() }
        }
        .sheet(isPresented: $showingHistory) {
            HistoryView(store: model.store, sync: model.sync)
        }
        .sheet(item: $cloningProfile) { profile in
            CloneProfileSheet(profile: profile, library: library) { copy in
                shotCurve.recipe = copy.recipe
            }
        }
        .sheet(isPresented: $showingProfiles) {
            ProfileLibraryView(library: library, currentRecipe: shotCurve.recipe) { armed in
                shotCurve.recipe = armed.recipe
            }
        }
        .sheet(item: $editingProfile) { editor in
            ProfileEditorView(editor: editor, library: library) { saved in
                library.arm(saved)
                shotCurve.recipe = saved.recipe
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsView(model: model)
        }
    }

    // MARK: Layout

    /// Whether to split the dashboard into two columns.
    ///
    /// **A measurement, not an orientation and not a size class.** Both are the
    /// wrong instrument here:
    ///
    /// * `horizontalSizeClass` is `.regular` on a 13-inch iPad in *both*
    ///   orientations, so it cannot tell the two apart at all — and the two are
    ///   the whole question.
    /// * Asking the device for its orientation is worse on iPadOS 26, where an
    ///   iPad app is a **resizable window**. There is no orientation to ask
    ///   about; there is a canvas, and the user can make it any shape they
    ///   like. (The system says so out loud: a programmatic rotation request
    ///   comes back `UISceneErrorDomain Code=101`, "the current windowing mode
    ///   does not allow for programmatic changes to interface orientation".)
    ///
    /// So the question asked is the one that actually matters: *is this canvas
    /// wide enough to be worth two columns, and short enough to need them?*
    /// A half-screen window and a portrait iPad both answer no and keep the
    /// single column they are already tuned for.
    ///
    /// 900 is a floor rather than a device: the narrower column below wants
    /// ~480 points to keep its reading tiles two-up, and a chart under ~400 is
    /// not worth splitting the screen for.
    static func prefersColumns(_ size: CGSize) -> Bool {
        size.width >= 900 && size.width > size.height
    }

    /// The landscape phone, checked before ``prefersColumns(_:)``.
    ///
    /// Decided on measured height, not on the device, so a short iPad window
    /// gets it too. 600 sits between the tallest landscape phone
    /// (440, a Pro Max) and the shortest landscape iPad (744, a mini). Under
    /// 600 wide there is no room for a chart beside the action card.
    static func prefersCompactColumns(_ size: CGSize) -> Bool {
        size.width > size.height && size.height < 600 && size.width >= 600
    }

    /// The phone, and any iPad canvas taller than it is wide.
    ///
    /// Capped and centred, because everything inside grows to fill whatever it
    /// is given and an uncapped iPad column meant one enormously stretched
    /// phone layout.
    private var singleColumn: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.page) {
                DashboardHeader(
                    model: model, showProfiles: { showingProfiles = true },
                    showHistory: { showingHistory = true },
                    showSettings: { showingSettings = true })
                MachineTroubleCard(model: model)
                ReadOnlyFirmwareNotice(model: model)
                if model.state.hasWarningToShow { MachineWarningBanner(model: model) }
                ShotClockCard(model: model)
                MachineReadings(model: model)
                ScalePanel(model: model)
                if !model.samples.isEmpty || !model.scaleSamples.isEmpty {
                    LiveShotChartCard(model: model)
                }
                ControlPanel(
                    model: model, shotCurve: shotCurve, library: library,
                    showProfiles: { showingProfiles = true }, editArmedProfile: editArmedProfile)
                DashboardFooter(model: model)
            }
            .padding()
            .frame(maxWidth: Theme.contentMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.pageBackground)
    }

    /// **The landscape iPad, which is how this app is actually used**: the
    /// device sits on top of the machine, horizontally, and is read from across
    /// the kitchen while a shot runs (owner, 2026-09-12).
    ///
    /// Three states, from the owner's review of the first pass:
    ///
    /// * **Select**: the profile list is open, and the screen is the profile:
    ///   its target curve, its steps, the grinder, and the coffee.
    /// * **Running**: the list folds away so the chart gets the width, and the
    ///   shot draws over its target.
    /// * **Done** (finished or stopped): the shot against the target, and the
    ///   grinder card becomes the adjustment.
    ///
    /// The machine's run-status coils decide what a run is, not the app's own
    /// buttons: an M press on the machine is a manual run, shown without the
    /// profile's target (owner, 2026-09-27; ``RunOrigin``).
    ///
    /// **STOP is in the action card in every state, outside any scroll view**:
    /// it is the one control with a deadline on it, and a panic
    /// control is never taken away.
    private func columns(in size: CGSize) -> some View {
        let phase = ShotPhase.current(isRunning: isRunning, shotOnScreen: model.canClearShotView)
        let origin = phase == .select ? nil : runOrigin
        let plan = CurvePlan.make(from: shotCurve.recipe)
        // The sidebar runs the full height beside everything else, and the
        // header is a card at the top of the right-hand column.
        return HStack(alignment: .top, spacing: Theme.Spacing.card) {
                if phase == .select {
                    ProfileRail(
                        library: library,
                        select: { profile in
                            library.arm(profile)
                            shotCurve.recipe = profile.recipe
                        },
                        manage: { showingProfiles = true },
                        showHistory: { showingHistory = true },
                        showSettings: { showingSettings = true })
                    .frame(width: Self.railWidth(for: size))
                }
                VStack(spacing: Theme.Spacing.card) {
                    LandscapeHeader(model: model, library: library)
                        .padding(.horizontal, Theme.Spacing.page)
                        .padding(.vertical, Theme.Spacing.small)
                        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
                    MachineTroubleCard(model: model)
                    ReadOnlyFirmwareNotice(model: model)
                    if model.state.hasWarningToShow { MachineWarningBanner(model: model) }
                    ProfileTitle(
                        library: library, shotCurve: shotCurve, edit: editArmedProfile,
                        clone: phase == .select ? { cloningProfile = library.armed } : nil,
                        showsComparison: comparison != nil ? $showsComparison : nil,
                        elapsed: model.displayedElapsed, weight: model.currentWeight,
                        showsShot: phase != .select, origin: origin)
                    BrewChart(
                        samples: model.samples, scaleSamples: model.scaleSamples, plan: plan,
                        showsTarget: origin?.followsProfile ?? true,
                        comparison: comparison, showsComparison: $showsComparison,
                        ceiling: model.chartCeiling, elapsed: model.displayedElapsed,
                        showsClamp: !model.saturatedThisShot.isEmpty,
                        stages: stageTimeline(phase: phase)
                    ) {
                        if origin == .manual {
                            Text("Manual run from the M button: no profile target.")
                                .provenanceNote()
                        } else if origin == .freeRun {
                            Text("Free run from the slider: no profile target.")
                                .provenanceNote()
                        } else {
                            if origin == .machineButton {
                                Text(
                                    "Started on the machine. The target is the curve last sent from "
                                        + "this app.")
                                    .provenanceNote()
                            }
                        }
                    }
                    HStack(alignment: .top, spacing: Theme.Spacing.card) {
                        Group {
                            if phase == .running {
                                LiveReadouts(
                                    model: model, plan: plan, origin: origin
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .card(padding: Theme.Spacing.page, radius: Theme.Radius.panel)
                            } else {
                                GrinderCard(
                                    model: model, library: library, phase: phase, origin: origin,
                                    lastShot: lastShot, edit: editArmedProfile)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .layoutPriority(1)
                        ActionCard(model: model, library: library, shotCurve: shotCurve, phase: phase)
                        .frame(width: Self.actionCardWidth(for: size))
                    }
                    // Three buttons tall, set by the action card; the chart takes
                    // the rest (owner, 2026-09-27). It grows only if STOP has a
                    // refusal to show, which must never be cut off.
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        .padding()
        .background(Theme.pageBackground)
        .animation(.snappy(duration: 0.2), value: phase)
    }

    /// **The landscape phone**: the iPad's three phases side by side
    /// instead of stacked. ``columns(in:)`` stacks a header, the title and a
    /// three-button action row, which leaves a 440-point phone a ~50-point
    /// chart. Here the chart has the middle at full height and the action card
    /// holds the right edge, so STOP is outside any scroll view and never
    /// moves.
    ///
    /// Before a shot the profile list is on the left, as on the iPad, so the
    /// first screen says what Start will run; it folds away once a shot starts.
    /// Above the action card, as on the iPad: the live numbers during a shot,
    /// the grinder card, stacked, before and after one. The temperatures are in
    /// the header, as on the iPad (owner).
    private func compactColumns(in size: CGSize) -> some View {
        let phase = ShotPhase.current(isRunning: isRunning, shotOnScreen: model.canClearShotView)
        let origin = phase == .select ? nil : runOrigin
        let plan = CurvePlan.make(from: shotCurve.recipe)
        return HStack(alignment: .top, spacing: Theme.Spacing.small) {
                if phase == .select {
                    ProfileRail(
                        library: library,
                        select: { profile in
                            library.arm(profile)
                            shotCurve.recipe = profile.recipe
                        },
                        manage: { showingProfiles = true },
                        showHistory: { showingHistory = true },
                        showSettings: { showingSettings = true })
                    .frame(width: Self.compactRailWidth(for: size))
                }
              VStack(spacing: Theme.Spacing.small) {
                LandscapeHeader(model: model, library: library, compact: true)
                    .padding(.horizontal, Theme.Spacing.card)
                    .padding(.vertical, Theme.Spacing.tight)
                    .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.panel))
                HStack(alignment: .top, spacing: Theme.Spacing.small) {
                    VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                        MachineTroubleCard(model: model)
                        ReadOnlyFirmwareNotice(model: model)
                        if model.state.hasWarningToShow { MachineWarningBanner(model: model) }
                        ProfileTitle(
                            library: library, shotCurve: shotCurve, edit: editArmedProfile,
                            showsComparison: comparison != nil ? $showsComparison : nil,
                            elapsed: model.displayedElapsed, weight: model.currentWeight,
                            showsShot: phase != .select, origin: origin, compact: true)
                        BrewChart(
                            samples: model.samples, scaleSamples: model.scaleSamples, plan: plan,
                            showsTarget: origin?.followsProfile ?? true,
                            comparison: comparison, showsComparison: $showsComparison,
                            ceiling: model.chartCeiling, elapsed: model.displayedElapsed,
                            showsClamp: !model.saturatedThisShot.isEmpty,
                            stages: stageTimeline(phase: phase)
                        ) {
                            if origin == .manual {
                                Text("Manual run from the M button: no profile target.")
                                    .provenanceNote()
                            } else if origin == .freeRun {
                                Text("Free run from the slider: no profile target.")
                                    .provenanceNote()
                            } else {
                                if origin == .machineButton {
                                    Text(
                                        "Started on the machine. The target is the curve last sent from "
                                            + "this app.")
                                        .provenanceNote()
                                }
                            }
                        }
                    }
                    VStack(spacing: Theme.Spacing.small) {
                        if phase == .running {
                            LiveReadouts(
                                model: model, plan: plan, origin: origin, compact: true
                            )
                            .frame(maxHeight: .infinity, alignment: .top)
                            .card(padding: Theme.Spacing.small, radius: Theme.Radius.panel)
                        } else {
                            GrinderCard(
                                model: model, library: library, phase: phase, origin: origin,
                                lastShot: lastShot, edit: editArmedProfile, compact: true)
                        }
                        // Hugs its three buttons, at the bottom where a thumb is.
                        ActionCard(model: model, library: library, shotCurve: shotCurve, phase: phase, compact: true)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(width: Self.compactActionWidth(for: size))
                }
            }
        }
        .padding(Theme.Spacing.small)
        .background(Theme.pageBackground)
        .animation(.snappy(duration: 0.2), value: phase)
    }

    /// Narrower than the iPad's: the chart beside it needs the width more.
    static func compactRailWidth(for size: CGSize) -> CGFloat {
        min(240, max(180, size.width * 0.22))
    }

    static func compactActionWidth(for size: CGSize) -> CGFloat {
        min(280, max(220, size.width * 0.28))
    }

    static func railWidth(for size: CGSize) -> CGFloat {
        min(300, max(240, size.width * 0.2))
    }

    /// Start over STOP, with Resume and Reset half-width under it.
    static func actionCardWidth(for size: CGSize) -> CGFloat {
        min(420, max(320, size.width * 0.28))
    }

    /// The armed preset's latest filed shot, for the grey trace. Reloaded when
    /// the preset changes or a shot is filed, which is when starting shot 2
    /// turns shot 1 into the comparison.
    private func loadComparison() async {
        guard let store = model.store, let profileID = library.armed?.id,
            let shotID = try? await store.latestShotID(forProfile: profileID),
            let shot = try? await store.shot(id: shotID)
        else {
            comparison = nil
            lastShot = nil
            return
        }
        comparison = ComparisonShot(shot)
        lastShot = LastShotSummary(shot)
    }
}

#Preview {
    DashboardView()
}
