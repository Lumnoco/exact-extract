import CryptoKit
import Foundation

/// The server revision a profile was last in step with, and the stamps that
/// revision carries.
public struct ProfileSyncBase: Sendable, Equatable {
    public var rev: String
    public var modifiedAt: Double
    public var deviceID: UUID

    public init(rev: String, modifiedAt: Double, deviceID: UUID) {
        self.rev = rev
        self.modifiedAt = modifiedAt
        self.deviceID = deviceID
    }
}

/// What applying another device's profile did.
public struct ProfileApplyResult: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case inserted, updated
        /// Nothing to write: the same revision, or the same recipe.
        case unchanged
        /// This device's edit stays and goes up over the server's.
        case keptLocal
    }

    public var outcome: Outcome
    /// The copy made when both devices had edited it, if one was.
    public var copy: UUID?
}

/// Profiles sync like coffees, except that a clash keeps both edits
///, so neither device's work is lost.
///
/// A clash is an edit on this device since the revision it was last in step
/// with (``ProfileSyncBase``), meeting a different revision from another
/// device. "Has an unpushed edit" alone is not enough: an edit that started
/// from the server's current revision is not a clash, and must not make a
/// copy. The newer edit (last-writer-wins on `modified_at`, then device id)
/// keeps the profile; the older is kept as a copy named
/// "<name> (older edit)", with a uuid derived from the profile and the losing
/// stamp so a retry finds the copy it already made. The copy is made by
/// whichever device sees the clash, in its own name, so its push sends it.
///
/// Identical recipes never clash: `updated_at`, `created_at` and
/// `last_used_at` are ignored, and numbers compare as numbers (a whole real
/// comes back from JSON as an integer).
extension ShotStore {

    public static let olderEditSuffix = " (older edit)"

    /// Fields that say when, not what.
    private static let profileTimeFields: Set<String> = ["updated_at", "created_at", "last_used_at"]

    // MARK: Base

    public func profileSyncBase(uuid: UUID, server: String) throws -> ProfileSyncBase? {
        try database.withStatement(
            "SELECT rev, modified_at, device_id FROM profile_sync_base WHERE server = ?1 AND uuid = ?2"
        ) { statement in
            try statement.bind(server, at: 1)
            try statement.bind(uuid.uuidString, at: 2)
            guard try statement.step(), let device = UUID(uuidString: statement.string(2))
            else { return nil }
            return ProfileSyncBase(
                rev: statement.string(0), modifiedAt: statement.double(1), deviceID: device)
        }
    }

    public func setProfileSyncBase(_ base: ProfileSyncBase, uuid: UUID, server: String) throws {
        try database.withStatement(
            """
            INSERT OR REPLACE INTO profile_sync_base (server, uuid, rev, modified_at, device_id)
            VALUES (?1, ?2, ?3, ?4, ?5)
            """
        ) { statement in
            try statement.bind(server, at: 1)
            try statement.bind(uuid.uuidString, at: 2)
            try statement.bind(base.rev, at: 3)
            try statement.bind(base.modifiedAt, at: 4)
            try statement.bind(base.deviceID.uuidString, at: 5)
            try statement.run()
        }
    }

    public func clearProfileSyncBase(uuid: UUID, server: String) throws {
        try database.withStatement(
            "DELETE FROM profile_sync_base WHERE server = ?1 AND uuid = ?2"
        ) { statement in
            try statement.bind(server, at: 1)
            try statement.bind(uuid.uuidString, at: 2)
            try statement.run()
        }
    }

    /// Whether this device has edited the profile since its base: the row is
    /// in this device's name and its stamps are not the base's. A profile
    /// with no base was never on this server, so it is unsynced if it is ours.
    public func profileHasUnsyncedEdit(uuid: UUID, server: String) throws -> Bool {
        guard let local = try syncStamp(.profile, uuid: uuid) else { return false }
        guard local.deviceID == (try deviceID()) else { return false }
        guard let base = try profileSyncBase(uuid: uuid, server: server) else { return true }
        return local.modifiedAt != base.modifiedAt || local.deviceID != base.deviceID
    }

    // MARK: Apply

