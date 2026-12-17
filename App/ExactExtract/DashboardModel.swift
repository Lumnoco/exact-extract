import ExactExtractCore
import ExactExtractStore
import ExactExtractTransport
import Foundation
import Observation

/// A ``ShotSample`` with an identity, for `ForEach`.
///
/// The sample type itself lives in `ExactExtractTransport` so its accumulation
/// rules can be unit-tested without a UI; `Identifiable` is a SwiftUI concern
/// and stays here.
struct PlottedSample: Identifiable {
    let id: Int
    let sample: ShotSample

    var time: Double { sample.time }
    var pressure: Double { sample.pressure }
    var flow: Double { sample.flow }
}

/// A ``ScaleSample`` with an identity, for `ForEach`. Same reasoning as
/// ``PlottedSample``.
struct PlottedScaleSample: Identifiable {
    let id: Int
    let sample: ScaleSample

    var time: Double { sample.time }
    var weight: Double { sample.weight }
    var flowRate: Double { sample.flowRate }
}

/// What the dashboard binds to.
///
/// Deliberately thin. It owns no machine state of its own: ``state`` is
/// whatever ``LitaSession``'s reducer says, copied over on each event. The one
/// thing it adds is history — the reducer keeps only the latest report, and a
/// graph needs the series.
///
/// It never infers. If the machine has not reported a shot time, there is no
/// shot, however many buttons have been pressed.
@MainActor
@Observable
final class DashboardModel {

    private(set) var state = MachineState()
    private(set) var lastEventDescription: String?

    /// The current shot's series. Accumulation rules — when to append, when to
    /// clear — live in ``ShotRecorder``, which is tested; this class only
    /// forwards events to it.
    private var recorder = ShotRecorder()

    var samples: [PlottedSample] {
        recorder.samples.enumerated().map { PlottedSample(id: $0.offset, sample: $0.element) }
    }

    /// True when the link underneath is a ``SimulatedLitaPeripheral``.
    ///
    /// Surfaced in the UI as a badge. A dashboard full of invented numbers that
    /// looks exactly like a dashboard full of real ones is a trap for anyone
    /// reading a screenshot later, including us.
    let isSimulated: Bool

    private let session: LitaSession
    private let demo: DemoMachineDriver?
    private var pump: Task<Void, Never>?


    /// The frame journal's switch on ``session``, on its own type
    ///.
    private let frameJournal: FrameJournalSwitch

    // MARK: The scale

    /// Weight reaches this app by **one of two routes**, and which one is
    /// correct is a fact about how the user paired their scale.
    ///
    /// **When the scale is bound to the Lita as an accessory, the app cannot
    /// open a link to it at all.** A BLE peripheral does not advertise while it
    /// is connected to something else, so a scan finds nothing — confirmed on
    /// the owner's machine, twice, with the scale powered on and in the room
    /// (Run 09). The app's own link requires an *unbound* scale.
    ///
    /// In the bound configuration the reading arrives anyway, because the
    /// machine relays it: **registers 8 and 11 carry scale mass at 0.1 g**, live
    /// even at idle (``ConnectionPreferences/ScaleSource/machineRelay``). It is
    /// the route the owner's setup uses.
    ///
    /// Scale and machine state are never conflated in the UI — but under the
    /// relay they genuinely share a fate, because there is only one link, and
    /// the properties below say so rather than pretending to an independence
    /// that is not there.
    let scaleSource: ConnectionPreferences.ScaleSource

    /// The Bookoo scale as its own link and lifecycle.
    ///
    /// `nil` under ``ConnectionPreferences/ScaleSource/machineRelay`` — not
    /// merely unused but *not built*, because constructing a
    /// `CoreBluetoothCentral` for a peripheral that cannot advertise would scan
    /// forever and report a failure that is not one.
    private let scaleCoordinator: ScaleCoordinator?

    /// Whether weight is arriving through the machine rather than a scale link.
    var weightComesFromMachine: Bool { scaleSource == .machineRelay }

    /// Why a weight shot could not start now, or `nil` when the machine can end
    /// one (``StartShotGate``).
    var weightShotRefusal: StartShotGate.Refusal? {
        StartShotGate.refusal(
            brewByWeight: true, weightComesFromMachine: weightComesFromMachine,
            scale: state.accessories.scale.status)
    }

    var isScaleSimulated: Bool {
        // With no link of our own, the question is whether the *machine* is
        // simulated — that is where the grams are coming from.
        scaleCoordinator?.isScaleSimulated ?? isSimulated
    }

    /// The scale's link state.
    ///
    /// Under the relay there is no scale link of ours. While the machine is
    /// connected, the machine's module says whether the Bookoo is linked, on
    /// FF55 — not the machine's own link, which showed the Bookoo live
    /// after it was switched off. Unknown (the module has not answered yet)
    /// reads as connecting, not ready.
    var scaleLinkState: LinkState {
        scaleCoordinator?.linkState ?? state.relayedScaleLink
    }

    /// The latest Bookoo weight report, or `nil` before the first one — and
    /// always `nil` under the relay, which produces no Bookoo frames.
    ///
    /// Read ``currentWeight`` instead for the number to display; this stays
    /// Bookoo-shaped because the fields the relay cannot supply (battery,
    /// buzzer, the raw frame) are exactly the ones a caller must not be handed
    /// a fabricated value for.
    var scaleReport: BookooWeightReport? { scaleCoordinator?.report }

    /// The weight to show, whichever route it came by.
    var currentWeight: Double? {
        guard let scaleCoordinator else { return state.telemetry?.weight }
        return scaleCoordinator.report?.weight
    }

    /// The scale timer to show. The relay has no scale timer of its own, so this
    /// is the machine's shot clock — the axis its samples are recorded against.
    var currentScaleElapsed: Double? {
        guard let scaleCoordinator else { return state.telemetry?.elapsedTime }
        return scaleCoordinator.report?.elapsedSeconds
    }

    /// Whether readings are still arriving. A connected scale that has gone
    /// quiet is a different state from a disconnected one, and the difference
    /// matters when a stop-at-weight is armed against it.
    ///
    /// Under the relay, weight is live exactly when telemetry is — and only if
    /// ``TelemetryFlags/hasScale`` is set, because that flag *zeroes the weight
    /// fields* rather than omitting them. A steady `0.0 g` from a machine that
    /// is relaying a real reading is the trap this guards (see
    /// ``weightSourceBlocker``).
    var scaleIsLive: Bool {
        guard let scaleCoordinator else {
            return state.isReportingLive && decodeFlags.hasScale
        }
        return scaleCoordinator.isLive
    }

    /// Frames the decoder rejected, surfaced rather than swallowed: on real
    /// hardware this is the first sign the protocol map has drifted.
    var scaleDecodeFailures: Int { scaleCoordinator?.decodeFailures ?? 0 }

    /// Why the chosen weight source cannot produce a reading, or `nil`.
    ///
    /// ### The relay depends on a decode flag, and that flag fails silently
    ///
    /// ``TelemetryFlags/hasScale`` does not merely omit the weight fields when
    /// it is clear — it reports them as a hard `0`. A machine faithfully
    /// relaying a real reading would then show `0.0 g` for the whole shot and
    /// look like an empty cup rather than a misconfiguration. It is also one of
    /// the three flags that come from the vendor's *cloud* record and cannot be
    /// read from the machine at all, so nothing corrects it on its
    /// own.
    ///
    /// Today the flag is `true` in ``TelemetryFlags/litaLA`` and is not
    /// user-settable, so this can only fire if that shipped default changes —
    /// which is precisely the moment someone needs to be told. `ScaleSourceModelTests`
    /// pins the dependency so such a change cannot pass silently, and this stays
    /// rather than being written as an assumption in a comment.
    var weightSourceBlocker: String? {
        guard scaleSource == .machineRelay, !decodeFlags.hasScale else { return nil }
        return "Weight is coming through the machine, but the “scale attached” decode flag "
            + "is off — which reports every weight as 0.0 g rather than as missing."
    }

    // MARK: Dose

