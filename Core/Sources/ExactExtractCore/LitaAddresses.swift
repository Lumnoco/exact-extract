/// Coil and register addresses for the Wendougee Lita.
///
/// Only addresses **confirmed** in `docs/04-protocol.md` appear here; that file
/// is the source of truth and this is its Swift mirror. Semantics marked a
/// guess there stay marked a guess here. Nothing in this file interprets a
/// value: these are addresses only. Decoding the telemetry block those
/// addresses point at is ``LitaTelemetryDecoder``'s job.
public enum LitaCoil {
    /// Start / stop a profiled shot ("make").
    ///
    /// ✅ **Confirmed on hardware**: the vendor app starting a
    /// *profiled* shot from a saved recipe writes this coil. The address map was
    /// right. A *manual* brew uses ``manualRun`` instead — two coils, two
    /// kinds of brew.
    ///
    /// ⚠️ Driven as a **momentary pulse**, not a level — `ON` then `OFF` 115 ms
    /// later, once, and the machine runs the profile to completion and stops
    /// itself. See ``LitaCommand``.
    public static let make: UInt16 = 0x0096

    /// Start / stop the resident preset on recipe slot 2, 3 or 4.
    ///
    /// ⚠️ **Undocumented until the basic-control-set work.** `make` is slot 1's trigger and these
    /// three are its siblings — all four are read by the STM32 **by number**,
    /// and each sets the brew channel to its own slot. "Start the profile on
    /// shortcut key 3" has been one coil write away the whole time.
    ///
    /// Toggles, like ``make``: pressed during a shot on that channel, they stop
    /// it. And if the current warning is 4, 5 or 8 a press **clears the fault**
    /// instead of starting anything; with warning 1 (tank empty) nothing happens
    /// at all.
    ///
    /// ⚠️ Not in `SafetyPolicy`'s allowlist. Adding them would give the app a
    /// "run key 3" button — a real feature and a deliberate decision, not a
    /// side effect of having found the address.
    public static let presetSlot2: UInt16 = 0x0097
    /// See ``presetSlot2``.
    public static let presetSlot3: UInt16 = 0x0098
    /// See ``presetSlot2``.
    public static let presetSlot4: UInt16 = 0x0099
    /// Unprofiled pump run. The vendor app reaches this coil from **two**
    /// controls: "manual brew" and "manual clean (backflush)".
    ///
    /// recovered it from `clean_logic.startClean`'s manual branch and
    /// named it accordingly, at `high` confidence. A hardware capture then watched
    /// the app's **manual brew** button drive this same coil on hardware. Both
    /// are right: a manual brew and a manual backflush are the same physical
    /// action — run the pump with no profile — and differ only in what is in the
    /// portafilter. The old name ("Cleaning action A — hot-water flush") was not
    /// false so much as too narrow, in a way that would stop someone reaching
    /// for the correct coil.
    ///
    /// Named `cleanA` until the backflush stop fix. A STOP that "pressed cleanA" read like it
    /// started a clean, on the one path where reading it wrong matters most.
    ///
    /// ⚠️ Driven as a **momentary pulse**, not a level — see ``LitaCommand``.
    /// The gate refuses a bare `ON` here.
    public static let manualRun: UInt16 = 0x009A
    /// Cleaning action B — group-head flush / clean cycle.
    ///
    /// recovered it from `clean_logic`'s auto branch (`setAutoClean`).
    /// corroborated it against a third party's live press (LitaLite,
    /// "water out the group head, no brew curve") — the two agree, so this is a
    /// clean/flush, not a brew. The old "which of A/B is which" hedge is settled:
    /// ``manualRun`` (0x009A) is the unprofiled *pump* (manual brew = backflush) and
    /// this is the flush. ⚠️ Still not driven on *our* hardware; the corroboration
    /// is third-party existence evidence, not our own capture.
    public static let cleanB: UInt16 = 0x009B
    /// Scale tare / zero. Confirmed `high` in the command-register map — the register is the
    /// decimal *string* `"156"` at the call site, so there is no smi-tagging
    /// ambiguity. Zeroes a scale; drives nothing on the machine.
    public static let scaleTare: UInt16 = 0x009C
    /// Free / manual-mode run.
    ///
    /// ✅ **Confirmed in the STM32 firmware**: this is the board's
    /// *native* brew trigger. `coil_command_dispatcher` starts the profiled brew
    /// on a `0x009D` edge only when the mode register `0x0F` == 4 (freeMode), and
    /// a second edge toggles it off. The vendor app always writes `reg 0x0F = 4`
    /// **before** pulsing this coil (`model_make`); a bare press with the
    /// mode register unarmed is a no-op — which is why a third party (LitaLite)
    /// saw "no effect" and wrongly guessed a service/test flag.
    public static let freeMode: UInt16 = 0x009D

