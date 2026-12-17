import ExactExtractCore
import ExactExtractTransport
import Foundation
import Observation

/// What the Free run control holds and sends: the priority and the
/// slider's value, the start, and the live setpoint stream.
///
/// Extracted from ``DashboardModel`` for the same reason as
/// ``StopAtWeightCoordinator``: the model is capped, and this is a
/// responsibility of its own. It does **not** stop a run. STOP is the model's
/// ``DashboardModel/emergencyStop()``, which presses whichever coil the status
/// block says is running, and that is ``LitaCoil/freeMode`` during a free run.
///
/// ### One run is one hold
///
/// ``start()`` expects the caller to have granted the ``LitaCoil/freeMode``
/// confirmation, which is what the hold button does. The gate spends it on the
/// start press, so a second run needs a second hold.
///
/// ### Only a run started here is steered
///
/// The setpoint goes into the half of `0x058B` this controller's ``priority``
/// names. A free run begun elsewhere (the vendor app, the front panel) may have
/// the other priority, and what a setpoint in the wrong half does is
/// (unverified), so such a run can be stopped from here but is not steered
/// (``canAdjust``).
@MainActor
@Observable
final class FreeRunController {

    /// What the run holds steady. Changed only while no run is on, so the
    /// slider's unit cannot change under a live setpoint.
    private(set) var priority: FreeRunPriority = .pressure

    /// The slider, in bar or ml/s by ``priority``. The fader shows it and
    /// ``move(to:)`` changes and sends it. Zero when a run starts, as the run
    /// itself does (the vendor sends `[0, 0]` first).
    var value: Double = 0

    /// A run is on: the machine reports it, or we pressed start and it has not
    /// had time to (``SafetyPolicy/freeRunStartGrace``). Fed by ``observe(machineReportsRun:now:)``.
    private(set) var isRunning = false

    /// Whether the slider is live: a run we started, still going.
    var canAdjust: Bool { isRunning && startedHere }

    /// Where a refusal goes, shown under STOP. The model wires it to its
    /// `lastDenial`, the one channel every other refusal uses.
    @ObservationIgnored var report: (String?) -> Void = { _ in }

    @ObservationIgnored private let session: LitaSession
    @ObservationIgnored private let stopAtWeight: StopAtWeightCoordinator

    /// When our start press went out, for the grace before the first poll can
    /// have seen the run.
    private var startedAt: Date?
    /// The run is the one ``start()`` began, not one the machine reported on
    /// its own.
    private var startedHere = false
    /// The machine has reported the run since it began, so its report, not the
    /// grace, now says when it is over.
    private var machineHasReported = false

    init(session: LitaSession, stopAtWeight: StopAtWeightCoordinator) {
        self.session = session
        self.stopAtWeight = stopAtWeight
    }

    /// Choose pressure or flow. Refused while a run is on.
    func setPriority(_ new: FreeRunPriority) {
        guard !isRunning else { return }
        priority = new
    }

    /// Start a run at zero, and arm the backstop for it.
    ///
    /// Not while one is on: the start press is the stop press too, so a second
    /// start would end the run it is under.
    func start() async {
        guard !isRunning else { return }
        value = 0
        // The clock as it stands before the run: the last run's, frozen. The
        // machine restarts it, but not before a report says so.
        let clockBefore = shotClock()
        do {
            try await session.startFreeRun(priority: priority)
            // The machine ends a run at 60 s; this is for the one that does not.
            stopAtWeight.armBackstop(ShotBackstop.freeRun)
            startedAt = Date()
            startedHere = true
            isRunning = true
            // The `[0, 0]` the session sends first is the trace's first point.
            staleClock = clockBefore
            lastTrace = FreeRunTrace(priority: priority, points: [.init(clock: 0, value: 0)])
            report(nil)
        } catch let denial as SafetyDenial {
            report(denial.operatorMessage)
        } catch let error as LitaSession.StartShotError {
            report(StartShotGate.message(for: error))
        } catch {
            report(String(describing: error))
        }
    }

