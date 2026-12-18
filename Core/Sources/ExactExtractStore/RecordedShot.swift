import ExactExtractCore
import Foundation

/// One shot, as stored.
public struct RecordedShot: Sendable, Equatable, Identifiable {

    /// `nil` until saved.
    public var id: Int64?

    /// When we first saw a running report, by *our* clock. Not the machine's —
    /// the machine reports elapsed seconds, not a wall time.
    public var startedAt: Date

    /// When the machine stopped reporting a time, by our clock.
    public var endedAt: Date?

    /// The flags the samples were decoded with.
    ///
    /// Stored per shot, not per install. Three of the four come from the
    /// vendor's cloud record rather than BLE and are still unverified, so if
    /// they are later corrected this is what says which shots need re-deriving
    /// and which were already right.
    public var flags: TelemetryFlags

    /// Free-text note, for the user.
    public var note: String

    /// Which coffee this was, if the user recorded one.
    ///
    /// A reference into the bean library rather than an embedded copy, so that
    /// correcting a bag's roast date fixes every shot pulled from it. `nil` is
    /// normal — plenty of shots get pulled without anyone writing anything
    /// down, and refusing to store those would just mean fewer shots stored.
    public var beanID: Int64?

    /// Dry dose in grams.
    ///
    /// Kept next to ``finalWeight`` and ``finalScaleWeight`` rather than
    /// derived from either: the brew ratio needs a dose that was *measured*,
    /// and inferring one from the output weight would be circular.
    public var dose: Double?

    /// Where the grinder was set. Empty when not recorded.
    public var grind: GrindSetting

    /// The saved profile Start ran for this shot, or `nil` for a shot
    /// started any other way: the machine's own buttons, or an unsaved curve.
    public var profileID: Int64?

    /// The curve Start actually sent for this shot.
    ///
    /// ``profileID`` alone cannot say what a shot was brewed with: the profile
    /// row is edited in place and nulled on delete, and the app applies the
    /// Select-tile overrides and the replay target on top of the saved row
    /// without saving them back. Only Start knows what went out, so Start files
    /// it here, and it is written once at insert and never touched again.
    ///
    /// `nil` means no curve of ours was sent: the shot was started from the
    /// machine's own buttons, was a live free run driven by setpoint writes
    ///, or was archived before schema 10 (not back-filled, because
    /// the profile row is not evidence of what ran).
    ///
    /// This is the recipe `DashboardModel.startShot` passed to
    /// `LitaSession.startShot`. The slot-1 register writes are
    /// `BrewCurveEncoder.encode` of it with `slot` forced to `.key1`, so the
    /// wire words are re-derivable from it.
    public var curveAsRun: SlotRecipe?

    /// The machine's settings blocks and firmware release as last read before
    /// the shot started. `nil` when none was read, and for every shot
    /// archived before schema 11. See ``MachineConfiguration``.
    public var machineConfiguration: MachineConfiguration?

    /// How it turned out. Empty when unrated, which is the normal
    /// state — see ``ShotRating/isEmpty``.
    public var rating: ShotRating

    public var samples: [ShotSample]

    /// The Bookoo scale's own series for this shot, if one was connected
    ///.
    ///
    /// Empty is a normal, expected state — the scale is optional hardware and
    /// the machine reports its own `tweight`. Kept as a separate series rather
    /// than merged into ``samples`` because they are two independent
    /// measurements on two links at two rates; see ``ScaleSample``.
    public var scaleSamples: [ScaleSample]

    /// The press-to-stop stretches this extraction was pulled in.
    ///
    /// One element for an ordinary shot; more when the operator stopped and
    /// started again, which the app files as one extraction. Their
    /// boundaries are on *our* clock, and they are the only record of the
    /// pauses: ``samples`` runs on a continuous axis that is the sum of the
    /// segments, so without these a three-minute pause and a three-second one
    /// are byte-identical rows. See ``ShotSegment``.
    ///
    /// **Empty means not recorded, not "never paused."** Shots archived before
    /// schema 7 are not the empty case — the migration gave each of them one
    /// segment, which it could do honestly because those rows are single-segment
    /// by construction. Empty is what a shot saved by a caller with no segments
    /// to give reads back as, and nothing fabricates one for it on the way in: a
    /// single segment spanning the row would claim the extraction ran unbroken,
    /// which is exactly the claim there would be no evidence for.
    public var segments: [ShotSegment]

    /// The scale-timer instant at which the puck first yielded.
    ///
    /// Stored rather than always recomputed so that the archive records *when
    /// we decided the shot started*, not just the series it was decided from —
    /// ``FirstDrop/defaultThreshold`` is provisional, and a shot saved under
    /// today's threshold should still say so after it changes. ``resolved()``
    /// is what fills it in from ``scaleSamples``.
    ///
    /// `nil` is ordinary: no scale connected, or the puck never yielded.
    public var firstDropScaleTime: Double?

    /// The run was started at the machine's M button, not by the app or a
    /// profile. Cleaning is usually done this way, and a run like that is not
    /// a shot to pull or to rate, so it is filed but left out of the history list
    /// and the done state. Whether a given M run was a clean or a manual brew is
    /// not something the app can tell.
    public var isManualRun: Bool

