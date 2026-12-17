import ExactExtractCore
import ExactExtractTransport
import Foundation

/// Machine, grinder and scale on one clock, driven by one scenario.
///
/// The scale is here rather than in its own harness because a shot is one event
/// measured twice: the Lita reports a weight over Modbus and the Bookoo streams
/// its own at ~10 Hz, and the app has to reconcile them. Driving them from
/// separate scripts produces a disagreement on every tick and tests nothing; one
/// scenario feeding both means a disagreement is a bug in the app's merging,
/// which is the thing worth finding.
///
/// Time is explicit. ``step(by:)`` advances everything by a fixed slice and
/// emits whatever reports fall due, so a test's twentieth tick produces the same
/// bytes on every run. ``run(seconds:)`` is the wall-clock wrapper for driving a
/// real app; it is the only part of this module that sleeps.
public actor EmulatorBench {

    /// How often each stream reports.
    ///
    /// The scale figure is **measured** — a Themis Ultra was observed streaming
    /// `03 0B` at roughly 10 Hz with no enable command. The heartbeat
    /// is **observed** at ~2 Hz by a third party. The telemetry rate is
    /// neither: the vendor app's monitor loop runs at roughly this order and
    /// nobody has timed a Lita, so it is a plausible guess and labelled one.
    public struct Cadence: Sendable, Equatable {
        public var telemetry: Double = 10
        public var scale: Double = 10
        public var heartbeat: Double = 2

        public init(telemetry: Double = 10, scale: Double = 10, heartbeat: Double = 2) {
            self.telemetry = telemetry
            self.scale = scale
            self.heartbeat = heartbeat
        }
    }

    // `nonisolated` because both are immutable references to actors of their
    // own: reaching them costs no hop, and a caller that wants to drive one
    // directly — the peripheral host relaying notifications, a test poking the
    // scale — should not have to await the bench to get at it.
    public nonisolated let machine: EmulatedLita
    public nonisolated let scale: SimulatedBookooScale
    public private(set) var scenario: Scenario
    public private(set) var cadence: Cadence
    public private(set) var now: Double = 0

    private var nextTelemetryAt: Double = 0
    private var nextScaleAt: Double = 0
    private var nextHeartbeatAt: Double = 0

    public init(
        scenario: Scenario,
        cadence: Cadence = Cadence(),
        flags: TelemetryFlags = .litaLA,
        faults: FaultProfile = .none,
        seed: UInt64 = 0
    ) {
        self.scenario = scenario
        self.cadence = cadence
        self.machine = EmulatedLita(
            scenario: scenario, flags: flags, faults: faults, seed: seed)
        self.scale = SimulatedBookooScale()
    }

    /// Connect both links, as an app would.
    public func connect() async throws {
        try await machine.connect()
        try await scale.connect()
    }

    public func disconnect() async {
        await machine.disconnect()
        await scale.disconnect()
    }

    /// Advance by `seconds` and emit whatever reports fall due.
    ///
    /// Reports are emitted at their cadence relative to emulator time, not once
    /// per call, so a caller stepping in 1-second slices still produces ten
    /// telemetry frames per second of scenario — the app sees the same stream
    /// whether it is being driven fast or slow.
    public func step(by seconds: Double) async {
        let target = now + seconds
        // Walk the due reports in time order rather than emitting them all at
        // the end of the slice: an app that times inter-frame gaps must see the
        // gaps the cadence describes.
        while true {
            let due = [nextTelemetryAt, nextScaleAt, nextHeartbeatAt].min() ?? target
            guard due <= target else { break }
            await advance(to: due)
            if due >= nextTelemetryAt {
                await machine.emitTelemetryReport()
                nextTelemetryAt = due + 1 / cadence.telemetry
            }
            if due >= nextScaleAt {
                await scale.emitWeightReport()
                nextScaleAt = due + 1 / cadence.scale
            }
            if due >= nextHeartbeatAt {
                await machine.emitHeartbeat()
                nextHeartbeatAt = due + 1 / cadence.heartbeat
            }
        }
        await advance(to: target)
    }

    /// Run for `seconds` of scenario time against the wall clock.
    ///
    /// For driving a real app — the phone, or the peripheral-role executable.
    /// Never use it in a test: it makes the suite slow and the result depends on
    /// how loaded the machine is, which is how CI found two real timing bugs
    /// that local runs never showed.
    public func run(seconds: Double, slice: Duration = .milliseconds(50)) async {
        let sliceSeconds = Double(slice.components.seconds)
            + Double(slice.components.attoseconds) / 1e18
        let deadline = now + seconds
        while now < deadline {
            await step(by: min(sliceSeconds, deadline - now))
            try? await Task.sleep(for: slice)
        }
    }

    /// Move every device's clock to `time` and re-sample the scale.
    private func advance(to time: Double) async {
        guard time > now else { return }
        let delta = time - now
        now = time
        await machine.advance(to: time)

        // The scale reads the same scenario the machine does, on whichever
        // timeline is live — so the two weight streams agree by construction and
        // any disagreement the app sees is its own.
        let elapsed = await machine.elapsedShotSeconds
        let sample: ScaleSample =
            elapsed.map { scenario.brew.sample(at: $0).scale }
            ?? scenario.idle.sample(at: time).scale
        await scale.setWeight(sample.weight, flow: sample.flow)
        // Only moves if the client started the timer. The bench does not start
        // it: a shot whose timer never runs because the app forgot to send
        // `tareAndStartTimer` should look wrong here too.
        await scale.advanceTimer(milliseconds: UInt32((delta * 1000).rounded()))
    }

    /// Start a shot the way the app does — by writing the coil — so the command
    /// path is exercised rather than bypassed.
    /// Press the shot coil — both frames, as the machine requires.
    ///
    /// Start and stop are the same press: the machine toggles on the edge. The
    /// two names are kept because callers read better for them, but they send
    /// identical bytes, and that is the point.
    public func pressShot() async throws {
        for frame in LitaCommand.pressShot() {
            try await machine.write(frame)
        }
    }

    public func startShot() async throws { try await pressShot() }
    public func stopShot() async throws { try await pressShot() }

    /// Send a grind command to the linked Milo.
    public func grind(sizeMicrons: UInt16, rpm: UInt16) async throws {
        try await machine.write(MiloCommand.grind(sizeMicrons: sizeMicrons, rpm: rpm))
    }
}
