import ExactExtractCore
import ExactExtractTransport
import Foundation

/// Emits weight reports from a ``SimulatedBookooScale`` so the scale card has
/// something to show during development.
///
/// - Warning: **These numbers are invented**, exactly like ``DemoMachineDriver``,
///   and the dashboard's `SIMULATED` badge covers this card too.
///
/// The one thing here that is *not* invented is the cadence and the frame
/// shape: a real Themis Ultra was measured streaming `03 0B` at roughly 10 Hz
/// with no enable command, and every report this driver produces goes
/// out as a real frame through the real decoder. So the app is exercised by the
/// same bytes a scale sends, at the same rate — only the weights are fiction.
actor DemoScaleDriver {

    private let scale: SimulatedBookooScale
    private var task: Task<Void, Never>?

    /// The machine driver, so the scale only pours while the machine pumps.
    ///
    /// This used to be absent and the scale ran its own 4-second-idle,
    /// pour-to-42 g loop forever. With the machine sitting idle the dashboard
    /// still showed weight climbing, a timer running and the shot chart rising,
    /// which reads exactly like a shot in progress — so Start and Stop appeared
    /// not to work even after the machine driver was made coil-driven. Two
    /// independent fictions were being told and only one of them was listening.
    private let machine: DemoMachineDriver?

    /// Measured on hardware, unlike the machine driver's tick.
    private let tick = Duration.milliseconds(100)

    /// Real time in the app, a hand-stepped clock in a test.
    private let clock: any Clock<Duration>

    init(
        scale: SimulatedBookooScale, machine: DemoMachineDriver? = nil,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.scale = scale
        self.machine = machine
        self.clock = clock
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in await self?.loop() }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func loop() async {
        var weight = 0.0
        var pouring = false
        var wasBrewing = false

        while !Task.isCancelled {
            // The machine decides, and a new pour begins on the *rising edge*
            // of brewing — not merely whenever the machine is brewing and we
            // are not pouring.
            //
            // That distinction was a bug. The pour also ends when the cup
            // reaches a plausible yield, which happens while the machine is
            // still pumping; the old condition then re-armed on the very next
            // tick, tared back to zero and poured again. The scale cycled
            // 0→42→0 for the rest of the shot, so whatever it happened to read
            // when the machine stopped was what you were left looking at —
            // a few grams, where the yield should have been.
            let brewing = await machine?.isBrewing ?? false
            defer { wasBrewing = brewing }

            if brewing, !wasBrewing {
                pouring = true
                weight = 0
                await scale.setWeight(0, flow: 0)
                // Through a real command frame rather than the simulator's
                // test hooks, so the app's own start-of-shot sequence is
                // exercised end to end — including the checksum.
                try? await scale.write(BookooCommand.tareAndStartTimer.frame)
            } else if !brewing, wasBrewing, pouring {
                pouring = false
                try? await scale.write(BookooCommand.stopTimer.frame)
            }

            if pouring {
                // A pour that decelerates as the shot ends, which is the shape
                // that makes a *predictive* stop different from a threshold.
                let flow = max(0.4, 2.2 - weight * 0.03)
                weight += flow * 0.1
                await scale.setWeight(weight, flow: flow)
                await scale.advanceTimer(milliseconds: 100)
                // A full cup stops the pour but does **not** re-arm it: only
                // a new shot does that. The weight then stands, which is the
                // yield, and is the thing worth reading after a shot.
                if weight >= 42 {
                    pouring = false
                    try? await scale.write(BookooCommand.stopTimer.frame)
                }
            } else {
                // Idle flow noise, measured: -0.01…+0.04 g/s, sign flipping
                // sample to sample. This is why the controller
                // has a prediction floor at all, so the demo must show it.
                //
                // The weight is *held*, not zeroed: a real scale keeps showing
                // what is on it, and holding the yield after a shot is also the
                // more useful thing to look at.
                let noise = Double.random(in: -0.01...0.04)
                await scale.setWeight(weight, flow: noise)
            }

            // `emitWeightReport` broadcasts on its own; the client is
            // subscribed to the same stream a real radio would feed.
            await scale.emitWeightReport()
            try? await clock.sleep(for: tick)
        }
    }
}