    /// Read-only status block: 7 coils from `0x00B6`.
    public static let statusBlockA: UInt16 = 0x00B6
    public static let statusBlockACount = 7
    /// Status coil: **on while a profiled run started the vendor's way is
    /// running**: curve upload, `0x0057 ← 2`, then a ``make`` press. This is
    /// how our Start shot starts one too, and a ``make`` press
    /// stops it.
    ///
    /// Every such run reports this bit and not ``profiledRunStatus``: all
    /// vendor-app runs in the 2026-09-26 captures, and all five app-uploaded
    /// runs in that day's iPad journals. The 2026-09-22 vendor captures stop
    /// one with a ``make`` press three times (A1, A3 twice). STOP not knowing
    /// this bit is why it pressed nothing on a runaway shot (journal
    /// 2026-09-26T215147Z).
    public static let curveRunStatus: UInt16 = 0x00B6
    /// Status coil: **on while a profiled run started by a bare ``make``
    /// press is running**, with no upload before it, and stopped by a
    /// ``make`` press. The STOP-on-manual-run fix, named from hardware: iPad journals
    /// 2026-09-26, two runs, cleared on the app's STOP and on the front-panel
    /// button alike. A run started the vendor's way reports
    /// ``curveRunStatus`` instead.
    public static let profiledRunStatus: UInt16 = 0x00B7
    /// Status coil: **on while a manual run is running**, the M button's
    /// time-limited run, stopped by a ``manualRun`` (`0x009A`) press as the
    /// vendor app does. Same evidence as ``profiledRunStatus``. A ``make``
    /// press during a manual run cut the water but left the pump holding
    /// 9 bar until the run's own 17 s limit.
    public static let manualRunStatus: UInt16 = 0x00BA
    /// Status coil: **on while a clean cycle runs**, from a ``cleanB`` press
    /// until the cycle ends itself or a second press stops it
    /// (`LITA-00BB-CLEAN-RUNNING`). Like hot water, a clean runs the
    /// shot clock (`LITA-CLEAN-RUNS-SHOT-CLOCK`).
    public static let cleanRunStatus: UInt16 = 0x00BB
    /// Status coil: **on while a hot-water cycle runs**, started by
    /// ``LitaRegister/hotWaterToggle`` `← 1`, and off when it is stopped by
    /// `← 0` or ends itself. The only status bit on during one. Named from the
    /// vendor capture of 2026-09-29, two runs (LITA-HOT-WATER-065F).
    public static let hotWaterRunStatus: UInt16 = 0x00BC
    /// Read-only status block: 8 coils from `0x00C1`.
    public static let statusBlockB: UInt16 = 0x00C1
    public static let statusBlockBCount = 8
    /// Status coil, bit 0 of ``statusBlockB``: **on while a free-mode run is in
    /// progress**, from its ``freeMode`` start press until a second press stops
    /// it or the machine ends it at 60.0 s (`LITA-00C1-BIT0-FREE-RUN`,
    /// `LITA-FREE-MODE-ENDS-AT-60S`, the free-mode work). It marks the run, not the pump:
    /// it stayed on after pumping stopped. Read as its own 8-coil block, the
    /// vendor's frame; whether one read spanning both blocks returns it is
    /// (unverified).
    public static let freeRunStatus: UInt16 = statusBlockB
}