    public init(
        id: Int64? = nil,
        startedAt: Date,
        endedAt: Date? = nil,
        flags: TelemetryFlags,
        note: String = "",
        beanID: Int64? = nil,
        dose: Double? = nil,
        grind: GrindSetting = GrindSetting(),
        profileID: Int64? = nil,
        curveAsRun: SlotRecipe? = nil,
        machineConfiguration: MachineConfiguration? = nil,
        rating: ShotRating = ShotRating(),
        samples: [ShotSample],
        scaleSamples: [ScaleSample] = [],
        segments: [ShotSegment] = [],
        firstDropScaleTime: Double? = nil,
        isManualRun: Bool = false
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.flags = flags
        self.note = note
        self.beanID = beanID
        self.dose = dose
        self.grind = grind
        self.profileID = profileID
        self.curveAsRun = curveAsRun
        self.machineConfiguration = machineConfiguration
        self.rating = rating
        self.samples = samples
        self.scaleSamples = scaleSamples
        self.segments = segments
        self.firstDropScaleTime = firstDropScaleTime
        self.isManualRun = isManualRun
    }

    /// A copy with ``firstDropScaleTime`` derived from ``scaleSamples`` if it
    /// was not set explicitly.
    ///
    /// Call this on the way into the store. It is not done in ``init`` because
    /// a shot loaded back from the archive must keep the instant it was saved
    /// with — re-deriving on load would silently restate old shots under
    /// today's threshold, which is the exact thing storing the instant exists
    /// to prevent.
    public func resolved() -> RecordedShot {
        guard firstDropScaleTime == nil else { return self }
        var copy = self
        copy.firstDropScaleTime = FirstDrop.time(in: scaleSamples)
        return copy
    }

    // MARK: The three clocks
    //
    // A shot has three defensible elapsed times and they disagree. Until
    // this struct exposed exactly one of them, called `duration`, and
    // anything reaching for "how long was the shot" silently got the most
    // inclusive. Each is now named for what it measures; none is called
    // `duration`, because that name cannot be made honest.

    /// Wall-clock seconds since brew start, as the machine reported them
    /// (register 1405). Includes pre-infusion and every inter-stage dwell.
    ///
    /// Derived, but stored too, so the history list does not have to load every
    /// sample of every shot to render.
    public var wallClockDuration: Double? { samples.last?.time }

    /// Seconds the pump actually ran, excluding inter-stage dwell
    /// (register 1417).
    ///
    /// `nil` for shots archived before schema 4 — see
    /// ``ShotSample/pumpActiveTime``.
    public var pumpActiveDuration: Double? { samples.last?.pumpActiveTime }

    /// Total water the pump moved, in millilitres (register 1411).
    ///
    /// ⚠️ **Not yield.** It runs 80–120 mL ahead of the drink because the
    /// grounds absorb ~1.5–2× the dose first. Deliberately *not*
    /// named `totalOut` or anything adjacent to ``finalWeight`` — the two sit
    /// next to each other on this type and the whole risk is that they read as
    /// the same measurement in different units.
    ///
    /// `nil` for shots archived before schema 6.
    public var totalWaterMl: Double? { samples.last?.pumpedVolumeMl }

    /// Seconds of actual extraction — first drop to the last scale reading, on
    /// the scale's own timer.
    ///
    /// **This is the recipe clock.** "30 g in 30 s" is a claim about this
    /// number, not about ``wallClockDuration``: pre-infusion happens while the
    /// cup is empty and flow is unobservable, so charging it against the recipe
    /// makes a yield/time target start life in a deficit it can never recover.
    ///
    /// `nil` without a scale, which is a normal configuration — hence the other
    /// two clocks staying first-class rather than this becoming the axis.
    public var extractionDuration: Double? {
        guard let first = firstDropScaleTime, let last = scaleSamples.last?.time else {
            return nil
        }
        return last - first
    }

    // MARK: The pauses
    //
    // Not a fourth clock. The three above all measure the *shot*, on axes the
    // machine and the scale supply; these two measure the extraction as a piece
    // of the morning, on our clock, and they exist because ``wallClockDuration``
    // deliberately does not include the time nobody was pulling coffee.

    /// Seconds this extraction spent stopped, summed over every pause.
    ///
    /// `0` for a shot that was pulled in one go — which is a measurement, not a
    /// default: one segment means one press, and one press means no pause.
    ///
    /// `nil` when the pauses are **unknown**: a shot archived by a caller that
    /// recorded no segments, or one where a segment other than the last has no
    /// end, which leaves the gap after it unmeasurable. The difference from `0`
    /// is the whole point of the column — "we know it was never paused" and "we
    /// have no idea" must not read the same.
    public var pausedTime: Double? {
        guard let first = segments.first else { return nil }
        var total: Double = 0
        var previousEnd = first.endedAt
        for segment in segments.dropFirst() {
            guard let end = previousEnd else { return nil }
            total += segment.startedAt.timeIntervalSince(end)
            previousEnd = segment.endedAt
        }
        // An open last segment leaves the extraction's own end unknown, but not
        // the gaps before it — those are all closed by the segment that follows
        // them. Only a *middle* segment without an end makes the sum unknowable,
        // which the loop above catches.
        return total
    }