    /// The dose for the shot about to be pulled, in grams.
    ///
    /// Held here rather than on ``ShotDetailView`` because the two answer
    /// different questions. That screen records what *went into* a shot after
    /// the fact — the machine can start before anyone has said which bag they
    /// ground — and is the source of truth for the archive. This is a
    /// forward-looking intent, and it exists for one reason: the scale can only
    /// show a brew ratio if it is told the dose *before* the coffee lands on
    /// it.
    ///
    /// Setting it pushes ``BookooCommand/setDoseWeight(grams:)`` at the scale.
    /// Nothing else reads it — `RecordedShot.brewRatio` stays the source of
    /// truth for the ratio, and this deliberately does not write
    /// itself into the shot row.
    var shotDose: Double? {
        get { scaleCoordinator?.shotDose }
        set { scaleCoordinator?.shotDose = newValue }
    }

    /// Whether the scale is holding the dose we sent it.
    var doseState: ScaleDoseTracker.State { scaleCoordinator?.doseState ?? .unset }

    var scaleSamples: [PlottedScaleSample] {
        recorder.scaleSamples.enumerated().map {
            PlottedScaleSample(id: $0.offset, sample: $0.element)
        }
    }

    /// The on-device shot archive, extracted to its own coordinator
    ///. The model builds each `RecordedShot` from its own state and
    /// hands it over; the coordinator owns the store, its error, and the count.
    private let shotStore: ShotStoreCoordinator

    /// On-device history. `nil` if the store could not be opened —
    /// a dashboard that refuses to show live readings because a database file
    /// is unwritable would be the wrong trade, so failure here degrades to
    /// "no history" rather than "no app".
    var store: ShotStore? { shotStore.store }
    var storeError: String? { shotStore.storeError }

    /// Shot and coffee sync with the owner's own server. Off until
    /// paired in Settings, and never awaited by recording.
    let sync: SyncCoordinator

    /// The flags this session decodes with, recorded alongside any shot saved
    /// from it. Fixed to ``TelemetryFlags/litaLA``: both scaling flags are
    /// settled for this machine.
    private let decodeFlags: TelemetryFlags

    /// Whether the trace on screen is one extraction or two, and when it began
    ///. The start is captured while the shot runs: the reducer resets
    /// `state.shot` *before* it publishes `.shotEnded`, so reading
    /// `observedStart` at save time would stamp every shot's end as its start.
    private var lifecycle = ExtractionLifecycle()

    /// The simulated machine this model built, when it built one.
    ///
    /// Exists so `ExactExtractTests` can assert on **what the app actually
    /// sent** rather than on what it meant to send. Not academic:
    /// shipped an `emergencyStop()` that pressed three coils it should
    /// never have touched, and no test could see it, because this type
    /// constructs its own links.
    ///
    /// `nil` once the links are real, which is also the honest answer — there
    /// is nothing to introspect when the machine is on the bench.
    private(set) var simulatedMachine: SimulatedLitaPeripheral?

    /// Build the model's two links from the chosen ``ConnectionPreferences``
    ///. Each link is either the in-process stand-in or the real radio.
    /// Changing a mode rebuilds this model (see `RootView`), so the links are
    /// resolved exactly once, here, per connection generation.
    ///
    /// - Parameter clock: what the model's own timers wait on: the poll, the
    ///   demo's ticks and the link-health ticker. Real time in the app; a test
    ///   steps it by hand so a simulated shot takes no wall-clock time.
    ///   ⚠️ Only the *waiting* is virtual. The reducer's stall timeout, the link
    ///   monitor's grace and the start grace are judged against real `Date()`s
    ///   passed in by the session, so a stepped clock does not move them.
    init(
        connection: ConnectionPreferences = .shared,
        diagnostics: DiagnosticsPreferences = .shared,
        shotStoreLocation: ShotStore.Location? = nil,
        syncCredentials: SyncCredentialStore? = nil,
        syncTransport: SyncCoordinator.TransportFactory? = nil,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.sync = SyncCoordinator(credentials: syncCredentials, makeTransport: syncTransport)
        self.linkHealthTicker = LinkHealthTicker(clock: clock)
        self.shotStore = ShotStoreCoordinator(location: shotStoreLocation)
        // Handed to the session once, so there is a single source for what this
        // build believes about this machine.
        let flags = TelemetryFlags.litaLA
        self.decodeFlags = flags

        // The machine link. The `PeripheralLink` seam makes a real radio and the
        // in-process stand-in interchangeable (the CoreBluetooth hardware validation checked the real one
        // against a radio). `ReconnectingLink` is **mandatory** on the real path:
        // a bare `CoreBluetoothCentral` ends its byte stream on the first drop,
        // and without the wrapper the dashboard would go permanently blank after
        // the machine first blinked, with nothing reporting an error.
        switch connection.machine {
        case .real:
            let central = CoreBluetoothCentral(profile: .lita)
            // A device chosen from a browse takes precedence over
            // first-match. `nil` when nobody has ever picked one.
            central.setPreferredIdentifier(connection.machinePeripheralIdentifier)
            let link = ReconnectingLink(wrapping: central)
            self.session = LitaSession(link: link, telemetryFlags: flags, pollClock: clock)
            self.demo = nil
            self.simulatedMachine = nil
            self.isSimulated = false
        case .simulator:
            let machine = SimulatedLitaPeripheral(telemetry: DemoMachineDriver.idleTelemetry)
            self.session = LitaSession(link: machine, telemetryFlags: flags, pollClock: clock)
            self.demo = DemoMachineDriver(machine: machine, clock: clock)
            self.simulatedMachine = machine
            self.isSimulated = true
        }
        self.frameJournal = FrameJournalSwitch(session: session, diagnostics: diagnostics)
        self.machineSettings = MachineSettingsEditor(session: session)
        self.freeRun = FreeRunController(session: session, stopAtWeight: stopAtWeight)

        // A scale link is built **only** when the app is the thing talking to the
        // scale. Under the relay the scale is bound to the machine and
        // therefore not advertising, so a link here would scan forever and
        // report a failure that is not one. Its simulated form follows the
        // machine's demo driver, so it must be built after `self.demo`.
        self.scaleSource = connection.scaleSource
        self.scaleCoordinator =
            connection.scaleSource.opensOwnLink
            ? ScaleCoordinator(
                mode: connection.scale, machineDemo: self.demo,
                preferredIdentifier: connection.scalePeripheralIdentifier, clock: clock)
            : nil

        // The orchestration a scale event triggers reaches across the shared
        // recorder and stop-at-weight, so the model keeps it and installs it here.
        scaleCoordinator?.onWeightReport = { [weak self] report in
            guard let self else { return }
            // The recorder decides whether this belongs to a series; it keys off
            // the scale's own timer, not off anything asserted here.
            recorder.observe(scale: report)
            await evaluateStopAtWeight(
                weight: report.weight, flow: report.flowRate,
                elapsed: report.elapsedSeconds)
        }
        scaleCoordinator?.onDisconnected = { [weak self] in
            guard let self else { return }
            // Same rule as the machine series: samples either side of a dropout
            // are two disjoint stretches, and splicing them draws a curve that
            // never happened. And a stop-at-weight armed against a scale we can no
            // longer hear is a promise we cannot keep — disarm loudly.
            recorder.clearScaleSeries()
            if stopAtWeight.armed {
                stopAtWeight.disarm(reason: "disarmed — the scale disconnected")
            }
        }
        scaleCoordinator?.onError = { [weak self] message in
            self?.lastDenial = message
        }
        freeRun.report = { [weak self] message in self?.lastDenial = message }
        freeRun.shotClock = { [weak self] in self?.state.telemetry?.elapsedTime }
    }

    func start() async {
        guard pump == nil else { return }
        await openStore()
        await session.start()
        await setControlEnabled(true)

        // Attach the journal *before* `connect()` so the first frames — the ones
        // worth having on first contact with a machine whose protocol we inferred
        // — are recorded rather than missed.
        await frameJournal.attachIfEnabled()

        let events = await session.events()
        pump = Task { [weak self] in
            for await event in events {
                await self?.apply(event)
            }
        }

        try? await session.connect()
        // Poll: the real machine answers reads and never pushes, and it
        // answers them without any enabling write. The vendor app polls
        // 0x057C every ~500 ms, so we do too. The loop skips ticks while
        // disconnected, so it outlives a reconnect.
        await session.startPolling(every: .milliseconds(500))
        await demo?.start()

        await scaleCoordinator?.start()
        // Watches both links, so it is started here rather than inside the scale
        // coordinator — the two devices are independent and neither one's health
        // monitoring should stop because the other failed to come up.
        startLinkHealthTicker()
    }

