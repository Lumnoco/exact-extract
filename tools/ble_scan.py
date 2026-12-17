#!/usr/bin/env python3
"""
BLE recon helper for the Wendougee Lita/La research project.

Modes:
  scan                       list advertisers (name, address, RSSI, services, mfr data)
  --connect <addr|name>      connect and dump the full GATT table
  --dump <path>              also write the GATT dump to a file
  --listen <char-uuid>       after connect, subscribe and hex-print notifications
  --repl                     after connect, interactive write/subscribe prompt

Examples:
  python tools/ble_scan.py
  python tools/ble_scan.py --name lita --seconds 15
  python tools/ble_scan.py --connect AA:BB:CC:DD:EE:FF --dump research/ble-dumps/gatt.txt
  python tools/ble_scan.py --connect "Lita" --listen 0000xxxx-0000-1000-8000-00805f9b34fb

Requires: pip install bleak
Note: on macOS you address devices by the system UUID that bleak prints, not the
BT MAC (Apple hides it). Copy the address from `scan` output.
"""
import argparse
import asyncio
import contextlib
import datetime as _dt
import sys

try:
    from bleak import BleakClient, BleakScanner
except ImportError:
    sys.exit("bleak not installed — run: pip install bleak")


def _ts() -> str:
    return _dt.datetime.now().strftime("%H:%M:%S.%f")[:-3]


async def do_scan(seconds: float, name_filter: str | None) -> None:
    print(f"scanning {seconds:.0f}s ...\n")
    devices = await BleakScanner.discover(timeout=seconds, return_adv=True)
    rows = []
    for _, (dev, adv) in devices.items():
        nm = dev.name or adv.local_name or ""
        if name_filter and name_filter.lower() not in nm.lower():
            continue
        rows.append((adv.rssi if adv.rssi is not None else -999, dev, adv, nm))
    rows.sort(reverse=True)
    for rssi, dev, adv, nm in rows:
        print(f"{dev.address}  rssi={rssi:>4}  {nm!r}")
        if adv.service_uuids:
            print(f"    services: {', '.join(adv.service_uuids)}")
        if adv.manufacturer_data:
            for cid, data in adv.manufacturer_data.items():
                print(f"    mfr 0x{cid:04x}: {data.hex()}")
        if adv.service_data:
            for u, data in adv.service_data.items():
                print(f"    svc-data {u}: {data.hex()}")
    if not rows:
        print("(nothing matched)")


async def _resolve(target: str, seconds: float):
    dev = await BleakScanner.find_device_by_address(target, timeout=seconds)
    if dev:
        return dev
    return await BleakScanner.find_device_by_filter(
        lambda d, a: (d.name or a.local_name or "").lower() == target.lower()
        or target.lower() in (d.name or a.local_name or "").lower(),
        timeout=seconds,
    )


def _props(chars) -> str:
    return ",".join(chars) if chars else "-"


async def dump_gatt(client: BleakClient, out) -> None:
    def w(line: str = "") -> None:
        print(line)
        if out:
            out.write(line + "\n")

    w(f"# GATT dump {_ts()}  address={client.address}")
    for svc in client.services:
        w(f"\n[service] {svc.uuid}  ({svc.description})")
        for ch in svc.characteristics:
            w(f"  [char] {ch.uuid}  handle={ch.handle}  props={_props(ch.properties)}  ({ch.description})")
            if "read" in ch.properties:
                try:
                    val = await client.read_gatt_char(ch)
                    w(f"        read = {val.hex()}  {val!r}")
                except Exception as e:  # noqa: BLE001
                    w(f"        read failed: {e}")
            for d in ch.descriptors:
                w(f"        [desc] {d.uuid}  handle={d.handle}")


async def listen(client: BleakClient, char_uuid: str) -> None:
    def cb(_handle, data: bytearray) -> None:
        print(f"{_ts()}  notify {char_uuid}  len={len(data):>3}  {data.hex()}")

    await client.start_notify(char_uuid, cb)
    print(f"subscribed to {char_uuid} — Ctrl+C to stop")
    with contextlib.suppress(asyncio.CancelledError):
        while True:
            await asyncio.sleep(3600)


async def repl(client: BleakClient) -> None:
    print(
        "REPL commands:\n"
        "  sub <char-uuid>            subscribe, print notifications\n"
        "  w   <char-uuid> <hex>      write with response\n"
        "  wnr <char-uuid> <hex>      write without response\n"
        "  r   <char-uuid>            read\n"
        "  q                         quit\n"
    )

    def cb(_h, data: bytearray) -> None:
        print(f"  {_ts()}  <- {data.hex()}")

    loop = asyncio.get_event_loop()
    while True:
        line = (await loop.run_in_executor(None, input, "ble> ")).strip()
        if not line:
            continue
        parts = line.split()
        cmd = parts[0].lower()
        try:
            if cmd == "q":
                return
            if cmd == "sub":
                await client.start_notify(parts[1], cb)
                print(f"  subscribed {parts[1]}")
            elif cmd == "r":
                print("  =", (await client.read_gatt_char(parts[1])).hex())
            elif cmd in ("w", "wnr"):
                await client.write_gatt_char(
                    parts[1], bytes.fromhex(parts[2]), response=(cmd == "w")
                )
                print("  ok")
            else:
                print("  ?")
        except Exception as e:  # noqa: BLE001
            print(f"  error: {e}")


async def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seconds", type=float, default=10.0, help="scan window")
    ap.add_argument("--name", help="substring filter for scan")
    ap.add_argument("--connect", metavar="ADDR|NAME", help="connect and dump GATT")
    ap.add_argument("--dump", metavar="PATH", help="also write GATT dump here")
    ap.add_argument("--listen", metavar="CHAR_UUID", help="subscribe after connect")
    ap.add_argument("--repl", action="store_true", help="interactive prompt after connect")
    args = ap.parse_args()

    if not args.connect:
        await do_scan(args.seconds, args.name)
        return

    print(f"resolving {args.connect!r} ...")
    dev = await _resolve(args.connect, args.seconds)
    if not dev:
        sys.exit("device not found")
    print(f"connecting to {dev.address} ({dev.name!r}) ...")
    async with BleakClient(dev) as client:
        print("connected")
        out = open(args.dump, "w") if args.dump else None
        try:
            await dump_gatt(client, out)
        finally:
            if out:
                out.close()
                print(f"\ndump written to {args.dump}")
        if args.listen:
            await listen(client, args.listen)
        elif args.repl:
            await repl(client)


if __name__ == "__main__":
    with contextlib.suppress(KeyboardInterrupt):
        asyncio.run(main())