/// Holding-register addresses (FC03 read, FC06/FC10 write).
public enum LitaRegister {
    /// Main config/status block — 37 registers.
    public static let mainBlock: UInt16 = 0x0000
    /// 42, measured. A hardware capture: both vendor-app traces read
    /// `01 03 0000 002A` — quantity 42 — and the machine answered with 42. The
    /// value here was 37 (`0x25`), taken from a frame in the static analysis;
    /// the app on this firmware asks for five more.
    public static let mainBlockCount = 42

    /// Clean cycle settings, in ``mainBlock``: cleaning time and standing time
    /// in 0.1 s, and the cycle count. Placed on hardware by an FC03 diff
    /// around vendor writes (`LITA-CLEAN-PARAMS-0000-0002`).
    public static let cleanTime: UInt16 = 0x0000
    /// See ``cleanTime``.
    public static let cleanStandingTime: UInt16 = 0x0001
    /// See ``cleanTime``.
    public static let cleanCount: UInt16 = 0x0002
    /// Boiler setpoints in whole °C, in ``mainBlock``
    /// (`LITA-TEMP-SETPOINTS-0008-0009`).
    public static let steamSetpoint: UInt16 = 0x0008
    /// See ``steamSetpoint``.
    public static let brewSetpoint: UInt16 = 0x0009

    /// Curve/profile mode select (FC06): 0...3 the four curve modes
    ///, 4 free mode. The vendor's free-mode screen writes 4 here
    /// before its start press (`LITA-FREE-MODE-SEQUENCE`). No value means off.
    public static let freeModeParam: UInt16 = 0x000F

    /// Settings/params block — read as 16 (boiler params) or 64 registers.
    public static let settingsBlock: UInt16 = 0x0183

    /// How much of ``settingsBlock`` the app reads: the vendor app's length
    /// (`getDeviceSetting2`), and what a hardware capture read on hardware.
    public static let settingsBlockCount = 64

    /// Live telemetry block — the monitor loop reads this every cycle.
    /// Field offsets are mapped in `LitaTelemetryDecoder`.
    public static let telemetryBlock: UInt16 = 0x057C
    public static let telemetryBlockCount = 22

    /// The **main board's firmware version**, as a plain integer.
    ///
    /// This was called `modeFlag` on no evidence at all — the doc comment read
    /// "Mode/flag register" and cited nothing. It is the firmware version, and
    /// several independent sources say so:
    ///
    /// 1. **Hardware.** A hardware capture read this address and got **215**.
    ///
    /// ⭐ **The 215-vs-214 gap is the confirmation, not a discrepancy.** The
    /// production Lita tested runs v215; the image our findings describe is v214. The
    /// same register holding a different number on a different build is exactly
    /// what a version register does. A *mode* flag would not track the filename
    /// of a firmware release.
    ///
    /// ⚠️ What is **not** established: that the code path containing that store
    /// runs on every boot. Its enclosing init function faults when emulated on
    /// peripherals we do not model, so what is executed is the store itself, not
    /// the route to it. The hardware read is what covers that gap, and it
    /// covers it for v215 rather than in general. One read-only FC03 confirms it
    /// on any machine — see a research note that is not in the public release.
    ///
    /// The machine's *mode* is register **1465**, named separately under
    /// . The two were conflated by this name.
    public static let firmwareVersion: UInt16 = 0x05A1

    /// Hot water start / stop (`0001` / `0000`). Seen on the wire from the
    /// vendor app, both echoed (LITA-HOT-WATER-065F). A cycle left
    /// alone ends itself, and it runs the shot clock while it lasts.
    public static let hotWaterToggle: UInt16 = 0x065F

    // MARK: Destructive — never written by this client (see `SafetyPolicy`)

