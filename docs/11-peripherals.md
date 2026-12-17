# Peripherals in Scope — Bookoo Themis Ultra scale + Wendougee Milo grinder

Both are **in scope** for the custom app. The Lita acts as a BLE hub: the vendor
app pairs the scale and grinder *to the Lita*, and drives them via Modbus writes to
the Lita — it does **not** connect to them directly. Our app can do the same, and
can additionally talk to the scale directly (well-documented open protocol) so we
own the weight/flow stream regardless of the Lita.

---

## 1. Linkage architecture (from the official app's behaviour)

```
  our iOS app ──BLE/Modbus──> LITA ──BLE (machine-to-machine)──> MILO grinder
                               └────BLE (machine-to-machine)────> Bookoo scale
```

- `linkable_setting/linkable_params` (class `UnionParamsLogic`): pair/unpair an
  "external link device" (scale or grinder) by `BleActionService.assemblyHexCommonWrite`
  — i.e. writing the device id + link config to the **Lita** as Modbus, with a
  retry key/timer. `refreshExternalLinkIds` syncs the linked-id list.
- Link modes (strings): `linkAutoLinkOpen` (auto: grind→brew chain runs itself),
  `linkOperateLinkOpen` (manual/operate), `linkScaleOpen` (scale linkage on).
- Grinder connection state is polled from the Lita (`checkMiloConnection`) and its
  status surfaces in Lita telemetry: `grind_idle` / `grind_link`, "Adjusting grind",
  "Grinding in progress", "Coffee grinder error", "Paused".

## 2. "Shot profile drives the grinder" — confirmed feature

Vendor marketing (jcoffee / vellutto listings): *"When paired with a LITA BA/LA or
DATA S, selecting a brew profile on the machine sends the matching grind size and
RPM straight to the MILO … linked grinding curves automatically adjust grind size
and motor speed based on the selected espresso profile."*

In the official app (class `SetLinkLogic`):

| Method | Meaning |
|---|---|
| `updateGrindingSize` | per-curve target **burr spacing** (Milo range 0–600 µm, 64 mm flat burrs) — ⚠️ see the note below |
| `updateGrindingSpeed` | per-curve **RPM** (motor speed) |
| `updateCurvesTargetTime` | target extraction time for this curve |
| `updateSettingErrorTime` | acceptable deviation from target time |
| `updateSettingErrorCount` | # consecutive out-of-range shots before auto-adjusting |
| `_updateLinkSetting` | writes the link config to the Lita (`setLinkSetData` → Modbus, `upplowByte` hi/lo split) |
| `loadGrindHistory` | `MiloRecord` / `GrindHistoryItem` log |
| `onSingleGrindTap` / `testGrindRun` | trigger a single-dose test grind |
| `isAllConnected` | Lita + Milo (+ scale) all linked |
| `runGraininess` | the grind value actually sent for the run |

⚠️ **The µm figure is BURR SPACING, not resulting particle size** (owner,
confirmed on hardware 2026-09-04; see a research note that is not in the public release).
The vendor's vocabulary — `graininess`, `updateGrindingSize`, "grind fineness" —
blurs the two. The gap between the burrs is the setting; the particle-size
distribution is a consequence of it plus the beans and the burr geometry. Quote
the vendor's names when describing their app, but **never label this number
"grind size" anywhere a user or a shot record will read it.**

