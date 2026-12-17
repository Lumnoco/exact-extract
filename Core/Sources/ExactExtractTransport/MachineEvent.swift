import ExactExtractCore
import Foundation

/// The one event type the app observes.
///
/// , from the Decent post-mortem in a research note that is not in the public release:
/// de1app grew a thicket of `register_state_change_handler` callbacks and had to
/// be migrated to an event bus later, with parts of the codebase still stuck in
/// the old form years on. So there is exactly one stream and one event type
/// here, from the first commit, and nothing above the transport gets a callback.
///
/// Events split into two groups, and the split is load-bearing:
///
/// * **Observations** are things that arrived from outside — a link transition,
///   a decoded report, a frame we could not parse. They are the reducer's input.
/// * **Derivations** are things the reducer concluded by comparing one
///   observation to the last. They are the reducer's *output* only; feeding one
///   back in is a no-op, so a consumer that re-publishes events cannot create a
///   loop.
///
/// Note what is absent: there is no `.shotRequested`, no `.commandSent`. A
/// command we sent is not evidence of anything. See ``MachineReducer``.
public enum MachineEvent: Sendable, Equatable {

    // MARK: Observations

    /// The transport's lifecycle changed.
    case linkStateChanged(LinkState)

    /// A `0x057C` block arrived and decoded — either an unsolicited report or
    /// the answer to a poll. The reducer does not distinguish: a report is a
    /// report.
    case telemetryReported(LitaTelemetry)

    /// The seven-coil block at `0x00B6` was read.
    ///
    /// Carried as a bare bit vector because the bit order is **not known**.
    /// `docs/04-protocol.md` lists eight candidate flag names (`isClean`,
    /// `isScaleConnected`, `isWaterBox`, `showWaterAlarm`, `isOperating`,
    /// `isUpgrading`, `isAutoLinkConnected`, `isOperateLinkConnected`) for seven
    /// coils, and nothing pins a name to an index. Naming them here would be
    /// fabricating a mapping; a capture resolves it.
    case statusCoilsReported([Bool])

    /// The `0x00C1` status block was read: eight coils, LSB first. Bit 0 is
    /// ``LitaCoil/freeRunStatus``; bits 1–7 are unnamed. Its own read,
    /// the vendor's frame, so its own event and its own freshness stamp.
    case freeRunStatusReported([Bool])

    /// The `0x0000` block was read: the machine's settings.
    /// Only the reply to our own read of it; see ``MachineSettings``.
    case machineSettingsReported([UInt16])

    /// The `0x0183` block was read. Raw: its offsets are largely
    /// unmapped, so nothing here interprets it. Only the reply to our
    /// own read of it.
    case settingsBlockReported([UInt16])

    /// Register `0x05A1` was read: the firmware release.
    case firmwareVersionReported(FirmwareBuild)

    /// A notification arrived that no decoder accepted. Surfaced rather than
    /// dropped, so an unknown frame shape from real hardware is visible instead
    /// of silently swallowed.
    case frameUndecodable([UInt8])

    /// A queued command finished, one way or the other.
    case commandCompleted(CommandOutcome)

    /// A well-formed frame arrived on the FF55 event channel (`…2C10`).
    ///
    /// This is the BLE module talking, not the machine: a status
    /// heartbeat it pushes at ~2 Hz unasked, plus accessory-tunnel traffic.
    /// Nothing hydraulic rides it.
    ///
    /// The frame is surfaced whole and **not** interpreted. Exactly one value
    /// inside the heartbeat payload is identified (`0x0258` = register 33's
    /// standby setpoint) and the remaining byte positions are unmapped, so
    /// there is nothing yet to derive. What it is good for today is liveness:
    /// it arrives on the module's own schedule, so it says the radio is alive
    /// independently of whether the machine is answering polls.
    case moduleFrameReceived(FF55.Frame)

    // MARK: Derivations

    /// Telemetry began reporting a positive elapsed time.
    case shotStarted

    /// Telemetry stopped reporting an elapsed time. `duration` is the last
    /// elapsed value the machine reported, not a time we measured.
    case shotEnded(duration: Double)