    /// Factory recovery. Irreversible.
    public static let factoryRecovery: UInt16 = 0x05A3
    /// Save factory settings. Overwrites the factory baseline. Irreversible.
    public static let saveFactorySettings: UInt16 = 0x065C
    /// Erase factory settings. Irreversible.
    public static let eraseFactorySettings: UInt16 = 0x065D

    /// ⛔ **Reboots the machine.** The OTA entry point.
    ///
    /// An FC06 write to this address — *any* value — resets the machine into
    /// its bootloader shortly afterwards.
    ///
    /// The write **echoes normally first**, like any other FC06, which is what
    /// makes it dangerous: nothing on the wire distinguishes it from a
    /// harmless register write until the machine goes away. The frame is
    /// `01 06 FF00 00FF F99E`.
    ///
    /// Mid-shot this would stop a shot by killing the machine.
    public static let otaEntryReboot: UInt16 = 0xFF00
    /// Free-mode pressure/flow priority (FC06): **0 = pressure, 1 = flow.**
    /// Not an on/off toggle, which is what this was called until the priority-register fix: the
    /// vendor app writes the same value before the stop press as before the
    /// start, and writing 0 stops nothing (`LITA-05B3-PRIORITY`). The shot is
    /// started and stopped by `0x009D` press pairs.
    public static let freeModePriority: UInt16 = 0x05B3
    /// Free mode's live setpoint, FC10 `[pressure, flow]` ×10, the unused half
    /// 0 (`LITA-058B-LIVE-SETPOINT`, `LITA-058B-SCALE-X10`). The machine follows
    /// it with about a 1 s lag and holds the last value written; the vendor app
    /// re-sends it about every 500 ms but nothing needs that.
    public static let freeModeSetpoint: UInt16 = 0x058B
    /// Full scale of each half of ``freeModeSetpoint``: 12 bar or 12 ml/s.
    public static let freeModeSetpointRange: ClosedRange<UInt16> = 0...120

    /// Brew-curve segment bases — 167 registers each, written with FC10.
    ///
    /// Confirmed from the official app's traffic (`getCraftRegister`), which is the
    /// authoritative source: `register: 2048/2560/3048/3560, num: 167`.
    ///
    /// - Warning: `docs/04-protocol.md` originally listed these as
    ///   `0x1000/0x1400/0x17D0/0x1BD0` with 334 registers — exactly 2× the real
    ///   values. Our analysis tooling printed raw registers, so integers stored in
    ///   map literals came out **doubled**. Any constant lifted
    ///   from that output that originated in a map must be halved. Constants taken
    ///   from literal hex frame strings (e.g. the `0x0096` coil, the `0x057C`
    ///   telemetry block) are unaffected — those are verified correct.
    public static let curveSegmentBases: [UInt16] = [0x0800, 0x0A00, 0x0BE8, 0x0DE8]
    /// Registers per curve segment.
    public static let curveSegmentRegisterCount = 167

    /// Free-mode parameter block, written with FC10.
    public static let freeModeBlock: UInt16 = 0x02F8
    /// Registers in the free-mode block.
    public static let freeModeBlockRegisterCount = 64
}

/// Ready-made frames for the commands whose bytes are confirmed in
/// `docs/04-protocol.md`.
///
/// Thin sugar over ``ModbusEncoder`` — it exists so call sites read as
/// intent ("start a shot") rather than as an address, and so the golden-frame
/// tests exercise the same path the app will.
///
/// ## The shot coil takes a press, never a level
///
/// A hardware capture recorded the vendor app starting and stopping a brew. It
/// writes the coil **on and then off again within ~100 ms**, twice — once to
/// start, once to stop — and the machine toggles on the press. The `off` write
/// does not stop anything: brewing continued through it for nine seconds.
/// A hardware capture saw the same shape on ``LitaCoil/make`` itself, and the 2026-09-22
/// bench (C2, `edc73ec`) saw three hand stops, each a second press pair.
///
/// So ``pressShot()`` is the only shot command here. The start/stop API fix deleted the
/// `startShot()` / `stopShot()` level builders that sat beside it: they read
/// as the obvious API and sent a lone `FF00` or `0000`. `SafetyPolicy` also
/// refuses a bare `ON` to this coil, so a hand-built `.writeCoil` operation
/// cannot bring the trap back through the control layer.
///
/// ⚠️ ``manualRun(on:)``, ``cleanB(on:)`` and ``freeMode(on:)`` are still level
/// builders. The vendor app starts its cleaning cycle with a bare `ON` on
/// `0x009B`, so a level is not wrong everywhere in this block; the Backflush
/// press on `0x009A` is the backflush stop fix.
public enum LitaCommand {