    func stop() async {
        // An extraction is archived when the operator clears it, so
        // one still open at teardown would otherwise be lost. Archiving here
        // costs nothing when there is nothing to archive: `persistFinishedShot`
        // declines without an observed start and a non-empty series.
        await persistFinishedShot()

        linkHealthTicker.stop()

        await demo?.stop()
        pump?.cancel()
        pump = nil
        await session.stop()

        await scaleCoordinator?.stop()
    }

    // MARK: Event handling

    /// Deliver one event through the model's own handler, exactly as the event
    /// pump does.
    ///
    /// A test seam, and a deliberately narrow one: ``apply(_:)`` stays private
    /// because nothing in the app should hand this model an event the session
    /// did not derive. What a test cannot otherwise produce is the **ordering**,
    /// and the ordering is the whole of the test de-flake work.
    ///
    /// `LitaSession.ingest` publishes the observation first and the events it
    /// derived from it second — `.telemetryReported`, then the `.shotStarted`
    /// that came out of the same frame. Both go through ``apply(_:)``, and
    /// ``apply(_:)`` refreshes ``state`` from the session on *every* event. So
    /// the reducer has already moved the shot to `.running` by the time the
    /// *first* of the two is handled: a consumer — the dashboard, a test's
    /// `waitUntil` — reads a running shot one event before `.shotStarted`
    /// arrives, and anything it does in that window happens with the start event
    /// still queued behind it.
    ///
    /// That window is one event wide and no test can time it. It is handed over
    /// here instead.
    func deliverEventForTesting(_ event: MachineEvent) async {
        await apply(event)
    }

    private func apply(_ event: MachineEvent) async {
        // Captured before the refresh below: the reducer has already run by the
        // time this event arrives, so `state.shot.isRunning` is the *new* truth
        // and the only way to see the edge is to remember the old one.
        let wasRunning = state.shot.isRunning
        let previousStart = state.shot.observedStart
        state = await session.state
        freeRun.observe(machineReportsRun: state.isFreeRunInProgress)

        // . The machine says the Bookoo went away during a weight shot we
        // started. Nothing else ends that shot short of the backstop or the power
        // switch (2026-09-26 findings §3), so stop it now. Only a backstop that
        // ends on weight says so: a free run's does not. The meaning of `88`
        // rests on one capture (n = 1); a stop on a wrong reading costs a shot,
        // and a missed one costs a runaway.
        if case .moduleFrameReceived(let frame) = event, AccessoryLinkEvent(frame) != nil,
            stopAtWeight.backstop?.endsOnWeight == true, state.shot.isRunning,
            state.accessories.scale.status == .unlinked
        {
            await sendStop()
            lastDenial = [StartShotGate.scaleLostMidShot, lastDenial].compactMap { $0 }
                .joined(separator: " ")
        }

        // A run began with this report: from idle, or straight after another
        // run whose end the stall timer had not yet called.
        let runBegan =
            state.shot.isRunning && (!wasRunning || state.shot.observedStart != previousStart)

        // A run beginning may close the extraction on screen, and that has to
        // be resolved **before** `recorder.observe` sees this report.
        // The recorder keys a segment off `observedStart` and appends, so one
        // line later this sample is already segment 2 of the finished
        // extraction and the boundary is gone. Which runs close it is
        // `ExtractionLifecycle.runBegan`'s decision.
        if runBegan,
            lifecycle.runBegan(
                hasSamples: !recorder.samples.isEmpty, replacingRunningShot: wasRunning)
        {
            await endCompletedExtraction()
        }

        recorder.observe(event, state: state)

        // The coils can arrive a poll after the clock starts, so the lifecycle
        // takes the first report that names the origin.
        if state.shot.isRunning, let origin = RunOrigin.from(statusCoils: state.latestStatusCoils) {
            lifecycle.originObserved(manual: origin == .manual)
        }

        // Every report, running or idle. The accumulator is about the register
        // rather than the shot: it needs to see the value an idle machine holds
        // between segments, or the next segment's opening reads as a fresh
        // baseline and is lost.
        if case .telemetryReported(let telemetry) = event {
            // . On every report, whichever scale is in use: the
            // runaway it guards against is exactly the shot whose weight
            // never arrives.
            if stopAtWeight.observeShotClock(
                telemetry.elapsedTime, shotRunning: state.shot.isRunning) == .stop
            {
                await sendStop()
            }
            extraction.observe(
                pumpedVolumeMl: telemetry.pumpedVolumeMl,
                pumpActiveTime: telemetry.pumpActiveTime,
                weight: telemetry.weight)
            // The scale reaches us *through* the machine in this configuration
            //, so the telemetry report is also a weight report: it
            // feeds the same scale series and the same stop-at-weight the
            // Bookoo link would have fed. The running-shot gate is
            // `state.shot.isRunning` rather than the telemetry clock, because
            // the block holds the previous shot's frozen values until a new one
            // starts (Run 09 §3c).
            if scaleSource == .machineRelay {
                recorder.observe(
                    relayedWeight: telemetry, shotIsRunning: state.shot.isRunning)
                await evaluateStopAtWeight(
                    weight: telemetry.weight,
                    flow: telemetry.scaleFlow ?? 0,
                    elapsed: telemetry.elapsedTime ?? 0)
            }
        }

        // Accumulated from every report, not just the ones that arrive while a
        // shot is running: a flow register railed on an idle machine is the
        // same evidence of a wrong scaling guess, and it is worth seeing before
        // someone locks a portafilter in.
        scalingEvidence.observeSaturation(state.telemetry?.saturated)

        switch event {
        case .shotStarted:
            segmentOpenedExtraction = lifecycle.segmentStarted(
                observedStart: state.shot.observedStart)
            if segmentOpenedExtraction {
                scalingEvidence.extractionOpened(saturatedNow: state.telemetry?.saturated)
                extractionMachineConfiguration = MachineConfiguration(state)
            }
            lastEventDescription =
                extractionSegments > 1
                ? "shot resumed (segment \(extractionSegments))" : "shot started"
            await alignScaleWithShot()
        case .shotEnded(let duration):
            // **Not archived here**. The machine stopping is the end
            // of a *segment*, and the operator may be about to start again —
            // archiving on every stop would file one extraction as two or three
            // shots. The extraction is written when they end it, in
            // `clearShotView()`, and as a backstop in `stop()`.
            // Interrupted, or finished? This is the whole of the shot-terminus work.
            let finished = lifecycle.segmentEnded()
            lastEventDescription = String(
                format: finished ? "shot ended at %.1fs" : "shot paused at %.1fs", duration)
            // . An M-button run is filed as it ends, tagged, and the
            // screen goes back to choosing a profile: it is not a shot to read,
            // and nothing is left on screen unfiled. Not when another
            // run has already taken over the clock: the run that began
            // closed this extraction before this event arrived.
            if lifecycle.isManualRun == true, !state.shot.isRunning {
                await endCompletedExtraction()
                lastEventDescription = "M-button run filed"
                break
            }
            // The trace **stays** on screen: a finished shot is the thing you
            // most want to look at. Clearing it here would wipe the shot STOP
            // just ended before anyone could read it. It is left up until the
            // next shot displaces it or the operator clears it by hand.
        case .shotRetracted:
            // . It was hot water, which runs the shot clock. Nothing it
            // recorded is filed; a run that joined an extraction already open
            // is left in it, since one segment cannot be taken back alone.
            if segmentOpenedExtraction { discardExtraction() }
            lastEventDescription = "hot water"
        case .warningRaised(let code):
            lastEventDescription = "warning \(code)"
        case .warningCleared:
            lastEventDescription = "warning cleared"
        case .reportingBecameLive:
            lastEventDescription = "reporting live"
        case .reportingBecameStale:
            lastEventDescription = "reporting stale"
        case .frameUndecodable:
            lastEventDescription = "undecodable frame"
        case .moduleFrameReceived:
            // Deliberately not surfaced. The module's heartbeat arrives twice a
            // second, so writing it into `lastEventDescription` would overwrite
            // every other event before anyone could read it — and it says
            // nothing the user acts on. It is liveness, and it lives in
            // `state.lastModuleFrameAt` for whatever wants it.
            break
        case .linkStateChanged(let link):
            if link != .ready {
                // The recorder drops the series for the same reason, and the
                // two must agree: a total covering a stretch we could not see
                // is a number we are not entitled to.
                extraction.reset()
                lifecycle.linkLost()
                // The session drops its confirmations on disconnect. Control
                // itself stays on: there is no unlock step (owner).
            }
        case .telemetryReported, .statusCoilsReported, .freeRunStatusReported,
            .machineSettingsReported, .settingsBlockReported, .firmwareVersionReported,
            .commandCompleted:
            break
        }
    }

