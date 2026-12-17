import ExactExtractCore
import Foundation

/// The report-driven state machine.
///
/// One rule, from which everything else follows — Decent's own words about the
/// DE1, quoted in a research note that is not in the public release: *"it is not what the DE1
/// was told to do, but what it reports that it is doing that causes
/// transitions."* Their early code trusted the commands it had sent and had to
/// be rewritten. We start where they ended up.
///
/// Concretely: ``MachineEvent/commandCompleted(_:)`` changes **nothing** here,
/// not even when the command succeeded. A successful `01 05 0096 FF00` means the
/// machine acknowledged the frame. It does not mean a shot is running — the
/// pump may not have started, the machine may be gating the command on a state
/// we cannot see, the echo may be from a queued write we have since superseded.
/// A shot starts when, and only when, the machine reports a shot time.
///
/// The reducer is a pure function of state and event, with the clock passed in.
/// That is what makes the interesting cases testable without waiting for them:
/// every transition below is reachable in a unit test with three lines and no
/// hardware.
public enum MachineReducer {

    /// Apply one event.
    ///
    /// - Parameters:
    ///   - state: mutated in place.
    ///   - event: an *observation*. Derived events are ignored, so a consumer
    ///     that republishes the whole event stream cannot feed the reducer its
    ///     own conclusions.
    ///   - now: the caller's clock, for ``MachineState/lastReportAt`` and
    ///     ``ShotState/observedStart``.
    /// - Returns: the events this transition derived, in the order they
    ///   happened. Empty is the common case.
    @discardableResult
    public static func reduce(
        _ state: inout MachineState,
        _ event: MachineEvent,
        at now: Date = Date()
    ) -> [MachineEvent] {
        switch event {
        case .linkStateChanged(let link):
            return applyLink(&state, link)

        case .telemetryReported(let telemetry):
            return applyTelemetry(&state, telemetry, at: now)

        case .statusCoilsReported(let coils):
            // Stored, and read here only for hot water and clean. Five bits
            // are named from hardware (the STOP-on-manual-run fix,
            // `LitaCoil.curveRunStatus` / `profiledRunStatus` /
            // `manualRunStatus` / `cleanRunStatus` / `hotWaterRunStatus`); the
            // rest are still unknown. Stamped so a reader can tell a
            // report from before this shot began.
            state.statusCoils = coils
            state.statusCoilsAt = now
            return applyClockCycles(&state, state.latestStatusCoils ?? coils, at: now)

        case .freeRunStatusReported(let coils):
            // . Bit 0 is a free-mode run; the rest are unnamed.
            state.freeRunStatusCoils = coils
            state.freeRunStatusCoilsAt = now
            return applyClockCycles(&state, state.latestStatusCoils ?? [], at: now)

        case .machineSettingsReported(let registers):
            // A short read is not the machine's settings; keep what we had.
            if let settings = MachineSettings(registers: registers) {
                state.settings = settings
                state.settingsAt = now
            }
            return []

        case .settingsBlockReported(let registers):
            // Kept raw, so length is the only check: a short read is
            // not the block, and what we had stands.
            if registers.count == LitaRegister.settingsBlockCount {
                state.settingsBlock = registers
                state.settingsBlockAt = now
            }
            return []

        case .firmwareVersionReported(let build):
            state.firmwareBuild = build
            state.firmwareBuildAt = now
            return []

        case .moduleFrameReceived(let frame):
            // Recorded, not interpreted. The module's heartbeat is the only
            // signal on this channel we can currently read, and only as
            // liveness — the payload's byte positions are unmapped.
            state.lastModuleFrame = frame
            state.lastModuleFrameAt = now
            // the one family on this channel we can read, the
            // accessory list and its connect/disconnect pushes.
            if let link = AccessoryLinkEvent(frame) {
                state.accessories.apply(link)
            }
            if let milo = MiloHeartbeat(frame) { state.milo = milo }
            return []

        case .frameUndecodable(let bytes):
            state.recentUndecodableFrames.append(bytes)
            let overflow =
                state.recentUndecodableFrames.count - MachineState.undecodableFrameHistoryLimit
            if overflow > 0 {
                state.recentUndecodableFrames.removeFirst(overflow)
            }
            return []

        case .commandCompleted:
            // Intentionally inert. See the type's doc comment.
            return []

        case .shotStarted, .shotEnded, .shotRetracted, .warningRaised, .warningCleared,
            .reportingBecameLive, .reportingBecameStale:
            // Derivations are outputs. Feeding one back in is a no-op.
            return []
        }
    }

