import ExactExtractStore
import Foundation

/// A ``SyncRecord`` as a CouchDB document, and back.
///
/// ```
/// { "_id": <uuid>, "type": "shot" | "bean" | "profile", "format": 1,
///   "device_id": <uuid>, "modified_at": <unix seconds>,
///   "fields": { <column>: null | number | string | {"base64": …} },
///   "_attachments": { "samples.json.gz" | "photo" | "thumbnail": … } }
/// ```
///
/// A shot's samples go as one gzip attachment and a bean's photo and
/// thumbnail as their own attachments, all inline in the same PUT, so the
/// other device never sees a shot without its samples. Other blob columns
/// (a shot's two ~100-byte register blocks) are small enough to go inline.
enum SyncDocument {

    static let format = 1
    static let samplesAttachment = "samples.json.gz"
    /// Bean columns sent as attachments rather than fields.
    static let beanAttachments = ["photo", "thumbnail"]

    enum Failure: Error { case malformed(String) }

    // MARK: Encode

    /// - Parameter serverAttachments: names the server's current revision
    ///   already holds. A shot's samples never change, so one the server has
    ///   is sent back as a stub; omitting it would delete it (trap 1 in
    ///   a research note that is not in the public release).
    static func encode(
        _ record: SyncRecord, rev: String?, serverAttachments: Set<String>
    ) throws -> [String: Any] {
        var fields: [String: Any] = [:]
        var attachments: [String: Any] = [:]
        for (name, value) in record.fields {
            if record.entity == .bean, beanAttachments.contains(name) {
                // Always sent whole: a photo can change, and a stub would
                // keep the old one. NULL means none, so it is left out.
                if case .blob(let bytes) = value {
                    attachments[name] = [
                        "content_type": "application/octet-stream",
                        "data": Data(bytes).base64EncodedString(),
                    ]
                }
                continue
            }
            fields[name] = json(value)
        }
        if record.entity == .shot {
            if serverAttachments.contains(samplesAttachment) {
                attachments[samplesAttachment] = ["stub": true]
            } else {
                attachments[samplesAttachment] = [
                    "content_type": "application/gzip",
                    "data": try Gzip.compress(encodeChildren(record.children))
                        .base64EncodedString(),
                ]
            }
        }
        var doc: [String: Any] = [
            "_id": record.uuid.uuidString,
            "type": record.entity.rawValue,
            "format": format,
            "device_id": record.deviceID.uuidString,
            "modified_at": record.modifiedAt,
            "fields": fields,
        ]
        if !attachments.isEmpty { doc["_attachments"] = attachments }
        if let rev { doc["_rev"] = rev }
        return doc
    }

    static func encodeChildren(_ children: [String: SyncTable]) throws -> Data {
        var tables: [String: Any] = [:]
        for (name, table) in children {
            tables[name] = ["columns": table.columns, "rows": table.rows.map { $0.map(json) }]
        }
        return try JSONSerialization.data(
            withJSONObject: ["format": format, "tables": tables], options: [.sortedKeys])
    }

    static func json(_ value: SyncValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .integer(let v): return v
        case .real(let v): return v
        case .text(let v): return v
        case .blob(let v): return ["base64": Data(v).base64EncodedString()]
        }
    }

    // MARK: Decode

    /// The stamps a document carries, without decoding the rest.
    static func stamp(_ doc: [String: Any]) -> (modifiedAt: Double, deviceID: UUID)? {
        guard let modified = (doc["modified_at"] as? NSNumber)?.doubleValue,
            let device = (doc["device_id"] as? String).flatMap(UUID.init(uuidString:))
        else { return nil }
        return (modified, device)
    }

    /// A pulled document as a record. Attachments must be inline (fetched
    /// with `?attachments=true`); a stub decodes as absent.
    static func decode(_ doc: [String: Any]) throws -> SyncRecord {
        guard let id = (doc["_id"] as? String).flatMap(UUID.init(uuidString:)),
            let entity = (doc["type"] as? String).flatMap(SyncEntity.init(rawValue:)),
            let (modifiedAt, deviceID) = stamp(doc),
            let rawFields = doc["fields"] as? [String: Any]
        else { throw Failure.malformed("document is missing its id, type, stamps or fields") }
        var fields = try rawFields.mapValues(value)
        var children: [String: SyncTable] = [:]
        let attachments = doc["_attachments"] as? [String: Any] ?? [:]
        func inline(_ name: String) -> Data? {
            ((attachments[name] as? [String: Any])?["data"] as? String)
                .flatMap { Data(base64Encoded: $0) }
        }
        switch entity {
        case .shot:
            if let gz = inline(samplesAttachment) {
                children = try decodeChildren(try Gzip.decompress(gz))
            }
        case .bean:
            for name in beanAttachments {
                fields[name] = inline(name).map { .blob([UInt8]($0)) } ?? .null
            }
        case .profile:
            break  // all fields, no attachments
        }
        return SyncRecord(
            entity: entity, uuid: id, modifiedAt: modifiedAt, deviceID: deviceID,
            fields: fields, children: children)
    }

    static func decodeChildren(_ data: Data) throws -> [String: SyncTable] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tables = root["tables"] as? [String: Any]
        else { throw Failure.malformed("samples attachment") }
        var out: [String: SyncTable] = [:]
        for (name, raw) in tables {
            guard let table = raw as? [String: Any], let columns = table["columns"] as? [String],
                let rows = table["rows"] as? [[Any]]
            else { throw Failure.malformed("samples table \(name)") }
            out[name] = SyncTable(columns: columns, rows: try rows.map { try $0.map(value) })
        }
        return out
    }

    static func value(_ raw: Any) throws -> SyncValue {
        switch raw {
        case is NSNull: return .null
        case let string as String: return .text(string)
        case let object as [String: Any]:
            guard let b64 = object["base64"] as? String, let data = Data(base64Encoded: b64)
            else { throw Failure.malformed("blob") }
            return .blob([UInt8](data))
        case let number as NSNumber:
            // Integer or real as JSONSerialization parsed it. A real that
            // happens to be whole comes back as an integer; SQLite's column
            // affinity turns it back into a REAL on the way in.
            if CFNumberIsFloatType(number) { return .real(number.doubleValue) }
            return .integer(number.int64Value)
        default:
            throw Failure.malformed("field value \(type(of: raw))")
        }
    }
}
