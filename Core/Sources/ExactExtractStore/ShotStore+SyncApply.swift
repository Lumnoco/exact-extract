import Foundation

/// A column value exactly as SQLite stored it.
public enum SyncValue: Sendable, Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob([UInt8])
}

/// Rows of one child table, without their `shot_id`.
public struct SyncTable: Sendable, Equatable {
    public var columns: [String]
    public var rows: [[SyncValue]]

    public init(columns: [String], rows: [[SyncValue]]) {
        self.columns = columns
        self.rows = rows
    }
}

/// One shot, bean or profile as it travels between devices (the Pi sync server,
/// ).
///
/// A copy of the row, column by column, rather than a `RecordedShot`: what
/// arrives is byte-for-byte what the recording device stored, derived columns
/// included, and a column added by a later migration travels without this
/// file changing. Local join keys (`id`, `bean_id`, `profile_id`) and the
/// change log's own `change_seq` stay behind; `bean_uuid` and `profile_uuid`
/// are how a row names its coffee and profile on the other side.
public struct SyncRecord: Sendable, Equatable {
    public var entity: SyncEntity
    public var uuid: UUID
    /// Unix seconds, kept as a `Double` so a round trip through JSON compares
    /// equal and last-writer-wins never sees a phantom difference.
    public var modifiedAt: Double
    public var deviceID: UUID
    public var fields: [String: SyncValue]
    /// A shot's samples, scale samples and segments. Empty for a bean, and
    /// for a shot pulled without its attachment (it is then not inserted).
    public var children: [String: SyncTable]

    public init(
        entity: SyncEntity, uuid: UUID, modifiedAt: Double, deviceID: UUID,
        fields: [String: SyncValue], children: [String: SyncTable] = [:]
    ) {
        self.entity = entity
        self.uuid = uuid
        self.modifiedAt = modifiedAt
        self.deviceID = deviceID
        self.fields = fields
        self.children = children
    }

    /// Last-writer-wins order: the later edit, and on an exact tie the larger
    /// device id, so two devices always pick the same winner.
    public static func isNewer(
        _ a: (modifiedAt: Double, deviceID: UUID), than b: (modifiedAt: Double, deviceID: UUID)
    ) -> Bool {
        if a.modifiedAt != b.modifiedAt { return a.modifiedAt > b.modifiedAt }
        return a.deviceID.uuidString > b.deviceID.uuidString
    }
}

/// What applying a pulled change did.
public enum SyncApplyOutcome: Sendable, Equatable {
    case inserted, updated
    /// This device's copy is the later edit (or the same one), so it stays
    /// and will win when it is pushed.
    case keptLocal
    /// A shot this device lacks arrived without its samples; nothing written.
    case missingChildren
}

/// Where this device has got to with one sync server.
public struct SyncCursor: Sendable, Equatable {
    public var pushSequence: Int64
    public var pullSince: String
    public var lastSuccessAt: Date?

    public init(pushSequence: Int64 = 0, pullSince: String = "0", lastSuccessAt: Date? = nil) {
        self.pushSequence = pushSequence
        self.pullSince = pullSince
        self.lastSuccessAt = lastSuccessAt
    }
}

extension ShotStore {

    /// The shot tables whose rows travel with their shot.
    static let shotChildTables = ["sample", "scale_sample", "segment"]

    /// Columns that never travel: local keys, and the stamps that travel
    /// beside the fields instead.
    private static let localOnlyColumns: Set<String> = [
        "id", "change_seq", "uuid", "device_id", "modified_at", "bean_id", "profile_id",
    ]

    /// Columns of one table that stay on this device. A profile's
    /// `last_used_at` orders this device's library by what this device
    /// brewed; it is not an edit and never travels.
    static func localOnly(_ entity: SyncEntity) -> Set<String> {
        entity == .profile ? localOnlyColumns.union(["last_used_at"]) : localOnlyColumns
    }

    static func table(_ entity: SyncEntity) throws -> String { entity.rawValue }

    // MARK: Export

