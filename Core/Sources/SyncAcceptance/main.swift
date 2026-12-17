// acceptance: two simulated devices record offline, then both sync
// through a real CouchDB, and each ends up with every shot and bean, none
// duplicated, deletions honoured. The profile-sync work: profiles too, and when both edit
// one profile, exactly one copy keeps the older edit on both.
//
// Not a test target, so it stays out of the counted suites: it needs a
// server. `tools/sync_acceptance.sh` starts a throwaway `couchdb:3`, makes a
// database with one user per device, runs this, and removes the container.
//
// Environment: COUCH_DB_URL, DEVICE_A_PASSWORD, DEVICE_B_PASSWORD
// (users `device-a`, `device-b`).

import ExactExtractCore
import ExactExtractStore
import ExactExtractSync
import Foundation

let environment = ProcessInfo.processInfo.environment
guard let dbURL = environment["COUCH_DB_URL"].flatMap(URL.init(string:)),
    let passwordA = environment["DEVICE_A_PASSWORD"],
    let passwordB = environment["DEVICE_B_PASSWORD"]
else {
    print("set COUCH_DB_URL, DEVICE_A_PASSWORD and DEVICE_B_PASSWORD")
    exit(2)
}

var failures = 0
@MainActor func check(_ condition: Bool, _ message: String) {
    print("  \(condition ? "ok  " : "FAIL") \(message)")
    if !condition { failures += 1 }
}

let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("exact-extract-acceptance-\(UUID().uuidString)")
let t0 = Date(timeIntervalSince1970: 1_790_000_000)

func shot(_ offset: Double, beanID: Int64? = nil) -> RecordedShot {
    let start = t0.addingTimeInterval(offset)
    return RecordedShot(
        startedAt: start, endedAt: start.addingTimeInterval(30), flags: .litaLA, beanID: beanID,
        dose: 18.2, grind: GrindSetting(value: 12.5, label: "12½"),
        rating: ShotRating(overall: 4, acidity: 2),
        samples: (0..<300).map {
            ShotSample(
                time: Double($0) * 0.1, pressure: 9.07, flow: 2.31, weight: Double($0) * 0.12,
                brewTemperature: 93, registers: (0..<22).map(UInt16.init))
        },
        segments: [ShotSegment(startedAt: start, endedAt: start.addingTimeInterval(30))])
}

@MainActor struct Device {
    let name: String
    let store: ShotStore
    let client: SyncClient
    let offline: SyncClient

    init(_ name: String, password: String, dbURL: URL) throws {
        self.name = name
        store = try ShotStore(.file(directory.appendingPathComponent("\(name).sqlite")))
        // Page size 2 so `_changes` and the change log page several times.
        client = SyncClient(
            store: store,
            transport: URLSessionSyncTransport(
                databaseURL: dbURL, username: name, password: password),
            serverID: dbURL.absoluteString, pageSize: 2)
        // Nothing listens on port 9; this is the Pi being down.
        offline = SyncClient(
            store: store,
            transport: URLSessionSyncTransport(
                databaseURL: URL(string: "http://127.0.0.1:9/shots")!, username: name,
                password: password, timeout: 3),
            serverID: "offline")
    }

    func sync() async {
        let report = await client.sync()
        print(
            "  \(name): pulled \(report.pulled) (+\(report.pulledDeletions) deletes), "
                + "pushed \(report.pushed) (+\(report.pushedDeletions) deletes), "
                + "kept local \(report.keptLocal), lost to server \(report.lostToServer), "
                + "copies \(report.copiesKept)"
                + (report.failure.map { ", FAILED: \($0)" } ?? ""))
        if report.failure != nil { failures += 1 }
    }

    func shotUUIDs() async throws -> [UUID] {
        var uuids: [UUID] = []
        for summary in try await store.summaries(limit: 1000) {
            if let uuid = try await store.uuid(of: .shot, id: summary.id) { uuids.append(uuid) }
        }
        return uuids
    }
}

