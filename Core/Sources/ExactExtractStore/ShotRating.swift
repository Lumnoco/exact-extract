import Foundation

/// How a shot turned out.
///
/// ### This is the label, and without it nothing is learnable
///
/// The store already records what the machine and the scale *did*. It records
/// nothing about whether the result was any good. Every model worth building on
/// top of this archive needs `(inputs, outcome)` pairs, and this is the outcome
/// half.
///
/// ### Why an overall score *and* four axes
///
/// ``overall`` is the scalar a preference loop optimises. On its own
/// it is a weak signal: it says a shot was a 3 but not which way to move, so
/// the search has to rediscover the direction by trial. The four axes carry
/// **direction**, which is what turns "tens of shots" into a realistic budget
/// instead of hundreds.
///
/// ### Why the axes are deviations, not amounts
///
/// Each axis is **how far off the target this shot was**, on −2...+2, where
/// **0 means "this was right"** — not "there was none of it". A shot with no
/// perceptible acidity scores −2, a searingly sour one +2, and a
/// correctly-bright one 0.
///
/// Absolute amounts would be the obvious alternative and are much worse here:
/// the ideal amount of acidity depends on the bean, so an absolute scale would
/// need a per-bean target learned before the ratings meant anything. A
/// deviation scale is already relative to whatever the taster wanted, which
/// makes 0 the optimum on every axis for every coffee — an objective a loop can
/// actually minimise.
public struct ShotRating: Sendable, Equatable, Hashable, Codable {

    /// Valid range for ``overall``.
    public static let overallRange = 1...5

    /// Valid range for every deviation axis. Symmetric, with 0 as the optimum.
    public static let axisRange = -2...2

    /// Overall, 1 (undrinkable) to 5 (as good as this bean has been).
    ///
    /// `nil` when unrated, which is the normal state for most shots.
    public var overall: Int?

    /// Sour ↔ flat. Negative is flat and lifeless, positive is sour.
    public var acidity: Int?

    /// Negative is thin and hollow, positive is harsh and bitter.
    public var bitterness: Int?

    /// Negative is lacking sweetness, positive is cloying.
    public var sweetness: Int?

    /// Negative is watery, positive is heavy or muddy.
    public var body: Int?

    /// True when nothing has been recorded at all.
    ///
    /// The store treats this exactly like an empty note: it is stored as a row
    /// of nulls rather than being an error, because an unrated shot is normal
    /// and a log that refused to save one would be useless.
    public var isEmpty: Bool {
        overall == nil && acidity == nil && bitterness == nil
            && sweetness == nil && body == nil
    }

    /// True when an overall score is present but no axis is.
    ///
    /// Worth distinguishing: this is a shot a preference loop can score but
    /// cannot take a gradient from.
    public var isScalarOnly: Bool {
        overall != nil && acidity == nil && bitterness == nil
            && sweetness == nil && body == nil
    }

    /// Values are **clamped**, not rejected.
    ///
    /// These come from pickers and sliders, where an out-of-range value is a
    /// caller's arithmetic slip rather than a fact worth preserving — and a
    /// throwing initializer for a taste note would be hostile. Clamping is the
    /// documented behaviour and is tested, so a caller relying on it is relying
    /// on something real.
    public init(
        overall: Int? = nil,
        acidity: Int? = nil,
        bitterness: Int? = nil,
        sweetness: Int? = nil,
        body: Int? = nil
    ) {
        self.overall = overall.map { $0.clamped(to: Self.overallRange) }
        self.acidity = acidity.map { $0.clamped(to: Self.axisRange) }
        self.bitterness = bitterness.map { $0.clamped(to: Self.axisRange) }
        self.sweetness = sweetness.map { $0.clamped(to: Self.axisRange) }
        self.body = body.map { $0.clamped(to: Self.axisRange) }
    }

    /// The axes as a fixed-order vector, with `nil` for anything unrated.
    ///
    /// Order is `[acidity, bitterness, sweetness, body]` and is **part of the
    /// contract** — a model trained on one ordering and fed another is silently
    /// wrong rather than broken. Anything consuming this should pin the order
    /// in its own tests.
    public var axisVector: [Int?] { [acidity, bitterness, sweetness, body] }

    /// Total absolute deviation across the rated axes, or `nil` when no axis
    /// was rated.
    ///
    /// A convenience objective: 0 is a shot that was right on every axis the
    /// taster bothered to score. Deliberately ignores ``overall``, which is a
    /// separate and not-necessarily-consistent judgement.
    public var totalDeviation: Int? {
        let rated = axisVector.compactMap { $0 }
        guard !rated.isEmpty else { return nil }
        return rated.reduce(0) { $0 + abs($1) }
    }
}

/// Where the grinder was set for a shot.
///
/// Two fields because grinders disagree about what a setting *is*. The Milo
/// reports microns (0–600, `docs/11-peripherals.md`); a hand grinder counts
/// clicks; an E61-era doser has an unnumbered collar someone has marked with a
/// pen. ``value`` holds a number when there is one, ``label`` holds what the
/// user would actually say out loud.
///
/// Recording both is not redundancy. Only ``value`` can be fitted against
///, and only ``label`` survives changing grinders.
public struct GrindSetting: Sendable, Equatable, Hashable, Codable {

    /// The numeric setting, in whatever unit the grinder uses. Unit-less on
    /// purpose: a fit against it only needs it to be monotonic and consistent
    /// within one grinder, which is all any espresso grinder guarantees anyway.
    public var value: Double?

    /// What the user calls it — "12", "2.5 turns", "just past the mark".
    public var label: String?

    public var isEmpty: Bool { value == nil && (label ?? "").isEmpty }

    public init(value: Double? = nil, label: String? = nil) {
        self.value = value
        self.label = label
    }
}

extension Int {
    fileprivate func clamped(to range: ClosedRange<Int>) -> Int {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
