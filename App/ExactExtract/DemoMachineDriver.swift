import ExactExtractCore
import ExactExtractTransport
import Foundation

/// Animates a ``SimulatedLitaPeripheral``'s registers so the dashboard has
/// something to draw during development.
///
/// - Warning: **These numbers are invented.** They are not a model of the Lita,
///   not a capture, and not evidence of anything. `SimulatedLitaPeripheral`
///   deliberately models no physics — we have never seen the machine run, and
///   inventing a thermal model inside the shipped package would be fabricating
///   evidence. This driver lives in the *app* target instead, exists only to
///   exercise the UI, and the dashboard shows a `SIMULATED` badge whenever it is
///   running so a screenshot can never be mistaken for hardware output.
///
/// What it does reproduce faithfully is the *shape* of the conversation: it
/// writes registers and lets the machine report them, so the dashboard is
/// driven by reports exactly as it would be on real hardware. It never tells
/// the UI anything directly.
actor DemoMachineDriver {

    private let machine: SimulatedLitaPeripheral
    private var task: Task<Void, Never>?

    /// Reporting cadence. The vendor app's monitor loop runs at roughly this
    /// rate, and the Bookoo scale was measured at ~10 Hz, so 10 Hz is
    /// a plausible order of magnitude — not a measured Lita figure.
    private let tick = Duration.milliseconds(100)

    /// What the tick waits on. The app runs on real time; a test hands in a
    /// clock it steps by hand, so a simulated shot takes no wall-clock time
    ///.
    private let clock: any Clock<Duration>

    init(machine: SimulatedLitaPeripheral, clock: any Clock<Duration> = ContinuousClock()) {
        self.machine = machine
        self.clock = clock
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            await self?.loop()
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Whether the demo machine is currently pumping.
    ///
    /// Read by ``DemoScaleDriver`` so the scale only sees liquid when the
    /// machine is actually producing it. Coffee does not land in the cup on a
    /// schedule of its own.
    private(set) var isBrewing = false

    /// How many frames of `writeLog` have already been examined for presses.
    private var seenWrites = 0

    /// Whether the app has pressed the shot coil since we last looked, and how
    /// many times.
    ///
    /// The machine's action coils are edge-triggered: a press is
    /// `FF00` then `0000`, so the coil's *resting* value says nothing about
    /// whether one happened. Counting the `FF00` edges is the only way to see
    /// it, and it is also exactly what the real machine does.
    ///
    /// Also the clean coil's presses, and the last value the app
    /// wrote to the hot-water register, if it wrote one.
    ///
    /// And the free-mode coil's, which is the same kind of press.
    private func newWrites() async -> (
        presses: Int, cleanPresses: Int, freePresses: Int, hotWater: UInt16?
    ) {
        let log = await machine.writeLog
        guard log.count > seenWrites else { return (0, 0, 0, nil) }
        let fresh = log[seenWrites...]
        seenWrites = log.count
        // Built by the encoder rather than written out, so the address and the
        // frame shape cannot drift from the real one. The CRC is dropped: the
        // first six bytes are slave, FC05, address and value, which is the
        // whole identity of the frame.
        let press = Array(ModbusEncoder.writeCoil(address: LitaCoil.make, on: true).prefix(6))
        let clean = Array(ModbusEncoder.writeCoil(address: LitaCoil.cleanB, on: true).prefix(6))
        let free = Array(ModbusEncoder.writeCoil(address: LitaCoil.freeMode, on: true).prefix(6))
        let hotWater = Array(
            ModbusEncoder.writeRegister(address: LitaRegister.hotWaterToggle, value: 0).prefix(4))
        return (
            fresh.filter { $0.count >= 6 && Array($0.prefix(6)) == press }.count,
            fresh.filter { $0.count >= 6 && Array($0.prefix(6)) == clean }.count,
            fresh.filter { $0.count >= 6 && Array($0.prefix(6)) == free }.count,
            fresh.last { $0.count >= 6 && Array($0.prefix(4)) == hotWater }
                .map { UInt16($0[4]) << 8 | UInt16($0[5]) })
    }

    private func loop() async {
        var elapsed = 0.0
        var phase = Phase.idle
        var weight = 0.0

        while !Task.isCancelled {
            // Every tick, first: did the app press the shot coil? A press
            // toggles, because that is what an edge-triggered coil does — the
            // same frames start and stop a shot, and only the machine's state
            // separates them.
            //
            // This used to be a free-running timer that brewed for 30 s, idled
            // for 3, and repeated forever regardless of what the app did. That
            // made the entire control surface untestable: you could not tell
            // whether a shot started because you pressed Start or because the
            // driver felt like it, and Stop appeared not to work because the
            // next shot began immediately. A demo that ignores the controls is
            // worse than no demo, because it looks like the controls are broken.
            let writes = await newWrites()
            if writes.presses % 2 == 1 {
                switch phase {
                case .idle:
                    phase = .brewing
                    elapsed = 0
                    weight = 0
                    // The machine resets its per-shot counters at brew start —
                    // that is what "ramping 0 → 46 across a shot" means. So a
                    // resume starts these over, and summing across the pause is
                    // the app's job (`ExtractionTotals`).
                    //
                    // The shot clock resets with them, and is observed doing so:
                    // Run 04 watched register 1 "reset to `0.5` at the
                    // start". That drop is also how the reducer sees a *start*,
                    // because a decrease is movement as much as an increase is
                    // — a demo that held the clock across a brew start
                    // would report a machine that could never begin a second
                    // shot.
                    //
                    // Belt to that braces, strictly: the brewing branch below
                    // runs on this same tick and publishes the live clock, so
                    // `writeIdle` never gets a chance to report the stale value.
                    // It is reset anyway because the four fields are one fact
                    // about one shot, and leaving one of them behind is how the
                    // next person reading this gets it wrong.
                    held = (volume: 0, pumpTime: 0, weight: 0, elapsed: 0)
                case .brewing:
                    phase = .idle
                    elapsed = 0
                case .hotWater, .clean, .free:
                    break
                }
            }
            // A clean, as the vendor capture of 2026-09-30 showed it:
            // a press restarts the clock, which runs for every cycle's time and
            // standing time (16.1 s for 2 × 4 s + 4 s) and ends itself; a second
            // press ends it sooner.
            if writes.cleanPresses % 2 == 1 {
                switch phase {
                case .idle:
                    let time = await machine.register(LitaRegister.cleanTime)
                    let standing = await machine.register(LitaRegister.cleanStandingTime)
                    let count = await machine.register(LitaRegister.cleanCount)
                    cleanLength = Double(count) * Double(time + standing) / 10
                    phase = .clean
                    elapsed = 0
                    held = (volume: 0, pumpTime: 0, weight: held.weight, elapsed: 0)
                case .clean:
                    phase = .idle
                case .brewing, .hotWater, .free:
                    break
                }
            }
            // A free run, as the captures and the bench check showed it
            // (`LITA-00C1-BIT0-FREE-RUN`, `LITA-FREE-MODE-ENDS-AT-60S`):
            // a press with `0x000F` at 4 starts it, restarting the clock and
            // raising `0x00C1` bit 0; it ends itself at 60.0 s. A second press
            // ends it sooner, which is what the app's STOP sends; that a bare
            // press stops the real machine's run is (unverified), since the
            // vendor writes `0x05B3` first. A press with `0x000F` at anything
            // else is not a free run, so it does nothing here.
            if writes.freePresses % 2 == 1 {
                switch phase {
                case .idle:
                    if await machine.register(LitaRegister.freeModeParam) == 4 {
                        phase = .free
                        elapsed = 0
                        weight = 0
                        freePressure = 0
                        freeFlow = 0
                        freeVolume = 0
                        held = (volume: 0, pumpTime: 0, weight: 0, elapsed: 0)
                    }
                case .free:
                    phase = .idle
                case .brewing, .hotWater, .clean:
                    break
                }
            }
            // Hot water, as the vendor capture of 2026-09-29 showed it:
            // `← 1` restarts the clock and the pumped count and ends itself,
            // after ~15 s there; `← 0` ends it sooner.
            switch (writes.hotWater, phase) {
            case (1?, .idle):
                phase = .hotWater
                elapsed = 0
                held = (volume: 0, pumpTime: 0, weight: held.weight, elapsed: 0)
            case (0?, .hotWater):
                phase = .idle
            default:
                break
            }

            // The machine's own M button. A hand on the machine raises
            // `manualRunStatus` itself, which nothing the app writes can do, so
            // the driver only follows that coil: a run while it is on, the shot
            // clock and pump moving, and none of the app-run bits lit, which is
            // what the bench journal of 2026-09-27 showed (OBSERVED, the profiled-run STOP fix,
            // not confirmed). It ends when the coil drops, not at 30 s.
            let mButtonDown = await machine.coil(LitaCoil.manualRunStatus)
            switch (mButtonDown, phase) {
            case (true, .idle):
                phase = .brewing
                machineButtonRun = true
                elapsed = 0
                weight = 0
                held = (volume: 0, pumpTime: 0, weight: 0, elapsed: 0)
            case (false, .brewing) where machineButtonRun:
                phase = .idle
                elapsed = 0
            default:
                break
            }
            if phase != .brewing { machineButtonRun = false }

            isBrewing = phase == .brewing
            // The real machine reports a run our Start shot began on this status
            // coil (it uploads first), and STOP chooses its coil from
            // it. It was `profiledRunStatus`, the bare-press bit, so no
            // demo run ever looked like a real one and the profiled-run STOP fix went unseen.
            await machine.setCoil(LitaCoil.curveRunStatus, to: isBrewing && !machineButtonRun)
            // Its own bit, and no other: STOP presses the one coil whose status
            // is on, so a free run that also lit the curve's would have none to
            // press.
            await machine.setCoil(LitaCoil.freeRunStatus, to: phase == .free)
            await machine.setCoil(LitaCoil.hotWaterRunStatus, to: phase == .hotWater)
            await machine.setCoil(LitaCoil.cleanRunStatus, to: phase == .clean)

            switch phase {
            case .idle:
                await writeIdle()

            case .brewing:
                elapsed += 0.1
                // A rough pre-infuse → ramp → plateau shape. Invented.
                let pressure = min(9.0, elapsed < 6 ? elapsed * 0.5 : 3 + (elapsed - 6) * 1.5)
                // Cup flow, g/s — what lands in the cup, and what the scale
                // sees. Small, and slow to start while the puck absorbs.
                let flow = elapsed < 6 ? 0.4 : min(2.4, 0.4 + (elapsed - 6) * 0.4)
                // Pump flow, mL/s — a different quantity, several times larger,
                // because 1.5–2× the dose is absorbed by the grounds before
                // anything reaches the cup. Feeding one number to both registers
                // made register 18 round to zero once it was correctly read raw,
                // so the dashboard showed 0.00 /s through a live extraction.
                // Run 02 measured register 18 peaking at 9 on a shot
                // averaging ~8.4 mL/s, which is the range this tracks.
                let pumpFlow = elapsed < 6 ? 2.0 + elapsed * 0.5 : min(9.0, 5.0 + (elapsed - 6) * 0.6)
                weight += flow * 0.1
                held = (
                    volume: pumpFlow * elapsed, pumpTime: elapsed, weight: weight,
                    elapsed: elapsed)
                await writeBrewing(
                    elapsed: elapsed, pressure: pressure, flow: flow, pumpFlow: pumpFlow,
                    weight: weight)
                // A profiled shot self-terminates; the machine stops itself
                // (Run 04b). It does **not** then start another one.
                if elapsed >= 30 && !machineButtonRun {
                    phase = .idle
                    elapsed = 0
                }

            case .free:
                // Follows the live setpoint, `[pressure, flow]` in tenths at
                // `0x058B`, about a second behind it. The half the
                // priority leaves at 0 follows from the other by an invented
                // ratio: there is no model of the pump behind any of this.
                elapsed += 0.1
                let setpoint = [
                    await machine.register(LitaRegister.freeModeSetpoint),
                    await machine.register(LitaRegister.freeModeSetpoint + 1),
                ]
                var targetPressure = Double(setpoint[0]) / 10
                var targetFlow = Double(setpoint[1]) / 10
                if setpoint[1] == 0 { targetFlow = targetPressure * 0.5 }
                if setpoint[0] == 0 { targetPressure = min(12, targetFlow * 1.2) }
                freePressure += (targetPressure - freePressure) * 0.1
                freeFlow += (targetFlow - freeFlow) * 0.1
                // No puck: what the pump moves lands in the cup.
                weight += freeFlow * 0.1
                freeVolume += freeFlow * 0.1
                held = (volume: freeVolume, pumpTime: elapsed, weight: weight, elapsed: elapsed)
                await writeBrewing(
                    elapsed: elapsed, pressure: freePressure, flow: freeFlow, pumpFlow: freeFlow,
                    weight: weight, volume: freeVolume, setpoint: setpoint)
                // The machine ends it at 60.0 s on the shot clock and holds the
                // clock there, as it does after any run (`LITA-FREE-MODE-ENDS-AT-60S`).
                if elapsed >= 59.95 {
                    phase = .idle
                    elapsed = 0
                }

            case .hotWater:
                // The clock and the pumped count move; pressure and flow are
                // left at rest, since nothing reads them for hot water.
                elapsed += 0.1
                held = (volume: 7.5 * elapsed, pumpTime: elapsed, weight: held.weight, elapsed: elapsed)
                await writeIdle()
                if elapsed >= 15 { phase = .idle }

            case .clean:
                // Only the clock: the pulses' pressure is left at rest.
                elapsed += 0.1
                held = (volume: held.volume, pumpTime: elapsed, weight: held.weight, elapsed: elapsed)
                await writeIdle()
                if elapsed >= cleanLength { phase = .idle }
            }

            await machine.emitTelemetryReport()
            try? await clock.sleep(for: tick)
        }
    }

    private enum Phase { case idle, brewing, hotWater, clean, free }

    /// The brewing phase was started by the machine's M button, not by the app
    ///, so it lights `manualRunStatus` alone and runs until released.
    private var machineButtonRun = false

    /// How long the running clean lasts, from the machine's own settings.
    private var cleanLength = 0.0

    /// A free run's pressure (bar), flow (ml/s) and pumped total (ml): they
    /// follow the setpoint, so they are carried between ticks.
    private var freePressure = 0.0
    private var freeFlow = 0.0
    private var freeVolume = 0.0

    /// What the last shot left behind in the registers that survive it.
    ///
    /// ⚠️ **This is the one part of the idle machine that is not invented**
    ///. LitaLite observed register 7 "ramping 0 → 46 across a shot and
    /// **holding at 46 afterwards**", owner-confirmed against the machine's own
    /// display. This driver used to zero every register the moment
    /// the shot stopped, which contradicts the only observation anyone has, and
    /// it was that invented zero — not the machine — that made the dashboard's
    /// totals vanish the instant an operator pressed stop.
    ///
    /// Registers 8/11 (weight) and 13 (pump-active time) are held on the same
    /// reasoning by analogy. Neither has been observed either way: register 13
    /// the vendor app never reads at all, so no capture of it exists. Held
    /// rather than zeroed because a counter that survives its shot is the
    /// behaviour we have evidence *for* on the one register anyone has watched,
    /// and inventing the opposite for its neighbours would be choosing the
    /// shape we know is wrong somewhere.
    ///
    /// `elapsed` — register 1, the shot clock — is held for a stronger reason
    /// than either of those, and it is the reason the reducer works the way it
    /// does (holding). The Lita does **not** zero register 1
    /// when a shot ends: it freezes it at the final duration and reports that
    /// forever. Measured three independent times (a research note that is not in the public release
    /// §6): a freshly-woken idle machine reporting `12` across reads a minute
    /// apart, a finished manual shot frozen at `51` for the next eighty
    /// seconds, and Run 04b's profiled shot freezing at `6.7` while the
    /// pressure was still falling. That is why ``MachineReducer`` decides
    /// running/idle from the *movement* of register 1 rather than its value,
    /// and why it ends a shot on ``MachineReducer/elapsedStallTimeout``.
    ///
    /// This driver used to write a plain `0` here the instant the pump stopped,
    /// which made the decoder produce `elapsedTime == nil` and sent the reducer
    /// down its `reported == nil` branch — the branch whose own comment says it
    /// "has never been observed and is kept because nothing rules it out". So
    /// every shot in the simulator ended through a path the real machine has
    /// never taken, instantly, while every shot on hardware ends through the
    /// stall timeout, two seconds later. The 2 s hold is user-visible — the
    /// timer and the shot bar sit still after the machine has actually
    /// stopped — and until this was fixed nobody had ever seen it.
    ///
    /// All four reset when the next shot begins, which is what "ramping 0 → 46"
    /// says happens for the totals and what Run 04's "reset to `0.5` at the
    /// start" says happens for the clock.
    private var held = (volume: 0.0, pumpTime: 0.0, weight: 0.0, elapsed: 0.0)

    /// A machine that has never brewed: every counter and the clock at zero.
    ///
    /// The demo's ``SimulatedLitaPeripheral`` must start from this, not from
    /// its default `nominalTelemetry`, which is a mid-shot vector (27.5 s,
    /// 2.1 mL/s) this driver never wrote. The session polls before the first
    /// tick, so that vector reached the model, and a shot pressed in that
    /// window counted its flow as the shot's peak.
    static let idleTelemetry = registers(
        elapsed: 0, pressure: 0, flow: 0, pumpFlow: 0, weight: 0, brew: 93.2)

    private func writeIdle() async {
        var values = Self.idleTelemetry
        // Pressure and flow genuinely fall to nothing when the pump stops. The
        // totals and the shot clock do not.
        values[1] = UInt16(clamping: Int((held.elapsed * 10).rounded()))
        values[7] = UInt16(clamping: Int(held.volume.rounded()))
        values[8] = UInt16(clamping: Int((held.weight * 10).rounded()))
        values[11] = UInt16(clamping: Int((held.weight * 10).rounded()))
        values[13] = UInt16(clamping: Int(held.pumpTime.rounded()))
        await machine.setTelemetryRegisters(values)
    }

    /// - Parameters:
    ///   - volume: the pumped total, when it is not `pumpFlow × elapsed` (a free
    ///     run's flow moves, so its total is accumulated).
    ///   - setpoint: what `0x058B` holds, which this write would otherwise
    ///     overwrite with zero: the register sits inside the telemetry block
    ///    .
    private func writeBrewing(
        elapsed: Double, pressure: Double, flow: Double, pumpFlow: Double, weight: Double,
        volume: Double? = nil, setpoint: [UInt16] = [0, 0]
    ) async {
        await machine.setTelemetryRegisters(
            Self.registers(
                elapsed: elapsed, pressure: pressure, flow: flow, pumpFlow: pumpFlow,
                weight: weight,
                // Group temperature dips slightly under flow, then recovers.
                brew: 93.2 - min(1.2, flow * 0.4), volume: volume, setpoint: setpoint))
    }

    /// Registers as the machine would report them: raw, unscaled, in the units
    /// `LitaTelemetryDecoder` expects. Going through the register layer rather
    /// than handing the UI decoded values keeps the decoder in the loop.
    private static func registers(
        elapsed: Double, pressure: Double, flow: Double, pumpFlow: Double, weight: Double,
        brew: Double, volume: Double? = nil, setpoint: [UInt16] = [0, 0]
    ) -> [UInt16] {
        func scaled(_ value: Double) -> UInt16 {
            UInt16(clamping: Int((value * 10).rounded()))
        }
        var values = [UInt16](repeating: 0, count: LitaRegister.telemetryBlockCount)
        values[1] = scaled(elapsed)  // tenths, because isFastTime
        values[2] = 0  // no warning
        values[4] = scaled(123.4)  // steam boiler
        values[5] = scaled(brew)
        values[6] = scaled(pressure)
        // Pumped volume, mL, unscaled — a running total, not a rate.
        values[7] = UInt16(clamping: Int((volume ?? pumpFlow * elapsed).rounded()))
        // The free-mode setpoint's two registers, `0x058B` and `0x058C`, are
        // telemetry-block offsets 15 and 16. Kept, not zeroed.
        values[Int(LitaRegister.freeModeSetpoint - LitaRegister.telemetryBlock)] = setpoint[0]
        values[Int(LitaRegister.freeModeSetpoint - LitaRegister.telemetryBlock) + 1] = setpoint[1]
        values[8] = scaled(weight)
        values[11] = scaled(weight)
        // Pump-on seconds, unscaled (the decoder reads register 13 raw). This
        // was never written at all, so the Pump time tile could only ever read
        // 0 through an entire shot.
        //
        // Equal to the shot clock here because this demo profile has no dwell.
        // On a curve with `awaitTime` the two diverge and the gap *is* the
        // dwell, which is what that tile is for.
        values[13] = UInt16(clamping: Int(elapsed.rounded()))
        // Register 18 is RAW, not tenths. `litaLA` carries
        // `isFastSpeed: false` — corrected on 2026-09-04 by Run 02 — so the
        // decoder reads this register undivided. This line still said
        // `scaled(flow)` afterwards, feeding it 10× and pinning every demo
        // sample to the decoder's clamp of 12: the dashboard showed a flat,
        // physically absurd 12.00 /s that looked like a plateau rather than a
        // fault. Register 19 (scale flow) *is* always ÷10, so it keeps `scaled`.
        //
        // It also needs the *pump* flow, not the cup flow. Feeding the cup's
        // 0.4–2.4 g/s into a raw register rounds most of a shot to zero, so the
        // dashboard read `0.00 /s` through a live extraction — visible only by
        // actually looking at the screen, never by a build.
        values[18] = UInt16(clamping: Int(pumpFlow.rounded()))
        values[19] = scaled(flow)
        values[20] = 320  // water level, raw counts out of 400
        values[21] = scaled(92.5)
        return values
    }
}
