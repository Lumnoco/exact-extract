/// What a free run was told to hold, against the machine's clock.
///
/// The setpoint as the operator moved it: `value` is bar or ml/s by
/// ``priority``, 0…12, at `clock` seconds on the machine's shot clock. Between
/// two points the setpoint held the earlier one's value, since a setpoint is
/// held until the next is written (`LITA-058B-LIVE-SETPOINT`). That is a trace
/// of the request: the pressure or flow the machine delivered, about a second
/// behind it, is in the shot's own samples.
///
/// In Core because a profile saved from a free run keeps it.
public struct FreeRunTrace: Sendable, Equatable, Codable {
    public struct Point: Sendable, Equatable, Codable {
        /// Machine shot-clock seconds.
        public var clock: Double
        /// Bar or ml/s, by the trace's priority.
        public var value: Double

        public init(clock: Double, value: Double) {
            self.clock = clock
            self.value = value
        }
    }

    public var priority: FreeRunPriority
    public var points: [Point]
    /// The shot clock when the run ended, `nil` while it is on. The last
    /// point's value held until then.
    public var endClock: Double?

    public init(priority: FreeRunPriority, points: [Point], endClock: Double? = nil) {
        self.priority = priority
        self.points = points
        self.endClock = endClock
    }

    /// The mean setpoint over `[from, to)`: each point's value weighted by how
    /// long it held there. Before the first point the run was at 0.
    public func mean(from start: Double, to end: Double) -> Double {
        guard end > start else { return value(at: start) }
        var total = 0.0
        for (index, point) in points.enumerated() {
            let next = index + 1 < points.count ? points[index + 1].clock : .infinity
            let held = min(next, end) - max(point.clock, start)
            if held > 0 { total += point.value * held }
        }
        return total / (end - start)
    }

    /// The setpoint in force at `clock`.
    public func value(at clock: Double) -> Double {
        points.last { $0.clock <= clock }?.value ?? 0
    }
}
