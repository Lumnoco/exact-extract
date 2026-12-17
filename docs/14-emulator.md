# The machine + grinder emulator

Round-trip messaging with nothing switched on: send a command, have something
change, get a report back that says so.

This is a step beyond `SimulatedLitaPeripheral`, which answers Modbus
correctly and models **nothing** — registers hold what a test puts in them, and
starting a shot flips a coil. That is right for codec tests and cannot answer the
question above. The emulator adds a clock, a shot, a grinder, faults, and a
scale on the same timeline.

`SimulatedLitaPeripheral` is unchanged and still the right tool for codec-level
tests. The two now share one Modbus responder (`ModbusRegisterFile`) so they
cannot drift into two parsers.

---

## 1. What is real and what is invented

The single most important thing about this module.

**Status** is this table's own ladder, strongest first: **Executed** (run
against the machine's own firmware behaviour, the firmware check) · **Measured** (seen on our own
hardware) · **Captured** (emitted byte-for-byte from a recorded frame) ·
**`our-firmware-re`** (read out of the firmware image, never run or observed) ·
**Grounded** (the shipping codec, reused rather than reimplemented) · **Likely**
· **Guess** · **Invented**.

`our-firmware-re` is borrowed by name from `tools/open_questions.py`'s
`evidence_source` axis and carries the same meaning and the same rank there:
above `our-static-analysis`, below a live capture, and **never settling** a
claim on its own.

⚠️ It is a distinct rung rather than a shade of "grounded" because the
difference has bitten twice, both times in this project's own notes. The brew-trigger trace
recorded that coil `0x96` never reaches the STM32; it does, and the read was
missed because it sits at command-window offset zero. The basic-control-set work first named `0x9D`
as the channel-0 trigger off the same kind of reading; it is the `freeMode`
coil. Where a row's *behaviour* is Measured but its *explanation* is
`our-firmware-re`, both are stated, because only the first of them is evidence.

| Piece | Status |
|---|---|
| Modbus framing, CRC, exception rules | **Grounded** — the shipping `ExactExtractCore` codec, reused, not reimplemented |
| The `0x057C` register layout and scaling | **Grounded** — the telemetry-block decode; encoded by the exact inverse of the shipping decoder, and tested by round-tripping through it |
| `FF55` framing and checksum | **Grounded** — the FF55 heartbeat decode, pinned to `tests/vectors/ff55-frames.json` |
| The `FF55` status heartbeat | **Captured** — emitted byte-for-byte from the third-party frame in the vector file, never synthesised |
| The activity ping | **Measured** — Run 00. Fires on **connect**, payload `05`, with nothing sent. The prior-art review's "first Modbus activity" reading is falsified |
| Grind size / RPM payload (`0x20`) | **Grounded** — the live `grinder_settings_push` vector decodes to the values the vendor app's call site sends |
| Auto-link registers `0x01C8` / `0x01CA` / `0x01CB` | **Likely** — the grinder link-register map, recovered statically, never seen on a wire |
| `0x9A` link-mode payload | **Guess** — the command byte is confirmed, the payload is not. The raw bytes are kept so a test can assert on the frame instead |
| The `0x0259` heartbeat | **Measured** — our own 39-frame capture (Run 00), replacing the third-party one |
| The coil **press** (`FF00` then `0000`) | **Measured** — Run 04, and recorded in the vendor's own JS all along |
| `scenarios/captured-profiled-shot.json` | **Measured** — resampled from a real shot on our machine |
| `scenarios/single-shot.json` | **Invented.** See below |
| The **64-register FC03 cap**, and that exceeding it is answered with *silence* rather than an exception | **Executed** — the register-gap survey read it out of the STM32, the firmware check ran the firmware and confirmed 64 answers / 65 does not |
| Stage times are whole seconds, `× 1000` into a **16-bit** field, so **65 s is the ceiling** and above it wraps | **Executed** — an authored 600 s stage runs 10.18 s on the real firmware |
| `awaitTime` **extends** its stage rather than replacing its run time | **Executed** — the resident slot-2 curve spends 20 s in a stage authored 10 s + 10 s wait |
| The end marker is stage field `+4`, and a curve without one **never terminates** | **Executed** — state walks to 21 and sticks |
| A completed profile and a weight-terminated shot end in **different states** (101 vs 0) | **Executed** — the firmware check |
| Mode-2 stage field `+1` selects the pump set: 1 = brew pump, 2 = brew + pressure-regulated pump, anything else = **nothing runs** | **Executed** — the mode-2 frame investigation |
| The machine **validates nothing** a client writes — no range check, no address check | **Executed** — `0xFFFF` stored raw; register 4288 readable |
| Coils `0x97`/`0x98`/`0x99` start recipe slots 2/3/4, and all four brew triggers are toggles | **Executed** — the basic-control-set work; they were missing from the map entirely, so the emulator answered nothing where the machine would have brewed |
| Telemetry registers **9 and 10** are the volume and weight brew targets | **Executed** — the shot state-machine review; they were in the block we polled all along and the encoder left them at zero as "unmapped" |
| A write to `0xFF00` **echoes and then the machine goes away** | **Executed** — the register-gap survey; modelled as an echo followed by a dropped link on the next tick |
| FC01/03/05/06 require a frame of **exactly 8 bytes**, and a ninth is dropped in silence | **Executed** — the firmware-faithful emulator work; the CRC is recomputed over the padding, so this is the length gate and not the CRC check in disguise |
| FC10 requires `byteCount + 9 == frameLength`, in **both** directions | **Executed** — the firmware-faithful emulator work; this is the gate that eats the vendor app's own mode-2 stage frame (byteCount 12, length 19, required 21) |
| FC10 never checks its declared **quantity** against its byte count — a frame declaring 3 registers while carrying 2 is accepted and the echo repeats the lie | **Executed** — the firmware-faithful emulator work. ⚠️ **Not modelled**, and deliberately: this responder parses through the shipping `ModbusDecoder`, which cross-checks the two fields, and sharing one parser with the client is worth more than reproducing a quirk that lives below it. The divergence is asserted in `ModbusRegisterFileTests` so it is a stated fact rather than a gap mistaken for fidelity |
| Telemetry **freezes** when a shot ends rather than zeroing, and clears when the next shot starts | **Measured** — Run 04 §6, three independent ways (an idle machine reporting `12` a minute apart; a finished shot frozen at `51` for eighty seconds; Run 04b freezing at `6.7` while pressure still fell). The **mechanism** is `our-firmware-re` — see the row below |
| The two register banks, `0x2000007C` (Modbus-facing) and `0x20000078` (runtime), synced field-by-field by two firmware routines on their own schedules | **`our-firmware-re`** — read out of the image and the bank pointers resolved from its literal pool, but ⚠️ **not executed**. The firmware check drives the 1 ms tick and the main-loop step and neither populates the telemetry block: an 80 s shot leaves registers 1405–1425 flat zero in *both* banks, so whatever maintains them is in a periodic task that check does not reach. This is the **explanation** for the row above, not its evidence — the emulator would emit the same bytes if the explanation were wrong |

