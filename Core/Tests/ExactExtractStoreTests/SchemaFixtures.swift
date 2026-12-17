import Foundation

@testable import ExactExtractStore

/// Fabricating an older database, for the migration tests.
///
/// ### Why by subtraction rather than a checked-in fixture
///
/// The alternative is a hand-written `.sqlite` per old version. Those rot: a
/// fixture is only as faithful as whoever wrote it, nothing checks it still
/// resembles what that version actually produced, and a subtle difference makes
/// the migration test pass while the real upgrade fails. Creating the current
/// schema and removing what each version added keeps the "old" state derived
/// from the real one.
///
/// ### Why it lives here and not in a test file
///
/// It used to be inline in `ShotStoreTests`, and the bean, dose and rating schema broke it — winding
/// `user_version` back to 1 without also removing what v3 added left a `bean`
/// table that the v3 migration then tried to create again. Every future
/// migration would have broken it the same way, in as many test files as
/// happened to do this. One function, updated once per schema version.
enum SchemaFixture {

    /// Columns v3 added to `shot`.
    private static let v3ShotColumns = [
        "bean_id", "dose_g", "grind_setting", "grind_label",
        "rating_overall", "rating_acidity", "rating_bitterness",
        "rating_sweetness", "rating_body",
    ]

    /// Wind an existing store file back to `version`, undoing every migration
    /// above it in reverse order.
    ///
    /// The database must not be open elsewhere when this is called.
    static func windBack(_ url: URL, to version: Int32) throws {
        let raw = try SQLiteDatabase(.file(url))
        defer { raw.close() }

        // Undone first, because these run in reverse migration order.
        if version < 15 {
            // Back to v13's triggers, which do not name the new columns. The
            // re-stamp is not undone: v14 has no use for the old stamps.
            for table in ["shot", "profile"] {
                for kind in ["insert", "update", "delete"] {
                    try raw.execute("DROP TRIGGER \(table)_sync_\(kind)")
                }
            }
            try raw.execute("DROP INDEX shot_profile_uuid")
            try raw.execute("ALTER TABLE shot DROP COLUMN profile_uuid")
            try raw.execute("ALTER TABLE profile DROP COLUMN bean_uuid")
            try raw.execute("DROP TABLE profile_sync_base")
            for table in ["shot", "profile"] {
                try raw.execute(ShotStore.syncTriggers(for: table))
            }
        }

        if version < 14 {
            try raw.execute("DROP TABLE sync_cursor")
        }

        if version < 13 {
            // Triggers and indexes before the columns they name.
            for table in ["shot", "bean", "profile"] {
                for kind in ["insert", "update", "delete"] {
                    try raw.execute("DROP TRIGGER \(table)_sync_\(kind)")
                }
                try raw.execute("DROP INDEX \(table)_uuid")
                try raw.execute("DROP INDEX \(table)_change_seq")
                for column in ["uuid", "modified_at", "device_id", "change_seq"] {
                    try raw.execute("ALTER TABLE \(table) DROP COLUMN \(column)")
                }
            }
            try raw.execute("ALTER TABLE shot DROP COLUMN bean_uuid")
            try raw.execute("DROP TABLE tombstone")
            try raw.execute("DROP TABLE local_sync_state")
        }

        if version < 12 {
            try raw.execute("ALTER TABLE shot DROP COLUMN is_manual_run")
        }

        if version < 11 {
            for column in [
                "main_block", "main_block_read_at", "settings_block", "settings_block_read_at",
                "firmware_version", "firmware_read_at",
            ] {
                try raw.execute("ALTER TABLE shot DROP COLUMN \(column)")
            }
        }

        if version < 10 {
            try raw.execute("ALTER TABLE shot DROP COLUMN curve_json")
        }

        if version < 9 {
            try raw.execute("ALTER TABLE profile DROP COLUMN free_run_json")
        }

        if version < 8 {
            // The index goes before the column it covers, as for v3.
            try raw.execute("ALTER TABLE shot DROP COLUMN profile_id")
            try raw.execute("DROP TABLE profile")
        }

        if version < 7 {
            // The table goes whole, backfill included — winding back to before
            // means a database that never knew where a segment was, not
            // one holding empty segment rows.
            try raw.execute("DROP TABLE segment")
        }

        if version < 6 {
            try raw.execute("ALTER TABLE sample DROP COLUMN pumped_volume_ml")
        }

        if version < 5 {
            try raw.execute("ALTER TABLE bean DROP COLUMN photo")
            try raw.execute("ALTER TABLE bean DROP COLUMN thumbnail")
        }

        if version < 4 {
            try raw.execute("ALTER TABLE shot RENAME COLUMN wall_clock_duration TO duration")
            try raw.execute("ALTER TABLE shot DROP COLUMN first_drop_scale_time")
            try raw.execute("ALTER TABLE sample DROP COLUMN pump_active_time")
        }

        if version < 3 {
            // The index has to go before the column it covers, or SQLite
            // refuses the drop. `bean`'s own index goes with the table.
            try raw.execute("DROP INDEX shot_bean_id")
            try raw.execute("DROP TABLE bean")
            for column in v3ShotColumns {
                try raw.execute("ALTER TABLE shot DROP COLUMN \(column)")
            }
        }

        if version < 2 {
            try raw.execute("DROP TABLE scale_sample")
            try raw.execute("ALTER TABLE shot DROP COLUMN final_scale_weight")
        }

        try raw.execute("PRAGMA user_version = \(version)")
    }

    /// A path in a fresh temporary directory. Caller removes the directory.
    static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-extract-test-\(UUID().uuidString)/shots.sqlite")
    }
}