    /// Apply a sequence of events, accumulating the derivations.
    @discardableResult
    public static func reduce(
        _ state: inout MachineState,
        events: [MachineEvent],
        at now: Date = Date()
    ) -> [MachineEvent] {
        events.flatMap { reduce(&state, $0, at: now) }
    }

    /// Mark reporting stale when nothing has arrived for `interval`.
    ///
    /// Time passing is not an event, so it cannot come through ``reduce(_:_:at:)``
    /// — but "the machine stopped talking while still connected" is a real
    /// transition a UI must show. Callers drive this from a timer.
    ///
    /// It does **not** end a running shot: a gap in reports is a gap in our
    /// knowledge, not evidence that the machine stopped. The shot keeps its last
    /// reported elapsed time, and ``MachineState/isReportingLive`` going false
    /// is the signal that the number is no longer current.
    @discardableResult
    public static func expireStaleReporting(
        _ state: inout MachineState,
        now: Date,
        after interval: TimeInterval
    ) -> [MachineEvent] {
        guard state.isReportingLive else { return [] }
        guard let last = state.lastReportAt, now.timeIntervalSince(last) > interval else {
            return []
        }
        state.isReportingLive = false
        return [.reportingBecameStale]
    }

    // MARK: - Transitions

    private static func applyLink(
        _ state: inout MachineState, _ link: LinkState
    ) -> [MachineEvent] {
        guard link != state.link else { return [] }
        state.link = link
        guard link != .ready else {
            // Connecting proves nothing about reporting. `isReportingLive` is
            // set by a report arriving, never by getting a link.
            return []
        }

        var derived: [MachineEvent] = []
        if state.isReportingLive {
            state.isReportingLive = false
            derived.append(.reportingBecameStale)
        }
        // A dropped link is not a finished shot, so no `.shotEnded` is emitted
        // — we do not know what the machine did after it stopped talking. The
        // shot slice resets because none of it is current any more; the last
        // telemetry is kept so a UI can show it greyed out.
        state.shot = ShotState()
        // Whatever the module said about its accessories was said over this
        // link. The Bookoo may have gone while we could not hear.
        state.accessories.forgetStatus()
        state.milo = nil
        state.settings = nil
        state.settingsAt = nil
        // . The same goes for the 0x0183 block. The release could only
        // change through an update, but a value nobody re-read since the drop
        // is not one to file a shot with either.
        state.settingsBlock = nil
        state.settingsBlockAt = nil
        state.firmwareBuild = nil
        state.firmwareBuildAt = nil
        return derived
    }

    /// Hot water and a clean both run the shot clock (the hot-water work and the cleaning-cycle work;
    /// LITA-HOT-WATER-RUNS-SHOT-CLOCK, LITA-CLEAN-RUNS-SHOT-CLOCK), and the
    /// coil that says so can arrive after the report that started a shot. So a
    /// shot running when one of those coils comes on, with no run-status coil
    /// beside it, was that cycle: it is retracted, never ended, so nothing
    /// files it.
    ///
    /// A free-mode run is a run-status coil, not a cycle: it is a shot pulled
    /// live from a slider, so its clock is the shot's (the free-mode work,
    /// LITA-FREE-MODE-RUNS-SHOT-CLOCK).
    private static func applyClockCycles(
        _ state: inout MachineState, _ coils: [Bool], at now: Date
    ) -> [MachineEvent] {
        let runStatus = [
            LitaCoil.curveRunStatus, LitaCoil.profiledRunStatus, LitaCoil.manualRunStatus,
            LitaCoil.freeRunStatus,
        ]
        if runStatus.contains(where: { MachineState.isOn($0, in: coils) }) {
            state.shot.clockCycle = nil
            return []
        }
        guard
            let cycle = [LitaCoil.hotWaterRunStatus, LitaCoil.cleanRunStatus]
                .first(where: { MachineState.isOn($0, in: coils) })
        else { return [] }
        state.shot.clockCycle = cycle
        guard state.shot.phase == .running else { return [] }
        state.shot.phase = .idle
        state.shot.observedStart = nil
        return [.shotRetracted]
    }

