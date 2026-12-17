// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "ExactExtractCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "ExactExtractCore", targets: ["ExactExtractCore"]),
        // The BLE transport: scan/connect/write/notify, plus the simulated
        // machine. Depends on the codec; the codec never depends on it, so
        // ExactExtractCore stays free of CoreBluetooth.
        .library(name: "ExactExtractTransport", targets: ["ExactExtractTransport"]),
        // A macOS command-line probe that drives the *real* CoreBluetooth
        // transport against real hardware. Not part of the app; it
        // exists because no unit test can validate a radio.
        .executable(name: "ble-probe", targets: ["BLEProbe"]),
        // On-device shot history and export. Depends only on the codec
        // (`ExactExtractCore`) — the sample types it persists live there since
        // so an app that only wants live readings does not pay for
        // storage, and storage does not drag in the BLE transport.
        .library(name: "ExactExtractStore", targets: ["ExactExtractStore"]),
        // Store sync through a CouchDB on the Pi. Depends on the
        // store, never the other way round: recording has no network code in
        // its path, so a missing server cannot reach it.
        .library(name: "ExactExtractSync", targets: ["ExactExtractSync"]),
        // The Pi sync server two-device acceptance run against a real CouchDB. An
        // executable rather than a test so it stays out of the counted
        // suites: it needs Docker. Run by tools/sync_acceptance.sh.
        .executable(name: "sync-acceptance", targets: ["SyncAcceptance"]),
        // Machine + grinder + scale emulation: a stateful, scripted Lita that
        // answers over the same `PeripheralLink` seam the app uses.
        // Deliberately a separate product from the transport, so the shipping
        // app links a radio and the tests link a machine.
        .library(name: "ExactExtractEmulator", targets: ["ExactExtractEmulator"]),
        // The emulator in BLE peripheral role: advertises the Lita's GATT from
        // a Mac so the iPhone app connects to it over the air.
        .executable(name: "ble-emulator", targets: ["BLEEmulator"]),
    ],
    targets: [
        .target(name: "ExactExtractCore"),
        .testTarget(
            name: "ExactExtractCoreTests",
            dependencies: ["ExactExtractCore"]
        ),
        .target(
            name: "ExactExtractTransport",
            dependencies: ["ExactExtractCore"]
        ),
        .testTarget(
            name: "ExactExtractTransportTests",
            dependencies: ["ExactExtractTransport", "ExactExtractCore"]
        ),
        .target(
            name: "ExactExtractStore",
            dependencies: ["ExactExtractCore"],
            // System SQLite from the SDK — no package dependency. `Core` has
            // none at all and that is deliberate: it is part of what keeps this
            // maintainable by one person, and `.unsafeFlags` already bit us once
            // by threatening to make the package unusable as a
            // dependency.
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(
            name: "ExactExtractStoreTests",
            dependencies: ["ExactExtractStore", "ExactExtractCore"]
        ),
        .target(
            name: "ExactExtractSync",
            dependencies: ["ExactExtractStore"]
        ),
        .testTarget(
            name: "ExactExtractSyncTests",
            dependencies: ["ExactExtractSync", "ExactExtractStore", "ExactExtractCore"]
        ),
        .executableTarget(
            name: "SyncAcceptance",
            dependencies: ["ExactExtractSync", "ExactExtractStore", "ExactExtractCore"]
        ),
        .target(
            name: "ExactExtractEmulator",
            dependencies: ["ExactExtractTransport", "ExactExtractCore"]
        ),
        .testTarget(
            name: "ExactExtractEmulatorTests",
            dependencies: ["ExactExtractEmulator", "ExactExtractTransport", "ExactExtractCore"]
        ),
        .executableTarget(
            name: "BLEEmulator",
            dependencies: ["ExactExtractEmulator", "ExactExtractTransport", "ExactExtractCore"],
            // Same TCC story as BLEProbe: the plist is copied into a .app
            // wrapper by tools/ble-emulator.sh at run time, not embedded.
            exclude: ["Info.plist"]
        ),
        .executableTarget(
            name: "BLEProbe",
            dependencies: ["ExactExtractTransport", "ExactExtractCore"],
            // Info.plist is not a resource: it is copied into a .app wrapper by
            // tools/ble-probe.sh at run time. Embedding it in the binary's
            // __TEXT,__info_plist section does *not* satisfy TCC — see the
            // header comment in that script.
            exclude: ["Info.plist"]
        ),
    ]
)
