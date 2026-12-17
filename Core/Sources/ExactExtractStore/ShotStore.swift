import ExactExtractCore
import Foundation

/// On-device shot history.
///
/// Local SQLite, no server, no account — a research note that is not in the public release's "my
/// data is my data". Everything here is exportable as CSV or JSON
/// (``ShotExport``), because a log you cannot get out of the app is not really
/// yours.
///
/// ### What it stores, and why it stores the raw bytes too
///
/// Every sample keeps the `0x057C` registers it was decoded from, and every
/// shot keeps the ``TelemetryFlags`` those registers were decoded with. Three
/// of the four flags come from the vendor's *cloud device record*, not from
/// BLE — we cannot read them from the machine, and a wrong guess is a clean 10×
/// error in elapsed time and flow. Storing decoded values alone would bake that
/// error permanently into the archive. Storing raw + flags means a later
/// correction re-derives history instead of invalidating it.
///
/// It also costs almost nothing: 22 registers is 44 bytes, so a 30-second shot
/// at 10 Hz adds about 13 KB.
public actor ShotStore {

    /// Internal, not private, for the sync queries in `ShotStore+Sync.swift`.
    let database: SQLiteDatabase

    public enum Location: Sendable {
        case file(URL)
        /// Private in-memory database — used by tests so they touch no
        /// filesystem and share no state.
        case memory
    }

    public init(_ location: Location) throws {
        switch location {
        case .file(let url):
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            self.database = try SQLiteDatabase(.file(url))
        case .memory:
            self.database = try SQLiteDatabase(.memory)
        }
        try Self.migrate(database)
    }

    /// The default on-device location: Application Support, excluded from
    /// backups only if the user asks — a shot log is exactly the kind of thing
    /// people expect to survive a restore.
    public static func defaultURL() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true)
        return base.appendingPathComponent("ExactExtract/shots.sqlite")
    }

    // MARK: Writing

    /// Persist a shot and its samples atomically. Returns the assigned id.
    @discardableResult
    public func save(_ shot: RecordedShot) throws -> Int64 {
        // Derive the first-drop instant here, on the way in, rather than on the
        // way out. A shot is stamped with the threshold it was saved
        // under; loading must not restate it under a later one.
        let shot = shot.resolved()
        // The same encoding as a profile's curve, so the two cannot drift
        //. Written at insert only; no UPDATE on `shot` touches it.
        let curve = try shot.curveAsRun.map {
            String(decoding: try BrewCurveIO.json(.slot($0)), as: UTF8.self)
        }
        // . Inline on the row, not deduplicated: two blocks are ~200
        // bytes, against the 44 bytes every *sample* already carries. Written
        // at insert only, like the curve.
        let machine = shot.machineConfiguration
        return try database.inTransaction {
            try database.withStatement(
                """
                INSERT INTO shot
                    (started_at, ended_at, wall_clock_duration, peak_pressure,
                     final_weight, note,
                     flag_fast_time, flag_fast_speed, flag_has_scale, flag_cleaning,
                     final_scale_weight,
                     bean_id, dose_g, grind_setting, grind_label,
                     rating_overall, rating_acidity, rating_bitterness,
                     rating_sweetness, rating_body,
                     first_drop_scale_time, profile_id, curve_json,
                     main_block, main_block_read_at, settings_block, settings_block_read_at,
                     firmware_version, firmware_read_at, is_manual_run)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11,
                        ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23,
                        ?24, ?25, ?26, ?27, ?28, ?29, ?30)
                """
            ) { statement in
                try statement.bind(shot.startedAt.timeIntervalSince1970, at: 1)
                try statement.bind(shot.endedAt?.timeIntervalSince1970, at: 2)
                try statement.bind(shot.wallClockDuration, at: 3)
                try statement.bind(shot.peakPressure, at: 4)
                try statement.bind(shot.finalWeight, at: 5)
                try statement.bind(shot.note, at: 6)
                try statement.bind(shot.flags.isFastTime, at: 7)
                try statement.bind(shot.flags.isFastSpeed, at: 8)
                try statement.bind(shot.flags.hasScale, at: 9)
                try statement.bind(shot.flags.isCleaning, at: 10)
                try statement.bind(shot.finalScaleWeight, at: 11)
                try statement.bind(shot.beanID, at: 12)
                try statement.bind(shot.dose, at: 13)
                try statement.bind(shot.grind.value, at: 14)
                try statement.bind(shot.grind.label, at: 15)
                try statement.bind(shot.rating.overall, at: 16)
                try statement.bind(shot.rating.acidity, at: 17)
                try statement.bind(shot.rating.bitterness, at: 18)
                try statement.bind(shot.rating.sweetness, at: 19)
                try statement.bind(shot.rating.body, at: 20)
                try statement.bind(shot.firstDropScaleTime, at: 21)
                try statement.bind(shot.profileID, at: 22)
                try statement.bind(curve, at: 23)
                try statement.bind(machine?.mainBlock.map(RegisterBlob.encode), at: 24)
                try statement.bind(machine?.mainBlockReadAt?.timeIntervalSince1970, at: 25)
                try statement.bind(machine?.settingsBlock.map(RegisterBlob.encode), at: 26)
                try statement.bind(machine?.settingsBlockReadAt?.timeIntervalSince1970, at: 27)
                try statement.bind(machine?.firmwareVersion, at: 28)
                try statement.bind(machine?.firmwareVersionReadAt?.timeIntervalSince1970, at: 29)
                try statement.bind(shot.isManualRun, at: 30)
                try statement.run()
            }

            let id = database.lastInsertedID

            try database.withStatement(
                """
                INSERT INTO sample
                    (shot_id, seq, time, pressure, flow, weight, brew_temp,
                     registers, pump_active_time, pumped_volume_ml)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
                """
            ) { statement in
                for (index, sample) in shot.samples.enumerated() {
                    // One prepared statement, rewound and re-bound per sample.
                    try statement.reset()
                    try statement.bind(id, at: 1)
                    try statement.bind(Int64(index), at: 2)
                    try statement.bind(sample.time, at: 3)
                    try statement.bind(sample.pressure, at: 4)
                    try statement.bind(sample.flow, at: 5)
                    try statement.bind(sample.weight, at: 6)
                    try statement.bind(sample.brewTemperature, at: 7)
                    try statement.bind(RegisterBlob.encode(sample.registers), at: 8)
                    try statement.bind(sample.pumpActiveTime, at: 9)
                    try statement.bind(sample.pumpedVolumeMl, at: 10)
                    try statement.run()
                }
            }

            // The scale series, if there was one. Empty is the normal case for
            // a machine with no scale paired, and writes nothing.
            if !shot.scaleSamples.isEmpty {
                try database.withStatement(
                    """
                    INSERT INTO scale_sample (shot_id, seq, time, weight, flow_rate, raw)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                    """
                ) { statement in
                    for (index, sample) in shot.scaleSamples.enumerated() {
                        try statement.reset()
                        try statement.bind(id, at: 1)
                        try statement.bind(Int64(index), at: 2)
                        try statement.bind(sample.time, at: 3)
                        try statement.bind(sample.weight, at: 4)
                        try statement.bind(sample.flowRate, at: 5)
                        try statement.bind(sample.raw, at: 6)
                        try statement.run()
                    }
                }
            }

            // Where the extraction stopped and started again. One row
            // for an ordinary shot, more for a paused one.
            //
            // **Nothing is synthesised when the list is empty.** The v7
            // migration does give every pre-existing row a segment, and the two
            // are not in tension: those rows are single-segment *by
            // construction*, because before the paused-extraction work a stop archived the shot
            // outright. A caller that hands us no segments today is telling us
            // it did not record them, which is not the same statement, and
            // inventing one would assert a shot ran unbroken on no evidence.
            if !shot.segments.isEmpty {
                try database.withStatement(
                    """
                    INSERT INTO segment (shot_id, seq, started_at, ended_at, axis_offset)
                    VALUES (?1, ?2, ?3, ?4, ?5)
                    """
                ) { statement in
                    for (index, segment) in shot.segments.enumerated() {
                        try statement.reset()
                        try statement.bind(id, at: 1)
                        try statement.bind(Int64(index), at: 2)
                        try statement.bind(segment.startedAt.timeIntervalSince1970, at: 3)
                        try statement.bind(
                            segment.endedAt?.timeIntervalSince1970, at: 4)
                        try statement.bind(segment.axisOffset, at: 5)
                        try statement.run()
                    }
                }
            }
            return id
        }
    }

    /// Attach or replace a shot's note.
    public func setNote(_ note: String, for id: Int64) throws {
        try database.withStatement("UPDATE shot SET note = ?1 WHERE id = ?2") { statement in
            try statement.bind(note, at: 1)
            try statement.bind(id, at: 2)
            try statement.run()
        }
    }

    /// Attach or replace a shot's rating.
    ///
    /// Its own method because rating happens *after* the shot — you taste it,
    /// then you score it — so the common path is updating a row that was
    /// written minutes ago, not re-saving a whole `RecordedShot` with its
    /// hundreds of samples.
    ///
    /// Passing an empty ``ShotRating`` clears the rating, which is how a
    /// mis-tap gets undone.
    public func setRating(_ rating: ShotRating, for id: Int64) throws {
        try database.withStatement(
            """
            UPDATE shot SET rating_overall = ?1, rating_acidity = ?2,
                            rating_bitterness = ?3, rating_sweetness = ?4,
                            rating_body = ?5
            WHERE id = ?6
            """
        ) { statement in
            try statement.bind(rating.overall, at: 1)
            try statement.bind(rating.acidity, at: 2)
            try statement.bind(rating.bitterness, at: 3)
            try statement.bind(rating.sweetness, at: 4)
            try statement.bind(rating.body, at: 5)
            try statement.bind(id, at: 6)
            try statement.run()
        }
    }

    /// Attach or replace what went *into* a shot.
    ///
    /// Also an after-the-fact update: the machine can start a shot before
    /// anyone has told the app which bag they just ground.
    public func setPreparation(
        beanID: Int64?, dose: Double?, grind: GrindSetting, for id: Int64
    ) throws {
        try database.withStatement(
            """
            UPDATE shot SET bean_id = ?1, dose_g = ?2, grind_setting = ?3,
                            grind_label = ?4
            WHERE id = ?5
            """
        ) { statement in
            try statement.bind(beanID, at: 1)
            try statement.bind(dose, at: 2)
            try statement.bind(grind.value, at: 3)
            try statement.bind(grind.label, at: 4)
            try statement.bind(id, at: 5)
            try statement.run()
        }
    }

    // MARK: Beans

    /// Insert a bean, or update it when it already carries an id. Returns the
    /// id either way.
    @discardableResult
    public func save(_ bean: BeanRecord) throws -> Int64 {
        if let id = bean.id {
            try database.withStatement(
                """
                UPDATE bean SET name = ?1, roaster = ?2, origin = ?3, process = ?4,
                                roast_level = ?5, roasted_on = ?6, notes = ?7
                WHERE id = ?8
                """
            ) { statement in
                try statement.bind(bean.name, at: 1)
                try statement.bind(bean.roaster, at: 2)
                try statement.bind(bean.origin, at: 3)
                try statement.bind(bean.process, at: 4)
                try statement.bind(bean.roastLevel?.rawValue, at: 5)
                try statement.bind(bean.roastedOn?.timeIntervalSince1970, at: 6)
                try statement.bind(bean.notes, at: 7)
                try statement.bind(id, at: 8)
                try statement.run()
            }
            return id
        }

        try database.withStatement(
            """
            INSERT INTO bean (name, roaster, origin, process, roast_level,
                              roasted_on, notes, created_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
            """
        ) { statement in
            try statement.bind(bean.name, at: 1)
            try statement.bind(bean.roaster, at: 2)
            try statement.bind(bean.origin, at: 3)
            try statement.bind(bean.process, at: 4)
            try statement.bind(bean.roastLevel?.rawValue, at: 5)
            try statement.bind(bean.roastedOn?.timeIntervalSince1970, at: 6)
            try statement.bind(bean.notes, at: 7)
            try statement.bind(bean.createdAt.timeIntervalSince1970, at: 8)
            try statement.run()
        }
        return database.lastInsertedID
    }

    /// The bean library, most recently added first.
    public func beans(limit: Int = 200) throws -> [BeanRecord] {
        try database.withStatement(
            """
            SELECT id, name, roaster, origin, process, roast_level, roasted_on,
                   notes, created_at, thumbnail
            FROM bean ORDER BY created_at DESC LIMIT ?1
            """
        ) { statement in
            try statement.bind(Int64(limit), at: 1)
            var results: [BeanRecord] = []
            while try statement.step() {
                results.append(Self.bean(from: statement))
            }
            return results
        }
    }

    public func bean(id: Int64) throws -> BeanRecord? {
        try database.withStatement(
            """
            SELECT id, name, roaster, origin, process, roast_level, roasted_on,
                   notes, created_at, thumbnail
            FROM bean WHERE id = ?1
            """
        ) { statement in
            try statement.bind(id, at: 1)
            guard try statement.step() else { return nil }
            return Self.bean(from: statement)
        }
    }

    /// Delete a bean. Shots pulled from it are **kept**, with their `bean_id`
    /// set to NULL by the foreign key.
    ///
    /// Cascading would be the wrong default here: deleting a finished bag is a
    /// routine tidy-up, and it must not silently take a month of shot history
    /// with it. The shot is still a real measurement without knowing which
    /// coffee it was.
    public func deleteBean(id: Int64) throws {
        try database.withStatement("DELETE FROM bean WHERE id = ?1") { statement in
            try statement.bind(id, at: 1)
            try statement.run()
        }
    }

    /// The full-size photo of a bag, or `nil` if none was taken.
    ///
    /// Deliberately its own query. ``BeanRecord`` carries only the thumbnail,
    /// so nothing pays for the full image until something displays it.
    public func beanPhoto(id: Int64) throws -> [UInt8]? {
        try database.withStatement("SELECT photo FROM bean WHERE id = ?1") { statement in
            try statement.bind(id, at: 1)
            guard try statement.step() else { return nil }
            return statement.optionalBlob(0)
        }
    }

    /// Attach or clear a bag's photo.
    ///
    /// Its own method rather than fields on ``save(_:)`` for the same reason
    /// ``setRating(_:for:)`` is: the common edit is a photo added to a coffee
    /// that already exists, and routing it through a whole-record save would
    /// mean every caller carrying the image around just to rename a bag.
    ///
    /// Passing `nil` for both clears the photo. The two are written together
    /// because a thumbnail without its photo — or the reverse — is a state no
    /// reader should have to handle.
    public func setBeanPhoto(
        photo: [UInt8]?, thumbnail: [UInt8]?, for id: Int64
    ) throws {
        try database.withStatement(
            "UPDATE bean SET photo = ?1, thumbnail = ?2 WHERE id = ?3"
        ) { statement in
            try statement.bind(photo, at: 1)
            try statement.bind(thumbnail, at: 2)
            try statement.bind(id, at: 3)
            try statement.run()
        }
    }

    public func beanCount() throws -> Int {
        try database.withStatement("SELECT COUNT(*) FROM bean") { statement in
            _ = try statement.step()
            return Int(statement.int64(0))
        }
    }

    // MARK: Profiles

    /// Insert a new profile or update an existing one. Returns its id.
    ///
    /// `updated_at` is stamped here, not trusted from the caller: it orders the
    /// library, and a stale copy saved back must not look newer than it is.
    @discardableResult
    public func save(_ profile: ProfileRecord, now: Date = Date()) throws -> Int64 {
        let curve = String(decoding: try BrewCurveIO.json(.slot(profile.recipe)), as: UTF8.self)
        let freeRun = try profile.freeRun.map {
            String(decoding: try JSONEncoder().encode($0), as: UTF8.self)
        }
        let sql =
            profile.id == nil
            ? """
            INSERT INTO profile (name, bean_id, curve_json, dose_g, grind_setting, grind_label,
                                 grind_rpm, notes, updated_at, last_used_at, free_run_json,
                                 created_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
            """
            : """
            UPDATE profile SET name = ?1, bean_id = ?2, curve_json = ?3, dose_g = ?4,
                               grind_setting = ?5, grind_label = ?6, grind_rpm = ?7,
                               notes = ?8, updated_at = ?9, last_used_at = ?10,
                               free_run_json = ?11
            WHERE id = ?12
            """
        try database.withStatement(sql) { statement in
            try statement.bind(profile.name, at: 1)
            try statement.bind(profile.beanID, at: 2)
            try statement.bind(curve, at: 3)
            try statement.bind(profile.dose, at: 4)
            try statement.bind(profile.grind.value, at: 5)
            try statement.bind(profile.grind.label, at: 6)
            try statement.bind(profile.grindRPM, at: 7)
            try statement.bind(profile.notes, at: 8)
            try statement.bind(now.timeIntervalSince1970, at: 9)
            try statement.bind(profile.lastUsedAt?.timeIntervalSince1970, at: 10)
            try statement.bind(freeRun, at: 11)
            if let id = profile.id {
                try statement.bind(id, at: 12)
            } else {
                try statement.bind(profile.createdAt.timeIntervalSince1970, at: 12)
            }
            try statement.run()
        }
        return profile.id ?? database.lastInsertedID
    }

    /// Every profile, the most recently used first, then the most recently
    /// edited. A profile whose stored curve no longer decodes is skipped rather
    /// than failing the whole library.
    public func profiles() throws -> [ProfileRecord] {
        try database.withStatement(
            """
            SELECT \(Self.profileColumns) FROM profile
            ORDER BY last_used_at IS NULL, last_used_at DESC, updated_at DESC
            """
        ) { statement in
            var results: [ProfileRecord] = []
            while try statement.step() {
                if let profile = Self.profile(from: statement) { results.append(profile) }
            }
            return results
        }
    }

    public func profile(id: Int64) throws -> ProfileRecord? {
        try database.withStatement(
            "SELECT \(Self.profileColumns) FROM profile WHERE id = ?1"
        ) { statement in
            try statement.bind(id, at: 1)
            guard try statement.step() else { return nil }
            return Self.profile(from: statement)
        }
    }

    /// Delete a profile. Shots pulled with it keep everything they recorded;
    /// only their `profile_id` goes to NULL.
    public func deleteProfile(id: Int64) throws {
        try database.withStatement("DELETE FROM profile WHERE id = ?1") { statement in
            try statement.bind(id, at: 1)
            try statement.run()
        }
    }

    /// Stamp a profile as just used by Start.
    public func markProfileUsed(id: Int64, at date: Date = Date()) throws {
        try database.withStatement("UPDATE profile SET last_used_at = ?1 WHERE id = ?2") {
            statement in
            try statement.bind(date.timeIntervalSince1970, at: 1)
            try statement.bind(id, at: 2)
            try statement.run()
        }
    }

    private static let profileColumns = """
        id, name, bean_id, curve_json, dose_g, grind_setting, grind_label, grind_rpm,
        notes, created_at, updated_at, last_used_at, free_run_json
        """

    private static func profile(from statement: SQLiteDatabase.Statement) -> ProfileRecord? {
        guard case .slot(var recipe) = try? BrewCurveIO.decodeJSON(Data(statement.string(3).utf8))
        else { return nil }
        recipe.name = statement.string(1)
        return ProfileRecord(
            id: statement.optionalInt64(0),
            recipe: recipe,
            beanID: statement.optionalInt64(2),
            dose: statement.optionalDouble(4),
            grind: GrindSetting(value: statement.optionalDouble(5), label: statement.optionalString(6)),
            grindRPM: statement.optionalInt(7),
            notes: statement.string(8),
            createdAt: Date(timeIntervalSince1970: statement.double(9)),
            updatedAt: Date(timeIntervalSince1970: statement.double(10)),
            lastUsedAt: statement.optionalDouble(11).map(Date.init(timeIntervalSince1970:)),
            // A trace that no longer decodes loses the replay choice, not the
            // profile: its curve and targets are in curve_json.
            freeRun: statement.optionalString(12).flatMap {
                try? JSONDecoder().decode(FreeRunTrace.self, from: Data($0.utf8))
            })
    }

    private static func bean(from statement: SQLiteDatabase.Statement) -> BeanRecord {
        BeanRecord(
            id: statement.int64(0),
            name: statement.string(1),
            roaster: statement.string(2),
            origin: statement.string(3),
            process: statement.string(4),
            roastLevel: statement.optionalInt(5).flatMap(RoastLevel.init(rawValue:)),
            roastedOn: statement.optionalDouble(6).map(Date.init(timeIntervalSince1970:)),
            notes: statement.string(7),
            createdAt: Date(timeIntervalSince1970: statement.double(8)),
            // Thumbnail only — the full photo is `beanPhoto(id:)`, so a list
            // of beans never drags every image into memory.
            thumbnail: statement.optionalBlob(9))
    }

    // MARK: Reading

    /// Most recent shots first.
    ///
    /// - Parameter includeManualRuns: whether to list the runs started at the
    ///   machine's M button as well. Off by default, so that every
    ///   caller that means "my shots" gets exactly that.
    public func summaries(limit: Int = 100, includeManualRuns: Bool = false) throws
        -> [ShotSummary]
    {
        try database.withStatement(
            """
            SELECT s.id, s.started_at, s.ended_at, s.wall_clock_duration, s.peak_pressure,
                   s.final_weight, s.note, COUNT(p.seq), s.final_scale_weight,
                   s.bean_id, b.name, s.dose_g, s.rating_overall, s.is_manual_run
            FROM shot s
            LEFT JOIN sample p ON p.shot_id = s.id
            LEFT JOIN bean b ON b.id = s.bean_id
            WHERE ?2 OR s.is_manual_run = 0
            GROUP BY s.id
            ORDER BY s.started_at DESC
            LIMIT ?1
            """
        ) { statement in
            try statement.bind(Int64(limit), at: 1)
            try statement.bind(includeManualRuns, at: 2)
            var results: [ShotSummary] = []
            while try statement.step() {
                results.append(
                    ShotSummary(
                        id: statement.int64(0),
                        startedAt: Date(timeIntervalSince1970: statement.double(1)),
                        endedAt: statement.optionalDouble(2).map(Date.init(timeIntervalSince1970:)),
                        wallClockDuration: statement.optionalDouble(3),
                        peakPressure: statement.optionalDouble(4),
                        finalWeight: statement.optionalDouble(5),
                        finalScaleWeight: statement.optionalDouble(8),
                        sampleCount: Int(statement.int64(7)),
                        note: statement.string(6),
                        beanID: statement.optionalInt64(9),
                        // A LEFT JOIN, so this is NULL both when no bean was
                        // recorded and when the bean has since been deleted.
                        // Those are the same thing to a history list.
                        beanName: statement.optionalString(10),
                        dose: statement.optionalDouble(11),
                        ratingOverall: statement.optionalInt(12),
                        isManualRun: statement.bool(13)))
            }
            return results
        }
    }

    /// A full shot with its samples, or `nil` if there is no such id.
    public func shot(id: Int64) throws -> RecordedShot? {
        let header = try database.withStatement(
            """
            SELECT started_at, ended_at, note,
                   flag_fast_time, flag_fast_speed, flag_has_scale, flag_cleaning,
                   bean_id, dose_g, grind_setting, grind_label,
                   rating_overall, rating_acidity, rating_bitterness,
                   rating_sweetness, rating_body, first_drop_scale_time, profile_id,
                   curve_json,
                   main_block, main_block_read_at, settings_block, settings_block_read_at,
                   firmware_version, firmware_read_at, is_manual_run
            FROM shot WHERE id = ?1
            """
        ) { statement -> ShotHeader? in
            try statement.bind(id, at: 1)
            guard try statement.step() else { return nil }
            return ShotHeader(
                startedAt: Date(timeIntervalSince1970: statement.double(0)),
                endedAt: statement.optionalDouble(1).map(Date.init(timeIntervalSince1970:)),
                note: statement.string(2),
                flags: TelemetryFlags(
                    isFastTime: statement.bool(3),
                    isFastSpeed: statement.bool(4),
                    hasScale: statement.bool(5),
                    isCleaning: statement.bool(6)),
                beanID: statement.optionalInt64(7),
                dose: statement.optionalDouble(8),
                grind: GrindSetting(
                    value: statement.optionalDouble(9),
                    label: statement.optionalString(10)),
                rating: ShotRating(
                    overall: statement.optionalInt(11),
                    acidity: statement.optionalInt(12),
                    bitterness: statement.optionalInt(13),
                    sweetness: statement.optionalInt(14),
                    body: statement.optionalInt(15)),
                firstDropScaleTime: statement.optionalDouble(16),
                profileID: statement.optionalInt64(17),
                // A curve that no longer decodes reads as not recorded rather
                // than failing the whole shot: its samples are still good.
                curveAsRun: statement.optionalString(18).flatMap {
                    guard case .slot(let recipe) = try? BrewCurveIO.decodeJSON(Data($0.utf8))
                    else { return nil }
                    return recipe
                },
                // Same rule: a block that no longer decodes is not recorded,
                // and the shot still loads.
                machineConfiguration: MachineConfiguration(
                    mainBlock: statement.optionalBlob(19).flatMap { try? RegisterBlob.decode($0) },
                    mainBlockReadAt: statement.optionalDouble(20).map(Date.init(timeIntervalSince1970:)),
                    settingsBlock: statement.optionalBlob(21).flatMap {
                        try? RegisterBlob.decode($0)
                    },
                    settingsBlockReadAt: statement.optionalDouble(22).map(
                        Date.init(timeIntervalSince1970:)),
                    firmwareVersion: statement.optionalInt(23),
                    firmwareVersionReadAt: statement.optionalDouble(24).map(
                        Date.init(timeIntervalSince1970:))),
                isManualRun: statement.bool(25))
        }
        guard let header else { return nil }

        let samples = try samples(forShot: id)
        return RecordedShot(
            id: id, startedAt: header.startedAt, endedAt: header.endedAt,
            flags: header.flags, note: header.note,
            beanID: header.beanID, dose: header.dose, grind: header.grind,
            profileID: header.profileID,
            curveAsRun: header.curveAsRun,
            machineConfiguration: header.machineConfiguration.isEmpty
                ? nil : header.machineConfiguration,
            rating: header.rating,
            samples: samples,
            scaleSamples: try scaleSamples(forShot: id),
            segments: try segments(forShot: id),
            firstDropScaleTime: header.firstDropScaleTime,
            isManualRun: header.isManualRun)
    }

    /// The shot row minus its series.
    ///
    /// A named type rather than the tuple this used to be: The bean, dose and rating schema took it from
    /// four fields to nine, and a nine-element tuple indexed by `.7` is exactly
    /// how two nullable columns end up swapped without the compiler noticing.
    private struct ShotHeader {
        let startedAt: Date
        let endedAt: Date?
        let note: String
        let flags: TelemetryFlags
        let beanID: Int64?
        let dose: Double?
        let grind: GrindSetting
        let rating: ShotRating

        /// `nil` both for a shot with no scale and for one archived before
        /// schema 4. Left `nil` rather than re-derived on load — see
        /// ``RecordedShot/resolved()``.
        let firstDropScaleTime: Double?
        let profileID: Int64?
        let curveAsRun: SlotRecipe?
        let machineConfiguration: MachineConfiguration
        let isManualRun: Bool
    }

    /// A shot's scale series, in recorded order. Empty when no scale was
    /// recording, which is not an error.
    public func scaleSamples(forShot id: Int64) throws -> [ScaleSample] {
        try database.withStatement(
            """
            SELECT time, weight, flow_rate, raw
            FROM scale_sample WHERE shot_id = ?1 ORDER BY seq
            """
        ) { statement in
            try statement.bind(id, at: 1)
            var results: [ScaleSample] = []
            while try statement.step() {
                results.append(
                    ScaleSample(
                        time: statement.double(0),
                        weight: statement.double(1),
                        flowRate: statement.double(2),
                        raw: statement.blob(3)))
            }
            return results
        }
    }

    /// A shot's segments, oldest first.
    ///
    /// Every row the v7 migration touched has exactly one. Empty means a caller
    /// saved the shot without recording them — see ``RecordedShot/segments`` for
    /// why that is not read as "never paused".
    public func segments(forShot id: Int64) throws -> [ShotSegment] {
        try database.withStatement(
            """
            SELECT started_at, ended_at, axis_offset
            FROM segment WHERE shot_id = ?1 ORDER BY seq
            """
        ) { statement in
            try statement.bind(id, at: 1)
            var results: [ShotSegment] = []
            while try statement.step() {
                results.append(
                    ShotSegment(
                        startedAt: Date(timeIntervalSince1970: statement.double(0)),
                        endedAt: statement.optionalDouble(1)
                            .map(Date.init(timeIntervalSince1970:)),
                        axisOffset: statement.double(2)))
            }
            return results
        }
    }

    /// A shot's samples, in recorded order.
    public func samples(forShot id: Int64) throws -> [ShotSample] {
        try database.withStatement(
            """
            SELECT time, pressure, flow, weight, brew_temp, registers,
                   pump_active_time, pumped_volume_ml
            FROM sample WHERE shot_id = ?1 ORDER BY seq
            """
        ) { statement in
            try statement.bind(id, at: 1)
            var results: [ShotSample] = []
            while try statement.step() {
                results.append(
                    ShotSample(
                        time: statement.double(0),
                        pressure: statement.double(1),
                        flow: statement.double(2),
                        weight: statement.double(3),
                        brewTemperature: statement.double(4),
                        pumpActiveTime: statement.optionalDouble(6),
                        pumpedVolumeMl: statement.optionalDouble(7),
                        registers: try RegisterBlob.decode(statement.blob(5))))
            }
            return results
        }
    }

    public func shotCount() throws -> Int {
        try database.withStatement("SELECT COUNT(*) FROM shot") { statement in
            _ = try statement.step()
            return Int(statement.int64(0))
        }
    }

    /// The most recent shot pulled from a profile: the dashboard's comparison
    /// trace. Before shot 1 it is yesterday's last shot; while shot 2
    /// runs it is this morning's shot 1, because a new run is what files the
    /// finished one.
    public func latestShotID(forProfile profileID: Int64) throws -> Int64? {
        try database.withStatement(
            "SELECT id FROM shot WHERE profile_id = ?1 ORDER BY started_at DESC, id DESC LIMIT 1"
        ) { statement in
            try statement.bind(profileID, at: 1)
            guard try statement.step() else { return nil }
            return statement.int64(0)
        }
    }

    // MARK: Deleting

    /// Delete one shot. Its samples go with it, via `ON DELETE CASCADE`.
    public func delete(id: Int64) throws {
        try database.withStatement("DELETE FROM shot WHERE id = ?1") { statement in
            try statement.bind(id, at: 1)
            try statement.run()
        }
    }

    /// Delete every shot. Separate from ``delete(id:)`` and deliberately
    /// explicit — this is the call a UI must confirm before making.
    ///
    /// **The bean library survives.** Beans are reference data the user typed,
    /// not shot data: "clear my shot history" should not also throw away the
    /// bag details they entered this morning. ``deleteAllBeans()`` is the
    /// separate, separately-confirmed call.
    public func deleteAll() throws {
        try database.inTransaction {
            try database.execute(
                """
                DELETE FROM segment; DELETE FROM scale_sample;
                DELETE FROM sample; DELETE FROM shot;
                """)
        }
    }

    /// Delete the whole bean library. Shots are kept, with their `bean_id`
    /// nulled — same reasoning as ``deleteBean(id:)``.
    public func deleteAllBeans() throws {
        try database.execute("DELETE FROM bean")
    }
}