    // MARK: The scale

    /// Tare the scale and start its timer as the shot begins — but only when a
    /// stop-at-weight is armed.
    ///
    /// `tareAndStartTimer` is one command precisely so the two cannot drift
    /// apart, and it is what puts the scale's series on the same zero as the
    /// machine's shot. It is not sent unconditionally: zeroing someone's scale
    /// because the machine started is a surprising thing to do to a device they
    /// may be using for something else, and outside stop-at-weight nothing here
    /// needs the two clocks aligned.
    ///
    /// Does nothing under the relay: there is no scale link to send a tare on,
    /// and no scale timer to start. The relay's series is recorded against the
    /// machine's own shot clock instead, which is already zeroed by the machine
    /// at brew start — so the alignment this performs is one that configuration
    /// gets for free.
    private func alignScaleWithShot() async {
        guard let scaleCoordinator else { return }
        guard stopAtWeight.armed, scaleLinkState == .ready else { return }
        // First segment only. On a resume the cup is still under the
        // group with the extraction's coffee already in it, so taring would
        // zero the yield the operator is part-way through collecting and
        // restart the scale's timer — which `ShotRecorder.observe(scale:)`
        // reads as a new series, discarding everything poured before the pause.
        // The stop-at-weight target is a target for the *drink*, and the drink
        // does not start over because someone paused to look at the puck.
        guard extractionSegments <= 1 else { return }
        stopAtWeight.resetController()
        try? await scaleCoordinator.tareAndStartTimer()
    }

    /// Whether the app can tare at all.
    ///
    /// It cannot under the relay: taring is a command *to the scale*, and in
    /// that configuration we have no channel to the scale — only a read of what
    /// the machine says it weighs. The machine does expose a `scaleTare` command
    /// coil, which is the obvious route, but it is an actuation we have never
    /// exercised on hardware and it belongs behind the safety gate with evidence
    /// rather than behind this button on an assumption (follow-up filed).
    var canTareScale: Bool { scaleCoordinator != nil }

    /// Whether setting a dose does anything.
    ///
    /// It does not under the relay, for the same reason tare does not: the dose
    /// exists *only* so the scale can show a brew ratio on its own display
    ///, and with no channel to the scale there is nowhere to send it.
    /// Nothing else in the app reads it — `RecordedShot.brewRatio` stays the
    /// source of truth for the archive — so a dose typed here would go nowhere
    /// at all, silently. Offering a control that is a no-op is worse than not
    /// offering it.
    var canSetDose: Bool { scaleCoordinator != nil }

    /// Tare the scale.
    ///
    /// Not routed through ``SafetyPolicy``, deliberately: that gate exists for
    /// a machine with a heated boiler under pressure, and applying its ceremony
    /// to a load cell would be cargo-culting the constraint while making the
    /// real gates less effective through confirmation fatigue. See the note on
    /// ``BookooScaleClient``.
    ///
    /// Nothing here marks the scale as tared. The next report reading zero is
    /// what says it worked — the same report-driven rule the machine side
    /// follows. A tare is also ignored by the scale while it is in auto mode,
    /// which is a state we cannot currently observe.
    func tareScale() async {
        guard let scaleCoordinator else {
            lastDenial =
                "Weight is coming through the machine, so the app has no channel to the "
                + "scale — tare it on the scale itself."
            return
        }
        do {
            try await scaleCoordinator.tare()
            lastDenial = nil
        } catch {
            lastDenial = "Tare failed: \(error)"
        }
    }

    // MARK: Stop at weight

    /// The stop-at-weight state and its Core controller, extracted to its own
    /// type. The model keeps the *blocker* (only it knows the live link
    /// and control state) and the *send* (it drives the machine); everything else
    /// — target, armed, projection, outcome — lives here, and the model forwards
    /// the handful of properties the control panel binds to.
    private let stopAtWeight = StopAtWeightCoordinator()

    /// The Free run control's state and sends. Stopping one is
    /// ``emergencyStop()``, as for every other run.
    let freeRun: FreeRunController

    /// The backstop armed for the run in progress, if any: a weight shot's
    /// or a free run's. Read by tests, to see what a start armed.
    var armedBackstop: ShotBackstop? { stopAtWeight.backstop }

    /// Target mass in the cup, grams. Forwarded so the panel's slider can two-way
    /// bind `$model.stopAtWeightTarget`.
    var stopAtWeightTarget: Double {
        get { stopAtWeight.target }
        set { stopAtWeight.target = newValue }
    }

    var stopAtWeightArmed: Bool { stopAtWeight.armed }
    var stopAtWeightProjection: Double? { stopAtWeight.projection }
    var stopAtWeightOutcome: String? { stopAtWeight.outcome }

    /// Why arming is unavailable, or `nil` when it is available.
    ///
    /// Stated rather than hidden, the same way the locked controls state their
    /// reason. A disabled button with no explanation is indistinguishable from
    /// a broken one.
    var stopAtWeightBlocker: String? {
        if let weightSourceBlocker { return weightSourceBlocker }
        if scaleLinkState != .ready {
            guard scaleSource == .machineRelay else { return "the scale is not connected" }
            return state.link == .ready
                ? "the machine does not report the Bookoo connected"
                : "the machine is not connected — no weight is arriving"
        }
        if !state.isConnected { return "the machine is not connected — nothing to stop" }
        if !controlEnabled { return "control is switched off" }
        return nil
    }

    /// **The lag this depends on has never been measured.**
    ///
    /// `systemLag` is a 0.5 s placeholder — scale latency plus the machine's own
    /// stop time plus coffee already in flight — and calibrating it needs the
    /// *machine*, which is the hardware capture sessions. Wiring the scale up does not make this
    /// number true, so the UI says so wherever the feature appears. The
    /// measured-target safety net underneath (stop when the filtered weight
    /// actually reaches the target) does not depend on it.
    var stopAtWeightIsCalibrated: Bool { false }

    func setStopAtWeightArmed(_ armed: Bool) {
        stopAtWeight.setArmed(armed, blocked: stopAtWeightBlocker != nil)
    }

    /// Feed one weight reading to stop-at-weight, from whichever source produced
    /// it.
    ///
    /// Takes plain numbers rather than a `BookooWeightReport` so the relay can
    /// use it without synthesising a Bookoo frame it has no bytes for. The
    /// controller never cared which device measured the grams — only the machine
    /// stop at the end of it does, and that is unchanged.
    private func evaluateStopAtWeight(
        weight: Double, flow: Double, elapsed: Double
    ) async {
        let decision = stopAtWeight.observe(
            weight: weight, flow: flow, elapsed: elapsed,
            shotRunning: state.shot.isRunning)
        if decision == .stop {
            await sendStop()
        }
    }