**Auto-grind closed loop** (strings: *"The grind size is automatically calibrated
according to the time of coffee extraction"*): after each shot, if extraction time
is off `targetTime` by more than `errorTime` for `errorCount` shots in a row →
step grind finer (ran fast) or coarser (ran slow). Simple; reimplementable
client-side.

Also present: **9 time-based dosing presets** on the Milo, `set_single_grind_component`
with `rpm` + "Single Dose", `grindingThickness`.

Milo register addresses on the Lita: not yet isolated (writes go through
`assemblyHexCommonWrite`/`setLinkSetData` with a computed base — likely in the
settings block or a dedicated link block). Pull from a capture.

## 3. Bookoo Themis Ultra — BLE protocol (OFFICIAL, open)

Source: `github.com/BooKooCode/OpenSource` → `bookoo_ultra_scale/protocols.md`
(cloned to `research/bookoo-opensource/`, updated 2026-08-12). All 16-bit UUIDs on
the standard `0000xxxx-0000-1000-8000-00805F9B34FB` base.

| | |
|---|---|
| Service | `0x0FFE` |
| Weight/data char | `0xFF11` — **`[read, write, notify]`** |
| Command char | `0xFF12` — **`[read, write, notify]`** |

⚠️ **Both characteristics advertise read + write + notify** — measured on a
Themis Ultra (`BOOKOO_SC_U 123456`) 2026-09-01, not read off a datasheet. This
table previously called `FF11` "notify" and `FF12` "write", which is what we
*use* them for, not what they *are*.

🚨 **We subscribe to BOTH, and this paragraph used to say `FF11` only.** It read:
*"probed three times, including runs that wrote a tare: every frame arrived on
`FF11`, zero on `FF12`"* — a true observation and a false generalisation. Those
runs never sent a command `FF12` answers. See **"`FF12` is a request/response
channel"** below; it carries the serial number, the dose readback and unsolicited
state pushes.

**Most commands still get nothing back.** A `tare` does land — the scale beeps —
and there is no reply on either characteristic, so for `tare`, `stopTimer` and
`resetTimer` a Bookoo command really is fire-and-forget and must be confirmed
from the weight stream. A `withResponse` write gives delivery and nothing more.
The exceptions are `setDoseWeight` (echoes on `FF11`) and the three `FF12` query
commands below.

### `setDoseWeight` works, and it **is** acknowledged

`setDoseWeight` (`0x0D`, grams ×10 big-endian) tells the scale the input dose so
it can show a brew ratio on its own display. Measured on a Themis Ultra
2026-09-01 — it works, and unlike every other command it gets a real reply:

```
[3542ms] writing 6B  03 0A 0D 00 B4 B0     <- setDoseWeight(18.0 g)
[3751ms] notify 20B  powder 18.00 g        <- ~210 ms
...
[1493ms] writing 6B  03 0A 0D 00 C8 CC     <- setDoseWeight(20.0 g)
[1700ms] notify 20B  powder 20.00 g        <- echoes the new value
```

The reply is a **`03 0F` powder-weight frame on `FF11`** — the message type
`BookooDecoder` already models as `powderWeight`. It echoes the value that was
set, so it confirms *what* was applied and not merely that something was.

**Powder frames are never spontaneous:** six seconds of idle listening produced
zero. So a powder frame is unambiguously a response.

> 🚨 **Superseded on the `FF12` half — see "FF12 is a request/response channel"
> below.** `FF12` does notify; we had only ever listened to it while idle. The
> rest of this box is still correct: `setDoseWeight` gets a real echo on `FF11`,
> and `tare` / `stopTimer` / `resetTimer` get nothing anywhere.

> ⚠️ This revises the section above. "The scale has no application-level
> acknowledgement channel" was too strong. `setDoseWeight` gets a real echo on
> `FF11` as a **distinct message type**; `tare`, `stopTimer` and `resetTimer`
> get none and must be confirmed from the data stream. The right mental model is
> not "acks or no acks" but **"several message types across two channels, some of
> which are replies"** — the second half of that sentence is the part we got
> wrong twice, first by assuming one channel and then by assuming the other was
> silent.

**What consumes this.** `ScaleDoseTracker` correlates the echo with
the write. Three things it encodes that are easy to get wrong:

- The echo is compared against `BookooCommand.quantisedDoseGrams(_:)`, **not
  against the requested grams**. The wire carries grams ×10, so a request of
  18.04 g leaves as 18.0 g and the scale echoes 18.00 — obedience, not
  disagreement. Both numbers come from one implementation so they cannot drift.
- **Silence past a 2 s deadline is a verdict, not a timeout error.**
  `setDoseWeight` wants firmware ≥ V3.2.4 beta / V4.0.0 and an older scale is
  expected to ignore it with no error and no echo, so absence is the only signal
  that firmware floor was hit. `SimulatedBookooScale.setRespondsToDose(false)`
  models that scale, because otherwise the one failure expected in the field
  would be the one path with no test.
- The tracker **resets on link drop**. The dose is state held inside the scale,
  it powers off after ~15 minutes, and it comes back holding nothing we told it
  about the *session* — so the
  app re-sends on the link becoming ready rather than assuming.

**Whose dose wins: the app's.** A value set on the scale by hand is overwritten
without asking. Decided rather than defaulted — the app is where the shot is
recorded, and a scale display disagreeing with the archive is worse than a
hand-set value being replaced. Nothing downstream reads what this overwrites,
because:

The 20-byte weight frame carries **no ratio field** — see `BookooWeightReport`.
So the ratio the scale computes is for its own display only, and an app wanting
a ratio computes it from dose and weight itself, which is what
`RecordedShot.brewRatio` already does. Setting the dose on the scale
is about the *scale's* screen being right when someone glances at it.

### The full GATT tree, and the one characteristic never to write to

`tools/ble-probe.sh --profile bookoo --gatt` surveys every service and
characteristic rather than the three the profile names. Read-only: it discovers,
and reads values only where `read` is advertised.

```
GATT survey of BOOKOO_SC_U 123456 — 3 characteristics
  service 0FFE
    FF11  [read, write, notify]
    FF12  [read, write, notify]
  service FE59
    8EC90003-F315-4F60-9FB8-838830DAEA50  [write, indicate]
```

🚨 **`FE59` is Nordic Semiconductor's DFU service, and `8EC90003-…` is its
Buttonless DFU characteristic. NEVER WRITE TO IT.** A single byte there reboots
the scale into its bootloader, where it is no longer a scale until a firmware
image arrives or it times out. This is the Bookoo's counterpart to the Lita's
destructive registers — and it is *worse* in one respect: those need an arming
write, this is one byte with no ceremony.

It is deliberately **not** in `BLEDeviceProfile.bookooScale`, so nothing in the
app can reach it by accident. The profile names three UUIDs and
`CoreBluetoothCentral` discovers only those, which is exactly the property that
makes a narrow profile worth keeping.

Two other things the survey settles:

- **The scale is a Nordic nRF5x part**, not Espressif like the Lita's radio
 . Different silicon, different OTA path, and any evergreen thinking
  about the scale should start from Nordic's Secure DFU rather than YMODEM.
- **There is no Device Information Service (`180A`).** So the firmware revision
  is *not* readable over GATT, and the Bookoo and Milo BLE survey's firmware floor cannot be settled
  that way — it needs the vendor app's own device-info screen. Worth knowing
  before someone goes looking for the cheap route, as I did.

ℹ️ The GAP/GATT services (`1800`/`1801`) do not appear because CoreBluetooth
hides them from applications. Their absence here is an Apple policy, not a
finding about the device — an iOS/macOS capture reads the device name through a
path the app never sees.

### ⚠️ `peripheralNotFound` — asleep, or off?

The handbook line has been *"the scale sleeps after ~15 min and reports
`peripheralNotFound`, which reads like a code failure and is not — tap it"*.
That is only half right, and the missing half costs scans.

`off15m` in the weight line is Bookoo's **automatic shutdown** duration, not a
standby timer — their own command table calls it *"the automatic shutdown
duration from 5-30 minutes"*. Past it the scale is **off**, and tapping the pan
does nothing because there is nothing running to notice the tap. It needs the
**power button**.

So: `peripheralNotFound` **inside** the window is usually a sleepy radio and a
tap wakes it; **past** the window the device is powered down and only the button
brings it back. Retrying is the wrong move in both cases and definitely in the
second — three consecutive 16-second scans were spent learning this.

Note what survives the power cycle and what does not. **Settings persist**: the
dose read back as `18.00 g` after a full off/on cycle. The *session* — timer,
tare, anything mid-flight — does not.

### `setDoseWeight` confirmed against the vendor app's own bytes (2026-09-02)

A third capture caught the vendor app setting four different doses. Every frame
matches what `BookooCommand.setDoseWeight` builds, byte for byte, and every echo
decodes to the value asked for:

| command | ×10 sent | grams | echo `u24` | ×100 | latency |
|---|---|---|---|---|---|
| `03 0A 0D 00 C8 CC` | 200 | 20.0 g | 2000 | 20.00 g | 46 ms |
| `03 0A 0D 00 DC D8` | 220 | 22.0 g | 2200 | 22.00 g | 58 ms |
| `03 0A 0D 00 F0 F4` | 240 | 24.0 g | 2400 | 24.00 g | 62 ms |
| `03 0A 0D 00 B4 B0` | 180 | 18.0 g | 1800 | 18.00 g | 66 ms |

This is the strongest evidence in the whole peripheral map: **nothing about
these bytes was generated by the code they validate.** The ×10-out / ×100-back
asymmetry is now confirmed four times over, and the echo arrives on **`FF11`**
(handle `0x0013`), not on the characteristic the command went to — exactly as
The scale-dose work modelled it.

> ⚠️ **The latency is a property of the host, not the scale.** We recorded
> ~190 ms for this exchange from the Mac via `ble-probe`; the phone sees
> **46–66 ms**, three to four times faster. Different BLE stack, different
> connection interval.
>
> That matters beyond curiosity: **the ~270 ms tare latency quoted as a term of
> `systemLag` was also measured from the Mac**, and the app runs on
> the phone. Calibrating stop-at-weight against Mac-measured numbers would bake
> in a lag the shipping configuration never sees. Re-measure on the device.

### 🚨 The auto-mode settlement has never been seen

`03 0D` is decoded from Bookoo's specification and **no capture has ever
contained one**:

| capture | message types | weight range | `03 0D` |
|---|---|---|---|
| vendor app, session 2 | `0B` `0C` `0E` `10` | **1288.5 g** | no |
| vendor app, session 3 | `0B` `0F` `10` | 0.1 g | no |
| our probe, 120 s listen | `0B` only | water poured, flow-rate mode | no |

The first row is the load-bearing one: that is the **vendor's own app**, driving
the scale through heavy pan activity, and it never produced an auto-mode event
either. So this is not a gap in our client.

**Auto mode needs something we have not done.** Being in flow-rate mode and
receiving a pour is not sufficient. Candidates, untested: a separate auto-mode
enable in the app (the mode *enable* list is only Weighing / Flow Rate / Ratio,
with no "auto"), a firmware floor, or a start condition we are not meeting.

⚠️ **Consequence for anything built on it.** `BookooSettlement` is the only
decode in the codec with no captured frame behind it — everything else here was
confirmed by making a value move. Bookoo's document has already proven
incomplete twice (buzzer range, and two end conditions against the app's three),
so a spec-only decode of a frame nobody has observed is a hypothesis with types
attached. `ShotRecorder` and `RecordedShot` must keep deriving their numbers
from the **weight stream**, which is confirmed, and must not wait on a
settlement that may never arrive.

### The auto-mode settlement payload was documented all along

`BookooMessage.autoMode` decoded the state byte and threw the rest away, with a
comment saying *"`docs/11` describes the settlement payload but gives no byte
offsets"*. **`docs/11` is this file — our own summary of Bookoo's
`protocols.md`, which specifies every offset.** We cited the summary, found it
lacking, and never reopened the source sitting in `research/bookoo-opensource/`.

| byte | field |
|---|---|
| 2 | event state (`00` stopped, `01` started, `02` ready, `03` exit ready, `04` exit done) |
| 3–5 | milliseconds, `u24` |
| 6 | weight sign (ASCII `+`/`-`) |
| 7–9 | grams ×100, `u24` |
| 10 | result sign |
| 11–12 | **average flow rate *or* ratio** ×100, `u16` |

⚠️ **Byte 11–12 is one field carrying either quantity**, per Bookoo's own
wording, presumably chosen by the scale's mode — which nothing in the frame
reports. `BookooSettlement.flowOrRatioResult` deliberately keeps the ambiguous
name rather than picking one: a fifty-fifty guess would produce a plausible
number under the wrong label, which is exactly how `pumpedVolumeMl` nearly
became yield. `RecordedShot.brewRatio` stays the source of truth.

An all-zero payload decodes to **no settlement**, not a 0.00 g shot. "This event
carries nothing" and "the shot yielded nothing" are different claims and only
one of them is about coffee.

⚠️ **The lesson, which is not about this scale.** When a doc of ours says
something is unknown, check whether it means *unknown* or merely
*unsummarised*. This sat undecoded for weeks behind a comment that sounded
authoritative and was describing our own note-taking.

### `FF12` is a request/response channel (corrected 2026-09-02)

**We said for a day that `FF12` never notifies. It does.** The correction came
from an iOS PacketLogger capture of the **vendor app** driving the scale — the
first time anything but our own code has been watched talking to it.

Handle `0x0010` is `FF12`, the characteristic we write commands to. Three
command/reply pairs, none of which we send:

| write | reply | latency | payload |
|---|---|---|---|
| `03 0A 0A 00 00 03` | `03 0C` | ~59 ms | `01 90` + ASCII **`SN0000a0aaa0a0`** + `00` |
| `03 0A 0F 00 00 06` | `03 0E` | ~56 ms | `02 05 01 01 00…` |
| `03 0A 14 00 00 1D` | `03 10` | ~56 ms | `01 02 00 02 00 07 08 00…` |

All checksum-valid. **Commands `0x0A`, `0x0F` and `0x14` are not in the command
table above** — they were never in it, and we would not have found them by
sending the ones we knew.

`FF12` also pushes **unsolicited**: a second `03 0E` arrived 9.7 s after the
last write with byte 2 changed `02` → `00`, so this is a state-change channel as
well as a reply channel.

**`03 0E` — the mode configuration. Byte 3 confirmed 2026-09-02.**

Byte 3 is a **bitmask of the modes enabled in the vendor app**, watched moving
against changes the owner made there:

| byte 3 | bits | enabled |
|---|---|---|
| `05` | `101` | Weighing + Ratio |
| `04` | `100` | Ratio only |
| `07` | `111` | all three |

**bit 0 = Weighing, bit 1 = Flow Rate, bit 2 = Ratio** — the order the app lists
them. Three distinct values each matching a state described independently, and
`0x07` was a *stated prediction* before the run that produced it rather than a
reading explained afterwards. Unknown bits are preserved, not masked off: a
firmware with a fourth mode must not read as fewer modes than are enabled.

**Byte 2 is the mode the scale is currently in.** Confirmed the same way, with
the mode known *before* each run:

| scale shows | byte 2 |
|---|---|
| Weighing | `0x00` |
| Ratio | `0x02` |

The index matches the bit position in the mask, so **Flow Rate = `0x01` is the
only assignment consistent with both halves** — and it is the one value here
inferred rather than observed, which `BookooMode.flowRate` says in its own doc
comment. An unrecognised value is preserved as `.other`, never defaulted to
weighing: reporting the scale as being in a mode it is not in is worse than
admitting we do not know.

In the decisive run byte 2 moved `02`→`00` while the mask held at `07`, so the
two fields moved independently and neither reading is propping up the other.

This also retires a loose end: the unsolicited `03 0E` in the vendor capture
carried `0x00` and had been filed as an unexplained state change. The scale was
in weighing mode.

**What byte 2 is not:** the **buzzer level**. Byte 2 was `02` while the buzzer
was on 2, which is exactly the sort of coincidence that becomes a belief. Set
the buzzer to 5 — confirmed by `bz5` in the same run's weight line — and `03 0E`
did not move. Byte 3 is not the **battery** either: 80 % in every capture
spanning its `05`→`04` change.

Bytes 4–5 are `01 01` in everything seen. Untested candidates from the app's
settings screen: the auto-mode flow-vs-ratio choice, the end condition, flow
smoothing, anti-mistouch.

⚠️ **Method note, learned the hard way twice.** `ble-probe`'s weight line prints
`bz<level> sm<smoothing> off<minutes>` so a run carries both the stimulus and
the scale's own confirmation of it. **An unchanged frame only means something
when the stimulus is known to have been applied** — two "mode button" runs here
produced unchanged frames that were uninterpretable, because nothing in the
output said whether the button had been pressed. Prefer a stimulus the same run
can verify.

**Decoded so far:** only `03 0C`, the serial number, whose payload is legible
ASCII. `03 0E` and `03 10` stay `.unrecognised` — carried with their bytes, not
named. Naming a frame whose meaning is unknown would put structure in the model
that nothing established.

> ✅ **`03 10` carries the configured dose. Confirmed 2026-09-02 by changing it.**
>
> | dose | frame | bytes 6–8 |
> |---|---|---|
> | 18 g | `03 10 01 02 00 02 00 07 08 00…00 1D` | 1800 |
> | 20 g | `03 10 01 02 00 02 00 07 D0 00…00 C5` | 2000 |
>
> `setDoseWeight(20.0)`, then re-send `03 0A 14 00 00 1D`. **Exactly one payload
> byte moved** — byte 8, `0x08` → `0xD0` — plus the checksum. Four static
> observations had all read 1800 while the dose happened to be 18 g and could
> only ever have *suggested* this; the change is what pins the meaning and the
> offset together.
>
> Decoded as a **u24 at byte 6**, grams ×100. Reading it as a u16 at byte 7 fits
> the evidence identically — byte 6 could only go non-zero at 655.36 g, past
> what the scale weighs — so the two agree for every dose that can exist and the
> choice is arbitrary. u24 matches the shape `03 0F` already uses for the same
> quantity.
>
> Bytes 2–5 are `01 02 00 02` in every frame at both doses. Still unknown, still
> not guessed at.
>
> **This is a readback**, which is the useful part: it is the only way to ask the
> scale what dose it currently holds rather than telling it. Relevant to
> The scale-dose work's "whose dose wins" — the app can now *check* instead of assuming.

### The timer is a state machine, and `resetTimer` is not unconditional

Measured on a Themis Ultra 2026-09-01. **`resetTimer` (`0x06`) is silently
ignored while the timer is running** — no error, no ack, the clock simply keeps
counting:

```
[2722ms] writing 6B  03 0A 06 00 00 0F   <- reset, timer running
[2871ms] notify 20B   23.8s
[3500ms] notify 20B   24.4s              <- 780 ms later, still climbing
```

Stop it first and the same command works:

```
[4601ms] writing 6B  03 0A 05 00 00 0C   <- stop
[4749ms] notify 20B   43.7s
[4868ms] notify 20B   43.8s              <- frozen, ~270 ms
...
[2503ms] writing 6B  03 0A 06 00 00 0F   <- reset, timer stopped
[2712ms] notify 20B    0.0s              <- ~210 ms
```

So the required sequence is **stop → reset**, and a client that sends a bare
`resetTimer` mid-shot will believe it worked. There is nothing on the wire to
say otherwise; the only evidence is the clock continuing to tick.

### Command semantics, measured

Every row observed on a Themis Ultra 2026-09-01. The two columns matter because
three of these behave differently depending on the state they arrive in — which
is not something the command names suggest.

| Command | From stopped / zero | From running | Latency |
|---|---|---|---|
| `tare` `0x01` | zeroes the reading | same | ~270 ms |
| `startTimer` `0x04` | starts counting | **no-op** — clock continues unbroken | ~270 ms |
| `stopTimer` `0x05` | — | freezes the clock | ~270 ms |
| `resetTimer` `0x06` | (already zero) | **silently ignored** | ~210 ms |
| `tareAndStartTimer` `0x07` | starts from zero | **restarts from zero** | ~240 ms |
| `setDoseWeight` `0x0D` | echoes a `powder` frame | same | ~190 ms |

`tareAndStartTimer` observed against a running clock:

```
[3187ms] writing 6B  03 0A 07 00 00 0E
[3337ms] notify 20B   35.8s      <- still the old count
[3423ms] notify 20B    0.0s      <- restarted
[3634ms] notify 20B    0.1s      <- and counting
```

**This resolves the auto-start worry.** `tareAndStartTimer` is *unconditional*:
whatever state the timer was in — stopped, running, mid-count — it ends up
running from zero. So a spurious auto-start before a shot cannot corrupt the
recording, because the command we send at shot start re-zeros regardless.

Better still, the reset produces a **backwards jump** in the clock, and
`ShotRecorder` already treats a backwards-moving timer as the start of a new
series. The behaviour we want falls out of the command we were already sending.

⚠️ The contrast worth remembering: `startTimer` on a running clock does
**nothing**, while `tareAndStartTimer` restarts it. Reaching for the
narrower-sounding command is the mistake — at shot start, send `0x07`.

⚠️ **The timer was found already running before any timer command was sent** —
3.3 s on the clock when `startTimer` first went out, having only ever sent a
`tare`. The likeliest explanation is that the scale auto-starts its timer on a
weight change (the 202 g test load being placed or removed), which is a
documented Bookoo behaviour class. **Unverified**, and it matters: The scale-wiring work sends
`tareAndStartTimer` at shot start, and what that does to an already-running
timer is unknown. `ShotRecorder` treats a timer going *backwards* as the start
of a new series, so a spurious auto-start is not harmless.

### …but a tare **is** confirmable, from the weight stream

Measured with a 202.10 g load on the pan:

```
[2498ms] writing 6B  03 0A 01 00 00 08
[2676ms] notify 20B  202.10g      <- still the old reading
[2766ms] notify 20B    0.00g      <- tared
```

**~270 ms from write to effect, visible in the second frame after the write.**
The load is still on the pan, so this is not the scale settling — it is the
zero point moving.

So the absence of an ack channel matters less than it first appears. The
confirmation is a **discontinuity in the weight stream**: a drop to ~0.00 g
within a frame or two of the write, while the physical load is unchanged.

The one case it cannot confirm is a scale already reading ~0.00 g — and that is
exactly the case where a failed tare does no harm. Worth stating plainly because
the tempting design is to give up on confirmation entirely.

Consequences for `StopAtWeightController` and the scale-wiring work:

- `tare` **can** be confirmed: watch for the drop, with a timeout of a few frame
  periods. Do not treat `withResponse` completing as the command having worked —
  that is delivery, not action.
- Retrying is safe only for idempotent commands. `tare` is; `startTimer` is not.
- The ~270 ms figure is a real, measured component of the stop-at-weight work's `systemLag`,
  which has otherwise never been measured. It is the command path only —
  scale-reporting latency and the machine's own valve delay are separate terms.

The same class of mistake on the Lita was the notify-subscription fix, and it cost a working
client — this table used to describe our *usage* as though it described the
hardware.
| Checksum | XOR of all preceding bytes |

### Weight notification — `03 0B`, 20 bytes

| Bytes | Field | Encoding |
|---|---|---|
| 1–2 | header `03 0B` | |
| 3–5 | milliseconds | u24 big-endian |
| 6 | weight unit | 01 = g, 02 = oz |
| 7 | weight sign | `+` / `-` |
| 8–10 | **weight ×100** | u24 big-endian → grams |
| 11 | flow sign | |
| 12–13 | **flow rate ×100** | u16 big-endian → g/s |
| 14 | battery % | |
| 15–16 | standby time (min ×10) | u16 |
| 17 | buzzer gear | |
| 18 | flow-smoothing flag | |
| 19 | 00 | |
| 20 | checksum | XOR |

### Commands — `03 0A <cmd> <d2> <d3> <xor>`

| cmd | action |
|---|---|
| `01` | tare (ignored in auto mode) |
| `02` | beep level (d3 = 0–5; 0 = mute) |
| `03` | auto-off minutes (d3 = 5–30) |
| `04`/`05`/`06` | timer start / stop / reset (timing & ratio modes only) |
| `07` | **tare + start timer** (recommended) |
| `08` | flow smoothing on/off (d2 = 0/1) |
| `09` | calibrate (weight mode only) |
| `0B` | auto-mode stop condition (d2: 0 = flow stops, 1 = container removed) |
| `0D` | **set powder/dose weight** (d2,d3 = grams ×10, big-endian) — FW ≥ V3.2.4 beta / V4.0.0 |
| `15` | shutdown — FW ≥ V4.0.0 (not while charging) |

### Auto-mode event — `03 0D` (FW ≥ V4.0.0)

The scale itself detects brew start/stop and emits: `00` stopped · `01` started ·
`02` ready · `03` exit-ready · `04` exit-done, plus settlement data (final weight,
and **avg flow rate or brew ratio = liquid ÷ powder ×100**).

### Powder-weight notification — `03 0F` (FW ≥ V3.2.4 beta / V4.0.0)

Sign + powder weight ×100 (u24 big-endian).

> Reference impls: `despresso`'s Bookoo scale driver (older subset — weight
> + tare + timer only), `github.com/makerwolf/bookoo` (Home Assistant: weight, flow,
> timer, tare/start/stop/reset), `github.com/Zer0-bit/esp-arduino-ble-scales`
> (Themis + Themis Ultra tested).

## 4. Scope decisions for the custom app

1. **Talk to the Bookoo Ultra directly** over BLE (protocol above) — the app owns
   the weight/flow/ratio stream for shot logging and its own predictive
   stop-at-weight, independent of the Lita. This is core to "my data is my data".
2. **Support the Lita↔Milo linkage** — read/write the per-curve grind size + RPM +
   auto-time-adjust config as part of our curve model; show grinder status from
   Lita telemetry; expose the test-grind trigger. (Needs the Milo/link register
   addresses — a capture.)
3. **Reimplement the auto-grind loop client-side** as an option (target time ±
   tolerance × N shots → step grind), so it works even if we later talk to a Milo
   directly.
4. **Investigate a direct Milo BLE path** — check whether the Milo exposes its own
   GATT (standalone pairing / a Milo app). If so, add a direct driver like the
   scale; if not, the Lita link is the only route. TODO.

## 5. Open items

- [ ] Milo / link-setting register addresses on the Lita (`assemblyHexCommonWrite`
      / `setLinkSetData` trace, or capture while pairing + selecting a linked curve).
- [ ] Does the Milo have its own BLE GATT? (standalone use / direct driver)
- [ ] Confirm Themis Ultra firmware version on the owner's unit → which commands
      (`0D` dose, `15` shutdown, `03 0D` auto-mode) are available.
- [ ] Whether the Lita relays live scale weight into its own telemetry block
      (`isScaleConnected` flag seen) or only uses it internally for auto-stop.
