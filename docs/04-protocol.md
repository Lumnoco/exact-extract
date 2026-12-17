# Lita LA Bluetooth protocol reference

What Exact Extract knows about how a Wendougee Lita LA talks over Bluetooth
Low Energy, written as plain facts. Where a fact has been seen on a real
machine it says **observed on hardware**; anything not yet seen there is marked
*(unverified)*. The code is the final word: `Core/Sources/ExactExtractCore/`
for the codecs, `tests/vectors/` for the golden frames both the Swift and
Python implementations are pinned to.

> [!WARNING]
> Writing to this machine can drive a pump and heaters under pressure. Read
> [`07-legal-safety.md`](07-legal-safety.md) first. The machine itself
> validates nothing a client writes (no range check, no address check), so
> every bound has to be enforced by the client.

## Transport

| Property | Value |
|---|---|
| Roles | phone or tablet = GATT central, machine = peripheral |
| Discovery | by advertised **name** prefix; no service-UUID filter |
| Bonding / pairing | **none** (observed on hardware): no passkey, no allow-list |
| Write type | **write without response** only; neither characteristic offers an acknowledged write (observed on hardware) |
| MTU | 197 bytes of usable payload at ATT MTU 200 (observed on hardware) |
| Payload | Modbus RTU frames, plus a small side channel framed as `FF55…` |
| Reporting | **polled**: the machine answers reads and does not push telemetry (observed on hardware) |

## GATT map

| UUID | Role |
|---|---|
| `00010203-0405-0607-0809-0A0B0C0D1910` | primary service |
| `00010203-0405-0607-0809-0A0B0C0D2B10` | **Modbus channel, full duplex**: requests are written here and responses notify back on the same characteristic |
| `00010203-0405-0607-0809-0A0B0C0D2C10` | **FF55 channel**: an unsolicited status heartbeat, accessory links and the grinder tunnel. Also readable and writable. Never answers a Modbus request |

⚠️ **Subscribe to both.** A client that subscribes only to `…2C10` writes
commands successfully and never receives a Modbus reply.

There is no account, login or token on the Bluetooth link. After connecting,
a client subscribes to both characteristics, polls the telemetry block and the
status coils, and can ask the FF55 channel which accessories are linked.

## Modbus framing

```text
 field             bytes  notes
 ---------------   -----  ---------------------------------------------
 slave address     1      always 0x01
 function code     1      0x01 read coils · 0x03 read holding registers ·
                          0x05 write single coil · 0x06 write single register ·
                          0x10 write multiple registers
 payload           n      FC03: startHi startLo qtyHi qtyLo
                          FC05: addrHi addrLo valueHi valueLo (FF00 on / 0000 off)
                          FC06: addrHi addrLo valHi valLo
                          FC10: addrHi addrLo qtyHi qtyLo byteCount data…
 CRC-16/MODBUS     2      init 0xFFFF, poly 0xA001, appended little-endian
```

Limits the machine enforces:

- **FC03 answers at most 64 registers.** Ask for more and there is no reply at
  all, not an exception frame. A 167-register recipe slot is read in chunks.
- FC01, FC03, FC05 and FC06 requests must be **exactly 8 bytes**; a longer frame
  is dropped in silence.
- FC10 requires `byteCount + 9 == frame length`.

## Coils

| Coil | Meaning |
|---|---|
| `0x0096` | **profiled shot**: starts recipe slot 1; the profile ends itself (observed on hardware) |
| `0x0097` / `0x0098` / `0x0099` | start recipe slots 2, 3 and 4 *(unverified)* |
| `0x009A` | **manual brew and hot-water flush** (observed on hardware) |
| `0x009B` | **group-head clean**; status coil `0x00BB` is on while it runs (observed on hardware) |
| `0x009D` | **free run** (manual pressure or flow): starts and stops on presses, after register `0x000F` is set to 4 (observed on hardware) |
| `0x00B6` (+7) | read-only run-status block: `0x00B6` profiled run after an upload, `0x00B7` profiled run from a bare press, `0x00BA` manual run (observed on hardware) |
| `0x00C1` (+8) | read-only status block |

**A coil is pressed, not held.** The client writes `FF00` and then `0000` about
100 ms later, like a finger on a button (observed on hardware). Each brew
trigger is a **toggle**: pressing the coil of the run that is on stops it.

## Holding registers

| Register | Count | Meaning |
|---|---|---|
| `0x0000` | 37 | main configuration block (see *Settings*) |
| `0x000F` | 1 | requested mode; 4 selects free run |
| `0x0057` | 1 | written as 2 before a profiled shot starts |
| `0x0183` | 16 or 64 | settings and tuning block |
| `0x057C` | 22 | **live telemetry**, polled every cycle |
| `0x058B` | 2 | free-run live setpoint `[pressure, flow]` ×10, streamed about every 500 ms; the unused one is 0 (observed on hardware) |
| `0x05A1` | 1 | main-board firmware release |
| `0x05B3` | 1 | free-run priority: 0 = pressure, 1 = flow (observed on hardware) |
| `0x0800` / `0x0A00` / `0x0BE8` / `0x0DE8` | 167 each | **recipe slots 1–4** |
| `0x01C8` / `0x01CA` / `0x01CB` | 1 each | grinder auto-link loop: error count, target time, error time (times in tenths of a second) *(unverified)* |