    /// The run announced by the last ``shotStarted`` was a hot-water cycle, not
    /// a shot: it runs the same clock, and the status coil that says which it
    /// was can arrive after the report that started it. Nothing ran
    /// that should be filed.
    case shotRetracted

    /// ``LitaTelemetry/warningNumber`` went from 0 to non-zero.
    case warningRaised(Int)

    /// ``LitaTelemetry/warningNumber`` went back to 0.
    case warningCleared(previous: Int)

    /// The first report since connecting, or since the last stall.
    case reportingBecameLive

    /// Reports stopped: either the link left ``LinkState/ready`` or a staleness
    /// deadline passed with no report.
    case reportingBecameStale

    /// Whether this event is an observation (reducer input) rather than a
    /// derivation (reducer output).
    public var isObservation: Bool {
        switch self {
        case .linkStateChanged, .telemetryReported, .statusCoilsReported,
            .freeRunStatusReported, .machineSettingsReported, .settingsBlockReported,
            .firmwareVersionReported, .frameUndecodable, .commandCompleted, .moduleFrameReceived:
            true
        case .shotStarted, .shotEnded, .shotRetracted, .warningRaised, .warningCleared,
            .reportingBecameLive, .reportingBecameStale:
            false
        }
    }
}

/// Where a shot is, as far as the machine has said.
public enum ShotPhase: Sendable, Equatable {
    /// No shot time is being reported.
    case idle
    /// The machine is reporting a positive, live elapsed time.
    case running
}

/// Why a shot stopped, as far as the reports can say.
///
/// The machine distinguishes more cases than this internally — a profile that
/// runs to its end marker finishes in state `101`, a shot cut off by the weight
/// target ends in state `0` — but that state byte is **not in the 22-register
/// block we poll**, so a client cannot see it today. What a client *can* see is
/// whether the accumulator on the live axis reached the machine's own target,
/// which the same block has always carried in registers 9 and 10 and which we
/// only started decoding in the shot state-machine review.
public enum ShotOutcome: Sendable, Equatable {

    /// The accumulator reached the target the machine was aiming at.
    case reachedTarget

    /// The shot ended with the accumulator short of the target.
    ///
    /// ⚠️ **This is two things, not one.** A profile that runs out of stages
    /// ends here, and so does a shot somebody stopped by hand. They mean
    /// different things when you look at the shot afterwards, and separating
    /// them needs the machine's state byte — register 4288, or the machine mode
    /// at register 1465. Both are readable (FC03 checks no address) and neither
    /// is confirmed on hardware yet, so neither is polled. Do not guess between
    /// them in a UI; say the shot ended short.
    case endedBeforeTarget

    /// No target was reported, so nothing can be said about why it ended.
    ///
    /// Normal rather than exceptional: the targets are zero until a shot has
    /// run, and a free/manual-mode run has no target at all.
    case unknown
}

/// The shot slice of ``MachineState``.
public struct ShotState: Sendable, Equatable {

    public var phase: ShotPhase = .idle

    /// The most recent elapsed time the machine reported, seconds.
    public var elapsed: Double?

    /// When *we* first saw a running report. Our clock, not the machine's —
    /// useful for aligning against a scale's time series (the Decent
    /// "normalise every series to espresso start" lesson), never for display in
    /// place of ``elapsed``.
    public var observedStart: Date?

    /// The last elapsed value we saw, and when we saw it — the two things the
    /// running/idle decision actually needs.
    ///
    /// `elapsedTime` being present does **not** mean a shot is running. Register
    /// 1 holds the *last* shot's duration indefinitely: a freshly-woken idle
    /// machine reported `12` and held it across reads a minute apart, and a
    /// finished shot froze at `51` for the next eighty seconds. A shot is
    /// running while that number is **changing**, not while it is non-zero.
    public var lastElapsedAt: Date?

    /// The status coil of a cycle that is running the clock, so its motion is
    /// not a shot: ``LitaCoil/hotWaterRunStatus`` (the hot-water work,
    /// LITA-HOT-WATER-RUNS-SHOT-CLOCK) or ``LitaCoil/cleanRunStatus`` (the cleaning-cycle work,
    /// LITA-CLEAN-RUNS-SHOT-CLOCK); `nil` for a shot. Set when that coil comes
    /// on. Cleared only once the clock has stalled with that coil off, because
    /// the clock was seen to tick once more 0.2 s after the hot-water coil went
    /// off; or when a run-status coil comes on.
    public var clockCycle: UInt16?

