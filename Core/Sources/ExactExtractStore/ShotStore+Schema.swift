import Foundation

/// The on-disk schema: its version and the migrations that reach it.
///
/// Adding a migration means appending a step to ``migrate(_:)`` and bumping
/// ``schemaVersion`` here, and updating `SchemaFixture.windBack` in the tests.
extension ShotStore {

    /// Schema version this build writes and understands.
    ///
    /// Tracked in SQLite's own `PRAGMA user_version`. Opening a file written by
    /// a *newer* build fails rather than proceeding: an old binary writing a
    /// schema it does not understand corrupts data quietly, and a shot log that
    /// is silently wrong is worse than one that refuses to open.
    public static let schemaVersion: Int32 = 15

    /// `nonisolated` because ``init`` runs it before the actor exists.
    /// Safe: nothing else can hold a reference to `database` yet.
    static func migrate(_ database: SQLiteDatabase) throws {
        let current = try database.withStatement("PRAGMA user_version") { statement in
            _ = try statement.step()
            return Int32(statement.int64(0))
        }

        guard current <= Self.schemaVersion else {
            throw StoreError.schemaTooNew(found: current, supported: Self.schemaVersion)
        }
        guard current < Self.schemaVersion else { return }

        // Migrations run in order, each guarded by the version it upgrades
        // from. Adding one means appending a step and bumping schemaVersion —
        // never editing an existing step, which would leave already-migrated
        // installs in a state no code path produces.
        //
        // Each step's DDL and its `user_version` bump commit together.
        // SQLite's DDL and `PRAGMA user_version` are both transactional, so a
        // kill partway through an upgrade leaves the store at the last step
        // that finished, and the next open resumes from there. A single bump
        // at the end left committed columns behind an older version, and the
        // re-run ALTER then failed with "duplicate column name" on every open.
        func step(_ version: Int32, _ body: () throws -> Void) throws {
            guard current < version else { return }
            try database.inTransaction {
                try body()
                try database.execute("PRAGMA user_version = \(version)")
            }
        }

        try step(1) {
            try database.execute(
                """
                CREATE TABLE shot (
                    id             INTEGER PRIMARY KEY AUTOINCREMENT,
                    started_at     REAL    NOT NULL,
                    ended_at       REAL,
                    duration       REAL,
                    peak_pressure  REAL,
                    final_weight   REAL,
                    note           TEXT    NOT NULL DEFAULT '',
                    flag_fast_time INTEGER NOT NULL,
                    flag_fast_speed INTEGER NOT NULL,
                    flag_has_scale INTEGER NOT NULL,
                    flag_cleaning  INTEGER NOT NULL
                );

                CREATE TABLE sample (
                    shot_id    INTEGER NOT NULL REFERENCES shot(id) ON DELETE CASCADE,
                    seq        INTEGER NOT NULL,
                    time       REAL    NOT NULL,
                    pressure   REAL    NOT NULL,
                    flow       REAL    NOT NULL,
                    weight     REAL    NOT NULL,
                    brew_temp  REAL    NOT NULL,
                    registers  BLOB    NOT NULL,
                    PRIMARY KEY (shot_id, seq)
                );

                CREATE INDEX shot_started_at ON shot(started_at DESC);
                """)
        }

        // v2: the Bookoo scale's own series, as its own table.
        //
        // A separate table rather than columns on `sample`, because the two
        // series are not aligned: they arrive on different links at different
        // rates and either can be absent. Joining them row-for-row would
        // require inventing readings for whichever one was missing.
        try step(2) {
            try database.execute(
                """
                CREATE TABLE scale_sample (
                    shot_id    INTEGER NOT NULL REFERENCES shot(id) ON DELETE CASCADE,
                    seq        INTEGER NOT NULL,
                    time       REAL    NOT NULL,
                    weight     REAL    NOT NULL,
                    flow_rate  REAL    NOT NULL,
                    raw        BLOB    NOT NULL,
                    PRIMARY KEY (shot_id, seq)
                );

                ALTER TABLE shot ADD COLUMN final_scale_weight REAL;
                """)
        }

        // v3: what went into the shot, and how it turned out.
        //
        // Up to here the archive recorded only what the machine and the scale
        // did. Nothing recorded the inputs (which coffee, how much, ground how
        // fine) or the outcome (was it any good). Those are the two halves of
        // the `(inputs, outcome)` pair that every learned feature needs —
        // 's similarity search, the grind-resistance fit, the profile tuner's
        // preference loop — and none of them can start without this.
        //
        // Every added column is nullable with no default. An unrated shot with
        // no bean is the *normal* case, not a degraded one, and a schema that
        // made it awkward would just mean fewer shots recorded.
        try step(3) {
            try database.execute(
                """
                CREATE TABLE bean (
                    id          INTEGER PRIMARY KEY AUTOINCREMENT,
                    name        TEXT    NOT NULL,
                    roaster     TEXT    NOT NULL DEFAULT '',
                    origin      TEXT    NOT NULL DEFAULT '',
                    process     TEXT    NOT NULL DEFAULT '',
                    roast_level INTEGER,
                    roasted_on  REAL,
                    notes       TEXT    NOT NULL DEFAULT '',
                    created_at  REAL    NOT NULL
                );

                CREATE INDEX bean_created_at ON bean(created_at DESC);

                ALTER TABLE shot ADD COLUMN bean_id INTEGER
                    REFERENCES bean(id) ON DELETE SET NULL;
                ALTER TABLE shot ADD COLUMN dose_g REAL;
                ALTER TABLE shot ADD COLUMN grind_setting REAL;
                ALTER TABLE shot ADD COLUMN grind_label TEXT;
                ALTER TABLE shot ADD COLUMN rating_overall INTEGER;
                ALTER TABLE shot ADD COLUMN rating_acidity INTEGER;
                ALTER TABLE shot ADD COLUMN rating_bitterness INTEGER;
                ALTER TABLE shot ADD COLUMN rating_sweetness INTEGER;
                ALTER TABLE shot ADD COLUMN rating_body INTEGER;

                CREATE INDEX shot_bean_id ON shot(bean_id);
                """)
        }

        // v4: name the clock, and stop dropping the second one.
        //
        // A shot has three defensible elapsed times — wall-clock since brew
        // start (reg 1405), pump-active excluding dwell (reg 1417), and time
        // since first drop. The archive stored the first under the unqualified
        // name `duration`, decoded the second and threw it away, and never
        // derived the third. The defect was never which clock we picked; it was
        // that nothing said which one it was, and the shot-feature extractor
        // would have inherited it silently.
        //
        // `first_drop_scale_time` is an *instant* on the scale's own timer, not
        // a re-based axis. The series stays exactly as recorded, so every clock
        // remains computable and a better first-drop threshold re-derives
        // history instead of invalidating it — and, decisively, a scale-less
        // shot keeps a primary clock, which re-basing would have taken away.
        //
        // `pump_active_time` is nullable with no default rather than 0: rows
        // written before this migration were never given the value, and a
        // backfilled zero is a fabricated measurement. The raw register block
        // is in `sample.registers`, so those rows are re-derivable.
        try step(4) {
            try database.execute(
                """
                ALTER TABLE shot RENAME COLUMN duration TO wall_clock_duration;
                ALTER TABLE shot ADD COLUMN first_drop_scale_time REAL;
                ALTER TABLE sample ADD COLUMN pump_active_time REAL;
                """)
        }

        // v5: a photo of the bag.
        //
        // A coffee is recognised by its label long before anyone reads the name
        // off it — "which of these three bags is it" is a visual question, and
        // at 7am it is the only one being asked. So the library list and the
        // coffee picker both want an image per row.
        //
        // Two columns rather than one. `thumbnail` is small enough to select
        // for every row of a list; `photo` is the full-size image and is only
        // ever fetched for the one bean being looked at. One column would force
        // a choice between pulling megabytes to draw 40pt squares and having no
        // image in the list at all.
        //
        // Blobs in the row rather than files on disk beside the database,
        // because `docs/08`'s "my data is my data" is only true if the archive
        // is one file you can copy. A photo library that lives somewhere else
        // and breaks when the database is moved is not the user's data in any
        // useful sense. Both are downscaled JPEGs, so the cost is bounded.
        try step(5) {
            try database.execute(
                """
                ALTER TABLE bean ADD COLUMN thumbnail BLOB;
                ALTER TABLE bean ADD COLUMN photo BLOB;
                """)
        }

        // v6: pumped volume, the third register we decoded and threw
        // away. Same defect as v4's pump-active time, in the same struct.
        //
        // Nullable with no default, for the same reason: rows written before
        // this were never given the value, and a backfilled 0 would read as
        // "the pump moved no water". The raw block is in `sample.registers`, so
        // those rows stay re-derivable.
        //
        // ⚠️ This is water through the pump, NOT yield. The grounds absorb
        // ~1.5-2x the dose before anything reaches the cup, so it runs 80-120 mL
        // ahead of the drink. Storing it next to `weight` makes it
        // newly easy to reach for as "how much came out"; it is not.
        try step(6) {
            try database.execute(
                """
                ALTER TABLE sample ADD COLUMN pumped_volume_ml REAL;
                """)
        }

        // v7: where the extraction stopped, and for how long.
        //
        // made `sample.time` the *extraction's* axis — each segment
        // offset by where the last one finished — so a paused extraction plots
        // one monotonic curve. That axis is the sum of the segments, not the
        // time from the first press to the last, and the consequence is that a
        // three-minute pause and a three-second pause produce identical rows.
        // The wall-clock length of an extraction was not recoverable from
        // anything stored.
        //
        // Only the *gap* was lost, and only the gap is added here. The segment
        // boundaries themselves were always derivable — `sample.registers` keeps
        // the machine's register 1 verbatim and it falls back to a low value at
        // each brew start — but the machine reports nothing while it is stopped,
        // so no amount of re-reading the series produces a duration nobody
        // observed. These timestamps are ours, taken from the reducer's
        // `observedStart` and `lastElapsedAt`; they are the raw observation
        // here, and everything else (how many segments, how long each ran, the
        // pauses between them) stays derived from them.
        //
        // `seq`, as the two other series tables call it (`INDEX` is a SQLite
        // keyword). `axis_offset` is NOT NULL because a segment always has
        // one — zero for the first — and it is the join between this table and
        // `sample.time`, so a null there would sever the two.
        //
        // The backfill invents nothing. Every row written before this migration
        // is single-segment by construction: until the paused-extraction work a stop *archived* the
        // shot, so a paused extraction was already filed as separate rows and no
        // stored shot has ever spanned a pause. Segment 0 therefore starts where
        // the shot starts, ends where the shot ends, and sits at offset 0 — the
        // same three values already in the row, copied rather than guessed.
        // `ended_at` stays NULL where the shot's own is NULL; a shot that never
        // recorded an end does not acquire one here.
        try step(7) {
            try database.execute(
                """
                CREATE TABLE segment (
                    shot_id     INTEGER NOT NULL REFERENCES shot(id) ON DELETE CASCADE,
                    seq         INTEGER NOT NULL,
                    started_at  REAL    NOT NULL,
                    ended_at    REAL,
                    axis_offset REAL    NOT NULL,
                    PRIMARY KEY (shot_id, seq)
                );

                INSERT INTO segment (shot_id, seq, started_at, ended_at, axis_offset)
                SELECT id, 0, started_at, ended_at, 0 FROM shot;
                """)
        }

        // v8: saved profiles, each optionally tied to a bean, and the
        // profile a shot was pulled with. The curve is stored as the versioned
        // BrewCurveDocument JSON rather than as columns, so the file
        // format and the table cannot drift apart. Deleting a bean or a profile
        // keeps what referenced it, the same rule as `shot.bean_id`.
        try step(8) {
            try database.execute(
                """
                CREATE TABLE profile (
                    id            INTEGER PRIMARY KEY AUTOINCREMENT,
                    name          TEXT    NOT NULL,
                    bean_id       INTEGER REFERENCES bean(id) ON DELETE SET NULL,
                    curve_json    TEXT    NOT NULL,
                    dose_g        REAL,
                    grind_setting REAL,
                    grind_label   TEXT,
                    grind_rpm     INTEGER,
                    notes         TEXT    NOT NULL DEFAULT '',
                    created_at    REAL    NOT NULL,
                    updated_at    REAL    NOT NULL,
                    last_used_at  REAL
                );

                CREATE INDEX profile_bean_id ON profile(bean_id);

                ALTER TABLE shot ADD COLUMN profile_id INTEGER
                    REFERENCES profile(id) ON DELETE SET NULL;
                """)
        }

        // v9: the free run a profile was saved from, as FreeRunTrace
        // JSON. NULL for a profile authored in the editor. Its presence is what
        // says the profile's volume and weight targets were both measured, so
        // either may end a replay.
        try step(9) {
            try database.execute("ALTER TABLE profile ADD COLUMN free_run_json TEXT")
        }

        // v10: the curve Start sent for the shot, as the same
        // BrewCurveDocument JSON a profile row holds. Written once at insert.
        //
        // No back-fill. The Select-tile overrides and the replay target are
        // applied on top of the saved profile without saving it, so the profile
        // row is not evidence of what ran, and copying it into old shots would
        // assert a curve nobody observed. NULL means "not recorded".
        try step(10) {
            try database.execute("ALTER TABLE shot ADD COLUMN curve_json TEXT")
        }

        // v11: the machine's 0x0000 and 0x0183 blocks raw (the
        // samples' RegisterBlob encoding) and its firmware release, each with
        // the time it was read. NULL for every older shot: nothing was read.
        try step(11) {
            try database.execute(
                """
                ALTER TABLE shot ADD COLUMN main_block BLOB;
                ALTER TABLE shot ADD COLUMN main_block_read_at REAL;
                ALTER TABLE shot ADD COLUMN settings_block BLOB;
                ALTER TABLE shot ADD COLUMN settings_block_read_at REAL;
                ALTER TABLE shot ADD COLUMN firmware_version INTEGER;
                ALTER TABLE shot ADD COLUMN firmware_read_at REAL;
                """)
        }

        // v12: a run started at the machine's M button, filed so
        // nothing is lost but kept out of the history list and the done
        // state. Its own column, not `flag_cleaning`: that one records the
        // decode flags a shot was read with (``TelemetryFlags/isCleaning``),
        // and a later re-derive would decode an M run as if the app's Clean
        // cycle had been running. 0 for every older shot, which were all filed
        // as shots, whatever started them.
        try step(12) {
            try database.execute(
                """
                ALTER TABLE shot ADD COLUMN is_manual_run INTEGER NOT NULL DEFAULT 0;
                """)
        }

        // v13: identities and a change log, so two devices can share
        // one library. Row ids are per device — the iPad's shot 42 is not the
        // iPhone's — so `shot`, `bean` and `profile` get a permanent `uuid`,
        // and a shot names its coffee by `bean_uuid` too. `bean_id` stays as
        // the local join key; the triggers below keep the pair in step.
        //
        // `change_seq` is the sync cursor: one counter for the whole store,
        // bumped by every insert, update and delete, so "changed since X" is
        // an exact comparison. Not `modified_at`: wall clocks on two devices
        // disagree and two edits can share a timestamp. `modified_at` and
        // `device_id` record when and where a row last changed, for resolving
        // a conflict between devices, which is the transport's job.
        //
        // A deleted row is still erased, foreign keys and all, so every read
        // keeps its meaning, and a `tombstone` row records the delete so it
        // can travel. The samples, scale samples and segments are not stamped:
        // they never change after recording and travel with their shot.
        //
        // `local_sync_state` is this device's own and never syncs: its id and
        // the counter. A store file copied to another device brings its id
        // with it, which is right for a restore and wrong for a clone.
        try step(13) {
            let deviceID = UUID().uuidString
            try database.execute(
                """
                ALTER TABLE shot ADD COLUMN uuid TEXT;
                ALTER TABLE shot ADD COLUMN bean_uuid TEXT;
                ALTER TABLE shot ADD COLUMN modified_at REAL;
                ALTER TABLE shot ADD COLUMN device_id TEXT;
                ALTER TABLE shot ADD COLUMN change_seq INTEGER;
                ALTER TABLE bean ADD COLUMN uuid TEXT;
                ALTER TABLE bean ADD COLUMN modified_at REAL;
                ALTER TABLE bean ADD COLUMN device_id TEXT;
                ALTER TABLE bean ADD COLUMN change_seq INTEGER;
                ALTER TABLE profile ADD COLUMN uuid TEXT;
                ALTER TABLE profile ADD COLUMN modified_at REAL;
                ALTER TABLE profile ADD COLUMN device_id TEXT;
                ALTER TABLE profile ADD COLUMN change_seq INTEGER;

                CREATE TABLE local_sync_state (
                    id         INTEGER PRIMARY KEY CHECK (id = 1),
                    device_id  TEXT    NOT NULL,
                    change_seq INTEGER NOT NULL
                );
                INSERT INTO local_sync_state (id, device_id, change_seq)
                VALUES (1, '\(deviceID)', 0);

                CREATE TABLE tombstone (
                    entity     TEXT    NOT NULL,
                    uuid       TEXT    NOT NULL,
                    deleted_at REAL    NOT NULL,
                    device_id  TEXT    NOT NULL,
                    change_seq INTEGER NOT NULL,
                    PRIMARY KEY (entity, uuid)
                );

                UPDATE bean SET uuid = \(Self.sqlNewUUID), modified_at = created_at,
                                device_id = '\(deviceID)';
                UPDATE profile SET uuid = \(Self.sqlNewUUID), modified_at = updated_at,
                                   device_id = '\(deviceID)';
                UPDATE shot SET uuid = \(Self.sqlNewUUID),
                                bean_uuid = (SELECT uuid FROM bean WHERE bean.id = shot.bean_id),
                                modified_at = COALESCE(ended_at, started_at),
                                device_id = '\(deviceID)';
                """)

            // Every existing row is a change nobody has synced yet. Each gets
            // its own sequence number, so a cursor can page through them.
            func maxID(_ table: String) throws -> Int64 {
                try database.withStatement("SELECT COALESCE(MAX(id), 0) FROM \(table)") {
                    _ = try $0.step()
                    return $0.int64(0)
                }
            }
            let beans = try maxID("bean")
            let profiles = try maxID("profile")
            let shots = try maxID("shot")
            try database.execute(
                """
                UPDATE bean SET change_seq = id;
                UPDATE profile SET change_seq = id + \(beans);
                UPDATE shot SET change_seq = id + \(beans + profiles);
                UPDATE local_sync_state SET change_seq = \(beans + profiles + shots);

                CREATE UNIQUE INDEX shot_uuid ON shot(uuid);
                CREATE UNIQUE INDEX bean_uuid ON bean(uuid);
                CREATE UNIQUE INDEX profile_uuid ON profile(uuid);
                CREATE INDEX shot_change_seq ON shot(change_seq);
                CREATE INDEX bean_change_seq ON bean(change_seq);
                CREATE INDEX profile_change_seq ON profile(change_seq);
                CREATE INDEX tombstone_change_seq ON tombstone(change_seq);
                """)
            for table in ["shot", "bean", "profile"] {
                try database.execute(Self.syncTriggers(for: table))
            }
        }

        // v14: where this device has got to with a sync server. Two
        // cursors, because the directions are unrelated: `push_seq` is a
        // position in this store's own change log, `pull_since` is the
        // server's opaque `_changes` token. Keyed by server, so pairing with
        // a fresh database starts both from the beginning instead of
        // silently never pushing what an old cursor had already passed.
        // Device-local, like `local_sync_state`: it never syncs.
        try step(14) {
            try database.execute(
                """
                CREATE TABLE sync_cursor (
                    server          TEXT    PRIMARY KEY,
                    push_seq        INTEGER NOT NULL DEFAULT 0,
                    pull_since      TEXT    NOT NULL DEFAULT '0',
                    last_success_at REAL
                );
                """)
        }

        // v15: profiles sync too. Integer ids are per device, so a
        // shot names its profile by `profile_uuid` and a profile its coffee by
        // `bean_uuid`, kept in step with the local ids by the triggers, as
        // `shot.bean_uuid` already is. `profile_sync_base` remembers, per
        // server, the revision each profile was last in step with: an edit
        // made since that revision and a different revision on the server is
        // a real clash, and the client keeps both (see `ShotStore+ProfileSync`).
        //
        // Brewing stamps `last_used_at` on every Start. That is not an edit:
        // the new profile update trigger skips a write that changes
        // `last_used_at` and leaves `updated_at` alone, and `last_used_at`
        // never travels. Otherwise the device that brewed last would win every
        // clash with the recipe it had, not the one someone wrote.
        //
        // The re-stamp is for databases that synced under v14, whose push
        // cursor is already past every profile (it skipped them). Each profile
        // gets a fresh `change_seq` so it is pushed once; the Pi has no profile
        // docs, so its stamps need not change. A shot that has a profile is
        // already on the server without one, so it needs a stamp genuinely
        // newer than the server's to be sent and taken: `modified_at` is now,
        // in this device's name. Only those shots: a shot without a profile has
        // nothing new to say.
        try step(15) {
            for table in ["shot", "profile"] {
                for kind in ["insert", "update", "delete"] {
                    try database.execute("DROP TRIGGER \(table)_sync_\(kind)")
                }
            }
            try database.execute(
                """
                ALTER TABLE shot ADD COLUMN profile_uuid TEXT;
                ALTER TABLE profile ADD COLUMN bean_uuid TEXT;

                CREATE TABLE profile_sync_base (
                    server      TEXT NOT NULL,
                    uuid        TEXT NOT NULL,
                    rev         TEXT NOT NULL,
                    modified_at REAL NOT NULL,
                    device_id   TEXT NOT NULL,
                    PRIMARY KEY (server, uuid)
                );

                UPDATE shot SET profile_uuid =
                    (SELECT uuid FROM profile WHERE profile.id = shot.profile_id);
                UPDATE profile SET bean_uuid =
                    (SELECT uuid FROM bean WHERE bean.id = profile.bean_id);
                """)
            func scalar(_ sql: String) throws -> Int64 {
                try database.withStatement(sql) {
                    _ = try $0.step()
                    return $0.int64(0)
                }
            }
            let counter = try scalar("SELECT change_seq FROM local_sync_state")
            let profiles = try scalar("SELECT COALESCE(MAX(id), 0) FROM profile")
            let shots = try scalar("SELECT COALESCE(MAX(id), 0) FROM shot")
            try database.execute(
                """
                UPDATE profile SET change_seq = id + \(counter);
                UPDATE shot SET change_seq = id + \(counter + profiles),
                                modified_at = \(Self.sqlNow),
                                device_id = (SELECT device_id FROM local_sync_state)
                WHERE profile_id IS NOT NULL;
                UPDATE local_sync_state SET change_seq = \(counter + profiles + shots);
                CREATE INDEX shot_profile_uuid ON shot(profile_uuid);
                """)
            try database.execute(
                Self.syncTriggers(
                    for: "shot", links: [Self.beanLink, Self.profileLink]))
            try database.execute(
                Self.syncTriggers(
                    for: "profile", links: [Self.beanLink],
                    // Only `markProfileUsed` changes `last_used_at` without
                    // `updated_at`; `save` always stamps `updated_at`.
                    skipUpdateWhen: "NEW.last_used_at IS NOT OLD.last_used_at AND NEW.updated_at IS OLD.updated_at"
                ))
        }
    }