    /// Seconds from the first press to the last reading of the last segment,
    /// pauses included, on our clock.
    ///
    /// Named at length on purpose. ``wallClockDuration`` is already "wall clock"
    /// as the *machine* means it — register 1405, summed across the segments and
    /// blind to the gaps between them — and a shot paused for three minutes has
    /// two very different honest answers to "how long did that take". This is
    /// the one a person watching the counter would give.
    ///
    /// `nil` when segments were not recorded, and when the last one is still
    /// open. Distinct from `endedAt - startedAt`, which is close but includes
    /// however long it took the app to decide the shot was over and file it.
    public var elapsedIncludingPauses: Double? {
        guard let first = segments.first, let end = segments.last?.endedAt else { return nil }
        return end.timeIntervalSince(first.startedAt)
    }

    public var peakPressure: Double? { samples.map(\.pressure).max() }

    public var finalWeight: Double? { samples.last?.weight }

    /// Final weight from the scale, which is a different number from
    /// ``finalWeight`` and deliberately not reconciled with it. When the two
    /// disagree that is a fact about the shot, not an error to be smoothed.
    public var finalScaleWeight: Double? { scaleSamples.last?.weight }

    /// Brew ratio as the `N` in `1:N`, or `nil` without both a dose and an
    /// output weight.
    ///
    /// **Prefers the scale.** ``finalScaleWeight`` comes from the one device in
    /// this project whose protocol is hardware-validated (`docs/11` §3);
    /// ``finalWeight`` is the machine's `tweight`, decoded with scaling flags
    /// that are still unverified and where a wrong guess is a clean 10× error.
    /// Where both exist the scale wins — and the two are still never
    /// reconciled, per the scale-wiring work.
    public var brewRatio: Double? {
        guard let dose, dose > 0 else { return nil }
        guard let yield = finalScaleWeight ?? finalWeight else { return nil }
        return yield / dose
    }
}

/// A row in the history list: everything needed to render it without loading
/// the samples.
public struct ShotSummary: Sendable, Equatable, Identifiable {
    public let id: Int64
    public let startedAt: Date
    public let endedAt: Date?

    /// Wall-clock seconds since brew start (register 1405), named for the clock
    /// it is.
    ///
    /// The history list shows this one because it is the only clock every shot
    /// has — ``RecordedShot/extractionDuration`` needs a scale, and a list that
    /// showed a time for some rows and a dash for others would be worse than a
    /// list that is clear about which time it shows.
    public let wallClockDuration: Double?

    public let peakPressure: Double?
    public let finalWeight: Double?
    /// The scale's final weight, or `nil` when no scale was recording. Stored
    /// on the row so the history list can show it without loading a series.
    public let finalScaleWeight: Double?
    public let sampleCount: Int
    public let note: String

    public let beanID: Int64?

    /// Denormalized from the bean library so the list can render "Ethiopia
    /// Guji" without a second query per row. `nil` when no bean was recorded,
    /// or when the bean has since been deleted.
    public let beanName: String?

    public let dose: Double?

    /// Just the scalar. The deviation axes are not summarised — they exist to
    /// be fitted against, not skimmed in a list.
    public let ratingOverall: Int?

    /// See ``RecordedShot/isManualRun``.
    public let isManualRun: Bool

    public init(
        id: Int64, startedAt: Date, endedAt: Date?, wallClockDuration: Double?,
        peakPressure: Double?, finalWeight: Double?, finalScaleWeight: Double? = nil,
        sampleCount: Int, note: String,
        beanID: Int64? = nil, beanName: String? = nil,
        dose: Double? = nil, ratingOverall: Int? = nil, isManualRun: Bool = false
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.wallClockDuration = wallClockDuration
        self.peakPressure = peakPressure
        self.finalWeight = finalWeight
        self.finalScaleWeight = finalScaleWeight
        self.sampleCount = sampleCount
        self.note = note
        self.beanID = beanID
        self.beanName = beanName
        self.dose = dose
        self.ratingOverall = ratingOverall
        self.isManualRun = isManualRun
    }
}

// MARK: - Register blob encoding

enum RegisterBlob {

    /// Registers are stored big-endian, which is the order they arrive in on
    /// the wire. That means a hex dump of the blob is byte-identical to the
    /// Modbus payload — so a stored shot can be replayed through the decoder,
    /// or pasted into `tools/decode_telemetry.py`, with no conversion step.
    static func encode(_ registers: [UInt16]) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(registers.count * 2)
        for register in registers {
            bytes.append(UInt8(truncatingIfNeeded: register >> 8))
            bytes.append(UInt8(truncatingIfNeeded: register))
        }
        return bytes
    }

    static func decode(_ bytes: [UInt8]) throws -> [UInt16] {
        guard bytes.count % 2 == 0 else {
            throw StoreError.corruptRow(
                "register blob has an odd length (\(bytes.count) bytes)")
        }
        return stride(from: 0, to: bytes.count, by: 2).map { offset in
            UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
        }
    }
}
