import Foundation
import Security

/// What pairs this device with the sync server: the database URL and
/// this device's own login.
///
/// The whole thing lives in the Keychain, the URL included, so there is one
/// item to write and one to forget. Never in `UserDefaults` or the shot
/// database: the database is what syncs, and defaults land in backups as
/// plain text.
struct SyncCredentials: Codable, Equatable, Sendable {
    var serverURL: URL
    var login: String
    var password: String

    /// The Pi's CouchDB on the home network (`deploy/pi/exactextract-sync`).
    static let defaultServerURL = URL(string: "http://192.168.1.10:5984/exactextract")!

    /// The two logins the server knows. One per device, so the server's
    /// access log says which one wrote.
    static let knownLogins = ["device-ipad", "device-iphone"]

    /// What a cursor is keyed by: the URL without a trailing slash, so
    /// `…/exactextract` and `…/exactextract/` are the same server and do not
    /// start the cursors over.
    var serverID: String {
        var text = serverURL.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    /// The URL, or `nil` if it is not a usable `http`/`https` address.
    static func parseServerURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            url.host?.isEmpty == false
        else { return nil }
        return url
    }
}

/// Where ``SyncCredentials`` are kept. Injected so tests never touch the real
/// Keychain, which the app under test shares with them.
protocol SyncCredentialStore: AnyObject {
    func load() -> SyncCredentials?
    func save(_ credentials: SyncCredentials) throws
    func clear() throws
}

/// The real one: a single generic-password item.
final class KeychainSyncCredentialStore: SyncCredentialStore {
    private let service: String

    init(service: String = "com.exactextract.sync") {
        self.service = service
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "pairing",
        ]
    }

    struct KeychainError: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "Keychain error \(status)" }
    }

    func load() -> SyncCredentials? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return try? JSONDecoder().decode(SyncCredentials.self, from: data)
    }

    func save(_ credentials: SyncCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        // After first unlock, not "when unlocked": the launch sync can run
        // before the owner has unlocked a phone that rebooted overnight.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }
}

/// For tests and previews: forgets everything when it goes.
final class InMemorySyncCredentialStore: SyncCredentialStore {
    private(set) var credentials: SyncCredentials?

    init(_ credentials: SyncCredentials? = nil) {
        self.credentials = credentials
    }

    func load() -> SyncCredentials? { credentials }
    func save(_ credentials: SyncCredentials) throws { self.credentials = credentials }
    func clear() throws { credentials = nil }
}
