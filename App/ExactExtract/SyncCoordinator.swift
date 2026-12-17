import ExactExtractStore
import ExactExtractSync
import Foundation
import Observation

/// Runs ``SyncClient`` for the app: when to sync, and what to tell the owner
/// about it.
///
/// Everything here is fire-and-forget. ``requestSync()`` returns at once and
/// nothing awaits it, so recording and the UI never wait on the network, and
/// a Pi that is off or out of reach is just a status line.
///
/// Unpaired means no network at all: no request, and so no local-network
/// prompt, until the owner has typed a password.
@MainActor
@Observable
final class SyncCoordinator {

    typealias TransportFactory = (SyncCredentials) -> any SyncTransport

    private let credentialStore: SyncCredentialStore
    private let makeTransport: TransportFactory
    private var store: ShotStore?
    private var client: SyncClient?

    private(set) var credentials: SyncCredentials?
    private(set) var isSyncing = false
    /// The last sync that ran to the end, kept on the store's cursor so it
    /// survives a relaunch.
    private(set) var lastSyncedAt: Date?
    /// Why the last sync stopped, in plain words, or `nil` if it did not.
    private(set) var lastProblem: String?
    /// Bumped whenever a sync brought something in, so an open History knows
    /// to reload.
    private(set) var pulledGeneration = 0

    /// A request that arrived while a sync was running. That run may already
    /// be past the change that prompted it (a shot filed mid-push), so it
    /// runs once more when it finishes.
    private var wantsAnotherRun = false
    private(set) var running: Task<Void, Never>?

    var isPaired: Bool { credentials != nil }

    /// - Parameters: `nil` for the real Keychain and the real network.
    init(credentials: SyncCredentialStore? = nil, makeTransport: TransportFactory? = nil) {
        let store = credentials ?? KeychainSyncCredentialStore()
        self.credentialStore = store
        self.makeTransport = makeTransport ?? SyncCoordinator.urlSessionTransport
        self.credentials = store.load()
    }

    nonisolated static func urlSessionTransport(_ credentials: SyncCredentials) -> any SyncTransport {
        URLSessionSyncTransport(
            databaseURL: credentials.serverURL, username: credentials.login,
            password: credentials.password)
    }

    /// The launch: attach the store that opened, and sync if paired.
    func start(with store: ShotStore?) async {
        await attach(store)
        requestSync()
    }

    /// The store opened. `nil` (it would not open) leaves sync off.
    func attach(_ store: ShotStore?) async {
        self.store = store
        client = nil
        await loadLastSuccess()
    }

    // MARK: Pairing

    func pair(_ credentials: SyncCredentials) throws {
        try credentialStore.save(credentials)
        self.credentials = credentials
        client = nil
        lastProblem = nil
        Task { await loadLastSuccess() }
        requestSync()
    }

    /// Forget the server. Shots here stay; they just stop syncing.
    func unpair() throws {
        try credentialStore.clear()
        credentials = nil
        client = nil
        lastProblem = nil
        lastSyncedAt = nil
    }

    // MARK: Syncing

    /// Sync soon. Returns immediately; safe to call from anywhere, any number
    /// of times.
    func requestSync() {
        guard let credentials, let store else { return }
        if running != nil {
            wantsAnotherRun = true
            return
        }
        let client = self.client ?? makeClient(credentials, store)
        running = Task { [weak self] in
            await self?.runUntilQuiet(client)
        }
    }

    private func makeClient(_ credentials: SyncCredentials, _ store: ShotStore) -> SyncClient {
        let made = SyncClient(
            store: store, transport: makeTransport(credentials), serverID: credentials.serverID)
        client = made
        return made
    }

    private func runUntilQuiet(_ client: SyncClient) async {
        isSyncing = true
        repeat {
            wantsAnotherRun = false
            let report = await client.sync()
            // Unpaired or re-paired while it ran: this report is about a
            // server we are no longer talking to.
            guard self.client === client else { break }
            record(report)
        } while wantsAnotherRun
        isSyncing = false
        running = nil
        // Re-paired mid-run: the new server's first sync is still owed.
        if wantsAnotherRun {
            wantsAnotherRun = false
            requestSync()
        }
    }

    private func record(_ report: SyncReport) {
        if report.pulled > 0 || report.pulledDeletions > 0 || report.copiesKept > 0 {
            pulledGeneration += 1
        }
        if let kind = report.failureKind {
            lastProblem = Self.plainWords(kind)
        } else {
            lastProblem = nil
            lastSyncedAt = report.finishedAt
        }
    }

    private func loadLastSuccess() async {
        guard let store, let credentials else {
            lastSyncedAt = nil
            return
        }
        lastSyncedAt = try? await store.syncCursor(server: credentials.serverID).lastSuccessAt
    }

    /// What the owner reads under "Last synced". Says what to do, not what
    /// the HTTP status was.
    static func plainWords(_ kind: SyncFailureKind) -> String {
        switch kind {
        case .unreachable:
            "Couldn't reach the sync server. It syncs again when this device is "
                + "back on the home network and the Pi is on."
        case .loginRefused:
            "The sync server turned down this device's login. Check the device "
                + "name and password."
        case .databaseMissing:
            "The sync server has no database at that address. Check the server URL."
        case .serverError:
            "The sync server had a problem. It tries again next time."
        case .unexpected:
            "Sync stopped on something unexpected. It tries again next time."
        }
    }
}
