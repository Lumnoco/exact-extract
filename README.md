# Exact Extract

**Your espresso machine, your app, your data.**

Exact Extract is an open-source iPad and iPhone app for the **Wendougee Lita LA**
pressure-profiling espresso machine. It talks to the machine directly over
Bluetooth: no account, no sign-up, no cloud. Every shot, recipe and setting
stays on your own devices.

It already runs a real Lita LA: it connects, shows the machine live, uploads
brew curves, and starts and stops shots.

> [!WARNING]
> **Unofficial, experimental, and at your own risk.** Exact Extract is an
> independent project. It is **not affiliated with, endorsed by, or supported by
> Wendougee**, Bookoo, or Decent Espresso. It controls a machine with a
> **pressurized, heated boiler**: a wrong or out-of-range command can damage the
> machine, void its warranty, or cause scalding or other injury. Read
> [`docs/07-legal-safety.md`](docs/07-legal-safety.md) before you connect it to
> a real machine, stay at the machine while it runs, and keep the plug within
> reach as a hard stop. The software is provided "as is", without warranty of
> any kind (see [`LICENSE`](LICENSE)).

## What it does

On an iPad (landscape, the main target) or an iPhone, with a Lita LA:

- **Live dashboard**: boiler temperatures, pressure, flow, weight and the
  machine's own warnings, all on one screen with no scrolling.
- **Recipes (brew curves)**: create, clone, upload and run them, with a live
  shot chart and a stage timeline.
- **Free run**: drive the pump by hand from a slider, then save the run as a
  recipe and replay it.
- **Hot water, cleaning and boiler temperature**, within the same limits the
  official app allows.
- **Shot history** on the device, each shot filed with the curve and machine
  settings it ran with.
- **Grinder and scale**: shows the Milo grinder and Bookoo scale linked to the
  machine.
- **Optional sync** between an iPhone and an iPad through a CouchDB server you
  host yourself, for example on a Raspberry Pi (`deploy/pi/`).
- **Safety gate**: on a machine firmware it has not been tested with, the app
  shows readings only and sends no commands.
- **Emulator**: a simulated machine and grinder, so you can try the app and run
  every test without any hardware (`docs/14-emulator.md`).

## How it works

The Lita speaks Modbus over Bluetooth Low Energy. Exact Extract is a native
SwiftUI app on top of a Swift package (`Core/`) that encodes and decodes that
protocol, keeps the shot store, and runs the emulator. A set of golden test
vectors (`tests/vectors/`) pins the Swift code and the Python reference tools
to the same bytes, so a change that breaks the wire format fails a test.

The protocol reference is [`docs/04-protocol.md`](docs/04-protocol.md).

## Getting started

- You need macOS with Xcode 27 and Swift 6.4, plus Python 3 for `tools/`.
- Build and run the app: [`App/README.md`](App/README.md). To install it on
  your own device, set your Apple developer team in the Xcode project (the
  `DEVELOPMENT_TEAM` setting) and change the bundle identifier.
- No machine yet? Run it against the emulator (`docs/14-emulator.md`).
- Connecting to a real machine for the first time? Follow
  [`docs/15-hardware-bringup.md`](docs/15-hardware-bringup.md).
- Scripts that talk to your devices read their IDs and hosts from
  `tools/local.env` (copy `tools/local.env.example`).
- Run every test suite: `tools/verify-local.sh`. It exits non-zero if any step
  fails, and checks the exact test totals in `tools/test-baseline.json`.

## Layout

| Path | Contents |
|---|---|
| `App/` | The SwiftUI app ([`App/README.md`](App/README.md)) |
| `Core/` | The Swift package: protocol codec, transport, shot store, sync, emulator ([`Core/README.md`](Core/README.md)) |
| `docs/04-protocol.md` | The protocol reference |
| `docs/07-legal-safety.md` | Use at your own risk, and the hardware safety rules |
| `docs/11-peripherals.md` | The Bookoo scale and Milo grinder |
| `docs/14-emulator.md` | The machine and grinder emulator |
| `docs/15-hardware-bringup.md` | Checklist for connecting to a real machine |
| `tests/vectors/` | Golden vectors the Swift and Python code are both pinned to |
| `scenarios/` | Scripted emulator runs |
| `tools/` | Python reference codecs and their tests, a BLE scanner, the emulator and probe scripts |
| `deploy/pi/` | The optional self-hosted sync server (CouchDB in Docker) |

## Contributing

Issues and pull requests are welcome. Please run `tools/verify-local.sh` before
sending a change, and keep the safety rules in
[`docs/07-legal-safety.md`](docs/07-legal-safety.md) in mind: a change that
sends a new command to the machine needs to say how it was tested.

## Device identifiers

Serial numbers and Bluetooth addresses of the test hardware are replaced with
placeholders throughout the docs and test data, for example `rng1a2b3`,
`123456` and `D0CF13A1B2C3`. Captured frames that carry them have their
checksums recomputed, so they still decode exactly as the originals did.

## License

Copyright 2026 Kevan Barsky. Licensed under the **Apache License, Version 2.0**;
see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE). Unless required by applicable
law or agreed to in writing, the software is distributed on an "AS IS" basis,
without warranties or conditions of any kind.

## Trademarks

Wendougee, Lita, Milo, Bookoo, Themis, Decent and DE1 are trademarks of their
respective owners. They are used here only to say which hardware this software
works with. This project does not include any of the vendors' code, firmware,
apps or assets, and the Apache License grants no rights to any of their
trademarks.