Some scenarios are measured and some are invented, and the machinery exists so
that the difference can never be lost:

- A scenario file **must** declare `provenance` (`fabricated` or
  `captured-from-hardware`) and a non-empty `basis`. `ScenarioLoader` refuses to
  load one that does not, and the refusal explains the rule rather than the
  decoder.
- `ble-emulator` prints a `*** SIMULATED ***` banner and the full basis on every
  run **for a fabricated scenario**, so a screenshot of a dashboard fed by one is
  self-incriminating. A `captured-from-hardware` scenario prints no such banner,
  because it is not a simulation of anything — it is a recording.
- ⚠️ A measured scenario can still have **unmeasured fields**.
  `captured-profiled-shot.json` leaves `pumpedVolumeMl` and `pumpActiveTime` at
  zero because the decoder did not recover them, and its `basis` says so in those
  words. "Captured" is a claim about provenance, not about completeness.

Things the emulator deliberately **does not** model, because doing so would
assert behaviour we have not established:

- **A thermal or hydraulic model.** Behaviour comes from a script, not physics.
- **The auto-grind closed loop.** `docs/11` §2 documents it but not where it
  runs, and the step size is unknown. The parameters and the grind history are
  recorded so a *client-side* loop can be tested against this.
- **Replies to `FF55` `0x82` / `0x8B`.** The response layout was never isolated
  ("unresolved — capture while pairing"). Inventing one would put
  bytes on the wire no machine has produced, and a client written against them
  would fail on hardware — the exact failure this module exists to prevent.
- **Registers 0, 3, 9, 10, 12, 14–17** of the telemetry block. Unmapped, left at
  zero. They are not zero on a real machine; we simply have no idea.
- **The bank sync itself.** The emulator models the *observable* consequence of
  the two banks — telemetry that freezes between shots — and not the two banks.
  Modelling the mechanism would mean choosing which fields each sync routine
  copies and how often it runs, and nothing we can run checks any of that
  (see the table). A second bank that guesses its own refresh schedule would be
  invented behaviour wearing a firmware citation, which is worse than no bank at
  all.
- **Which telemetry registers freeze, beyond the clock.** Register 1 is the one
  anybody has watched. Volume, weight and pump-active time are held **by
  analogy**, the same call `DemoMachineDriver` documents at length: a counter
  that survives its shot is the behaviour there is evidence *for* on the one
  register anyone measured, and inventing the opposite for its neighbours would
  be choosing the shape known to be wrong somewhere.

