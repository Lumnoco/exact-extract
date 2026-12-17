import ExactExtractCore
import ExactExtractEmulator
import ExactExtractTransport
import Foundation

// The emulator in BLE peripheral role.
//
// `EmulatedLita` answers over the `PeripheralLink` seam, which covers every
// consumer above the radio and none of the radio itself. This executable closes
// that gap: it stands the same emulator up as a real GATT peripheral so the
// iPhone app scans for it, connects, discovers the service, subscribes to both
// notify characteristics and negotiates an MTU — the whole path that no unit
// test can reach, for the same reason `ble-probe` exists.
//
// Run it through `tools/ble-emulator.sh`, never `swift run`: macOS attributes
// Bluetooth access to the *responsible* process, and a binary launched from a
// shell inherits the shell's lack of an NSBluetoothAlwaysUsageDescription and is
// killed before main().
//
// ## One radio, one advertisement
//
// A Mac advertises one local name at a time, so this hosts **one** device per
// process. `--device lita` is the default. The scale can be advertised instead,
// but not simultaneously — for a shot that drives machine, grinder and scale
// together, use `EmulatorBench` in process; that is what it is for.

let arguments = CommandLine.arguments.dropFirst()

func value(for flag: String) -> String? {
    guard let index = arguments.firstIndex(of: flag) else { return nil }
    let next = arguments.index(after: index)
    guard next < arguments.endIndex else { return nil }
    return arguments[next]
}

let logPath = value(for: "--log")
let scenarioPath = value(for: "--scenario")
let duration = Double(value(for: "--seconds") ?? "600") ?? 600

let logger = EmulatorLog(path: logPath)

guard let scenarioPath else {
    logger.write("usage: ble-emulator --scenario PATH [--seconds N] [--log PATH]")
    logger.write("EXIT 64")
    exit(64)
}

let scenario: Scenario
do {
    scenario = try ScenarioLoader.load(contentsOf: URL(fileURLWithPath: scenarioPath))
} catch {
    logger.write("scenario refused: \(error)")
    logger.write("EXIT 65")
    exit(65)
}

logger.write("scenario \(scenario.name) [\(scenario.provenance.rawValue)]")
if scenario.provenance.requiresSimulatedLabel {
    // Printed every run, deliberately. Someone will screenshot a dashboard fed
    // by this and the screenshot has to be self-incriminating.
    logger.write("*** SIMULATED — these numbers are invented, not measured. ***")
    logger.write("    basis: \(scenario.basis)")
}

let host = PeripheralHost(scenario: scenario, logger: logger)
await host.serve(seconds: duration)
logger.write("EXIT 0")
exit(0)
