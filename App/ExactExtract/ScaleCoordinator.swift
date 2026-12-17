import ExactExtractCore
import ExactExtractTransport
import Foundation
import Observation

/// The Bookoo scale as a **second, independent link**, extracted from
/// ``DashboardModel``.
///
/// The scale has nothing to do with the machine — one can be live while the
/// other is down, and "real scale, simulated machine" is the owner's normal
/// case today — so it gets its own link, its own connection lifecycle, its own
/// liveness and decode-failure tracking, and the dose it is told. All of that
/// lives here.
///
/// What stays in ``DashboardModel`` is the *orchestration* a weight report
/// triggers, because it reaches across both devices and the shared recorder:
/// feeding the shot recorder, driving stop-at-weight, clearing the scale series
/// on a drop. The model installs those as ``onWeightReport`` / ``onDisconnected``
/// and this type calls them at the right moments. Errors it cannot resolve
/// itself (a dose or tare that the scale refused) are surfaced through
/// ``onError`` so the one `lastDenial` line the model owns stays the one place
/// the UI reads.
@MainActor
@Observable
final class ScaleCoordinator {

    // MARK: Links

    private let scale: BookooScaleClient
    private let scaleSimulator: SimulatedBookooScale?
    private let scaleDemo: DemoScaleDriver?
    private var pump: Task<Void, Never>?
    private var statePump: Task<Void, Never>?
    private var livenessTicker: Task<Void, Never>?

    let isScaleSimulated: Bool

    // MARK: Observed state

    private(set) var linkState: LinkState = .disconnected
    /// The latest weight report, or `nil` before the first one.
    private(set) var report: BookooWeightReport?
    /// Whether reports are still arriving. A connected scale that has gone quiet
    /// is a different state from a disconnected one, and the difference matters
    /// when a stop-at-weight is armed against it.
    private(set) var isLive = false
    private var lastReportAt: Date?
    /// Frames the decoder rejected, surfaced rather than swallowed: on real
    /// hardware this is the first sign the protocol map has drifted.
    private(set) var decodeFailures = 0

    /// The dose for the shot about to be pulled, in grams. Setting it pushes
    /// ``BookooCommand/setDoseWeight(grams:)`` at the scale so its own display
    /// can show a brew ratio; nothing else reads it.
    var shotDose: Double? {
        didSet {
            guard shotDose != oldValue else { return }
            if let shotDose { RecallStore.shared.record(shotDose, for: .dose) }
            Task { await pushDose() }
        }
    }

    /// Whether the scale is holding the dose we sent it.
    private(set) var doseState: ScaleDoseTracker.State = .unset
    private var doseTracker = ScaleDoseTracker()

    // MARK: Orchestration installed by the model

    /// A weight report arrived. The model feeds the recorder and stop-at-weight;
    /// this coordinator has already recorded the report and marked itself live.
    var onWeightReport: (@MainActor (BookooWeightReport) async -> Void)?
    /// The scale link left `.ready`. The model clears the scale series and
    /// disarms a stop-at-weight that was relying on it.
    var onDisconnected: (@MainActor () -> Void)?
    /// A scale command failed. Routed to the model's `lastDenial`.
    var onError: (@MainActor (String) -> Void)?

    // MARK: Construction

    /// Build the link from the chosen mode. The simulated scale follows the
    /// machine when both are simulated — it pours when the machine pumps — which
    /// is why it takes the machine's demo driver; `machineDemo` is `nil` when the
    /// machine is real, and `DemoScaleDriver` accepts that (a simulated scale
    /// beside a real machine simply free-runs).
    ///
    /// - Parameter preferredIdentifier: a specific scale chosen from a browse
    ///  , or `nil` to fall back to first-match — the only behaviour
    ///   that existed before a device picker did.
    ///
    /// - Parameter clock: what the simulated scale's tick waits on. Only that:
    ///   the liveness ticker below judges staleness against real `Date()`s, so a
    ///   stepped clock would not move it.
    init(
        mode: ConnectionPreferences.LinkMode, machineDemo: DemoMachineDriver?,
        preferredIdentifier: String? = nil, clock: any Clock<Duration> = ContinuousClock()
    ) {
        switch mode {
        case .real:
            let central = CoreBluetoothCentral(profile: .bookooScale)
            central.setPreferredIdentifier(preferredIdentifier)
            let link = ReconnectingLink(wrapping: central)
            self.scale = BookooScaleClient(link: link)
            self.scaleSimulator = nil
            self.scaleDemo = nil
            self.isScaleSimulated = false
        case .simulator:
            let simulatedScale = SimulatedBookooScale()
            self.scale = BookooScaleClient(link: simulatedScale)
            self.scaleSimulator = simulatedScale
            self.scaleDemo = DemoScaleDriver(
                scale: simulatedScale, machine: machineDemo, clock: clock)
            self.isScaleSimulated = true
        }
    }