    /// Send the stop.
    ///
    /// `vital`, so a link blip at the moment of submission does not discard it,
    /// and `urgent` — derived from the operation by `LitaSession.isStop` — so it
    /// jumps the queue rather than waiting out someone else's retry schedule
    ///. It is **not** re-sent: The STOP-retry fix stopped the queue replaying an
    /// edge-triggered press on its own, because the press *is* the whole command
    /// and a second one against a machine that has just stopped starts
    /// it again. A stop that does not land is reported through `lastDenial`
    /// instead of being pressed again on the operator's behalf, which is also the
    /// safer default given the machine self-terminates the extraction.
    ///
    /// The safety gate never asks for a confirmation to turn something off —
    /// but it does still require control to be enabled, which is why arming
    /// checks for that up front rather than discovering it here.
    private func sendStop() async {
        do {
            // A PRESS, not an off-write. The edge-triggered STOP fix: the coil is edge-triggered,
            // so `writeCoil(on: false)` is inert — measured doing nothing on
            // hardware while a brew carried on for another nine seconds.
            try await session.sendControl(
                .pressCoil(address: LitaCoil.make), vital: true)
            lastDenial = nil
        } catch let denial as SafetyDenial where Self.isStopAlreadyInFlight(denial) {
            // the operator's STOP beat us to it. Nothing to report.
            lastDenial = nil
        } catch let denial as SafetyDenial {
            lastDenial = denial.operatorMessage
        } catch {
            lastDenial = String(describing: error)
        }
    }

    /// Whether the gate refused a press because a stop just went out.
    private static func isStopAlreadyInFlight(_ denial: SafetyDenial) -> Bool {
        if case .blockedPending(.stopInFlight, _) = denial {
            return true
        }
        return false
    }

    // MARK: Persistence

    private func openStore() async {
        await shotStore.open()
        // The launch sync. Not awaited: the dashboard comes up on the local
        // archive whether or not the Pi answers.
        await sync.start(with: shotStore.store)
    }

    /// Save the shot that just ended.
    ///
    /// Called when an extraction **ends**: from ``clearShotView()``, from
    /// ``endCompletedExtraction()`` when the next shot begins, from the
    /// backgrounding net in ``archiveOpenExtractionBeforeSuspension()``, and
    /// from ``stop()``. Not on `.shotEnded`, which ends a *segment*.
    ///
    /// Only a shot the *machine* reported reaches the archive: the start it
    /// files under is the one the reducer observed from the machine's shot
    /// clock, so what is saved actually happened rather than being one we
    /// asked for.
    ///
    /// The samples are read back from the recorder before it is reset, and the
    /// flags they were decoded with go into the same row. Those three
    /// cloud-sourced flags are unverified; storing them per shot is what lets a
    /// later correction re-derive the archive instead of invalidating it.
    private func persistFinishedShot() async {
        // `isOpen` rather than reading the store out: the marker below must only
        // be consumed when there is really a store to save into, so a failed-open
        // store does not silently drop the extraction and null its start.
        // Taking the start consumes it, so a second call with the same trace
        // still on screen (`stop()` following `clearShotView()`, or a teardown
        // right after one) cannot file the extraction twice.
        guard shotStore.isOpen, !recorder.samples.isEmpty,
            let startedAt = lifecycle.takeStartForArchive()
        else {
            return
        }
        let shot = RecordedShot(
            startedAt: startedAt,
            endedAt: Date(),
            flags: decodeFlags,
            machineConfiguration: extractionMachineConfiguration,
            samples: recorder.samples,
            // Empty whenever no scale was recording, which is the normal case
            // for a machine on its own.
            scaleSamples: recorder.scaleSamples,
            // The press-to-stop boundaries, and so the pauses. The
            // sample axis is the sum of the segments and cannot express the gap.
            segments: recorder.segments,
            isManualRun: lifecycle.isManualRun == true)
        extractionMachineConfiguration = nil
        await shotStore.save(shot)
        // Requested, not awaited: the backgrounding net calls this under a
        // background-task assertion that must not wait on the network.
        sync.requestSync()
    }

    /// Whether there is a finished-or-abandoned trace on screen that could be
    /// cleared by hand.
    ///
    /// A finished shot is deliberately **left on screen** — it is the thing you
    /// most want to look at — so this is the ordinary way an extraction ends,
    /// not just an escape hatch for a stranded trace. A link drop clears the
    /// series on its own; nothing else does.
    ///
    /// Deliberately false while a shot is running: clearing mid-shot would
    /// throw away the trace of the thing currently happening, and the reducer
    /// would go on appending to a series the operator thought they had reset.
    var canClearShotView: Bool {
        !state.shot.isRunning && !recorder.samples.isEmpty
    }

    /// The scale's flow reading, damped below the measured noise floor.
    ///
    /// An idle Themis Ultra reports flow jittering between −0.01 and +0.04 g/s
    /// with the sign flipping sample to sample — measured, the Bookoo driver — and
    /// the app renders that at 10 Hz to two decimals. The result is a number
    /// that never stands still and says nothing, which is worse than useless on
    /// a tile someone reads at a glance: it looks like the scale is measuring
    /// something when it is measuring its own noise.
    ///
    /// So below the floor this reports exactly zero rather than the jitter. The
    /// threshold is `StopAtWeightConfiguration`'s own
    /// ``minimumFlowForPrediction`` and not a number chosen here, so the tile
    /// and the controller cannot come to disagree about what counts as
    /// flowing — the same reason the control panel sources its denials from the
    /// policy rather than restating them.
    ///
    /// **Only the display is damped.** The chart, the recorder and the
    /// stop-at-weight controller all continue to see the raw value; nothing
    /// downstream is fed a rounded number.
    var displayedScaleFlow: Double? {
        let reported = scaleCoordinator == nil ? state.telemetry?.scaleFlow : scaleReport?.flowRate
        guard let flow = reported else { return nil }
        return abs(flow) < stopAtWeight.minimumFlowForPrediction ? 0 : flow
    }

    /// Whole-extraction totals, accumulated across every segment.
    ///
    /// See ``ExtractionTotals`` for why these are accumulated deltas rather
    /// than the raw registers or a sum of segment finals.
    private var extraction = ExtractionTotals()

    /// How many run/stop segments this extraction has had. `1` for an ordinary
    /// shot; more once it has been paused and resumed.
    var extractionSegments: Int { recorder.segmentCount }

    // MARK: Telemetry scaling

    /// Which fields hit the clamp this extraction, for the chart's axis
    ///, on its own type. Asked on every report.
    private let scalingEvidence = ScalingEvidence()

    // MARK: Frame journal

    /// Whether the frame journal is recording. See ``FrameJournalSwitch``.
    var frameJournalEnabled: Bool { frameJournal.isEnabled }

    func setFrameJournalEnabled(_ enabled: Bool) async {
        await frameJournal.setEnabled(enabled)
    }

    func exportFrameJournal() async -> String? {
        await frameJournal.export()
    }

    /// Whether the shot that just ended reached a terminus rather than being
    /// interrupted. See ``ExtractionLifecycle/reachedTerminus``.
    var extractionReachedTerminus: Bool { lifecycle.reachedTerminus }

    /// The operator asked for the next run to continue the paused extraction
    ///.
    var resumeArmed: Bool { lifecycle.resumeArmed }

    /// Make the next run a continuation of the paused extraction rather than a
    /// new shot. Only meaningful while paused.
    func armResume() {
        lifecycle.armResume(
            shotRunning: state.shot.isRunning, hasSamples: !recorder.samples.isEmpty)
    }

    /// The shot clock, on the **extraction's** axis.
    ///
    /// This is `recorder.wallClockDuration` — the same axis the chart plots and
    /// the same one that gets archived — and deliberately *not*
    /// ``MachineState/shot``'s `elapsed`, for two reasons:
    ///
    /// * **Register 1 restarts at every segment.** On an extraction of 18 s
    ///   then 13 s the chart runs to 31 and the pump-time tile shows the whole
    ///   extraction, so a register-driven timer would read `13.0` beside them.
    /// * **Register 1 holds the last shot's duration indefinitely** (the phantom-shot fix,
    ///   measured three ways), so after a Reset it would go on showing the
    ///   extraction the operator had just cleared.
    ///
    /// `nil` — rendered `—` — when there is no extraction, because then there
    /// genuinely is no shot time. The machine's own register stays available in
    /// ``ShotSample/registers`` on every sample, as that field's doc argues.
    var displayedElapsed: Double? { recorder.wallClockDuration }

