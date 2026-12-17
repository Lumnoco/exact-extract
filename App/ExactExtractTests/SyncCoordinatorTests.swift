import ExactExtractStore
import ExactExtractSync
import Foundation
import Testing

@testable import ExactExtract

/// The app's side of sync: when it runs, that it never runs
/// unpaired, and what it tells the owner. The client's own logic is tested in
/// `Core/Tests/ExactExtractSyncTests`.
@Suite("Sync coordinator")
@MainActor
struct SyncCoordinatorTests {

    private func coordinator(
        _ server: any SyncTransport, paired: Bool = true, store: ShotStore? = nil
    ) async throws -> SyncCoordinator {
        let sync = SyncCoordinator(
            credentials: InMemorySyncCredentialStore(paired ? .test : nil),
            makeTransport: { _ in server })
        await sync.attach(try store ?? ShotStore(.memory))
        return sync
    }

    private func settle(_ sync: SyncCoordinator) async {
        while let running = sync.running { await running.value }
    }

    @Test("Unpaired, a launch sends nothing at all")
    func unpairedLaunchIsSilent() async throws {
        let server = RecordingSyncServer()
        let model = isolatedModel(syncTransport: { _ in server })
        await model.start()
        #expect(!model.sync.isPaired)
        #expect(model.sync.running == nil)
        #expect(await server.requests.isEmpty)
        await model.stop()
    }

    @Test("Paired, a launch syncs without being awaited")
    func pairedLaunchSyncs() async throws {
        let server = RecordingSyncServer()
        let model = isolatedModel(
            syncCredentials: InMemorySyncCredentialStore(.test), syncTransport: { _ in server })
        await model.start()
        await settle(model.sync)
        #expect(await server.pulls == 1)
        #expect(model.sync.lastSyncedAt != nil)
        #expect(model.sync.lastProblem == nil)
        await model.stop()
    }

    @Test("A sync that works records when, and clears the last problem")
    func success() async throws {
        let server = RecordingSyncServer()
        let sync = try await coordinator(server)
        await server.setStatus(401)
        sync.requestSync()
        await settle(sync)
        #expect(sync.lastProblem != nil)

        await server.setStatus(200)
        sync.requestSync()
        await settle(sync)
        #expect(sync.lastProblem == nil)
        #expect(sync.lastSyncedAt != nil)
        #expect(!sync.isSyncing)
    }

    @Test("No Pi is a status line, not an error")
    func offline() async throws {
        let sync = try await coordinator(OfflineSyncTransport())
        sync.requestSync()
        await settle(sync)
        #expect(sync.lastProblem == SyncCoordinator.plainWords(.unreachable))
        #expect(sync.lastSyncedAt == nil)
        #expect(!sync.isSyncing)
    }

    @Test(
        "Each failure reads in plain words, with no status codes or issue numbers",
        arguments: [
            (401, SyncFailureKind.loginRefused), (404, .databaseMissing), (500, .serverError),
        ])
    func plainWords(status: Int, kind: SyncFailureKind) async throws {
        let server = RecordingSyncServer()
        await server.setStatus(status)
        let sync = try await coordinator(server)
        sync.requestSync()
        await settle(sync)
        let problem = try #require(sync.lastProblem)
        #expect(problem == SyncCoordinator.plainWords(kind))
        #expect(!problem.contains("HTTP"))
        #expect(!problem.contains(String(status)))
        #expect(!problem.contains("KEV"))
    }

    @Test("A request during a sync runs one more sync after it, not one per request")
    func requestDuringSyncRunsAgain() async throws {
        let server = RecordingSyncServer()
        let sync = try await coordinator(server)
        await server.hold()
        sync.requestSync()
        try await waitFor { await server.requests.count > 0 }
        // A shot filed, a delete, a foreground: all while the first is out.
        sync.requestSync()
        sync.requestSync()
        sync.requestSync()
        await server.release()
        await settle(sync)
        #expect(await server.pulls == 2)
    }

    @Test("Pairing saves to the credential store and syncs; forgetting stops it")
    func pairAndUnpair() async throws {
        let server = RecordingSyncServer()
        let keychain = InMemorySyncCredentialStore()
        let sync = SyncCoordinator(credentials: keychain, makeTransport: { _ in server })
        await sync.attach(try ShotStore(.memory))

        sync.requestSync()
        #expect(sync.running == nil, "nothing runs before pairing")

        try sync.pair(.test)
        #expect(keychain.credentials == .test)
        await settle(sync)
        #expect(await server.pulls == 1)

        try sync.unpair()
        #expect(keychain.credentials == nil)
        #expect(sync.lastSyncedAt == nil)
        sync.requestSync()
        #expect(sync.running == nil)
    }

    @Test("Last synced survives a relaunch: it is read back from the store")
    func lastSyncedSurvivesRelaunch() async throws {
        let store = try ShotStore(.memory)
        let first = try await coordinator(RecordingSyncServer(), store: store)
        first.requestSync()
        await settle(first)
        let when = try #require(first.lastSyncedAt)

        let relaunched = try await coordinator(OfflineSyncTransport(), store: store)
        let read = try #require(relaunched.lastSyncedAt)
        #expect(abs(read.timeIntervalSince(when)) < 1)
    }

    @Test("A trailing slash names the same server, so the cursors do not start over")
    func serverIDIgnoresTrailingSlash() throws {
        var a = SyncCredentials.test
        var b = SyncCredentials.test
        a.serverURL = URL(string: "http://192.168.1.10:5984/exactextract")!
        b.serverURL = URL(string: "http://192.168.1.10:5984/exactextract/")!
        #expect(a.serverID == b.serverID)
    }

    @Test("Only an http or https address with a host can be saved")
    func serverURLParsing() {
        #expect(SyncCredentials.parseServerURL(" http://192.168.1.10:5984/exactextract ") != nil)
        #expect(SyncCredentials.parseServerURL("https://pi.tailnet.ts.net/exactextract") != nil)
        #expect(SyncCredentials.parseServerURL("192.168.1.10:5984/exactextract") == nil)
        #expect(SyncCredentials.parseServerURL("ftp://pi/exactextract") == nil)
        #expect(SyncCredentials.parseServerURL("") == nil)
    }

    @Test("The delete-all warning says it reaches every synced device")
    func deleteAllWarning() {
        let warning = HistoryView.deleteAllWarning
        #expect(warning.contains("every device that syncs"))
        #expect(warning.contains("can't be undone"))
        #expect(!warning.contains("KEV"))
    }

    @Test("Last synced reads as words")
    func lastSyncedText() {
        let now = Date()
        #expect(SyncSettingsSection.lastSyncedText(nil, now: now) == "Not yet")
        #expect(SyncSettingsSection.lastSyncedText(now.addingTimeInterval(-5), now: now) == "Just now")
    }
}

/// Poll an actor-held condition on the wall clock, for at most `limit`.
@MainActor
func waitFor(
    _ limit: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + limit
    while !(await condition()), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(await condition(), "condition never held", sourceLocation: sourceLocation)
}