    // MARK: Lifecycle

    /// Bring the scale up.
    ///
    /// Subscribe *before* connecting: the scale streams `03 0B` the moment the
    /// notification pipe opens, with no enable command to send, so a
    /// client that connects first drops the first frames on the floor.
    func start() async {
        guard pump == nil else { return }
        await scale.start()

        let messages = await scale.messages()
        pump = Task { [weak self] in
            for await message in messages {
                await self?.apply(message)
            }
        }

        let states = await scale.link.stateUpdates()
        statePump = Task { [weak self] in
            for await state in states {
                await self?.applyLinkState(state)
            }
        }

        livenessTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                self?.refreshLiveness()
                await self?.refreshDecodeFailures()
                self?.expireDoseDeadline()
            }
        }

        try? await scale.connect()
        await scaleDemo?.start()
    }

    func stop() async {
        await scaleDemo?.stop()
        pump?.cancel()
        pump = nil
        statePump?.cancel()
        statePump = nil
        livenessTicker?.cancel()
        livenessTicker = nil
        await scale.stop()
        await scale.disconnect()
    }

    /// Ask for the scale link back, now. Used by the model's Retry.
    func connect() async throws {
        try await scale.connect()
    }

    // MARK: Commands

    /// Tare the scale.
    ///
    /// Not routed through `SafetyPolicy`, deliberately: that gate exists for a
    /// machine with a heated boiler under pressure, and applying its ceremony to
    /// a load cell would be cargo-culting the constraint while making the real
    /// gates less effective through confirmation fatigue. Nothing here marks the
    /// scale as tared — the next report reading zero is what says it worked.
    func tare() async throws {
        try await scale.send(.tare)
    }

    /// Tare and start the scale's timer in one command, so the two cannot drift
    /// apart, putting the scale's series on the same zero as the machine's shot.
    func tareAndStartTimer() async throws {
        try await scale.send(.tareAndStartTimer)
    }

    // MARK: Inbound

    private func apply(_ message: BookooMessage) async {
        switch message {
        case .weight(let report):
            self.report = report
            lastReportAt = Date()
            isLive = true
            await onWeightReport?(report)

        case .powderWeight(let grams, _):
            // The one reply this device sends. Powder frames are never
            // spontaneous, so this is unambiguously the answer to a
            // `setDoseWeight`, and it echoes the value applied rather than a bare
            // ack — the only free confirmation on the whole peripheral surface.
            doseTracker.observed(echo: grams)
            doseState = doseTracker.state

        case .autoMode, .deviceSerial, .doseSetting, .modeConfiguration, .unrecognised:
            // Not modelled yet; the raw frame is carried on the message for
            // whoever does. `deviceSerial` and the undecoded `FF12` replies arrive
            // on the *write* characteristic, which this client does not
            // pump. Listed so a new `BookooMessage` case keeps failing to compile
            // until someone decides what the app does with it.
            break
        }
    }

    private func applyLinkState(_ state: LinkState) async {
        linkState = state
        guard state != .ready else {
            // A scale that just came back has forgotten the dose — it sleeps
            // after ~15 minutes and wakes with none of our state. Re-send.
            await pushDose()
            return
        }
        isLive = false
        // The dose lives inside the scale. Once it is gone, claiming it still
        // holds one is a statement about a device we can no longer hear.
        doseTracker.reset()
        doseState = doseTracker.state
        report = nil
        onDisconnected?()
    }

    private func refreshLiveness() {
        guard let lastReportAt else {
            isLive = false
            return
        }
        // A Bookoo streams at ~10 Hz (measured). A second and a half of
        // silence is a dozen missed frames, not jitter.
        isLive = Date().timeIntervalSince(lastReportAt) < 1.5
    }

    private func refreshDecodeFailures() async {
        decodeFailures = await scale.recentDecodeFailures.count
    }

    /// Let an unanswered `setDoseWeight` time out. On the same 500 ms tick as
    /// liveness, well inside the 2 s deadline. Silence here is the only way a
    /// scale below the command's firmware floor ever announces itself.
    private func expireDoseDeadline() {
        doseTracker.tick()
        doseState = doseTracker.state
    }

    /// Tell the scale the dose. Sent on change and on the link becoming ready —
    /// the second half is not belt-and-braces: the dose is state held inside the
    /// scale, which sleeps and comes back not knowing anything we told it.
    private func pushDose() async {
        guard linkState == .ready, let shotDose else { return }
        do {
            try await scale.send(.setDoseWeight(grams: shotDose))
            doseTracker.sent(grams: shotDose)
            doseState = doseTracker.state
        } catch {
            onError?("Could not set the dose on the scale: \(error)")
        }
    }
}
