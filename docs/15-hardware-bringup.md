# Hardware bring-up — connecting the app to the real machine

A practical checklist for the day you sit down with the Lita, consolidating what
is scattered across our capture notes and the setup notes. The protocol and firmware are understood; this is the
sequence to go from "runs on the phone against a simulator" to "driving the real
machine."

Everything below is **software you already have**. The one thing that needed
building — a way to point the app at real hardware — is done.

## 0. Before you start

- **Only one thing talks to the machine at a time.** The Lita stops advertising
  while any phone holds a connection, so quit the **vendor app** (and any other
  BLE client) first. "Not found" almost always means something else is connected,
  not a bug.
- The Bluetooth logging profile's ~4-day life is **not** a deadline — reinstall
  Apple's profile and **reboot** whenever you want a fresh one (`the project notes`).
  PacketLogger is only needed to trace the *vendor* app; the app's own reads do
  not need it.

## 1. Put the app on the phone (UDID in tools/local.env)

```bash
xcodebuild build -project App/ExactExtract.xcodeproj -scheme ExactExtract \
  -destination "id=$EE_IPHONE_UDID" -allowProvisioningUpdates
xcrun devicectl device install app --device "$EE_IPHONE_UDID" <path>/ExactExtract.app
xcrun devicectl device process launch --device "$EE_IPHONE_UDID" com.lumnoco.exactextract
```

Two failures that look like bugs and are not:
- `Device State: unavailable` / `CoreDeviceError 4016` = **Developer Mode is off**
  (invisible in Settings until a Mac has tried once).
- Install works, launch refused, `FBSOpenApplication error 1` = the dev profile
  needs **trusting on-device** (Settings ▸ General ▸ VPN & Device Management).

## 2. Point the app at the machine (new —)

In the app: **Settings (gear) ▸ Connection**.

- **Machine → Real device.** The scale is independent; set **Scale → Real device**
  too if the Bookoo is on.
- The choice applies on **Done** (it rebuilds the links) and is remembered. The
  "SIMULATED" badge on the dashboard disappears once a link is real — that badge
  is the honest tell, so trust it.
- The app connects to the **first** matching advertiser — the Lita as
  `WDG_Data_<MAC>`, the Bookoo by its own name — and then stays with it. There is
  no device list yet (there is one of each); that is a follow-up on the first-run and pairing work.
- ⚠️ **On a real machine, control is live.** The STM32 owns every interlock and
  ends the shot itself, but a shot you start in the app starts on
  the counter. Have a cup under the group.

If it will not connect: confirm nothing else holds the machine (§0), and that the
phone's Bluetooth permission for the app is granted.

## 3. First contact — watch, do not touch

Point the app at the machine and just **read** for a minute:
- Temperatures, pressure, the `0x057C` telemetry block should populate and the
  status go **Live**.
- ⚠️ **Check flow scaling immediately.** `isFastSpeed` is a belief the machine
  cannot report (Settings ▸ This machine). If the dashboard flags a peak flow
  below its own average, the flow scaling is wrong — flip it there. A single shot
  settles it.

## 4. Validate the protocol map (the runsheet)

Work a research note that is not in the public release in order. The runs still open:
- **Run 05** — coil sweep (needs PacketLogger on the vendor app).
- **Run 06** — curve upload, mode 1 **and** mode 2 (the fragmented-write question: confirm a fragmented
  FC10 slot write is accepted).
- **Run 08** — steam and hot water.
- The read-only register sweep in `tools/ble-probe.sh` can run from the Mac
  independently — change one field, re-read the block, diff (no PacketLogger).

Attach a `FrameJournal` before any control session (`await session.attach(journal: FrameJournal())`)
and export it after — it is the difference between evidence and a shrug.
In the app this is wired for you: turn on the frame journal in Settings and use its
export action to hand off the capture.

## 5. Drive it (only after §3–4 agree)

- Start / stop a shot from the dashboard. Remember the coil facts:
  a **profiled** shot (`0x0096` / freeMode `0x009D`) self-terminates — one pulse
  is the whole interaction; a **manual** brew (`0x009A`) is press-to-start,
  press-to-stop.
- Stop-at-weight ships **visibly uncalibrated** (`systemLag`); calibrate it with
  the scale per `docs/13` §"systemLag calibration".

## What is deliberately NOT done yet (needs the bench)

- **Background BLE restore.** The `bluetooth-central` background mode +
  restore identifier + `willRestoreState` were removed on purpose and must be
  reinstated **together, on hardware**, or the app can be killed holding a live
  link to a running machine.
- **A live device picker / multiple-device selection** — the current flow
  first-match-wins, which is right for one machine; a picker is a follow-up to the first-run and pairing work.
- **The open ESP32 bridge (240)** is a separate, owner-gated hardware path
  (build under ESP-IDF, confirm UART pins, and a vendor-fw dump before any flash,
  The UART-tap plan). It has nothing to do with steps 1–5, which use the vendor radio as-is.
