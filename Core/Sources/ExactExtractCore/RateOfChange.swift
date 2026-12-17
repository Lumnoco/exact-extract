/// A counter's rate, averaged over a trailing window.
///
/// The machine's flow register 18 is whole mL/s: the per-second rise of the
/// pumped-volume counter, register 7, which counts whole millilitres. On
/// hardware it read a flat 1 through an espresso while the scale went 1.0 to
/// 1.8 g/s. Dividing the same counter's rise by a longer window gives
/// finer steps (0.5 mL/s over 2 s) at the cost of lagging by half the window.
/// It is the same information, smoothed, not a better measurement.
///
/// Also used for the flow into the cup, from the weight, so the live chart,
/// the relayed scale and the comparison shot all derive it one way.
public enum RateOfChange {

    public struct Point: Sendable, Equatable {
        public let time: Double
        public let rate: Double

        public init(time: Double, rate: Double) {
            self.time = time
            self.rate = rate
        }
    }

    /// The rate at each point, measured between the counter's **steps**: the
    /// rise from the oldest step inside the trailing `window` to the newest,
    /// over the time between them. Measuring from step to step is what makes a
    /// whole-mL counter at a steady 1.5 mL/s read 1.5, rather than flickering
    /// between the whole numbers either side as a window sliding over polls
    /// does.
    ///
    /// - Parameters:
    ///   - points: time and value, in time order.
    ///   - window: seconds to average over.
    ///   - minimumSpan: no rate until the steps span this much time, so the
    ///     first reading is not one poll's step.
    /// - Returns: one point per input point that has enough history. A value
    ///   that falls, as the counters do when a new segment starts, restarts
    ///   there instead of reading as a negative rate. A counter that has not
    ///   stepped for a whole window reads 0: the flow has stopped.
    public static func rates(
        _ points: [(time: Double, value: Double)],
        window: Double = 2,
        minimumSpan: Double = 1
    ) -> [Point] {
        var result: [Point] = []
        var steps: [(time: Double, value: Double)] = []
        for index in points.indices {
            let point = points[index]
            if index > 0, point.value < points[index - 1].value {
                steps = []
            }
            if steps.last?.value != point.value {
                steps.append(point)
            }
            guard let newest = steps.last else { continue }
            if point.time - newest.time > window {
                result.append(Point(time: point.time, rate: 0))
                continue
            }
            while let oldest = steps.first, newest.time - oldest.time > window {
                steps.removeFirst()
            }
            guard let oldest = steps.first, newest.time - oldest.time >= minimumSpan else { continue }
            let rate = (newest.value - oldest.value) / (newest.time - oldest.time)
            result.append(Point(time: point.time, rate: max(0, rate)))
        }
        return result
    }
}