    /// The slider moved. Sent only into a run started here.
    func valueChanged(_ new: Double) async {
        move(to: new)
        await sender?.value
    }

    /// A slider move: shown at once, sent in order. Moves arriving while a send
    /// is in flight collapse to the latest, so a stale value can never be the
    /// last one the machine gets (each move used to be its own task, free to
    /// arrive out of order).
    func move(to new: Double) {
        value = new.isFinite ? min(max(new, 0), FreeRunPriority.fullScale) : 0
        guard canAdjust else { return }
        pending = value
        guard sender == nil else { return }
        sender = Task { await drain() }
    }

    func released() async {
        guard canAdjust else { return }
        // Where the operator let go is the value the run then held.
        record(value)
        await sender?.value
        await session.flushThrottledWrite(key: LitaSession.freeRunSetpointKey)
    }

    @ObservationIgnored private var pending: Double?
    @ObservationIgnored private var sender: Task<Void, Never>?

    private func drain() async {
        while let offered = pending {
            pending = nil
            await send(offered)
        }
        sender = nil
    }

    private func send(_ offered: Double) async {
        guard canAdjust else { return }
        do {
            try await session.setFreeRunSetpoint(offered, priority: priority)
            record(offered)
        } catch is SafetyDenial {
            // The run ended between the drag and the gate. ``observe`` says so
            // on the next report; a refusal here would only be noise.
        } catch {
            report(String(describing: error))
        }
    }

    // MARK: Trace

    /// The setpoints of the run in progress, or of the last one that ran, until
    /// the next ``start()`` replaces it. Kept so that no run is lost:
    /// the owner's flow is to run one live, then save what it did.
    private(set) var lastTrace: FreeRunTrace?

    /// The shot clock the machine last reported, wired by the model. Seconds.
    @ObservationIgnored var shotClock: () -> Double? = { nil }

    /// The previous run's frozen clock, read at its start. A reading equal to
    /// it is the old run's, not this one's, until the clock moves.
    private var staleClock: Double?

    /// One setpoint offered at the machine's clock now. A second at the same
    /// clock replaces the first rather than stacking on it, so a drag that
    /// outpaces the clock leaves the value it ended on.
    private func record(_ value: Double) {
        guard var trace = lastTrace else { return }
        let clock = currentClock(after: trace.points.last?.clock ?? 0)
        if let last = trace.points.last, last.clock == clock {
            trace.points[trace.points.count - 1].value = value
        } else {
            trace.points.append(.init(clock: clock, value: value))
        }
        lastTrace = trace
    }

    /// The machine's clock for the run in progress: 0 until it has reported one
    /// (nothing, or the last run's), and never before the last point.
    private func currentClock(after floor: Double) -> Double {
        guard let reported = shotClock() else { return floor }
        if let staleClock {
            if reported == staleClock { return floor }
            self.staleClock = nil
        }
        return max(reported, floor)
    }

    /// Follow the machine: called with every report, with whether
    /// ``MachineState/isFreeRunInProgress`` says a run is on.
    func observe(machineReportsRun: Bool, now: Date = Date()) {
        if machineReportsRun {
            machineHasReported = true
            isRunning = true
            return
        }
        guard isRunning else { return }
        if !machineHasReported, let startedAt,
            now.timeIntervalSince(startedAt) < SafetyPolicy.freeRunStartGrace
        {
            return
        }
        // The trace is this run's only if we started it; its last setpoint
        // held until here, which is what a saved profile's last stage needs.
        if startedHere, var trace = lastTrace {
            trace.endClock = currentClock(after: trace.points.last?.clock ?? 0)
            lastTrace = trace
        }
        isRunning = false
        startedHere = false
        machineHasReported = false
        startedAt = nil
        value = 0
    }
}

extension FreeRunPriority {
    /// The picker's label.
    var title: String {
        switch self {
        case .pressure: "Pressure"
        case .flow: "Flow"
        }
    }

    /// What the slider's number is in.
    var unit: String {
        switch self {
        case .pressure: "bar"
        case .flow: "ml/s"
        }
    }
}