    /// Why the last shot stopped. `nil` until one has ended on this link.
    ///
    /// Deliberately not cleared when the next shot starts — the same reason
    /// ``elapsed`` is not: a finished shot's summary should survive until there
    /// is a newer one to replace it.
    public var outcome: ShotOutcome?

    public init(
        phase: ShotPhase = .idle,
        elapsed: Double? = nil,
        observedStart: Date? = nil,
        lastElapsedAt: Date? = nil,
        outcome: ShotOutcome? = nil
    ) {
        self.phase = phase
        self.elapsed = elapsed
        self.observedStart = observedStart
        self.lastElapsedAt = lastElapsedAt
        self.outcome = outcome
    }

    public var isRunning: Bool { phase == .running }
}

/// Everything the app knows about the machine, and nothing it merely hopes.
public struct MachineState: Sendable, Equatable {

    /// Transport lifecycle.
    public var link: LinkState = .disconnected

    /// The most recent decoded report, if any. Retained across a disconnect so a
    /// UI can grey out last-known values rather than blanking; check
    /// ``isReportingLive`` before treating it as current.
    public var telemetry: LitaTelemetry?

    /// When the last report arrived, by our clock.
    public var lastReportAt: Date?

    /// Raw `0x00B6` coil bits. See ``MachineEvent/statusCoilsReported(_:)``.
    public var statusCoils: [Bool]?

    /// When ``statusCoils`` last arrived, by our clock.
    public var statusCoilsAt: Date?

    /// ``statusCoils``, but only if they were read after the current shot
    /// began; otherwise `nil`, meaning "not known for this shot".
    ///
    /// . Telemetry and the status coils arrive on separate polls, so a
    /// shot can read as running while the last coil report still describes the
    /// idle machine before it. Trusting that report would say "nothing is
    /// running" about a shot that plainly is.
    public var currentStatusCoils: [Bool]? {
        guard let coils = statusCoils, let at = statusCoilsAt else { return nil }
        if let start = shot.observedStart, at < start { return nil }
        // The `0x00C1` block only if it too was read since the shot began:
        // a stale "no free run" would only delay its STOP by one poll, but a
        // stale "free run" would point a STOP at the wrong coil.
        var free = freeRunStatusCoils
        if let start = shot.observedStart, let freeAt = freeRunStatusCoilsAt, freeAt < start {
            free = nil
        }
        return Self.merged(coils, free)
    }

    /// Raw `0x00C1` coil bits. See ``MachineEvent/freeRunStatusReported(_:)``.
    public var freeRunStatusCoils: [Bool]?

    /// When ``freeRunStatusCoils`` last arrived, by our clock.
    public var freeRunStatusCoilsAt: Date?

    /// Both status blocks as one vector indexed from ``LitaCoil/statusBlockA``,
    /// so `0x00C1` sits at index 11 and every reader's index arithmetic holds.
    /// The four coils between the blocks are never read and stay `false`.
    static func merged(_ blockA: [Bool], _ blockB: [Bool]?) -> [Bool] {
        guard let blockB else { return blockA }
        let offset = Int(LitaCoil.statusBlockB - LitaCoil.statusBlockA)
        var all = blockA + Array(repeating: false, count: max(0, offset - blockA.count))
        all = Array(all.prefix(offset)) + blockB
        return all
    }

    /// The last reports of both blocks, merged, regardless of when they came.
    public var latestStatusCoils: [Bool]? {
        guard statusCoils != nil || freeRunStatusCoils != nil else { return nil }
        return Self.merged(statusCoils ?? [], freeRunStatusCoils)
    }

    /// The last status report says a free-mode run is in progress.
    public var isFreeRunInProgress: Bool { isStatusOn(LitaCoil.freeRunStatus) }

    /// The last status report says a hot-water cycle is running.
    public var isHotWaterRunning: Bool { isStatusOn(LitaCoil.hotWaterRunStatus) }

    /// The last status report says a clean cycle is running.
    public var isCleanRunning: Bool { isStatusOn(LitaCoil.cleanRunStatus) }