---

## 2. Layout

```
ExactExtractEmulator (library)          BLEEmulator (macOS executable)
├── Scenario / ScenarioLoader           └── PeripheralHost — CBPeripheralManager
├── TelemetryEncoder                        advertising the real Lita GATT
├── EmulatedLita   ── PeripheralLink
├── EmulatedMilo   ── state behind the Lita
├── FaultProfile / FaultEngine / SeededRandom
└── EmulatorBench  ── machine + grinder + scale on one clock
```

Two front ends over one device model:

- **In process.** `EmulatedLita` conforms to `PeripheralLink`, so everything
  above the radio — `LitaClient`, `CommandQueue`, `MachineReducer`,
  `ShotRecorder`, the app's own view models — runs against it unchanged and
  deterministically.
- **Over the air.** `ble-emulator` stands the same emulator up as a real GATT
  peripheral, covering what no in-process test can reach: advertising,
  discovery, characteristic properties, notification subscription, MTU. Those
  are exactly the layers the notify-subscription fix got wrong.

---

## 3. Running it

### In a test

```swift
let bench = EmulatorBench(scenario: try shippedScenario())
try await bench.connect()
try await bench.startShot()
await bench.step(by: 40)          // virtual time; no sleeping
```

`step(by:)` emits reports at their cadence relative to *emulator* time, not once
per call, so a caller stepping in one-second slices still produces ten telemetry
frames per second of scenario.

⚠️ **A big step overruns the notification stream, on purpose.**
`InboundFrameBroadcaster` buffers `.bufferingNewest(64)` — a live telemetry
consumer should see recent frames and drop stale ones rather than grow without
bound. `step(by: 40)` emits several hundred frames faster than any consumer
drains them, so the early ones are **discarded before anything can read them**.
That is the streaming layer behaving correctly, not the emulator losing data.

So: step in small slices if you are asserting on the *stream*, or assert on
`machine.responseLog`, which is unbounded and records everything the machine
reported. CI caught this twice in one afternoon — once as a race on the
collector, then again as a wait for frames that had already been dropped.

### Against the app, over the air

```bash
tools/ble-emulator.sh --seconds 600
```

It advertises as `WDG_Data_EMU`, which carries a `WDG_Data` prefix so
`BLEScanMatcher` matches it. It advertises the **local name only, no service
UUID** — the scan-prefix and characteristic check found the vendor app scans with `withNamePrefix` and an empty
`withServices` because the Lita does not advertise its 128-bit service.
Advertising ours would let a client that filters by service UUID work here and
fail on the machine.

**First run needs a permission click.** macOS raises a one-time Bluetooth prompt
for this bundle id. Until it is answered the radio sits at state `unknown` and
the emulator advertises nothing — it does not fail, it just never starts. The
emulator says so after four seconds. Allow it, or enable `ble-emulator` under
System Settings → Privacy & Security → Bluetooth.

**One radio advertises one name**, so the executable hosts one device. For a shot
that drives machine, grinder and scale together, use `EmulatorBench` in process.

---

## 4. Scenarios

Two timelines, because the two clocks are different things:

- `idle` — indexed by time since the emulator started.
- `brew` — indexed by **shot-elapsed** time, and it only advances once the client
  writes coil `0x0096`.

That split is what makes the round trip real. The app's own start command
advances the brew timeline, so a test that never sends one never sees a shot, and
a test that sends a stop mid-curve gets a shot that really stops there. Running
off the end of the brew timeline ends the shot and clears the coil, so a client
polling coil state sees the same ending the telemetry shows.

Values are written in **decoded units** — `9.0` bar, not `90`. `TelemetryEncoder`
applies the register scaling on every tick, so a scaling mistake fails a test
rather than hiding in a data file. Numeric fields interpolate linearly;
`warningNumber` steps, because blending warning 2 and warning 6 would report
warning 4, which indexes a different message entirely. Sampling past the last
keyframe **holds** rather than extrapolating — a linear extrapolation of a
pressure ramp reaches 40 bar in a minute.

The shipped scenario is `scenarios/single-shot.json`.

---

## 5. Faults

Every fault is drawn from a seeded PRNG, so a red run replays exactly from its
seed. A fault injector on `SystemRandom` gives a test that fails once and passes
on rerun, which trains you to hit rerun — worse than no fault injection at all.