    /// Whether the operator has paused an extraction that is still open.
    ///
    /// Distinct from "no shot is running": an idle machine with nothing pulled
    /// is not paused, and the shot card must not tell someone their extraction
    /// is waiting when there is no extraction.
    var isExtractionPaused: Bool {
        lifecycle.isPaused(shotRunning: state.shot.isRunning, hasSamples: !recorder.samples.isEmpty)
    }

    /// Whether a *finished* extraction is on screen, waiting to be read.
    ///
    /// The common case, since profiled shots end themselves. It stays on screen
    /// — a finished shot is the thing you most want to look at — and is
    /// archived and cleared by the next press, or by Reset.
    var isExtractionComplete: Bool {
        lifecycle.isComplete(
            shotRunning: state.shot.isRunning, hasSamples: !recorder.samples.isEmpty)
    }

    /// Archive the completed extraction and start clean, because a new shot is
    /// beginning.
    ///
    /// Deliberately not done at `.shotEnded`. A finished shot is left up to be
    /// read, and cleared only when the operator has visibly moved on.
    ///
    /// Same persist-then-clear order as ``clearShotView()``, and for the same
    /// reason: this must not be able to destroy a shot.
    private func endCompletedExtraction() async {
        await persistFinishedShot()
        discardExtraction()
    }

    /// Drop the extraction on screen without filing it: the trace, and the
    /// totals that go with it.
    private func discardExtraction() {
        recorder.clearSeries()
        extraction.reset()
        lifecycle.end()
        scalingEvidence.extractionDiscarded()
    }

    /// A cumulative tile's value: `nil` before the first report of an
    /// extraction — genuinely no reading yet — and the running total from then
    /// on, including a truthful `0`.
    ///
    /// ⚠️ **It never falls back to the live register, and must not.** Hardware
    /// holds these counters after a shot, so a fallback puts the
    /// *previous* extraction's totals on the tiles the moment this one is reset.
    /// Beware the fallback that looks right and never fires:
    /// `state.telemetry?.weight ?? <last sample>` is `nil` on the left only when
    /// ``MachineState/telemetry`` is, which is deliberately retained across a
    /// disconnect.
    private func extractionTotal(_ register: AccumulatingRegister) -> Double? {
        register.lastSeen == nil ? nil : register.total
    }

    /// Brew-by-weight for the whole extraction.
    ///
    /// The machine's own reading, not the Bookoo's — the scale panel has that,
    /// and it is the authority on yield.
    var displayedWeight: Double? {
        extractionTotal(extraction.weight)
    }

    /// What the pump has moved this extraction, mL.
    ///
    /// **Not yield.** Measured before the puck, and 80–120 mL ahead of the
    /// drink — see ``ShotSample/pumpedVolumeMl``.
    var displayedPumpedVolumeMl: Double? {
        extractionTotal(extraction.pumpedVolumeMl)
    }

    /// Pump-on seconds this extraction, excluding inter-stage dwell and the
    /// whole of any pause.
    var displayedPumpActiveTime: Double? {
        extractionTotal(extraction.pumpActiveTime)
    }

    /// Clear the live trace by hand, having first archived it.
    ///
    /// Persist-then-clear, in that order and for the same reason `.shotEnded`
    /// does it: this button must not be able to destroy a shot. If the trace
    /// belongs to a real run it lands in history and stays readable in shot
    /// detail; if it was never a shot — no observed start, no samples —
    /// `persistFinishedShot` declines and there was nothing to lose.
    func clearShotView() async {
        guard canClearShotView else { return }
        await persistFinishedShot()
        // The totals go with the trace, and only here. This is the
        // single place an extraction ends by the operator's hand — a stop is a
        // pause, and the whole point of the change is that a pause keeps its
        // numbers.
        discardExtraction()
        lastEventDescription = "extraction cleared"
    }

    /// How many shots the archive holds. Forwarded from the store coordinator
    /// — the tests watch this to prove an extraction was (or was not)
    /// filed.
    var savedShotCount: Int { shotStore.savedShotCount }

    // MARK: The backgrounding net

    /// The background-task assertion the archive below runs under, on its own
    /// type so the model does not import UIKit.
    private let backgroundArchive = BackgroundArchiveCover()

    /// The archive started by the most recent move to `.background`, or `nil`
    /// if the app has never backgrounded with an extraction open. Exposed so a
    /// test can await the *same* work the scene-phase hook starts.
    var pendingBackgroundArchive: Task<Void, Never>? { backgroundArchive.pending }

    /// Archive an extraction the operator stopped or finished and then walked
    /// away from.
    ///
    /// An extraction is archived when the operator presses Reset or starts the
    /// next shot, and the operator who stops, lifts the cup and walks
    /// off does neither. Swipe the app away — or let iOS jetsam it — and the
    /// shot would be gone. ``stop()`` archives too, but only runs when
    /// `RootView` rebuilds the dashboard, never on backgrounding. This is wired
    /// to the scene phase in ``DashboardView``.
    ///
    /// ## This is a net, not a second boundary
    ///
    /// Reset is still the only thing that *ends* an extraction. Nothing is
    /// cleared here — not the trace, not ``extraction``'s totals, not the
    /// saturation record. The operator who comes back to a foregrounded app
    /// finds their extraction exactly where they left it and ends it in the
    /// usual way; ``persistFinishedShot`` has already taken the extraction's
    /// start, so that Reset declines rather than filing the same extraction
    /// twice — the same guard that lets `stop()` follow `clearShotView()`.
    ///
    /// ## Why never mid-shot
    ///
    /// The guard is paused-or-complete, not merely "there are samples", so
    /// backgrounding **mid-shot archives nothing**. ``persistFinishedShot``
    /// takes the extraction's start when it writes, and `.shotStarted` only
    /// restamps a start that is `nil` — so archiving a shot still in progress
    /// would leave the running extraction with no start, and the Reset that
    /// eventually ended it would decline. The operator would silently lose the
    /// rest of the extraction on a path they take every day, to save the
    /// partial data of a rare mid-shot swipe-away.
    ///
    /// ## Why `.background`
    ///
    /// Not `.inactive`, which fires for the app switcher, Control Centre and an
    /// incoming call — none of which end an extraction. `.background` covers
    /// both loss paths: a swipe-away happens *from* the app switcher, so the app
    /// has already backgrounded, and jetsam only claims apps that are already
    /// suspended.
    ///
    /// Synchronous, because the assertion must be taken before the app can be
    /// suspended; see ``BackgroundArchiveCover``.
    func archiveOpenExtractionBeforeSuspension() {
        // Nothing open, or nothing that can be archived without breaking the
        // running shot. Cheap and silent — this fires on every backgrounding.
        // Paused (after STOP) or finished (ended itself, left up to be read):
        // either is unsaved until Reset or the next Start, and on the bench
        // closing the app came first.
        guard isExtractionPaused || isExtractionComplete else { return }
        // An archive already covered declines inside `run`, and its second
        // write would decline anyway: `persistFinishedShot` has nulled the start.
        backgroundArchive.run(named: "Archive the open extraction") { [weak self] in
            await self?.persistFinishedShot()
            self?.lastEventDescription = "open extraction archived"
        }
    }

    // MARK: Control

    /// Whether control writes are allowed. Mirrors the session's policy.
    ///
    /// On from ``start()``: there is no unlock step and no checklist (owner,
    /// ). What stands before water is the hold per start, the allowlist
    /// and the weight-shot gates; STOP is above all of them. Tests still turn
    /// it off to exercise the gate's locked answers.
    private(set) var controlEnabled = false
    /// The most recent refusal, for display. Cleared on the next success.
    private(set) var lastDenial: String?

    /// Whether an ``emergencyStop()`` is in flight.
    private(set) var isStopping = false

    func setControlEnabled(_ enabled: Bool) async {
        await session.enableControl(enabled)
        controlEnabled = enabled
    }