    private static func applyTelemetry(
        _ state: inout MachineState, _ telemetry: LitaTelemetry, at now: Date
    ) -> [MachineEvent] {
        var derived: [MachineEvent] = []

        state.telemetry = telemetry
        state.lastReportAt = now
        if !state.isReportingLive {
            state.isReportingLive = true
            derived.append(.reportingBecameLive)
        }

        if telemetry.warningNumber != state.warningNumber {
            let previous = state.warningNumber
            state.warningNumber = telemetry.warningNumber
            if telemetry.warningNumber == 0 {
                derived.append(.warningCleared(previous: previous))
            } else {
                derived.append(.warningRaised(telemetry.warningNumber))
            }
        }

        return applyShotClock(&state, telemetry.elapsedTime, at: now, into: derived)
    }

    /// How long the reported elapsed time may sit still before the shot is over.
    ///
    /// Elapsed is wall-clock since brew start, so it advances even through an
    /// inter-stage `awaitTime` dwell — that is what `pumpActiveTime` excludes,
    /// not this. So a stalled value genuinely means "not brewing", and the
    /// timeout only has to outlast dropped reports rather than a dwell.
    ///
    /// Two seconds at an observed 2–5 Hz report rate is four to ten missed
    /// reports. Generous — though the "shortest shot seen" it was measured
    /// against has since got shorter: Run 04b's profiled shot ran 6.7 s, which
    /// makes this nearer a third of one than the fifth originally claimed.
    public static let elapsedStallTimeout: TimeInterval = 2

    /// Decide whether a shot is running from the *movement* of the reported
    /// elapsed time.
    ///
    /// Register 1 is not a running flag. It holds the last shot's duration
    /// indefinitely — measured on hardware three separate ways — so the old
    /// rule ("`elapsedTime` is non-nil, therefore a shot is running") fired
    /// `.shotStarted` on the first report after connecting to an idle machine
    /// and then never fired `.shotEnded`, because that branch waited for a nil
    /// that never came. `ShotRecorder` would record a shot that was not
    /// happening.
    ///
    /// The rule instead:
    ///
    /// * The **first** report after connecting only establishes a baseline. It
    ///   can never start a shot, because a single sample cannot distinguish a
    ///   running clock from a frozen one.
    /// * A shot **starts** when the value *changes* — up because it is
    ///   counting, or down because it reset at the start of a new one. Both were
    ///   observed: the machine resets register 1 to a low value when a shot
    ///   begins.
    /// * A shot **ends** when the value stops changing for
    ///   ``elapsedStallTimeout``, or when the machine stops reporting a time at
    ///   all. The second case has never been observed and is kept because
    ///   nothing rules it out.
    /// Did the shot reach the machine's own target?
    ///
    /// Registers 9 and 10 are the volume and weight targets, and the firmware's
    /// own termini are `register 9 <= register 7` and
    /// `register 448 >= register 10 × 10`. Exactly one is live at a time — the
    /// axis is chosen by a selector register we do not poll — so whichever is
    /// non-zero is the one to judge against.
    ///
    /// ⚠️ Reads the **last report before the stall**, which is up to
    /// ``elapsedStallTimeout`` old. The accumulators freeze when the shot ends
    /// (they hold the finished shot's totals), so that staleness does
    /// not change the answer — but it does mean this cannot see anything the
    /// machine did in the final moment.
    static func outcome(of telemetry: LitaTelemetry?) -> ShotOutcome {
        guard let telemetry else { return .unknown }
        if telemetry.targetWeightGrams > 0 {
            return telemetry.weight >= telemetry.targetWeightGrams
                ? .reachedTarget : .endedBeforeTarget
        }
        if telemetry.targetVolumeMl > 0 {
            return telemetry.pumpedVolumeMl >= telemetry.targetVolumeMl
                ? .reachedTarget : .endedBeforeTarget
        }
        return .unknown
    }