| Fault | What it models |
|---|---|
| `notificationDropProbability` | A lost ATT notification. Unacknowledged at the protocol level, so a lost one is simply never mentioned again — a client that waits forever is the bug |
| `checksumCorruptionProbability` | Corrupts the trailing checksum only, leaving framing intact, so the **only** thing that can reject the frame is a checksum test. A client that skips one accepts it — that is the finding |
| `exceptionResponseProbability` | `serverDeviceBusy`, injected **after** the write has been applied: the command landed and the client was told it did not |
| `responseLatency` | Real time, not scenario time — the one non-deterministic knob |
| `dropAtSeconds` | A radio failure mid-scenario, not a hangup |
| `maximumWriteLength` | A hostile ATT MTU, for `ModbusChunker` |

The reason this is in the first cut: The stranded-command fix was a mid-flight disconnect
stranding queued commands that replayed on reconnect — including
`writeCoil(0x0096, on: true)`, which starts a shot. That bug was found by
reading, because nothing could produce the conditions. Now something can.

---

## 6. Open questions this would answer with one capture

- ~~Whether `0x057C` reporting survives a BLE drop~~ and ~~whether register 0
  self-clears~~: answered on hardware 2026-10-07. The machine never pushes
 , `0x057C ← 1` is the vendor's detection latch and reads back `0`,
  and any other value stays (`LITA-057C-LATCH-CLEARS`). Both
  emulators model that.
- The `FF55` `0x82` / `0x8B` response layouts, and the pairing write.
- The eleven unidentified heartbeat payload bytes.
- Whether the auto-grind loop runs on the machine or in the app.

All of them are the hardware capture sessions.

## 7. What this emulator structurally *cannot* prove

Section 6 lists questions one capture would answer. This section is different
and more uncomfortable: it lists things the emulator will **agree with us
about even when we are wrong**, and will go on agreeing with forever.

`TelemetryEncoder` is, by its own doc comment, "the exact inverse of
`LitaTelemetryDecoder.decode`", and the tests round-trip it through that same
decoder. A round trip through an inverse proves self-consistency and nothing
whatsoever about the machine. Both halves read the same table, so both halves
are wrong together, silently, and every test still passes.

Concretely — **every emulator and simulator test would still be green if any of
these were false**:

1. **Register index → field mapping.** Offsets 1, 2, 4, 5, 6, 7, 8, 11, 13, 18,
   19, 20 and 21 are shared between encoder and decoder. Swap any two and they
   swap on both sides.
2. **Scale factors** (÷10 vs raw, per register). Same shared table, same
   symmetry.
3. **`isFastTime` / `isFastSpeed` / `hasScale`.** The encoder takes the same
   `TelemetryFlags` the decoder does. These are the three flags
   `LitaTelemetry.swift` correctly refuses to give defaults to, and they cannot
   be read over BLE — so a wrong guess is a silent 10× error in everything
   displayed *and everything recorded*. See the telemetry-scaling work.
4. **One notification == one complete frame.** The simulator broadcasts whole
   frames by construction; the real radio is an ESP32-S3 UART bridge that may
   not. The frame-reassembly seam.
5. **The negotiated MTU and the write mode.** The simulator answers
   `maximumWriteLength()` from a stored integer. This is exactly why the `min()`
   bug needed real hardware to find.
6. **That a fragmented FC16 curve write is accepted.** `ModbusRegisterFile`
   takes any FC16 at any address. The fragmented-write question.
7. **Reply ordering and latency.** The simulator answers synchronously and in
   order. A UART bridge need not.
8. ~~**Whether `0x057C` reporting survives a drop, and whether register 0
   self-clears.**~~ Settled by the 2026-10-07 bench (see §6); the emulators
   follow the machine.

### Why the provenance machinery does not cover this

`ScenarioLoader` refusing an unlabelled scenario, and the `*** SIMULATED ***`
banner, are genuinely good and should be kept. But they defend against a
different failure: *presenting fabricated data as real*. The failure above is
*both sides of a round trip sharing the same wrong belief*, which no amount of
provenance labelling detects. The second is the one that will bite.

### The instruments that can settle these

- `FlowScalingCheck` (`LitaTelemetry.swift`) is the right detector for 1–3 and
  currently **has no trigger**. Wire it to the first real shot and make it
  shout — the telemetry-scaling work.
- A raw frame journal with per-frame decode outcomes, exportable from the phone,
  covers 4 and 7 — the logging work. Without it the only symptom is a bare timeout.
- `LinkDiagnostics` (`PeripheralLink.swift`) already models everything needed
  for 5 — negotiated MTU both ways, chosen write mode, per-characteristic
  notification counts. It has no screen.
- 6 is on the Run 06 sheet in a research note that is not in the public release.

**Rule of thumb for anyone reading this before a hardware session:** a green
emulator suite means the code is internally consistent. It is not evidence about
the machine, and it must never be cited as such in a findings document.
