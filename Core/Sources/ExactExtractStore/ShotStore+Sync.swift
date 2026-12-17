import Foundation

/// What a sync transport reads from the store. No network code:
/// this is the store's half, and works for any transport.
///
/// The stamps themselves are written by triggers (see
/// ``ShotStore/syncTriggers(for:)``), so nothing here has to be called for a
/// change to be recorded.
public enum SyncEntity: String, Sendable, CaseIterable {
    case shot, bean, profile
}

/// One row that changed, or one that was deleted.
public struct StoreChange: Sendable, Equatable {
    public let entity: SyncEntity
    public let uuid: UUID
    /// This device's row id, to load the row with. `nil` for a deletion:
    /// the row is gone and only its tombstone is left.
    public let localID: Int64?
    /// When the row last changed (or was deleted), and on which device.
    public let modifiedAt: Date
    public let deviceID: UUID
    /// Position in this store's change log. Local to this device.
    public let sequence: Int64

    public var isDeletion: Bool { localID == nil }
}

/// A page of changes and the cursor to ask from next.
public struct StoreChangeSet: Sendable, Equatable {
    public let changes: [StoreChange]
    /// Pass back as `since` for the next page. Equal to the `since` that
    /// produced this page when nothing has changed.
    public let cursor: Int64
}

extension ShotStore {

    /// This device's identity as a member of the shared library.
    public func deviceID() throws -> UUID {
        try database.withStatement("SELECT device_id FROM local_sync_state") { statement in
            guard try statement.step(), let id = UUID(uuidString: statement.string(0)) else {
                throw StoreError.corruptRow("local_sync_state has no device id")
            }
            return id
        }
    }

    /// Everything changed since `cursor`, oldest first: each row that was
    /// inserted or edited as it is now, and each deletion as a tombstone.
    ///
    /// A row edited twice since the cursor appears once, at its latest
    /// position. A shot's samples, scale samples and segments are not listed:
    /// they never change after recording, so they travel with the shot.
    ///
    /// Start from `0` for the whole library.
    public func changes(since cursor: Int64, limit: Int = 500) throws -> StoreChangeSet {
        // The cursor is the last position *read*, not the last change
        // returned: a skipped row must still be stepped past, or a page made
        // only of skipped rows would come back forever.
        var lastRead = cursor
        let changes = try database.withStatement(
            """
            SELECT 'shot', uuid, id, modified_at, device_id, change_seq
              FROM shot WHERE change_seq > ?1
            UNION ALL
            SELECT 'bean', uuid, id, modified_at, device_id, change_seq
              FROM bean WHERE change_seq > ?1
            UNION ALL
            SELECT 'profile', uuid, id, modified_at, device_id, change_seq
              FROM profile WHERE change_seq > ?1
            UNION ALL
            SELECT entity, uuid, NULL, deleted_at, device_id, change_seq
              FROM tombstone WHERE change_seq > ?1
            ORDER BY 6
            LIMIT ?2
            """
        ) { statement in
            try statement.bind(cursor, at: 1)
            try statement.bind(Int64(limit), at: 2)
            var results: [StoreChange] = []
            while try statement.step() {
                lastRead = statement.int64(5)
                // Every row has these after v13: the migration backfills them
                // and the triggers stamp every write. A row without them is
                // skipped rather than failing the whole page.
                guard let entity = SyncEntity(rawValue: statement.string(0)),
                    let uuid = UUID(uuidString: statement.string(1)),
                    let modifiedAt = statement.optionalDouble(3),
                    let deviceID = UUID(uuidString: statement.string(4))
                else { continue }
                results.append(
                    StoreChange(
                        entity: entity, uuid: uuid, localID: statement.optionalInt64(2),
                        modifiedAt: Date(timeIntervalSince1970: modifiedAt),
                        deviceID: deviceID, sequence: statement.int64(5)))
            }
            return results
        }
        return StoreChangeSet(changes: changes, cursor: lastRead)
    }

    /// The permanent id of a row, or `nil` if there is no such row.
    public func uuid(of entity: SyncEntity, id: Int64) throws -> UUID? {
        try database.withStatement("SELECT uuid FROM \(entity.rawValue) WHERE id = ?1") {
            statement in
            try statement.bind(id, at: 1)
            guard try statement.step() else { return nil }
            return statement.optionalString(0).flatMap(UUID.init(uuidString:))
        }
    }

    /// The coffee a shot names, by its permanent id. Can name a bean this
    /// device does not have yet, once shots arrive from another one.
    public func beanUUID(forShot id: Int64) throws -> UUID? {
        try database.withStatement("SELECT bean_uuid FROM shot WHERE id = ?1") { statement in
            try statement.bind(id, at: 1)
            guard try statement.step() else { return nil }
            return statement.optionalString(0).flatMap(UUID.init(uuidString:))
        }
    }
}