    /// The row behind a change, ready to push. `nil` when the row has gone
    /// since the change was listed.
    public func syncRecord(_ entity: SyncEntity, uuid: UUID) throws -> SyncRecord? {
        let table = try Self.table(entity)
        let row: (Int64, SyncRecord)? = try database.withStatement(
            "SELECT * FROM \(table) WHERE uuid = ?1"
        ) { statement in
            try statement.bind(uuid.uuidString, at: 1)
            guard try statement.step() else { return nil }
            var fields: [String: SyncValue] = [:]
            var id: Int64 = 0
            var modifiedAt = 0.0
            var deviceID: UUID?
            for column in 0..<statement.columnCount {
                let name = statement.columnName(column)
                switch name {
                case "id": id = statement.int64(column)
                case "modified_at": modifiedAt = statement.double(column)
                case "device_id": deviceID = UUID(uuidString: statement.string(column))
                case _ where Self.localOnly(entity).contains(name): continue
                default: fields[name] = statement.value(column)
                }
            }
            guard let deviceID else { throw StoreError.corruptRow("\(table) has no device id") }
            return (
                id,
                SyncRecord(
                    entity: entity, uuid: uuid, modifiedAt: modifiedAt, deviceID: deviceID,
                    fields: fields)
            )
        }
        guard let (id, exported) = row else { return nil }
        var record = exported
        if entity == .shot {
            for child in Self.shotChildTables {
                record.children[child] = try childRows(child, shotID: id)
            }
        }
        return record
    }

    private func childRows(_ table: String, shotID: Int64) throws -> SyncTable {
        try database.withStatement("SELECT * FROM \(table) WHERE shot_id = ?1 ORDER BY seq") {
            statement in
            try statement.bind(shotID, at: 1)
            let keep = (0..<statement.columnCount).filter { statement.columnName($0) != "shot_id" }
            var rows: [[SyncValue]] = []
            while try statement.step() {
                rows.append(keep.map { statement.value($0) })
            }
            return SyncTable(columns: keep.map { statement.columnName($0) }, rows: rows)
        }
    }

    /// When and where this device's copy of a row last changed, or `nil` if
    /// it has none.
    public func syncStamp(_ entity: SyncEntity, uuid: UUID) throws
        -> (modifiedAt: Double, deviceID: UUID)?
    {
        let table = try Self.table(entity)
        return try database.withStatement(
            "SELECT modified_at, device_id FROM \(table) WHERE uuid = ?1"
        ) { statement in
            try statement.bind(uuid.uuidString, at: 1)
            guard try statement.step(), let device = UUID(uuidString: statement.string(1))
            else { return nil }
            return (statement.double(0), device)
        }
    }

    // MARK: Apply

    /// Write another device's change, keeping its stamps.
    ///
    /// The sync-identity work triggers would stamp any ordinary write as this device's
    /// edit, and push would then bounce it straight back. An insert passes
    /// the remote `uuid`, `device_id` and `modified_at`, which the insert
    /// trigger keeps; an update sets `change_seq` itself, which the update
    /// trigger takes as "leave my stamps alone". Either way the row lands in
    /// the change log under the other device's id, which push skips.
    ///
    /// Not for a profile: a profile clash keeps both edits, which needs the
    /// server's revision. Use ``applyRemoteProfile(_:rev:server:)``.
    public func applyRemote(_ record: SyncRecord) throws -> SyncApplyOutcome {
        guard record.entity != .profile else {
            throw StoreError.corruptRow("a profile is applied with its revision")
        }
        let table = try Self.table(record.entity)
        return try database.inTransaction {
            if let local = try syncStamp(record.entity, uuid: record.uuid) {
                guard
                    SyncRecord.isNewer(
                        (record.modifiedAt, record.deviceID), than: (local.modifiedAt, local.deviceID))
                else { return .keptLocal }
                try updateRow(table, record)
                return .updated
            }
            // Deleted here and not yet pushed: the delete wins, as it does
            // the other way round.
            if try hasTombstone(record.entity, uuid: record.uuid) { return .keptLocal }
            if record.entity == .shot && record.children.isEmpty { return .missingChildren }
            try insertRow(table, record)
            if record.entity == .bean { try linkRows(to: record) }
            return .inserted
        }
    }

