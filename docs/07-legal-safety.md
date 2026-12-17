# Use at your own risk, and hardware safety

## Use at your own risk

Exact Extract is an independent, unofficial project. It is **not affiliated
with, endorsed by, or supported by Wendougee** or any other hardware vendor
named in this repository.

The software is provided **"as is", without warranty of any kind**, under the
Apache License 2.0 (see [`LICENSE`](../LICENSE)). You use it entirely at your
own risk. The authors are not liable for any damage to your machine, your
property or yourself, for a voided warranty, or for any other loss.

Sending commands from a third-party app to your machine is likely to void its
warranty. Only use Exact Extract with a machine you own.

## Hardware safety

The machine has one or two **heated boilers under pressure** and mains water.
Its firmware enforces limits (temperature, pressure, pump timeouts, dry-fire
protection), but a client that sends raw commands can push past what the
official app allows or interrupt a safety sequence.

Rules:

1. **Stay at the machine** whenever the app is connected to it, and keep the
   plug within reach as a hard stop.
2. **Never fuzz on hardware.** Experiment against the emulator
   (`docs/14-emulator.md`) or recorded frames. On the machine, only send
   commands whose meaning and range are known.
3. **First time on a real machine:** machine cold, water tank full (no dry
   fire), portafilter out, nothing nearby that can be scalded, one person
   watching. Follow [`docs/15-hardware-bringup.md`](15-hardware-bringup.md).
4. **Order of first live tests:** read version and configuration → subscribe to
   telemetry → wake → sleep → set a *lower* temperature → observe → only later
   anything that drives the pump or steam.
5. **Respect the official app's limits.** If it limits a temperature to a
   range, treat that range as a safety bound, not a suggestion. Exact Extract
   enforces those limits on the client side.
6. **Watch for interlock bypass.** If a command sequence can start the pump
   while a safety check would normally block it, don't use it.
7. **Know your recovery path:** a power cycle returns the machine to its
   firmware defaults. Confirm that early.
8. **Readings only on an untested firmware.** Every write was tested on one
   machine running firmware release 215. On any other release, or until the
   release has been read on the current connection, the app refuses every write
   except a stop and says why on the dashboard. There is no override.

## Checklist before sending a new kind of command

The app itself enforces a hold-to-confirm on every start, an allowlist of
writes, the weight-shot gates, a backstop that ends a runaway shot, and readings
only on an untested firmware. Use this checklist when you add a write that
nobody has sent before:

- [ ] The command and its range are known and documented
- [ ] This page re-read
- [ ] Machine cold, tank full, portafilter out, area clear
- [ ] Plug reachable
- [ ] Telemetry confirmed decoding correctly
- [ ] The command is read-only or trivially reversible
- [ ] Someone is watching the machine
