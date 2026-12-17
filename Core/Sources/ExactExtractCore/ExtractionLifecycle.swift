import Foundation

/// Whether the trace on screen is one extraction or two.
///
/// `MachineReducer` knows **segments**: the machine ran, the machine stopped.
/// An **extraction** is the operator's idea, one puck that may be paused and
/// resumed across several segments. The two disagreeing about order has caused
/// three bugs, so the decision lives here as a value
/// type with no UI and no I/O. It takes the events and says what they mean; the
/// caller does the archiving.
///
/// The order a caller must keep, per report:
/// 1. ``runBegan(hasSamples:replacingRunningShot:)`` **before** the report's
///    sample is recorded. When it returns `true`, archive (reading
///    ``takeStartForArchive()``), clear the trace, then call ``end()``.
/// 2. ``segmentStarted(observedStart:)`` / ``segmentEnded()`` for the
///    reducer's `.shotStarted` / `.shotEnded`.
public struct ExtractionLifecycle: Sendable, Equatable {

    /// When the extraction's first segment began. A resume does not restamp it,
    /// or a paused extraction would be filed as beginning when it resumed.
    ///
    /// `nil` when there is no extraction, or once its start has been handed to
    /// the archive, so the same trace cannot be filed twice.
    public private(set) var startedAt: Date?

    /// Whether the last segment ended on its own rather than by the operator's
    /// STOP.
    ///
    /// It decides what the next press means. A profiled shot ends itself (Run
    /// 04b), so treating the next press as a resume welded two back-to-back
    /// doubles into one 62-second row. After a terminus the next run is a new
    /// shot; only an interrupted one stays open.
    ///
    /// A stop at the machine's own button is indistinguishable from a profile
    /// ending itself, so it reads as a terminus. That is an assumption, not an
    /// observation; closing it needs a per-actuator running signal, the same
    /// thing `SafetyPolicy.isStoppingPress` waits on.
    public private(set) var reachedTerminus = false

    /// The operator asked for the next run to continue this extraction
    ///. Spent by the next run start, whichever way it goes, and
    /// disarmed when the extraction ends.
    public private(set) var resumeArmed = false

    /// The operator pressed STOP on the running shot: the only evidence that a
    /// segment was interrupted rather than finished.
    ///
    /// Not set by stop-at-weight: that firing is the shot reaching its target,
    /// which is a terminus.
    private var stopPressed = false

    /// Which shot ``stopPressed`` was aimed at: its `observedStart` when STOP
    /// was pressed, `nil` if nothing was running.
    ///
    /// The session publishes state before the events derived from it, so a shot
    /// reads as running while its `.shotStarted` is still queued, and that is
    /// exactly when an operator presses STOP. Without this, the late
    /// `.shotStarted` cleared the flag and the interrupted shot was filed as
    /// finished. `LitaSessionTests.stateLeadsTheStartEvent` measures the window.
    private var stopAimedAt: Date?

    /// Whether the extraction began as a run from the machine's M button
    ///; `nil` until the status coils have said how it began.
    ///
    /// Decided once, from the first run's origin, and never flipped by a later
    /// segment: an M pulse that joins a paused shot must not take a
    /// real shot out of History. Coil 186's meaning is OBSERVED, not
    /// confirmed.
    public private(set) var isManualRun: Bool?

    public init() {}

    // MARK: Events

    /// A run began. Returns `true` when the extraction on screen is over, and
    /// must be archived and cleared before this run's first sample is recorded
    ///. Spends an armed resume either way.
    ///
    /// It is over when the last segment reached a terminus, when it was paused
    /// and the operator did not arm Resume (the merged-segment fix: the machine restarts a
    /// profile from zero on every press, so a resume is only ever the
    /// operator's call), or when this run replaced one still in progress.
    ///
    /// - Parameters:
    ///   - hasSamples: whether a trace is on screen.
    ///   - replacingRunningShot: a run was already in progress, and this one
    ///     began before the stall timer ended it.
    public mutating func runBegan(hasSamples: Bool, replacingRunningShot: Bool) -> Bool {
        defer { resumeArmed = false }
        let pausedWithoutResume = hasSamples && !reachedTerminus && !resumeArmed
        return reachedTerminus || pausedWithoutResume || replacingRunningShot
    }

    /// The reducer announced a segment start. Returns `true` when it opens a new
    /// extraction rather than resuming the open one.
    ///
    /// A STOP aimed at a different shot, or at none (a press the machine
    /// ignored), is cleared here. One aimed at this same shot stands, because
    /// this is its late `.shotStarted` catching up.
    public mutating func segmentStarted(observedStart: Date?) -> Bool {
        if stopAimedAt != observedStart {
            stopPressed = false
            stopAimedAt = nil
        }
        reachedTerminus = false
        guard startedAt == nil else { return false }
        startedAt = observedStart
        return true
    }

    /// The reducer announced a segment end. Returns whether it reached a
    /// terminus, i.e. ended without the operator's STOP.
    @discardableResult
    public mutating func segmentEnded() -> Bool {
        reachedTerminus = !stopPressed
        stopPressed = false
        stopAimedAt = nil
        return reachedTerminus
    }

    /// The operator pressed STOP while the shot that began at `runningShotStart`
    /// was on screen (`nil` if none was).
    ///
    /// Record it before the write goes out: a press that stops the shot must
    /// count even if a later step of the stop sequence throws.
    public mutating func operatorPressedStop(runningShotStart: Date?) {
        stopAimedAt = runningShotStart
        stopPressed = true
    }

    /// Make the next run continue this extraction. Only while it is paused.
    public mutating func armResume(shotRunning: Bool, hasSamples: Bool) {
        guard isPaused(shotRunning: shotRunning, hasSamples: hasSamples) else { return }
        resumeArmed = true
    }

    /// Hand the extraction's start to the archive, once. `nil` when there is
    /// nothing to file or it has been filed already.
    public mutating func takeStartForArchive() -> Date? {
        defer { startedAt = nil }
        return startedAt
    }

    /// The extraction is over: archived and cleared, by the operator's Reset or
    /// by the next run. A pending STOP is left alone; it belongs to a shot, not
    /// to the extraction.
    public mutating func end() {
        startedAt = nil
        reachedTerminus = false
        resumeArmed = false
        isManualRun = nil
    }

    /// How the extraction's run began, as the status coils report it. Only the
    /// first answer counts; the coils can arrive a poll after the clock starts,
    /// so this is offered on every report while a run is going.
    public mutating func originObserved(manual: Bool) {
        if isManualRun == nil { isManualRun = manual }
    }

    /// The link left `.ready`. The trace is dropped with it, so a total
    /// covering a stretch we could not see is not archived as one.
    public mutating func linkLost() {
        startedAt = nil
        // The trace is gone, so its tag must go too, or the next extraction would
        // inherit it and be hidden from History.
        isManualRun = nil
    }

    // MARK: Questions

    /// Stopped by the operator with a trace still open: can be resumed.
    ///
    /// Not the same as "no shot is running": an idle machine with nothing
    /// pulled is not paused.
    public func isPaused(shotRunning: Bool, hasSamples: Bool) -> Bool {
        !shotRunning && hasSamples && !reachedTerminus
    }

    /// Ended on its own and still on screen to be read.
    public func isComplete(shotRunning: Bool, hasSamples: Bool) -> Bool {
        !shotRunning && hasSamples && reachedTerminus
    }
}
