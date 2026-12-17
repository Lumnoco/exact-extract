import ExactExtractCore
import ExactExtractStore
import Foundation
import Observation

/// Owns the on-device shot archive, extracted from ``DashboardModel``
///.
///
/// The model builds each ``RecordedShot`` from its own state — the recorder's
/// samples, the flags they were decoded with, the segment boundaries — because
/// that is model state; this type owns the *storage* of it: the open store, the
/// error if it could not be opened, and the running saved count the tests watch.
///
/// Failure degrades rather than throws: a dashboard that refuses to show live
/// readings because a database file is unwritable would be the wrong trade, so a
/// store that will not open leaves ``store`` nil and records ``storeError``, and
/// a save that fails records the error without taking the live dashboard down.
@MainActor
@Observable
final class ShotStoreCoordinator {

    /// Where the archive lives. `nil` means the real on-device file.
    ///
    /// Injected so tests get their own. The app target has one
    /// archive and every test that called `start()` used to open **that same
    /// file**, so a suite's rows outlived it and the next suite counted them.
    /// It survived only because the assertions were relative ("one more row
    /// than before") rather than absolute — which is a property of the
    /// assertions, not of the isolation, and the first absolute assertion
    /// anyone wrote would have failed for reasons nowhere near itself.
    ///
    /// The same shape as the test UserDefaults fix, and the same lesson: ``isolatedModel()`` is
    /// the one place a test gets a model, so isolating a store there isolates
    /// it everywhere. ⚠️ the test UserDefaults fix's trap was choosing *one* store and leaving
    /// the others shared — this is the store that was still shared.
    private let location: ShotStore.Location?

    init(location: ShotStore.Location? = nil) {
        self.location = location
    }

    private(set) var store: ShotStore?
    private(set) var storeError: String?
    private(set) var savedShotCount = 0

    /// Whether the store opened. The model checks this before nulling its
    /// shot-start marker, so a save with no store behind it does not consume the
    /// marker that stops the same extraction being filed twice.
    var isOpen: Bool { store != nil }

    func open() async {
        do {
            store = try ShotStore(location ?? .file(try ShotStore.defaultURL()))
        } catch {
            store = nil
            storeError = String(describing: error)
        }
    }

    /// What each Start knew about its shot: the profile it ran, and that
    /// profile's coffee, dose and grind, oldest first. Each is applied
    /// to the shot that began within ``ShotAnnotation/window`` after its Start,
    /// and used once. A shot started at the machine's own button later on is
    /// not labelled with a profile it never ran, and the previous run is not
    /// either.
    ///
    /// A list, not one slot: a finished shot stays on screen unfiled until the
    /// next Start opens the next one, so the next Start's label arrives before
    /// the previous shot has spent its own. One slot let the second Start
    /// overwrite it, and the first shot of every back-to-back pair was filed
    /// with no coffee.
    private(set) var pendingAnnotations: [ShotAnnotation] = []

    /// Start went out: the shot it begins is filed under `annotation`.
    func expectShot(_ annotation: ShotAnnotation) {
        pendingAnnotations.append(annotation)
    }

    func save(_ shot: RecordedShot) async {
        guard let store else { return }
        var shot = shot
        // Shots are filed in the order they began, so a label from a Start
        // before this shot began that this shot does not claim has no shot left
        // to claim it. Of those that do claim it, the latest Start is the one
        // that began it.
        if let claimed = pendingAnnotations.lastIndex(where: { $0.claims(shot) }) {
            pendingAnnotations[claimed].apply(to: &shot)
            pendingAnnotations.removeSubrange(...claimed)
        } else {
            pendingAnnotations.removeAll { $0.startedAt < shot.startedAt }
        }
        do {
            try await store.save(shot)
            savedShotCount = (try? await store.shotCount()) ?? savedShotCount
        } catch {
            // A failed save must not take the live dashboard down with it.
            storeError = String(describing: error)
        }
    }
}

/// The profile context of a shot Start began.
struct ShotAnnotation: Equatable {
    /// `nil` when the curve on Start was edited away from the saved profile:
    /// the coffee, dose and grind still describe the shot, the profile does not.
    var profileID: Int64?
    var beanID: Int64?
    var dose: Double?
    var grind: GrindSetting
    var startedAt: Date

    /// The recipe Start sent, after the Select-tile overrides and the replay
    /// target were applied. Present even with no profile armed, so
    /// the shot that ran an unsaved curve still records what it ran.
    var curve: SlotRecipe?

    /// How late after Start the recorded shot may begin and still be this one.
    /// Start returns on the press echo, and the first report that shows the
    /// shot running is a poll or two later.
    static let window: TimeInterval = 60

    /// How far before Start the shot may appear to begin and still be this one.
    /// Its start is when we first saw it running, after the press, but a Start
    /// with no profile stamps its annotation once the press echo is back.
    static let lead: TimeInterval = 2

    /// Whether `shot` is the one Start began. The run still on screen at Start
    /// began before it, and is filed after it when the next one opens.
    func claims(_ shot: RecordedShot) -> Bool {
        let delay = shot.startedAt.timeIntervalSince(startedAt)
        return delay >= -Self.lead && delay <= Self.window
    }

    init(profile: ProfileRecord, curveIsTheSaved: Bool, at startedAt: Date = Date()) {
        profileID = curveIsTheSaved ? profile.id : nil
        beanID = profile.beanID
        dose = profile.dose
        grind = profile.grind
        self.startedAt = startedAt
    }

    /// Start with no profile armed: nothing to file but the curve.
    init(at startedAt: Date = Date()) {
        profileID = nil
        beanID = nil
        dose = nil
        grind = GrindSetting()
        self.startedAt = startedAt
    }

    /// Fills what the shot does not already say. A shot that somehow arrives
    /// annotated keeps its own values.
    func apply(to shot: inout RecordedShot) {
        guard claims(shot) else { return }
        shot.profileID = shot.profileID ?? profileID
        shot.curveAsRun = shot.curveAsRun ?? curve
        shot.beanID = shot.beanID ?? beanID
        shot.dose = shot.dose ?? dose
        if shot.grind.isEmpty { shot.grind = grind }
    }
}