do {
    let a = try Device("device-a", password: passwordA, dbURL: dbURL)
    let b = try Device("device-b", password: passwordB, dbURL: dbURL)
    defer { try? FileManager.default.removeItem(at: directory) }

    print("== 1. both record offline")
    let kenya = try await a.store.save(BeanRecord(name: "Kenya", createdAt: t0))
    // About the size the app stores: JPEG at 1400 px (BeanPhoto.swift).
    let photo: [UInt8] = (0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
    try await a.store.setBeanPhoto(
        photo: photo, thumbnail: [1, 2, 3], for: kenya)
    var aShots: [Int64] = []
    for i in 0..<3 { aShots.append(try await a.store.save(shot(Double(i) * 60, beanID: kenya))) }
    var bShots: [Int64] = []
    for i in 0..<3 { bShots.append(try await b.store.save(shot(1000 + Double(i) * 60))) }
    // A shot deleted before it ever reached the server.
    try await b.store.delete(id: bShots.removeLast())
    let offlineA = await a.offline.sync()
    let offlineB = await b.offline.sync()
    check(offlineA.failure != nil && offlineB.failure != nil, "a down server fails the sync quietly")
    let countA = try await a.store.shotCount()
    let countB = try await b.store.shotCount()
    check(countA == 3 && countB == 2, "recording carried on")

    print("== 2. both sync")
    await a.sync()
    await b.sync()
    await a.sync()
    for device in [a, b] {
        let uuids = try await device.shotUUIDs()
        check(uuids.count == 5, "\(device.name) has all 5 shots (has \(uuids.count))")
        check(Set(uuids).count == uuids.count, "\(device.name) has no duplicates")
        check(try await device.store.beanCount() == 1, "\(device.name) has the one bean")
    }
    let beanUUID = try await a.store.uuid(of: .bean, id: kenya)!
    let bBeanID = try await b.store.beans().first { _ in true }?.id
    let bPhoto = try await b.store.beanPhoto(id: bBeanID ?? -1)
    check(bPhoto == photo, "a 600 KB photo arrived byte for byte")
    let aShotUUID = try await a.store.uuid(of: .shot, id: aShots[0])!
    var bCopy: Int64?
    for summary in try await b.store.summaries(limit: 1000)
    where try await b.store.uuid(of: .shot, id: summary.id) == aShotUUID {
        bCopy = summary.id
    }
    let copied = try await b.store.shot(id: bCopy ?? -1)
    check(copied?.samples.count == 300, "a shot arrives with all 300 samples")
    var original = try await a.store.shot(id: aShots[0])
    var comparable = copied
    for index in [0, 1] {
        var value = index == 0 ? original : comparable
        value?.id = nil
        value?.beanID = nil
        if index == 0 { original = value } else { comparable = value }
    }
    check(comparable == original, "and equals A's, field for field, apart from local ids")
    // A client with no cursors re-reads everything: if CouchDB had rewritten
    // a stamp or a number, it would see a difference and push or pull.
    let fresh = SyncClient(
        store: a.store,
        transport: URLSessionSyncTransport(databaseURL: dbURL, username: "device-a", password: passwordA),
        serverID: "fresh", pageSize: 2)
    let reread = await fresh.sync()
    check(
        reread.failure == nil && reread.pushed == 0 && reread.pulled == 0 && reread.lostToServer == 0,
        "stamps survive the server: a cursorless re-sync moves nothing "
            + "(pushed \(reread.pushed), pulled \(reread.pulled), lost \(reread.lostToServer))")
    check(
        try await b.store.beanUUID(forShot: bCopy ?? -1) == beanUUID && copied?.beanID == bBeanID,
        "and names the coffee by B's own row")

    print("== 3. A deletes a shot, B edits one, both sync")
    try await a.store.delete(id: aShots[1])
    try await b.store.setNote("edited on B", for: bCopy!)
    await a.sync()
    await b.sync()
    await a.sync()
    let deleted = try await a.store.uuid(of: .shot, id: aShots[1])
    check(deleted == nil, "gone on A")
    for device in [a, b] {
        check(try await device.store.shotCount() == 4, "\(device.name) has 4 shots")
    }
    check(try await a.store.shot(id: aShots[0])?.note == "edited on B", "B's note reached A")

    print("== 4. B deletes all; both sync")
    try await b.store.deleteAll()
    await b.sync()
    await a.sync()
    for device in [a, b] {
        check(try await device.store.shotCount() == 0, "\(device.name) has no shots")
        check(try await device.store.beanCount() == 1, "\(device.name) kept the bean library")
    }

    print("== 5. nothing left to move")
    let quietA = await a.client.sync()
    let quietB = await b.client.sync()
    check(
        quietA.pushed + quietA.pulled + quietA.pushedDeletions + quietA.pulledDeletions == 0
            && quietB.pushed + quietB.pulled + quietB.pushedDeletions + quietB.pulledDeletions == 0,
        "a second sync moves nothing (no echo)")

    print("== 6. profiles travel, and a shot keeps its profile")
    let morningID = try await a.store.save(
        ProfileRecord(
            recipe: SlotRecipe(
                name: "Morning", brewByWeight: true, weight: 36,
                stages: [BrewStage(time: 25, bar: 9, priority: .pressure)]),
            beanID: kenya, dose: 18, createdAt: t0))
    var brewed = shot(5000, beanID: kenya)
    brewed.profileID = morningID
    let brewedID = try await a.store.save(brewed)
    try await a.store.markProfileUsed(id: morningID)
    await a.sync()
    await b.sync()
    let morningUUID = try await a.store.uuid(of: .profile, id: morningID)!
    let bMorning = try await b.store.profiles().first
    check(
        try await b.store.uuid(of: .profile, id: bMorning?.id ?? -1) == morningUUID
            && bMorning?.beanID == bBeanID,
        "B has A's profile, naming B's own coffee row")
    let brewedUUID = try await a.store.uuid(of: .shot, id: brewedID)!
    var bBrewed: Int64?
    for summary in try await b.store.summaries(limit: 1000)
    where try await b.store.uuid(of: .shot, id: summary.id) == brewedUUID {
        bBrewed = summary.id
    }
    check(
        try await b.store.shot(id: bBrewed ?? -1)?.profileID == bMorning?.id,
        "and the shot pulled with it names B's row for it")
    try await b.store.markProfileUsed(id: bMorning?.id ?? -1)
    let used = await b.client.sync()
    check(used.pushed == 0, "brewing with it on B is not an edit (pushed \(used.pushed))")

    print("== 7. both edit the profile before syncing")
    var aEdit = try await a.store.profile(id: morningID)!
    aEdit.notes = "older edit, from A"
    try await a.store.save(aEdit)
    try await Task.sleep(for: .milliseconds(50))
    var bEdit = try await b.store.profile(id: bMorning?.id ?? -1)!
    bEdit.notes = "newer edit, from B"
    try await b.store.save(bEdit)
    let clash = [await a.client.sync(), await b.client.sync(), await a.client.sync()]
    check(clash.allSatisfy { $0.failure == nil }, "all three syncs ran")
    let copies = clash.map(\.copiesKept).reduce(0, +)
    check(copies == 1, "exactly one copy was made (\(copies))")
    func library(_ device: Device) async throws -> [String] {
        try await device.store.profiles().map { "\($0.name) / \($0.notes)" }.sorted()
    }
    let libraryA = try await library(a)
    let libraryB = try await library(b)
    print("  A: \(libraryA)")
    print("  B: \(libraryB)")
    check(
        libraryA == ["Morning (older edit) / older edit, from A", "Morning / newer edit, from B"],
        "the newer edit keeps the profile, the older is the copy")
    check(libraryA == libraryB, "both devices are identical")
    let settledA = await a.client.sync()
    let settledB = await b.client.sync()
    check(
        [settledA, settledB].allSatisfy { $0.pushed + $0.pulled + $0.copiesKept == 0 },
        "and a further sync moves nothing")

    print("== 8. A deletes the copy while B edits it: the edit stays")
    let copyOnA = try await a.store.profiles().first { $0.name.hasSuffix(ShotStore.olderEditSuffix) }!
    let copyOnB = try await b.store.profiles().first { $0.name.hasSuffix(ShotStore.olderEditSuffix) }!
    try await a.store.deleteProfile(id: copyOnA.id!)
    var kept = copyOnB
    kept.notes = "edited on B while A deleted it"
    try await b.store.save(kept)
    await a.sync()
    await b.sync()
    await a.sync()
    let keptA = try await library(a)
    check(keptA.contains("Morning (older edit) / edited on B while A deleted it"), "A has B's edit back")
    check(keptA == (try await library(b)), "both devices are identical")
} catch {
    print("ERROR \(error)")
    failures += 1
}

print(failures == 0 ? "ACCEPTANCE PASSED" : "ACCEPTANCE FAILED (\(failures))")
exit(failures == 0 ? 0 : 1)