    /// Whether the last status report has `coil` on.
    public func isStatusOn(_ coil: UInt16) -> Bool {
        latestStatusCoils.map { Self.isOn(coil, in: $0) } ?? false
    }

    /// Whether `coil` is on in a status report, indexed from `0x00B6` (both
    /// blocks merged, see ``merged(_:_:)``).
    public static func isOn(_ coil: UInt16, in statusCoils: [Bool]) -> Bool {
        let index = Int(coil) - Int(LitaCoil.statusBlockA)
        return statusCoils.indices.contains(index) && statusCoils[index]
    }

    /// The scale and grinder as the machine's BLE module reports them, from
    /// FF55 frames on `…2C10`. Unknown until the module answers the
    /// accessory-list query or pushes a connect/disconnect; forgotten when the
    /// machine link drops.
    public var accessories = AccessoryLinks()

    /// The Milo's latest heartbeat, relayed on FF55. `nil` until one
    /// arrives, and again after the machine link drops.
    public var milo: MiloHeartbeat?

    /// The machine's settings as last read. `nil` until a read
    /// answers, and again after the link drops: the vendor app can change them
    /// while we cannot hear, and a stale value shown as the machine's is a
    /// value someone will save back.
    public var settings: MachineSettings?

    /// When ``settings`` was read, by our clock. The machine's own
    /// screen can change a setting without telling us, so a shot filed with
    /// these carries this: they are as last read, not as run.
    public var settingsAt: Date?

    /// The `0x0183` block as last read, raw, and when. Cleared on a
    /// drop for the same reason as ``settings``. Flow Meter Type is offset 12,
    /// and it scales register 7 itself, so a shot's pumped volume
    /// can only be re-derived with this beside it.
    public var settingsBlock: [UInt16]?
    public var settingsBlockAt: Date?

    /// The firmware release as last read, and when. Behaviour is
    /// release-specific, and our firmware reading is of 214, not this machine's
    /// 215 (``FirmwareBuild/measuredOnOurMachine``).
    public var firmwareBuild: FirmwareBuild?
    public var firmwareBuildAt: Date?

    /// The Bookoo's link as seen through the machine, in link terms.
    ///
    /// The machine's own link while that is not up; once it is, what the
    /// module reports: linked is ready, unlinked is disconnected, and not yet
    /// reported is connecting. Never ready on the machine's say-so alone.
    public var relayedScaleLink: LinkState {
        guard link == .ready else { return link }
        switch accessories.scale.status {
        case .linked: return .ready
        case .unlinked: return .disconnected
        case .unknown: return .connecting
        }
    }

    /// Latest ``LitaTelemetry/warningNumber``. `0` is no warning.
    public var warningNumber: Int = 0

    public var shot = ShotState()

    /// Whether reports are currently flowing.
    ///
    /// Set by the arrival of a report, cleared by the link leaving
    /// ``LinkState/ready`` or by ``MachineReducer/expireStaleReporting(_:now:after:)``.
    /// Deliberately **not** set by a write echoing: a machine that echoes a write
    /// has not thereby said anything about its readings.
    public var isReportingLive: Bool = false

    /// The most recent frame from the FF55 event channel, if any.
    ///
    /// Kept whole and uninterpreted — see ``MachineEvent/moduleFrameReceived(_:)``
    /// for why there is nothing to derive from it yet.
    public var lastModuleFrame: FF55.Frame?

    /// When the last FF55 frame arrived, by our clock.
    ///
    /// A separate clock from ``lastReportAt`` on purpose. The module pushes its
    /// heartbeat on its own schedule and the machine answers polls on ours;
    /// they can stop independently, and which one stopped is the difference
    /// between "the radio is gone" and "the machine stopped answering". Folding
    /// them into one liveness flag would throw that distinction away.
    public var lastModuleFrameAt: Date?

    /// Frames received that nothing could decode, most recent last. Bounded, so
    /// a peripheral spewing garbage cannot grow this without limit.
    public var recentUndecodableFrames: [[UInt8]] = []

    /// How many undecodable frames to retain.
    public static let undecodableFrameHistoryLimit = 8

    public init() {}

    /// Whether the transport is up. The only place `.ready` is interpreted.
    public var isConnected: Bool { link == .ready }
}