    /// Grant the per-action confirmation for `address`.
    ///
    /// **Deliberately separate from ``send(_:)``, and it must stay separate.**
    /// A `confirming:` parameter on the send would let one tap both grant the
    /// tick and spend it, leaving the gate's one-shot machinery nothing to
    /// refuse — `SafetyDenial.confirmationRequired` unreachable from the UI.
    ///
    /// Split in two, the confirmation is something the operator *does*: it is
    /// granted by completing a hold and spent by the release that follows (see
    /// ``HoldToConfirmButton``). Anything that calls ``send(_:)`` without having
    /// been through that is refused by the policy, which is the point.
    ///
    /// The tick is one-shot at the gate, so calling this and then not sending
    /// leaves a live confirmation behind. The hold button is built so that
    /// cannot happen — nothing calls this until the hold completes, and a
    /// completed hold always releases into a send.
    func confirmAction(address: UInt16) async {
        await session.confirmAction(address: address)
    }

    /// Start a profiled shot running `recipe`.
    ///
    /// Uploads the curve to slot 1, writes `0x0057 ← 2`, then presses, which is
    /// what the vendor app does before every profiled shot. Pressing alone ran
    /// whatever slot 1 last held. Spends the START confirmation the
    /// same way ``send(_:)`` would.
    /// - Parameter annotation: what to file the shot under if it starts: the
    ///   armed profile's id, coffee, dose and grind.
    /// - Parameter guardsVolume: back a volume shot up too, as for a replayed
    ///   free run (``ShotBackstop``).
    /// - Returns: whether the press went out.
    @discardableResult
    func startShot(
        with recipe: SlotRecipe, annotation: ShotAnnotation? = nil, guardsVolume: Bool = false
    ) async -> Bool {
        // a weight shot only ends by itself when the machine
        // can weigh it. See `StartShotGate`. Refused before anything is sent.
        if recipe.brewByWeight, let refusal = weightShotRefusal {
            lastDenial = refusal.message
            // Unknown or unlinked: ask again, so the next Start can pass.
            if refusal != .scaleNotVisibleToMachine { await session.queryAccessories() }
            return false
        }
        do {
            try await session.startShot(with: recipe)
            // The machine will not stop a weight shot with nothing on the
            // scale, and nothing on it stops one either.
            stopAtWeight.armBackstop(ShotBackstop(recipe: recipe, guardsVolume: guardsVolume))
            // Filed with the curve that went out, with or without a profile:
            // the saved row may be edited or deleted later, and the tile
            // overrides and replay target never reach it.
            var filed = annotation ?? ShotAnnotation()
            filed.curve = recipe
            shotStore.expectShot(filed)
            lastDenial = nil
            return true
        } catch let denial as SafetyDenial {
            lastDenial = denial.operatorMessage
        } catch let error as LitaSession.StartShotError {
            lastDenial = StartShotGate.message(for: error)
        } catch {
            lastDenial = String(describing: error)
        }
        return false
    }

    /// Send a control command, surfacing a refusal rather than swallowing it.
    ///
    /// Takes no confirmation of its own on purpose; see ``confirmAction(address:)``.
    func send(_ operation: LitaOperation) async {
        do {
            try await session.sendControl(operation)
            lastDenial = nil
        } catch let denial as SafetyDenial {
            lastDenial = denial.operatorMessage
        } catch {
            lastDenial = String(describing: error)
        }
    }

    /// Hot water is running, or we started it moments ago: `0x00BC` came on
    /// 0.5–0.8 s after the start write in the vendor capture. The
    /// hot-water button stops rather than starts while this is true.
    var isHotWaterRunning: Bool {
        if state.isHotWaterRunning { return true }
        guard let at = hotWaterRequestedAt else { return false }
        return Date().timeIntervalSince(at) < 3
    }

    func startHotWater() async {
        await send(.writeRegister(address: LitaRegister.hotWaterToggle, value: 1))
        if lastDenial == nil { hotWaterRequestedAt = Date() }
    }

    /// A zero on this register is a stop, so it is never gated.
    func stopHotWater() async {
        hotWaterRequestedAt = nil
        await send(.writeRegister(address: LitaRegister.hotWaterToggle, value: 0))
    }

    /// A clean is running, or we started one moments ago: `0x00BB` came on
    /// ~0.5 s after the vendor's press on 2026-09-30.
    var isCleanRunning: Bool {
        if state.isCleanRunning { return true }
        guard let at = cleanRequestedAt else { return false }
        return Date().timeIntervalSince(at) < 3
    }

    /// A `0x009B` press pair, spending the clean's confirmation.
    func startClean() async {
        await send(.pressCoil(address: LitaCoil.cleanB))
        if lastDenial == nil { cleanRequestedAt = Date() }
    }

    /// The same press. While the clean runs the gate takes it for the STOP,
    /// ungated; STOP picks it too.
    func stopClean() async {
        cleanRequestedAt = nil
        await send(.pressCoil(address: LitaCoil.cleanB))
    }

    /// Stop the shot, and shut the hot water off.
    ///
    /// ⚠️ Both of these are PRESSES-or-zeroes chosen with care, and the list is
    /// deliberately **short**. Pressing every run coil in turn, so
    /// that someone reaching for STOP need not work out *which* thing is
    /// running, inverts against edge-triggered coils: the first press stops
    /// the shot, the machine is then idle, and the rest — landing within a few
    /// hundred ms, still inside the gate's stop window — **start** a backflush,
    /// a clean cycle and free mode.
    ///
    /// A stop that stops one thing is strictly better than a stop that starts
    /// three: it presses the one coil that stops what is running,
    /// never a list. Anything else a coil can do belongs in the control panel
    /// as an explicit, individually confirmed action.
    ///
    /// The press itself is the shot stop: a lone `writeCoil(on: false)`
    /// is **inert** here, because the action coils toggle on an edge and `0000`
    /// is only the release half of a button press. Measured on hardware — the
    /// vendor app's own `OFF` was followed by nine more seconds of brewing. The
    /// hot-water register stays a plain zero write: it is a register, not a
    /// coil, and nothing suggests it is edge-triggered.
    func emergencyStop() async {
        // . A tap that arrives while the first stop is still in flight is
        // a no-op, not a second press. Without this guard the impatient second
        // tap passes the gate — the machine is still brewing, because the first
        // press has not landed — and queues a second `.pressCoil`, which
        // restarts the shot (measured on the demo machine: three presses,
        // still brewing). The label alone does not prevent it.
        //
        // Deliberately **not** done by disabling the button: a disabled STOP is
        // the emergency-stop fix and the inert-STOP fix class of bug. The guard keeps it pressable and
        // makes only the redundant press inert, for exactly as long as the
        // sequence it would duplicate; once `defer` clears the flag a genuine
        // second stop works normally.
        guard !isStopping else { return }

        // In-flight, so the button can say so. Two sequential gated writes over
        // BLE are not instant, and a STOP that looks inert for half a second is
        // a STOP that gets pressed again — which, against edge-triggered coils,
        // is how you restart the thing you just stopped.
        isStopping = true
        defer { isStopping = false }

        // . With the link down nothing can reach the machine, and a press
        // is never held for the reconnect, so say that plainly. The gate's own
        // answer here was "Control is switched off", which is true and useless.
        guard state.isConnected else {
            lastDenial = "STOP not sent — the machine is not connected. " + Self.powerSwitchHint
            return
        }

        // The operator interrupting a shot is the *only* thing that keeps an
        // extraction open for a resume, so it is recorded before the
        // write goes out. The shot it was aimed at is read from the model's own
        // `state`, not asked of the session: this is a panic path and must not
        // wait on an actor busy with the very write it is about to queue. It is
        // current enough by construction, since the operator only knows there is
        // a shot to stop because this model showed them this value.
        lifecycle.operatorPressedStop(runningShotStart: state.shot.observedStart)

        // Each is attempted independently: one refusal must not stop the rest of
        // the sequence. Failures are collected and surfaced together — see below.
        var failures: [String] = []
        var steps: [(label: String, operation: LitaOperation)] = []
        // Press the coil that stops what is actually running. A
        // `make` press during an M-button run cut the water but left the pump
        // holding 9 bar; the vendor stops that run with `manualRun`. The status
        // coils say which run is on; when they cannot, say so rather than guess.
        // Hot water sets only its own status coil, so it leaves no coil to
        // press, and that is not a failure: the zero below stops it.
        let hotWater = isHotWaterRunning
        if let coil = SafetyPolicy.stopCoil(statusCoils: state.currentStatusCoils) {
            steps.append(("shot stop", .pressCoil(address: coil)))
        } else if !hotWater {
            failures.append(
                "shot stop: cannot tell what is running (no single run-status coil is on)")
        }
        // Hot water with control on, or when the machine says it is running.
        // With control off and none running there is nothing of ours to turn
        // off, and sending it anyway only made every locked STOP report itself
        // "incomplete", even one that stopped the shot cleanly.
        if controlEnabled || hotWater {
            hotWaterRequestedAt = nil
            steps.append(
                ("hot water off", .writeRegister(address: LitaRegister.hotWaterToggle, value: 0)))
        }
        for step in steps {
            do {
                try await session.sendControl(step.operation, vital: true)
            } catch let denial as SafetyDenial where Self.isStopAlreadyInFlight(denial) {
                // another stop (the backstop, stop-at-weight, or an
                // earlier tap) went out moments ago and is stopping the shot.
                // Pressing again would restart it, so not pressing is success.
                continue
            } catch let denial as SafetyDenial {
                failures.append("\(step.label): \(denial.operatorMessage)")
            } catch {
                failures.append("\(step.label): \(String(describing: error))")
            }
        }
        // never `try?`. A STOP that silently does nothing is worse
        // than one that refuses out loud — the user is standing at a machine
        // they believe they have just stopped. Surfaced through the same
        // `lastDenial` channel every other refusal uses, and cleared on success
        // so it cannot linger past the failure it describes.
        //
        // The shot press itself is now ungated whenever the machine is
        // observably brewing, control or not. The hot-water zero is not: it is
        // a register write with no running signal behind it, so the gate still
        // holds it below the control switch, and it is only attempted when
        // control is on. Each step is still named rather than lumped
        // together, so a refusal says which step it was.
        // A per-actuator running signal is what would close that gap; see
        // `SafetyPolicy.isStoppingPress(_:)`.
        //
        // When the shot press itself did not go out, the one other stop there is
        // is the power switch: the machine's top button does not stop a profiled
        // run (2026-09-26 findings §4). Say so where the operator is looking.
        lastDenial =
            failures.isEmpty
            ? nil
            : "STOP incomplete — " + failures.joined(separator: "; ")
                + (failures.contains { $0.hasPrefix("shot stop") } ? ". " + Self.powerSwitchHint : "")
    }

