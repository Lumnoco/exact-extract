# Toolchain setup (macOS)


## BLE scripting (this repo)

From the repo root — the same venv `tools/verify-local.sh` picks up, so the
firmware-emulation tests run instead of skipping (`requirements.txt` says which
tool needs which package):

```bash
python3 -m venv .venv --system-site-packages
.venv/bin/pip install -r requirements.txt
.venv/bin/python tools/ble_scan.py --help
```

First run pops the macOS Bluetooth permission prompt for the terminal app — allow it.

## iOS packet capture (primary dynamic-capture path — see a research note that is not in the public release §C)

- **PacketLogger.app** — inside **Additional Tools for Xcode**
  (<https://developer.apple.com/download/all/>, match your Xcode version). App is
  in the DMG's `Hardware/` folder; copy to `/Applications`.
- **Apple "Bluetooth" logging profile** for the iPhone —
  <https://developer.apple.com/bug-reporting/profiles-and-logs/>. Install via
  Settings ▸ General ▸ VPN & Device Management, then reboot the phone.
- Lightning/USB-C cable to tether the iPhone to the Mac; trust the computer.

## Phone-side

- **nRF Connect for iOS** — GATT explorer, manual read/write/subscribe from the iPhone.

## Over-the-air sniffer (recommended add-on — catches the pairing exchange)

- Nordic **nRF52840 dongle** (~$10) + "nRF Sniffer for Bluetooth LE" (Wireshark extcap).
- or **Sniffle** on a TI CC1352/CC26x2 board.
- `crackle` (`brew install crackle`) to decrypt a session if the pairing was captured.
