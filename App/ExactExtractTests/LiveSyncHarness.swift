import ExactExtractCore
import ExactExtractStore
import ExactExtractSync
import Foundation
import Testing

@testable import ExactExtract

/// A real CouchDB, reached from inside the app's own process.
///
/// Not part of the suite: it is off unless `EXACT_EXTRACT_LIVE_SYNC_URL` is
/// set, the same way `ScreenshotHarness` is gated. The test process is the
/// app, so its Info.plist's App Transport Security and local-network keys are
/// the ones in force, which is the point: this is how to check that the app
/// can reach a sync server at a private address over plain HTTP.
///
/// Set with `xcrun simctl spawn <udid> launchctl setenv`:
/// - `EXACT_EXTRACT_LIVE_SYNC_URL`: the database URL.
/// - `EXACT_EXTRACT_LIVE_SYNC_IPAD` / `…_IPHONE`: the two devices' passwords.
/// - `EXACT_EXTRACT_LIVE_SYNC_SEED=1`: file one shot as the iPhone and sync it,
///   so the app (as the iPad) has something to pull.
/// - `EXACT_EXTRACT_LIVE_SYNC_PAIR=1`: pair the app itself as the iPad, in the
///   real Keychain, so its next launch syncs. Undo with
///   `xcrun simctl keychain <udid> reset`.
private func liveSyncRequested() -> Bool {
    ProcessInfo.processInfo.environment["EXACT_EXTRACT_LIVE_SYNC_URL"] != nil
}

@Suite(
    "Live sync",
    .serialized,
    .enabled(if: liveSyncRequested(), "no live sync server given")
)
@MainActor
struct LiveSyncHarness {

    private let env = ProcessInfo.processInfo.environment

    private func credentials(_ login: String, _ key: String) throws -> SyncCredentials {
        let url = try #require(env["EXACT_EXTRACT_LIVE_SYNC_URL"].flatMap(URL.init(string:)))
        let password = try #require(env[key], "\(key) not set")
        return SyncCredentials(serverURL: url, login: login, password: password)
    }

    @Test("Reach the server, seed it, and pair the app")
    func run() async throws {
        let ipad = try credentials("device-ipad", "EXACT_EXTRACT_LIVE_SYNC_IPAD")

        // The ATS check: one plain GET of the database.
        let probe = SyncCoordinator.urlSessionTransport(ipad)
        do {
            let response = try await probe.send(SyncHTTPRequest(method: "GET", path: "/"))
            print("LIVESYNC probe: HTTP \(response.status)")
        } catch let error as URLError {
            print("LIVESYNC probe: URLError \(error.code.rawValue) \(error.localizedDescription)")
            throw error
        }

        if env["EXACT_EXTRACT_LIVE_SYNC_SEED"] != nil {
            let iphone = try credentials("device-iphone", "EXACT_EXTRACT_LIVE_SYNC_IPHONE")
            let store = try ShotStore(.memory)
            let start = Date().addingTimeInterval(-3_600)
            let trace = stride(from: 0.0, through: 30.0, by: 0.5).map { t in
                ShotSample(
                    time: t, pressure: t < 6 ? 3 : 9, flow: 2,
                    weight: max(0, (t - 6) * 1.5), brewTemperature: 93)
            }
            try await store.save(
                RecordedShot(
                    startedAt: start, endedAt: start.addingTimeInterval(30), flags: .litaLA,
                    note: "Pulled on the iPhone", dose: 18, samples: trace))
            let client = SyncClient(
                store: store, transport: SyncCoordinator.urlSessionTransport(iphone),
                serverID: iphone.serverID)
            let report = await client.sync()
            print("LIVESYNC seed: pushed \(report.pushed), failure \(report.failure ?? "none")")
            #expect(report.succeeded)
        }

        if env["EXACT_EXTRACT_LIVE_SYNC_PAIR"] != nil {
            try KeychainSyncCredentialStore().save(ipad)
            print("LIVESYNC paired the app as device-ipad")
        }
    }
}
