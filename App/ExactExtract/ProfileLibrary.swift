import ExactExtractCore
import ExactExtractStore
import Foundation
import Observation

/// The saved profiles, and which one Start runs.
///
/// A profile is the whole recipe for a cup: the curve, the coffee it was
/// dialled in for, the dose and the grind. Exactly one can be **armed**. That is
/// the answer to "what will Start run?", which before this lived in a view's
/// `@State` and was reset by every reinstall. The armed id persists; the
/// profiles themselves live in the shot store beside the beans they name.
@MainActor
@Observable
final class ProfileLibrary {

    private(set) var profiles: [ProfileRecord] = []
    private(set) var beans: [BeanRecord] = []
    /// A save or load that failed, for the library screen to show.
    private(set) var lastError: String?

    /// The profile Start runs, by id. Persisted.
    private(set) var armedID: Int64? {
        didSet {
            if let armedID { defaults.set(armedID, forKey: Self.armedKey) }
            else { defaults.removeObject(forKey: Self.armedKey) }
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var store: ShotStore?
    private static let armedKey = "armedProfileID"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.object(forKey: Self.armedKey) as? Int64
            ?? (defaults.object(forKey: Self.armedKey) as? Int).map(Int64.init)
        armedID = saved
    }

    /// Point at the store (it opens after the view appears) and load.
    func attach(_ store: ShotStore?) async {
        self.store = store
        await reload()
    }

    func reload() async {
        guard let store else { return }
        do {
            profiles = try await store.profiles()
            beans = try await store.beans()
            // An armed profile that no longer exists arms nothing rather than
            // pointing Start at a ghost.
            if let armedID, !profiles.contains(where: { $0.id == armedID }) { self.armedID = nil }
            lastError = nil
        } catch {
            lastError = String(describing: error)
        }
    }

    var armed: ProfileRecord? { profiles.first { $0.id == armedID && armedID != nil } }

    /// Grind, dose and yield changed on the Select screen's tiles and not saved
    ///. They hold while this profile stays armed, so a correction made
    /// for the second drink is still there when it is pulled, and go on Save,
    /// Revert, or arming another profile.
    var overrides = RecipeOverrides()

    /// Weight or volume for a replayed free run, picked on the Yield tile
    ///; `nil` is the default, ``ReplayTarget``. Goes on arming
    /// another profile.
    var replayByWeight: Bool?

    /// Why the machine could not end a weight shot now, or `nil` when it can
    ///. Wired by the dashboard to the model's scale state. Until
    /// then it says unknown, so a replay defaults to volume, which always ends.
    @ObservationIgnored var weightShotRefusal: () -> StartShotGate.Refusal? = { .bookooLinkUnknown }

    /// The armed profile as the next shot will run it: its saved values, a
    /// replay's target resolved, and the tile edits on top. What Start uploads
    /// and files the shot under.
    var armedForNextShot: ProfileRecord? {
        guard var profile = armed else { return nil }
        ReplayTarget.resolve(&profile, pick: replayByWeight, refusal: weightShotRefusal())
        overrides.apply(to: &profile)
        return profile
    }

    func arm(_ profile: ProfileRecord) {
        if profile.id != armedID {
            overrides = RecipeOverrides()
            replayByWeight = nil
        }
        armedID = profile.id
    }

    /// Write the tile edits into the armed profile. They stop being overrides.
    @discardableResult
    func saveOverrides() async -> ProfileRecord? {
        guard let next = armedForNextShot, !overrides.isEmpty else { return armed }
        guard let saved = await save(next) else { return nil }
        overrides = RecipeOverrides()
        arm(saved)
        return saved
    }

    func bean(for profile: ProfileRecord) -> BeanRecord? {
        guard let id = profile.beanID else { return nil }
        return beans.first { $0.id == id }
    }

    /// Save a new or edited profile, and return it as stored, or `nil` on failure.
    @discardableResult
    func save(_ profile: ProfileRecord) async -> ProfileRecord? {
        guard let store else {
            lastError = "The shot store is not open, so profiles cannot be saved."
            return nil
        }
        do {
            let id = try await store.save(profile)
            await reload()
            return profiles.first { $0.id == id }
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    func delete(_ profile: ProfileRecord) async {
        guard let store, let id = profile.id else { return }
        do {
            try await store.deleteProfile(id: id)
            if armedID == id { armedID = nil }
            await reload()
        } catch {
            lastError = String(describing: error)
        }
    }

    /// Save a copy and return it, so the caller can open it for editing.
    func duplicate(_ profile: ProfileRecord) async -> ProfileRecord? {
        await save(profile.duplicate())
    }

    /// Save a copy of `profile` for another coffee, under `name`, and arm it:
    /// a new bag usually means the next shot uses it (owner). The
    /// original, and the shots filed under it, are untouched.
    func clone(_ profile: ProfileRecord, beanID: Int64?, name: String) async -> ProfileRecord? {
        var copy = profile.duplicate()
        copy.beanID = beanID
        copy.name = name
        guard let saved = await save(copy) else { return nil }
        arm(saved)
        return saved
    }

    /// Add a coffee where it is being chosen, and return its id.
    func addBean(_ bean: BeanRecord) async -> Int64? {
        guard let store else {
            lastError = "The shot store is not open, so coffees cannot be saved."
            return nil
        }
        do {
            let id = try await store.save(bean)
            await reload()
            return id
        } catch {
            lastError = String(describing: error)
            return nil
        }
    }

    /// The store, for the coffee editor's photo handling.
    var shotStore: ShotStore? { store }

    /// Start ran this profile.
    func markUsed(_ id: Int64) async {
        try? await store?.markProfileUsed(id: id)
        await reload()
    }

    /// The library as the screen shows it: one section per coffee, the coffee
    /// most recently used first, and profiles with no coffee last.
    var sections: [ProfileSection] {
        var order: [Int64?] = []
        var grouped: [Int64?: [ProfileRecord]] = [:]
        for profile in profiles {  // already most-recently-used first
            let key = profile.beanID.flatMap { id in beans.contains { $0.id == id } ? id : nil }
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(profile)
        }
        let beansFirst = order.filter { $0 != nil } + order.filter { $0 == nil }
        return beansFirst.map { key in
            ProfileSection(
                bean: key.flatMap { id in beans.first { $0.id == id } },
                profiles: grouped[key] ?? [])
        }
    }
}

/// Tile edits to the armed profile that are not saved to it. `nil`
/// means the profile's own value.
struct RecipeOverrides: Equatable {
    /// Burr gap, µm.
    var grind: Int?
    /// Milo speed, rpm. Sent with the gap by Set on Milo.
    var rpm: Int?
    /// Dry dose, g.
    var dose: Double?
    /// The stop target in the profile's own unit: grams for a weight profile,
    /// millilitres for a volume one. It is what Start uploads, so the machine
    /// stops there.
    var yield: Int?
    /// Which target ``yield`` was set on, when it matters: a replayed free run
    /// can change target under it, and grams are not millilitres.
    /// `nil` applies it to whichever target the shot has.
    var yieldByWeight: Bool?

    var isEmpty: Bool { grind == nil && rpm == nil && dose == nil && yield == nil }

    /// The yield a tile may set: the editor's bounds. Never zero, because a
    /// zero target ends the shot almost at once.
    static func yieldRange(byWeight: Bool) -> ClosedRange<Int> {
        1...(byWeight ? CurveLimits.weight.upperBound : CurveLimits.water.upperBound)
    }

    func apply(to profile: inout ProfileRecord) {
        if let grind { profile.grind.value = Double(grind) }
        if let rpm { profile.grindRPM = rpm }
        if let dose { profile.dose = dose }
        if let yield, yieldByWeight.map({ $0 == profile.recipe.brewByWeight }) ?? true {
            let clamped = min(
                max(yield, Self.yieldRange(byWeight: profile.recipe.brewByWeight).lowerBound),
                Self.yieldRange(byWeight: profile.recipe.brewByWeight).upperBound)
            if profile.recipe.brewByWeight {
                profile.recipe.weight = clamped
            } else {
                profile.recipe.water = clamped
            }
        }
    }
}

/// One coffee's profiles, as the library lists them.
struct ProfileSection: Identifiable {
    let bean: BeanRecord?
    let profiles: [ProfileRecord]
    var id: Int64 { bean?.id ?? -1 }
}

extension ProfileRecord {

    /// "18 g → 36 g · 1:2.0", or "18 g → 40 ml", or just the target.
    var doseAndYield: String {
        let yield: String
        switch target {
        case .weight(let grams): yield = "\(grams) g"
        case .volume(let millilitres): yield = "\(millilitres) ml"
        }
        guard let dose else { return yield + (target.isWeight ? " by weight" : " by volume") }
        let arrow = String(format: "%g g → ", dose) + yield
        guard let ratio else { return arrow }
        return arrow + String(format: " · 1:%.1f", ratio)
    }

    /// "180 µm · preset A · 800 rpm", or nil when nothing was written down.
    var grindSummary: String? {
        let parts = [
            grind.value.map { String(format: "%g", $0) + " µm" },
            grind.label.flatMap { $0.isEmpty ? nil : $0 },
            grindRPM.map { "\($0) rpm" },
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension ProfileRecord.Target {
    var isWeight: Bool { if case .weight = self { true } else { false } }
}

extension BeanRecord {

    /// "9 days off roast", or nil without a roast date.
    func roastAge(now: Date = Date()) -> String? {
        guard let roastedOn else { return nil }
        let days = Calendar.current.dateComponents(
            [.day], from: Calendar.current.startOfDay(for: roastedOn),
            to: Calendar.current.startOfDay(for: now)
        ).day ?? 0
        switch days {
        case ..<0: return "roast date is in the future"
        case 0: return "roasted today"
        case 1: return "1 day off roast"
        default: return "\(days) days off roast"
        }
    }
}