    /// The two frames of a coil press, in order: `FF00` then `0000`.
    ///
    /// . This is what the vendor's `ble_action_js(reg)` emits
    /// (`tests/vectors/curve-encoding.json` → `makeCommand.coil_pulse`) and what
    /// A hardware capture saw on the wire. Both frames together are one command.
    public static func press(coil address: UInt16) -> [[UInt8]] {
        [
            ModbusEncoder.writeCoil(address: address, on: true),
            ModbusEncoder.writeCoil(address: address, on: false),
        ]
    }

    /// Press the profiled-shot coil: `01 05 00 96 FF 00 6C 16`, then
    /// `01 05 00 96 00 00 2D E6`. Starts a shot on an idle machine and stops one
    /// that is running — the machine toggles, so these are the same frames.
    public static func pressShot() -> [[UInt8]] { press(coil: LitaCoil.make) }

    /// Cleaning action A on/off.
    public static func manualRun(on: Bool) -> [UInt8] {
        ModbusEncoder.writeCoil(address: LitaCoil.manualRun, on: on)
    }

    /// Cleaning action B on/off.
    public static func cleanB(on: Bool) -> [UInt8] {
        ModbusEncoder.writeCoil(address: LitaCoil.cleanB, on: on)
    }

    /// Free / manual-mode run on/off.
    public static func freeMode(on: Bool) -> [UInt8] {
        ModbusEncoder.writeCoil(address: LitaCoil.freeMode, on: on)
    }

    /// Poll the 7-coil status block: `01 01 00 B6 00 07 9C 2E`.
    public static func readStatusBlockA() throws -> [UInt8] {
        try ModbusEncoder.readCoils(
            address: LitaCoil.statusBlockA, quantity: LitaCoil.statusBlockACount)
    }

    /// Poll the 8-coil status block: `01 01 00 C1 00 08 6C 30`.
    public static func readStatusBlockB() throws -> [UInt8] {
        try ModbusEncoder.readCoils(
            address: LitaCoil.statusBlockB, quantity: LitaCoil.statusBlockBCount)
    }

    /// Poll the live telemetry block.
    public static func readTelemetry() throws -> [UInt8] {
        try ModbusEncoder.readHoldingRegisters(
            address: LitaRegister.telemetryBlock, quantity: LitaRegister.telemetryBlockCount)
    }

    /// Upload one brew-curve segment, split to fit the negotiated MTU.
    ///
    /// - Parameters:
    ///   - segment: 1...4, indexing ``LitaRegister/curveSegmentBases``.
    ///   - registers: the encoded segment. The machine expects
    ///     ``LitaRegister/curveSegmentRegisterCount`` registers; this codec does
    ///     not enforce that, since the encoding itself is still unknown.
    ///   - maxPayloadBytes: usable BLE write payload.
    public static func uploadCurveSegment(
        _ segment: Int,
        registers: [UInt16],
        maxPayloadBytes: Int
    ) throws -> [ModbusRegisterWriteChunk] {
        guard let base = LitaRegister.curveSegmentBases.indices.contains(segment - 1)
            ? LitaRegister.curveSegmentBases[segment - 1] : nil
        else {
            throw ModbusError.invalidQuantity(
                requested: segment, allowed: 1...LitaRegister.curveSegmentBases.count)
        }
        return try ModbusChunker.writeRegisters(
            address: base, values: registers, maxPayloadBytes: maxPayloadBytes)
    }
}