    /// A local id column, the uuid column that names the same row on every
    /// device, and the table both point into.
    struct SyncLink {
        let idColumn: String
        let uuidColumn: String
        let parent: String
    }

    static let beanLink = SyncLink(idColumn: "bean_id", uuidColumn: "bean_uuid", parent: "bean")
    static let profileLink = SyncLink(
        idColumn: "profile_id", uuidColumn: "profile_uuid", parent: "profile")

    /// A random version-4 UUID in Foundation's uppercase form, evaluated per
    /// row, so a backfill or a trigger can mint one.
    static let sqlNewUUID = """
        (hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' ||
         substr(hex(randomblob(2)), 2) || '-' ||
         substr('89AB', 1 + (abs(random()) % 4), 1) || substr(hex(randomblob(2)), 2) || '-' ||
         hex(randomblob(6)))
        """

    /// Now, in the Unix seconds every other timestamp column uses.
    static let sqlNow = "((julianday('now') - 2440587.5) * 86400.0)"

    /// The triggers that stamp `table`'s rows for sync.
    ///
    /// Triggers rather than Swift so that no write path can forget: a new
    /// setter, a foreign key nulling `shot.bean_id` when a bean goes, and
    /// `deleteAll` are all covered by construction.
    ///
    /// An insert keeps any `uuid`, `modified_at` and `device_id` it was given
    /// and fills the rest. The update trigger fires only when `change_seq` is
    /// left alone, which keeps the triggers' own UPDATEs from re-firing it and
    /// is how a future apply of another device's change keeps that
    /// device's stamps: it sets `change_seq` itself and bumps the counter.
    ///
    /// Each link's uuid column follows its id column whenever the id is set
    /// or changes, and is left as given when it is not: a row from another
    /// device can name a coffee or profile this one has not received yet.
    ///
    /// The default links are what v13 created (a shot's `bean_uuid` only);
    /// that step must keep producing exactly what it did.
    ///
    /// - Parameter skipUpdateWhen: a condition under which an update is not
    ///   an edit and is left unstamped.
    static func syncTriggers(
        for table: String, links: [SyncLink]? = nil, skipUpdateWhen: String? = nil
    ) -> String {
        let links = links ?? (table == "shot" ? [beanLink] : [])
        let linkOnInsert = links.map {
            """
            \($0.uuidColumn) = CASE WHEN NEW.\($0.idColumn) IS NULL THEN NEW.\($0.uuidColumn)
                             ELSE (SELECT uuid FROM \($0.parent) WHERE \($0.parent).id = NEW.\($0.idColumn)) END,
            """
        }.joined(separator: "\n")
        let linkOnUpdate = links.map {
            """
            \($0.uuidColumn) = CASE WHEN NEW.\($0.idColumn) IS OLD.\($0.idColumn) THEN NEW.\($0.uuidColumn)
                             ELSE (SELECT uuid FROM \($0.parent) WHERE \($0.parent).id = NEW.\($0.idColumn)) END,
            """
        }.joined(separator: "\n")
        let skip = skipUpdateWhen.map { " AND NOT (\($0))" } ?? ""
        return """
            CREATE TRIGGER \(table)_sync_insert AFTER INSERT ON \(table) BEGIN
                UPDATE local_sync_state SET change_seq = change_seq + 1;
                UPDATE \(table) SET
                    uuid = COALESCE(NEW.uuid, \(sqlNewUUID)),
                    \(linkOnInsert)
                    modified_at = COALESCE(NEW.modified_at, \(sqlNow)),
                    device_id = COALESCE(NEW.device_id, (SELECT device_id FROM local_sync_state)),
                    change_seq = (SELECT change_seq FROM local_sync_state)
                WHERE id = NEW.id;
            END;

            CREATE TRIGGER \(table)_sync_update AFTER UPDATE ON \(table)
            WHEN NEW.change_seq IS OLD.change_seq\(skip) BEGIN
                UPDATE local_sync_state SET change_seq = change_seq + 1;
                UPDATE \(table) SET
                    \(linkOnUpdate)
                    modified_at = \(sqlNow),
                    device_id = (SELECT device_id FROM local_sync_state),
                    change_seq = (SELECT change_seq FROM local_sync_state)
                WHERE id = NEW.id;
            END;

            CREATE TRIGGER \(table)_sync_delete AFTER DELETE ON \(table) BEGIN
                UPDATE local_sync_state SET change_seq = change_seq + 1;
                INSERT OR REPLACE INTO tombstone (entity, uuid, deleted_at, device_id, change_seq)
                SELECT '\(table)', OLD.uuid, \(sqlNow), device_id, change_seq
                FROM local_sync_state;
            END;
            """
    }
}
