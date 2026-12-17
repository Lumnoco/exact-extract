# ExactExtract — iOS app target

The SwiftUI app. It links the local `Core` package and ships the M0/M1 surface
from a research note that is not in the public release: a live
telemetry dashboard, a control panel behind the safety gate, shot history with
export, and a brew-curve editor.

The **Bookoo Themis Ultra scale is a second, independent link**: its
own connection state, its own liveness, its own weight/flow/timer readings, a
direct tare, its own series on the chart and in every recorded shot. It is not
routed through the machine the way the vendor app does it, and scale-connected
is never conflated with machine-connected — one can be live while the other is
down, which is the normal case for the only hardware currently in the room.

**It can run against `SimulatedLitaPeripheral` / `SimulatedBookooScale`, or the
real radio — a first-run screen and a device picker choose which.**
The app used to come up on the simulator with no way to reach real hardware
short of editing `DashboardModel.init` and rebuilding. Now `FirstRunView` asks
once, before the dashboard ever appears, and `DevicePickerView` — reachable
again from Settings ▸ Connection — scans by name prefix, lists what it hears
sorted by signal strength, and remembers the specific peripheral chosen
(`ConnectionPreferences.machinePeripheralIdentifier` /
`scalePeripheralIdentifier`) rather than settling for whichever one answers
first. The two devices are independent; a real scale with a simulated machine
is a sensible thing to run today. Under the hood this is still
`ReconnectingLink(wrapping: CoreBluetoothCentral(profile: .lita))` — the
wrapper is not optional: a bare link ends its byte stream on any drop, and the
dashboard would otherwise go permanently blank with no error anywhere.

⚠️ The iOS Simulator has no CoreBluetooth radio at all, so the picker's scan
list and the permission/discovery failure states can only ever be exercised
against the real machine — see `docs/15-hardware-bringup.md`.

Doing that on a phone needs code signing, which is not configured (below).

## Building

```
xcodebuild -list -project App/ExactExtract.xcodeproj

xcodebuild build -project App/ExactExtract.xcodeproj -scheme ExactExtract \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO

xcodebuild build -project App/ExactExtract.xcodeproj -scheme ExactExtract \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.0' CODE_SIGNING_ALLOWED=NO
```

Both succeed on Xcode 27.0 (`27A5252f`) / Swift 6.4 / iOS 27.0 SDK, with no
compiler warnings. `CODE_SIGNING_ALLOWED=NO` is what lets the device build run
unsigned in CI; drop it when building to run on hardware.

## Layout

| Path | Role |
|---|---|
| `ExactExtract/ExactExtractApp.swift` | `@main` SwiftUI entry point |
| `ExactExtract/RootView.swift` | app root; renders `DashboardView` |
| `ExactExtract/DashboardView.swift`, `DashboardModel.swift` | live telemetry, connection state, the safety gate's UI, emergency stop |
| `ExactExtract/ControlPanel.swift` | the permitted control set, each action with its confirmation and its reason-for-being-locked |
| `ExactExtract/HistoryView.swift`, `ShareSheet.swift` | recorded shots from `ExactExtractStore`, and CSV/JSON export |
| `ExactExtract/CurveEditorView.swift`, `CurveEditorModel.swift` | the brew-curve editor and its JSON import/export |
| `ExactExtract/DemoMachineDriver.swift`, `DemoScaleDriver.swift` | drive the simulated machine and scale so the UI has something to show — **invented numbers**, which is what the `SIMULATED` badge is for. They wait on an injected clock (real time in the app); a test passes a `ManualClock` to `isolatedModel(clock:)` and steps it with `tickUntil` |
| `ExactExtract-Info.plist` | `NSBluetoothAlwaysUsageDescription`, `UIBackgroundModes: bluetooth-central` |
| `ExactExtract.xcodeproj` | the app target; `SWIFT_VERSION = 6.0`, deployment target iOS 17.0, iPhone + iPad |

`ExactExtract/` is a **synchronized file group** (Xcode 16+): every file in the
folder is a target member automatically, so adding a source file does not touch
`project.pbxproj` and cannot cause a merge conflict there. The consequence to
remember: anything you drop in that folder ships in the app. `Info.plist` sits
*outside* it for exactly that reason — inside, it would also be copied into the
bundle as a stray resource. `GENERATE_INFOPLIST_FILE` is `NO`; the checked-in
plist is the only source of truth for those keys.

`ExactExtractCore` is wired as an `XCLocalSwiftPackageReference` to `../Core` —
a path reference, no checkout, no version resolution, no network. Editing the
codec and rebuilding the app just works.

Nothing in the app hard-codes a frame. Every byte on the wire is built by
`ExactExtractCore`, and every control write goes through
`LitaSession.sendControl` — never `commands.submit` — so the safety gate cannot
be bypassed by a view that means well.

## Not configured yet

- **Code signing / provisioning.** Needs an Apple ID, so it cannot be set up
  headlessly. Set the team under Signing & Capabilities before running on
  hardware. `CODE_SIGN_STYLE` is `Automatic` with no team, which is why the
  verification builds pass `CODE_SIGNING_ALLOWED=NO`.
- **Background BLE is deliberately off**. `bluetooth-central` used to
  be declared in the plist with no state restoration behind it — the app held a
  live link while backgrounded, but an iOS termination left no relaunch path and
  no way back to the machine. On a device with a heated boiler that is the wrong
  half to have implemented: the app could be killed holding an open link to a
  machine with a shot running, leaving no client able to stop it while the user
  believes it is watching. The declaration is removed; the app now visibly
  disconnects when backgrounded, which is at least honest.

  Reinstating it means landing three things together: the plist key, a
  `CBCentralManagerOptionRestoreIdentifierKey` on the central, and a
  `willRestoreState` handler that rebuilds the session with the safety policy
  re-armed from scratch — the preflight checklist must **not** survive
  restoration, for the same reason a queued vital command must be re-authorised
 . Do it with the machine on the bench; a restoration path that has
  never been exercised against real hardware is worse than none.
- **No asset catalog / app icon.** Add one when there is a design.
- `NSBluetoothAlwaysUsageDescription` text is a first draft, and it is
  user-visible at the permission prompt.