    /// The fallback a failed STOP points at. Apart from an app's `0x0096` press,
    /// the power switch is the only thing that stops a profiled run.
    static var powerSwitchHint: String { "If it is still running, turn the machine off at its power switch." }

    // MARK: Derived display values
    //
    // Per-link-state text is ``LinkStatus``'s job, not the model's.

    /// Whether readings should be shown as current or greyed out.
    ///
    /// Not the same as "connected": the link can be up while the machine has
    /// gone quiet, and showing a three-minute-old temperature as if it were
    /// live is how someone burns themselves.
    var readingsAreCurrent: Bool { state.isReportingLive }

    /// Whether the last `.shotStarted` opened an extraction of its own, which a
    /// `.shotRetracted` can then drop whole.
    private var segmentOpenedExtraction = false

    /// The machine's configuration as last read when this extraction opened,
    /// filed with it. Taken at the start because the extraction is
    /// archived at its *end*, which can be after a drop has cleared the reads.
    private var extractionMachineConfiguration: MachineConfiguration?

    /// When our hot-water start went out, until the machine confirms it.
    private var hotWaterRequestedAt: Date?

    /// When our clean start went out, until the machine confirms it.
    private var cleanRequestedAt: Date?

    /// The clean and temperature settings.
    let machineSettings: MachineSettingsEditor

    // MARK: Saturation

    /// Which fields hit the decoder's clamp in the *latest* report.
    ///
    /// A clamped value is not a measurement, and the tiles rendering these must
    /// not draw it as one. Empty is the normal case.
    var saturatedNow: LitaTelemetry.Saturation {
        readingsAreCurrent ? (state.telemetry?.saturated ?? []) : []
    }

    /// Which fields have hit the clamp at any point in the current extraction.
    /// See ``ScalingEvidence/saturatedThisShot``.
    var saturatedThisShot: LitaTelemetry.Saturation { scalingEvidence.saturatedThisShot }

    /// The live chart's y-axis ceiling. See ``ScalingEvidence/chartCeiling(for:)``.
    var chartCeiling: Double { scalingEvidence.chartCeiling(for: recorder.samples) }

    // MARK: Link health and reconnection

    /// The attention-timing decision for both links, extracted to its
    /// own type. The model feeds it the current link states on the
    /// ticker and reads back whether each needs attention; retrying the links,
    /// and the transport calls that entails, stay here in the model.
    private let linkHealth = LinkHealthMonitor()

    private(set) var machineRetryInFlight = false
    private(set) var scaleRetryInFlight = false

    private let linkHealthTicker: LinkHealthTicker

    /// Why the machine link needs attention, or `nil` when it does not.
    ///
    /// Deliberately `nil` during a healthy connect: "Connecting…" is not a
    /// problem, it is a link doing its job, and a Retry button next to it
    /// invites someone to interrupt a connection that was about to succeed.
    var machineTroubleReason: String? {
        guard linkHealth.machineNeedsAttention else { return nil }
        return LinkStatus.describing(state.link, reportingLive: state.isReportingLive).reason
    }

    var scaleTroubleReason: String? {
        guard linkHealth.scaleNeedsAttention else { return nil }
        return LinkStatus.describing(scaleLinkState, reportingLive: scaleIsLive).reason
    }

    private func startLinkHealthTicker() {
        linkHealthTicker.start { [weak self] in self?.refreshLinkHealth() }
    }

    /// Feed the current state of both links to the ``LinkHealthMonitor``, which
    /// owns the attention-timing decision.
    private func refreshLinkHealth() {
        linkHealth.refresh(
            machineLink: state.link, machineLive: state.isReportingLive,
            scaleLink: scaleLinkState, scaleLive: scaleIsLive)
    }

    /// Ask for the machine link back, now.
    ///
    /// `ReconnectingLink` already backs off and retries underneath, so this is
    /// not the only route home. It exists because someone standing at a machine
    /// that has just dropped mid-shot should not have to know that, or sit out
    /// a backoff window, to ask again.
    func retryMachineLink() async {
        guard !machineRetryInFlight else { return }
        machineRetryInFlight = true
        defer { machineRetryInFlight = false }
        do {
            try await session.connect()
            // Restart the grace clock so a retry that lands in `.connecting`
            // gets the same grace a fresh connection does, not a re-offer on the
            // next tick.
            linkHealth.machineRetried()
            lastDenial = nil
        } catch {
            lastDenial = "Could not reconnect to the machine: \(Self.describeLink(error))"
        }
    }

    func retryScaleLink() async {
        guard !scaleRetryInFlight else { return }
        scaleRetryInFlight = true
        defer { scaleRetryInFlight = false }
        do {
            try await scaleCoordinator?.connect()
            linkHealth.scaleRetried()
            lastDenial = nil
        } catch {
            lastDenial = "Could not reconnect to the scale: \(Self.describeLink(error))"
        }
    }

    private static func describeLink(_ error: Error) -> String {
        (error as? LinkError).map(LinkStatus.describe) ?? String(describing: error)
    }
}

extension MachineConfiguration {
    /// What the session has read of the machine's configuration, or `nil` when
    /// it has read none of it.
    init?(_ state: MachineState) {
        self.init(
            mainBlock: state.settings?.registers, mainBlockReadAt: state.settingsAt,
            settingsBlock: state.settingsBlock, settingsBlockReadAt: state.settingsBlockAt,
            firmwareVersion: state.firmwareBuild?.version,
            firmwareVersionReadAt: state.firmwareBuildAt)
        if isEmpty { return nil }
    }
}