    /// Apply another device's delete. **A delete beats an edit**, so this does
    /// not compare stamps: "delete all" has to clear every device.
    ///
    /// Returns whether there was a row to delete.
    ///
    /// **A profile is the exception**: an edit made here since the
    /// revision the delete removed was made without seeing the delete, and
    /// nothing is ever dropped, so the profile stays and its edit is pushed
    /// back over the delete. `server` and `rev` (the deletion's revision) are
    /// required for a profile.
    @discardableResult
    public func applyRemoteDeletion(
        _ entity: SyncEntity, uuid: UUID, deletedAt: Double, deviceID: UUID,
        server: String? = nil, rev: String? = nil
    ) throws -> Bool {
        let table = try Self.table(entity)
        return try database.inTransaction {
            guard let id = try localID(table, uuid: uuid) else { return false }
            if entity == .profile, let server {
                if try profileHasUnsyncedEdit(uuid: uuid, server: server) {
                    // Base the edit on the deletion, so its PUT lands on it.
                    if let rev {
                        try setProfileSyncBase(
                            ProfileSyncBase(rev: rev, modifiedAt: deletedAt, deviceID: deviceID),
                            uuid: uuid, server: server)
                    }
                    return false
                }
                try clearProfileSyncBase(uuid: uuid, server: server)
            }
            // The foreign keys would null `shot.bean_id`, `profile.bean_id` and
            // `shot.profile_id` through ordinary UPDATEs, which the triggers
            // stamp as this device's edit of every row that named it. Null
            // them first, with the counter set explicitly. The deleting device
            // makes the same change to its own rows and pushes it.
            let dependents: [(table: String, column: String)] =
                switch entity {
                case .bean: [("shot", "bean_id"), ("profile", "bean_id")]
                case .profile: [("shot", "profile_id")]
                case .shot: []
                }
            for (dependent, column) in dependents {
                try bumpCounter()
                try database.withStatement(
                    """
                    UPDATE \(dependent) SET \(column) = NULL,
                        change_seq = (SELECT change_seq FROM local_sync_state)
                    WHERE \(column) = ?1
                    """
                ) { statement in
                    try statement.bind(id, at: 1)
                    try statement.run()
                }
            }
            try database.withStatement("DELETE FROM \(table) WHERE id = ?1") { statement in
                try statement.bind(id, at: 1)
                try statement.run()
            }
            // The delete trigger wrote a tombstone in this device's name; give
            // it back to the device that deleted, so push skips it.
            try database.withStatement(
                "UPDATE tombstone SET deleted_at = ?1, device_id = ?2 WHERE entity = ?3 AND uuid = ?4"
            ) { statement in
                try statement.bind(deletedAt, at: 1)
                try statement.bind(deviceID.uuidString, at: 2)
                try statement.bind(entity.rawValue, at: 3)
                try statement.bind(uuid.uuidString, at: 4)
                try statement.run()
            }
            return true
        }
    }

    func localID(_ table: String, uuid: UUID) throws -> Int64? {
        try database.withStatement("SELECT id FROM \(table) WHERE uuid = ?1") { statement in
            try statement.bind(uuid.uuidString, at: 1)
            return try statement.step() ? statement.int64(0) : nil
        }
    }

    func hasTombstone(_ entity: SyncEntity, uuid: UUID) throws -> Bool {
        try database.withStatement("SELECT 1 FROM tombstone WHERE entity = ?1 AND uuid = ?2") {
            statement in
            try statement.bind(entity.rawValue, at: 1)
            try statement.bind(uuid.uuidString, at: 2)
            return try statement.step()
        }
    }

    private func columns(of table: String) throws -> Set<String> {
        try database.withStatement("SELECT name FROM pragma_table_info(?1)") { statement in
            try statement.bind(table, at: 1)
            var names = Set<String>()
            while try statement.step() { names.insert(statement.string(0)) }
            return names
        }
    }

    func bumpCounter() throws {
        try database.execute("UPDATE local_sync_state SET change_seq = change_seq + 1")
    }

    /// Fields this build has a column for. A field from a newer build is
    /// dropped rather than failing the pull.
    func knownFields(_ table: String, _ record: SyncRecord) throws -> [(String, SyncValue)] {
        let known = try columns(of: table)
        return record.fields
            .filter { known.contains($0.key) && !Self.localOnly(record.entity).contains($0.key) }
            .sorted { $0.key < $1.key }
    }

    /// The links a table's rows carry: a shot names its coffee and profile,
    /// a profile its coffee.
    static func links(_ entity: SyncEntity) -> [SyncLink] {
        switch entity {
        case .shot: [beanLink, profileLink]
        case .profile: [beanLink]
        case .bean: []
        }
    }

    /// Each link's local id, from the uuid the record names, or NULL when
    /// that row is not here yet (it is linked when it lands).
    private func localLinks(for record: SyncRecord) throws -> [(String, SyncValue)] {
        try Self.links(record.entity).map { link in
            guard case .text(let raw)? = record.fields[link.uuidColumn],
                let uuid = UUID(uuidString: raw), let id = try localID(link.parent, uuid: uuid)
            else { return (link.idColumn, .null) }
            return (link.idColumn, .integer(id))
        }
    }

