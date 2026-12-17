import ExactExtractCore
import Foundation

/// A saved way of pulling a shot: the curve, and everything around it that
/// decides how the cup turns out.
///
/// The machine only knows the curve. The rest is what the owner has to get
/// right *before* holding Start, and what they want written on the shot
/// afterwards: which coffee, how much of it, and where the grinder was.
///
/// ### One source of truth for the target
///
/// Stop-at-weight vs stop-at-volume, and the number, live in ``recipe``
/// (`brewByWeight`, `weight`, `water`) because that is what the machine is
/// sent. This type derives ``target`` and ``ratio`` from it rather than keeping
/// a second copy that could disagree with what Start uploads.
public struct ProfileRecord: Sendable, Equatable, Identifiable {

    /// `nil` until saved.
    public var id: Int64?

    /// The curve Start uploads to slot 1. Its `name` is the profile's name.
    public var recipe: SlotRecipe

    /// The coffee this profile was dialled in for. `nil` is allowed: a profile
    /// can be a general starting point, not tied to one bag.
    public var beanID: Int64?

    /// Dry dose in grams.
    public var dose: Double?

    /// The Milo's **Linked** value for this profile: the burr gap in µm it
    /// grinds at when the machine drives it (`MILO-FIELD0-BURR-SPACING`). Its own
    /// value per profile, not a pointer to one of the grinder's few presets
    /// (owner, 2026-09-27). `label` is unused by profiles; shots still carry one.
    public var grind: GrindSetting

    /// The Linked speed, in rpm. Set on Milo sends it with the gap, as FF55
    /// `0x20` through the machine.
    public var grindRPM: Int?

    /// The Milo's burr range, µm (docs/11).
    public static let miloGrindRange: ClosedRange<Double> = 0...600
    /// The vendor app raises any lower speed to this.
    public static let miloMinimumRPM = 200

    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date
    /// When Start last ran it. Orders the library: the profile you pulled this
    /// morning is the one you want at the top tomorrow.
    public var lastUsedAt: Date?

    /// The free run this profile was saved from, or `nil` for one
    /// authored in the editor. Its setpoints are what the stages were fitted to.
    public var freeRun: FreeRunTrace?

    /// Whether either target may end a replay: a profile saved from a free run
    /// with a weight in the cup as well as its pumped volume (owner,
    /// 2026-10-03). An editor profile keeps the inactive target's old value,
    /// which nobody measured, so it never offers the other.
    public var offersBothTargets: Bool {
        freeRun != nil && recipe.water > 0 && recipe.weight > 0
    }

    public init(
        id: Int64? = nil,
        recipe: SlotRecipe,
        beanID: Int64? = nil,
        dose: Double? = nil,
        grind: GrindSetting = GrindSetting(),
        grindRPM: Int? = nil,
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        lastUsedAt: Date? = nil,
        freeRun: FreeRunTrace? = nil
    ) {
        self.id = id
        self.recipe = recipe
        self.beanID = beanID
        self.dose = dose
        self.grind = grind
        self.grindRPM = grindRPM
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.lastUsedAt = lastUsedAt
        self.freeRun = freeRun
    }

    public var name: String {
        get { recipe.name }
        set { recipe.name = newValue }
    }

    /// What ends the shot, as the recipe will send it.
    public enum Target: Sendable, Equatable {
        case weight(grams: Int)
        case volume(millilitres: Int)
    }

    public var target: Target {
        recipe.brewByWeight ? .weight(grams: recipe.weight) : .volume(millilitres: recipe.water)
    }

    /// Yield over dose, for a weight target with a dose. A volume target has no
    /// ratio: pumped water is not what lands in the cup.
    public var ratio: Double? {
        guard case .weight(let grams) = target, let dose, dose > 0 else { return nil }
        return Double(grams) / dose
    }

    /// A copy for "Duplicate": unsaved, renamed, never used.
    public func duplicate(now: Date = Date()) -> ProfileRecord {
        var copy = self
        copy.id = nil
        copy.name = name.isEmpty ? "Copy" : "\(name) copy"
        copy.createdAt = now
        copy.updatedAt = now
        copy.lastUsedAt = nil
        return copy
    }
}