    private static func applyShotClock(
        _ state: inout MachineState,
        _ reported: Double?,
        at now: Date,
        into derived: [MachineEvent]
    ) -> [MachineEvent] {
        var derived = derived
        let previous = state.shot.elapsed
        let hasBaseline = state.shot.lastElapsedAt != nil

        // The very first report after connecting establishes a baseline and
        // nothing else. One sample cannot tell a running clock from a frozen
        // one, and guessing "running" is what produced the phantom shot.
        guard hasBaseline else {
            state.shot.elapsed = reported
            state.shot.lastElapsedAt = now
            return derived
        }

        if reported != previous {
            // Changed — including nil→value and value→nil, both of which are
            // real transitions once a baseline exists. The machine resets
            // register 1 to a low value when a shot begins, so a *decrease* is
            // as much a start as an increase.
            state.shot.elapsed = reported
            state.shot.lastElapsedAt = now
            if reported == nil {
                if state.shot.phase == .running {
                    state.shot.outcome = outcome(of: state.telemetry)
                    derived.append(.shotEnded(duration: previous ?? 0))
                }
                state.shot.phase = .idle
                state.shot.observedStart = nil
            } else if let cycle = state.shot.clockCycle {
                // Hot water's or a clean's clock. A clock that went back with
                // that cycle's coil off is a new run, though: a shot started
                // straight after one must not be swallowed.
                if let previous, let reported, reported < previous,
                    !state.isStatusOn(cycle)
                {
                    state.shot.clockCycle = nil
                    state.shot.phase = .running
                    state.shot.observedStart = now
                    derived.append(.shotStarted)
                }
            } else if state.shot.phase == .idle {
                state.shot.phase = .running
                state.shot.observedStart = now
                derived.append(.shotStarted)
            } else if let previous, let reported, reported < previous {
                // . The clock went back towards zero while we still
                // thought the last run was going: a new run began inside the
                // stall window, before `elapsedStallTimeout` could end the old
                // one. On hardware an M run ended at the machine and a preset
                // run started ~2 s later (journal 2026-09-26T193316Z), and the
                // two were filed as one shot. The clock never runs backwards
                // within a run, so this is an end and a start. The ended run's
                // outcome is unknown: its last report is already overwritten.
                state.shot.outcome = .unknown
                derived.append(.shotEnded(duration: previous))
                state.shot.observedStart = now
                derived.append(.shotStarted)
            }
            return derived
        }

        // A cycle is over once its coil is off and its clock has stalled —
        // not at the coil alone, which the hot-water clock outlived.
        if let cycle = state.shot.clockCycle, !state.isStatusOn(cycle),
            let seenAt = state.shot.lastElapsedAt,
            now.timeIntervalSince(seenAt) >= elapsedStallTimeout
        {
            state.shot.clockCycle = nil
        }

        // Unchanged. A single repeated sample is just two reads inside one tenth
        // of a second; only a sustained stall means the shot is over.
        if state.shot.phase == .running,
            let seenAt = state.shot.lastElapsedAt,
            now.timeIntervalSince(seenAt) >= elapsedStallTimeout
        {
            state.shot.outcome = outcome(of: state.telemetry)
            derived.append(.shotEnded(duration: previous ?? 0))
            state.shot.phase = .idle
            state.shot.observedStart = nil
            // `elapsed` and `lastElapsedAt` are deliberately NOT cleared. The
            // machine goes on reporting the finished shot's duration for as long
            // as it likes, and forgetting it here would make the very next
            // report look like a change and start a phantom shot — the same bug
            // one step later.
        }
        return derived
    }
}
