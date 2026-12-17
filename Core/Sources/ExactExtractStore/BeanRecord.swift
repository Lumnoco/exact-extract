import Foundation

/// A coffee, in the user's own small library.
///
/// ### Why beans are a table and not three columns on `shot`
///
/// The same bag is pulled dozens of times. Every learned feature we might build
/// — the grind→resistance fit, similarity search, the
/// preference loop — groups shots *by bean* and is meaningless
/// without that grouping. Free-text bean names on each shot row would give us
/// "Ethiopia Guji", "ethiopia guji" and "Guji" as three different coffees.
///
/// ### Why almost everything is a plain `String`
///
/// Origin and process have no agreed vocabulary and inventing an enum for them
/// would mean rejecting real coffees the first time someone buys an anaerobic
/// co-ferment. ``RoastLevel`` is an enum because it genuinely is a small ordered
/// scale, and because a *number* is what a model would want.
public struct BeanRecord: Sendable, Equatable, Identifiable, Codable {

    /// `nil` until saved.
    public var id: Int64?

    /// The only field that must be present. Everything else is optional
    /// because a bag of coffee in front of you at 7am has a name and possibly
    /// nothing else you can be bothered to type.
    public var name: String

    public var roaster: String
    public var origin: String
    public var process: String

    public var roastLevel: RoastLevel?

    /// Roast date, not purchase date. Days-since-roast is the number that
    /// actually predicts how a shot behaves, and it is the reason this field
    /// exists at all.
    public var roastedOn: Date?

    public var notes: String

    /// When the record was created — *not* when the coffee was roasted. Used
    /// only to order the library sensibly.
    public var createdAt: Date

    /// A small JPEG of the bag, for recognising it at a glance.
    ///
    /// ### Why the thumbnail is here and the full photo is not
    ///
    /// A bag is recognised by its label long before anyone reads the name off
    /// it, which is the whole point: at 7am the question is "which of these
    /// three bags is it", and that is a visual question. So the library list
    /// and the coffee picker both need an image *per row*.
    ///
    /// Carrying the **thumbnail only** on this record is what keeps that
    /// affordable. ``ShotStore/beans(limit:)`` renders a list, and selecting
    /// the full-size photo for every row would pull megabytes into memory to
    /// draw a column of 40pt squares. The full image lives in the same row in
    /// the database and is fetched on demand by
    /// ``ShotStore/beanPhoto(id:)`` when something actually displays it.
    ///
    /// `nil` means no photo was taken, which is the normal state.
    public var thumbnail: [UInt8]?

    public init(
        id: Int64? = nil,
        name: String,
        roaster: String = "",
        origin: String = "",
        process: String = "",
        roastLevel: RoastLevel? = nil,
        roastedOn: Date? = nil,
        notes: String = "",
        createdAt: Date = Date(),
        thumbnail: [UInt8]? = nil
    ) {
        self.id = id
        self.name = name
        self.roaster = roaster
        self.origin = origin
        self.process = process
        self.roastLevel = roastLevel
        self.roastedOn = roastedOn
        self.notes = notes
        self.createdAt = createdAt
        self.thumbnail = thumbnail
    }

    /// Whole calendar days between the roast date and `date`, or `nil` when no
    /// roast date was recorded.
    ///
    /// Deliberately whole days: coffee rest is discussed in days, and a
    /// fractional answer would imply a precision the input does not have.
    ///
    /// ### Calendar days, not elapsed 24-hour periods
    ///
    /// Both ends are collapsed to the **start of their local day** before
    /// subtracting. Comparing the instants instead makes the answer depend on
    /// the time of day the roast was recorded — and, worse, on daylight saving:
    /// an interval spanning a DST change is 23 or 25 hours long, so a bag
    /// roasted on the 2nd and pulled on the 14th reports 11 days rather than
    /// 12. A roast date is a *date*; treating it as an instant is what
    /// introduces the error.
    public func daysOffRoast(at date: Date = Date()) -> Int? {
        guard let roastedOn else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: roastedOn),
            to: calendar.startOfDay(for: date)).day
        // A roast date in the future is user error, not a negative rest time.
        return days.map { max(0, $0) }
    }
}

/// How dark the roast is, as a small ordered scale.
///
/// Five levels, matching the vendor's own `roastIndex` — which their AI curve
/// generator normalizes by dividing by 4, so it spans 0...4 (see
/// a research note that is not in the public release §3). Using the same scale
/// means their model's input space and ours are comparable if we ever want to
/// check our recommendations against theirs.
///
/// The raw values are stored, so **do not renumber them**; a stored `2` must
/// keep meaning `medium` forever.
public enum RoastLevel: Int, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case light = 0
    case mediumLight = 1
    case medium = 2
    case mediumDark = 3
    case dark = 4

    /// The vendor's four-name vocabulary (浅烘 / 中烘 / 中深烘 / 深烘) covers
    /// only four of these five. This is our label set, not a translation of
    /// theirs.
    public var label: String {
        switch self {
        case .light: "Light"
        case .mediumLight: "Medium-Light"
        case .medium: "Medium"
        case .mediumDark: "Medium-Dark"
        case .dark: "Dark"
        }
    }

    /// The 0...1 value a model would consume, matching the vendor's
    /// `roastIndex / 4` normalization.
    public var normalized: Double { Double(rawValue) / 4.0 }
}