    func insertRow(_ table: String, _ record: SyncRecord) throws {
        var columns = try knownFields(table, record)
        columns.append(("uuid", .text(record.uuid.uuidString)))
        columns.append(("device_id", .text(record.deviceID.uuidString)))
        columns.append(("modified_at", .real(record.modifiedAt)))
        columns += try localLinks(for: record)
        let names = columns.map(\.0).joined(separator: ", ")
        let slots = (1...columns.count).map { "?\($0)" }.joined(separator: ", ")
        try database.withStatement("INSERT INTO \(table) (\(names)) VALUES (\(slots))") {
            statement in
            for (index, column) in columns.enumerated() {
                try statement.bind(column.1, at: Int32(index + 1))
            }
            try statement.run()
        }
        guard record.entity == .shot else { return }
        let shotID = database.lastInsertedID
        for (child, rows) in record.children where Self.shotChildTables.contains(child) {
            let known = try self.columns(of: child)
            let keep = rows.columns.indices.filter {
                known.contains(rows.columns[$0]) && rows.columns[$0] != "shot_id"
            }
            guard !rows.rows.isEmpty else { continue }
            let names = (["shot_id"] + keep.map { rows.columns[$0] }).joined(separator: ", ")
            let slots = (1...(keep.count + 1)).map { "?\($0)" }.joined(separator: ", ")
            try database.withStatement("INSERT INTO \(child) (\(names)) VALUES (\(slots))") {
                statement in
                for row in rows.rows where row.count == rows.columns.count {
                    try statement.reset()
                    try statement.bind(shotID, at: 1)
                    for (slot, index) in keep.enumerated() {
                        try statement.bind(row[index], at: Int32(slot + 2))
                    }
                    try statement.run()
                }
            }
        }
    }

    /// An edit of a row this device has. A shot's samples never change after
    /// recording, so only the row is rewritten.
    func updateRow(_ table: String, _ record: SyncRecord) throws {
        var columns = try knownFields(table, record)
        columns.append(("device_id", .text(record.deviceID.uuidString)))
        columns.append(("modified_at", .real(record.modifiedAt)))
        columns += try localLinks(for: record)
        try bumpCounter()
        let sets = columns.enumerated().map { "\($0.element.0) = ?\($0.offset + 1)" }
        let uuidSlot = columns.count + 1
        try database.withStatement(
            """
            UPDATE \(table) SET \(sets.joined(separator: ", ")),
                change_seq = (SELECT change_seq FROM local_sync_state)
            WHERE uuid = ?\(uuidSlot)
            """
        ) { statement in
            for (index, column) in columns.enumerated() {
                try statement.bind(column.1, at: Int32(index + 1))
            }
            try statement.bind(record.uuid.uuidString, at: Int32(uuidSlot))
            try statement.run()
        }
    }

    /// Rows that arrived before the coffee or profile they name get their
    /// local id once it lands, with the counter set explicitly so the link is
    /// not stamped as this device's edit.
    func linkRows(to parent: SyncRecord) throws {
        let table = try Self.table(parent.entity)
        guard let parentID = try localID(table, uuid: parent.uuid) else { return }
        for child in SyncEntity.allCases {
            for link in Self.links(child) where link.parent == table {
                try bumpCounter()
                try database.withStatement(
                    """
                    UPDATE \(child.rawValue) SET \(link.idColumn) = ?1,
                        change_seq = (SELECT change_seq FROM local_sync_state)
                    WHERE \(link.uuidColumn) = ?2 AND \(link.idColumn) IS NULL
                    """
                ) { statement in
                    try statement.bind(parentID, at: 1)
                    try statement.bind(parent.uuid.uuidString, at: 2)
                    try statement.run()
                }
            }
        }
    }

    // MARK: Cursors

    public func syncCursor(server: String) throws -> SyncCursor {
        try database.withStatement(
            "SELECT push_seq, pull_since, last_success_at FROM sync_cursor WHERE server = ?1"
        ) { statement in
            try statement.bind(server, at: 1)
            guard try statement.step() else { return SyncCursor() }
            return SyncCursor(
                pushSequence: statement.int64(0), pullSince: statement.string(1),
                lastSuccessAt: statement.optionalDouble(2).map(Date.init(timeIntervalSince1970:)))
        }
    }

    public func setSyncCursor(_ cursor: SyncCursor, server: String) throws {
        try database.withStatement(
            """
            INSERT INTO sync_cursor (server, push_seq, pull_since, last_success_at)
            VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT (server) DO UPDATE SET push_seq = ?2, pull_since = ?3,
                last_success_at = ?4
            """
        ) { statement in
            try statement.bind(server, at: 1)
            try statement.bind(cursor.pushSequence, at: 2)
            try statement.bind(cursor.pullSince, at: 3)
            try statement.bind(cursor.lastSuccessAt?.timeIntervalSince1970, at: 4)
            try statement.run()
        }
    }
}