The telemetry map, with each field's scale, lives in
`Core/Sources/ExactExtractCore/LitaTelemetry.swift`. Two facts worth knowing up
front: **weight is the linked Bookoo scale, relayed** (the machine has no scale
of its own), and register 1465 reports what the machine *is* doing, as against
register 15, which is what was asked of it.

### Settings

Placed on hardware in the `0x0000` block, each written as a one-register FC10:

| Register | Field | Unit |
|---|---|---|
| 0 | clean time | 0.1 s |
| 1 | standing time | 0.1 s |
| 2 | clean count | count |
| 8 | steam setpoint | whole °C |
| 9 | brew setpoint | whole °C |

The official app keeps brew at or below 110 °C and steam at or below 140 °C,
clean and standing time at 1–60 s, and the clean count at 1–5. Exact Extract
permits exactly these five writes, within those bounds, and asks for a
confirmation before changing a setpoint.

The `0x0183` block holds tuning values (flow and pressure loop gains, flow-meter
type, probe and tank flags, a hot-water time limit). None of them is a safe
write range, and the app never writes them. `tools/decode_settings.py` decodes
a read of the block.

### Warning codes

Index order: `0 waterShortage · 1 heatingTimeout · 2 waterTimeout ·
3 extractionTimeout · 4 noPressure · 5 NTC2 · 6 NTC1 · 7 waterError · …`
(18 in all).

## Recipes (brew curves)

Four recipe slots, one per base address above, 167 registers each. A slot is a
7-register header, one pad register at `base+7`, then a 6-register **stage**
record every 9 registers from `base+8`. `8 + 9·17 + 6 = 167`, so a slot holds
up to **18 stages**. The layout is confirmed on hardware in both directions.

Per-stage fields: `mode`, `flow`, `bar`, `time`, `water`, `weight`,
`pressureFlowPriority`, `awaitTime`, and an end marker. Stage times are whole
seconds ×1000 in a 16-bit field, so **65 s is the longest stage**. A curve
without an end marker never finishes.

The encoder is `Core/Sources/ExactExtractCore/BrewCurveCodec.swift`, mirrored by
`tools/curve_codec.py`, both pinned to `tests/vectors/curve-encoding.json`.

## Sequencing

- **Start a profiled shot:** write the recipe to slot 1 (header and stages, as
  FC10), then `0x0057 ← 2`, then press `0x0096`, each after the previous write's
  echo (observed on hardware). Pressing without an upload runs whatever slot 1
  last held.
- **How a shot ends.** For a constant-pressure curve the last stage running out
  does **not** stop the pump: the machine holds until the **weight** target, the
  **volume** target, or 450 s. In weight mode the volume target is ignored, and
  weight comes from the Bookoo, so a weight shot the machine cannot weigh runs
  on. Exact Extract refuses to start one and stops it itself if it overruns.
- **Stop:** press the coil of the run that is on: `0x0096` for `0x00B6` or
  `0x00B7`, `0x009A` for `0x00BA`. A second press soon after restarts the machine,
  so the app sends one.
- **Writes** are echoed; send the next write only after the previous echo.

## The FF55 side channel

```text
FF 55 [standing (2 B)] [command (1 B)] [length (2 B, big-endian)] [payload…] [checksum (1 B)]
```

`standing` is `FFFF` for the radio module itself and `0259` for the linked
accessory tunnel; `length` counts payload bytes only; the checksum is an 8-bit
sum from the `0x55` onward. Every frame in three listening sessions checksummed
valid (observed on hardware). Codec: `Core/Sources/ExactExtractCore/FF55.swift`,
vectors in `tests/vectors/ff55-frames.json`.

This is the radio module's own channel. Nothing hydraulic rides it:

| Command | Function |
|---|---|
| `0x20` | per-recipe grind size and RPM for the Milo grinder |
| `0x82` | scan for a scale to pair |
| `0x83` | heartbeat from the machine, alternating `01`/`00` on a ~6 s cycle (observed on hardware) |
| `0x86` / `0x88` | an accessory connected / disconnected |
| `0x87` | disconnect a linked device |
| `0x89` | forget (unpair) a linked device |
| `0x8B` | list linked accessories; one reply per accessory `[kind, linked, name]`. Query: `ff55ffff8b000100df` |
| `0x9A` | link-mode flags; the machine also sends one on connect with payload `05` (observed on hardware) |

The grinder's `0x0259` heartbeat is six big-endian 16-bit fields; field 0 is
the burr spacing in microns (observed on hardware). See
[`11-peripherals.md`](11-peripherals.md).

## Firmware updates

The machine has a firmware-update mode. Exact Extract never enters it: its
safety policy refuses the write that would.