    /// Apply another device's revision `rev` of a profile, keeping both edits
    /// if this device had edited it too.
    public func applyRemoteProfile(_ record: SyncRecord, rev: String, server: String) throws
        -> ProfileApplyResult
    {
        guard record.entity == .profile else {
            throw StoreError.corruptRow("not a profile")
        }
        let theirs = ProfileSyncBase(rev: rev, modifiedAt: record.modifiedAt, deviceID: record.deviceID)
        return try database.inTransaction {
            guard let local = try syncRecord(.profile, uuid: record.uuid) else {
                // Deleted here: an edit beats a delete for a profile, so it
                // comes back, and the delete is not sent.
                try database.withStatement(
                    "DELETE FROM tombstone WHERE entity = 'profile' AND uuid = ?1"
                ) { statement in
                    try statement.bind(record.uuid.uuidString, at: 1)
                    try statement.run()
                }
                try insertRow("profile", record)
                try linkRows(to: record)
                try setProfileSyncBase(theirs, uuid: record.uuid, server: server)
                return ProfileApplyResult(outcome: .inserted)
            }
            let base = try profileSyncBase(uuid: record.uuid, server: server)
            defer { try? setProfileSyncBase(theirs, uuid: record.uuid, server: server) }

            if local.modifiedAt == record.modifiedAt && local.deviceID == record.deviceID {
                return ProfileApplyResult(outcome: .unchanged)  // the revision we have
            }
            let dirty = try profileHasUnsyncedEdit(uuid: record.uuid, server: server)
            if !dirty {
                try updateRow("profile", record)
                return ProfileApplyResult(outcome: .updated)
            }
            // Edited here. Not a clash if the server has not moved since.
            if let base, base.rev == rev || (base.modifiedAt, base.deviceID) == (theirs.modifiedAt, theirs.deviceID) {
                return ProfileApplyResult(outcome: .keptLocal)
            }
            if Self.sameRecipe(local, record) {
                // Both made the same edit: take theirs, and nothing is pushed.
                try updateRow("profile", record)
                return ProfileApplyResult(outcome: .unchanged)
            }
            let localWins = SyncRecord.isNewer(
                (local.modifiedAt, local.deviceID), than: (record.modifiedAt, record.deviceID))
            let copy = try keepAsCopy(localWins ? record : local)
            if localWins { return ProfileApplyResult(outcome: .keptLocal, copy: copy) }
            try updateRow("profile", record)
            return ProfileApplyResult(outcome: .updated, copy: copy)
        }
    }

    /// Whether two profile records hold the same recipe.
    public static func sameRecipe(_ a: SyncRecord, _ b: SyncRecord) -> Bool {
        func recipe(_ record: SyncRecord) -> [String: SyncValue] {
            record.fields.filter { !profileTimeFields.contains($0.key) && !localOnly(.profile).contains($0.key) }
                .mapValues { value in
                    if case .integer(let whole) = value { return .real(Double(whole)) }
                    return value
                }
        }
        return recipe(a) == recipe(b)
    }

    /// The uuid of the copy that keeps the edit stamped `loser` of profile
    /// `uuid`: the same on every run, so a retry never makes a second.
    public static func copyUUID(of uuid: UUID, loser: (modifiedAt: Double, deviceID: UUID)) -> UUID {
        let key = "\(uuid.uuidString)|\(loser.modifiedAt.bitPattern)|\(loser.deviceID.uuidString)"
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50  // version 5 shape: name-derived
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            ))
    }

    /// Insert `loser` as a new profile in this device's name, so push sends
    /// it. Returns its uuid; does nothing if it is already here.
    private func keepAsCopy(_ loser: SyncRecord) throws -> UUID {
        let uuid = Self.copyUUID(of: loser.uuid, loser: (loser.modifiedAt, loser.deviceID))
        if try localID("profile", uuid: uuid) != nil { return uuid }
        var copy = loser
        copy.uuid = uuid
        copy.deviceID = try deviceID()
        if case .text(let name)? = copy.fields["name"], !name.hasSuffix(Self.olderEditSuffix) {
            copy.fields["name"] = .text(name + Self.olderEditSuffix)
        }
        try insertRow("profile", copy)
        return uuid
    }
}
