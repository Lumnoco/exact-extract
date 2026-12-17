import Foundation

/// A GATT characteristic's advertised properties.
///
/// A pure mirror of `CBCharacteristicProperties` for the bits this project
/// cares about. It exists so the write-mode policy — the one piece of GATT
/// logic with a real decision in it — can be unit-tested on a machine with no
/// Bluetooth radio. ``CoreBluetoothCentral`` maps the CoreBluetooth type
/// onto this one at the boundary.
public struct GATTCharacteristicProperties: OptionSet, Sendable, Hashable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let broadcast = GATTCharacteristicProperties(rawValue: 1 << 0)
    public static let read = GATTCharacteristicProperties(rawValue: 1 << 1)
    public static let writeWithoutResponse = GATTCharacteristicProperties(rawValue: 1 << 2)
    public static let write = GATTCharacteristicProperties(rawValue: 1 << 3)
    public static let notify = GATTCharacteristicProperties(rawValue: 1 << 4)
    public static let indicate = GATTCharacteristicProperties(rawValue: 1 << 5)
}

/// How a GATT write is issued.
public enum BLEWriteMode: Sendable, Equatable, Hashable {
    /// ATT Write Request — the peripheral acknowledges. Flow-controlled.
    case withResponse
    /// ATT Write Command — fire and forget. Needs client-side pacing.
    case withoutResponse
}

/// Chooses the write mode from a characteristic's advertised properties.
///
/// This mirrors the vendor app rather than picking a default. `writeData`
/// (see
/// a research note that is not in the public release §2d) does:
///
/// ```
/// hasSelectedCharacteristicProperty(char, [.write])
///   true  -> BleOutputProperty.withResponse
///   false -> BleOutputProperty.withoutResponse
/// ```
///
/// `docs/04-protocol.md` says "Write Without Response" unconditionally; the scan-prefix and characteristic check
/// showed that is only the fallback branch. We follow the app.
///
/// - Note: The scan-prefix and characteristic check rates the *polarity* of the boolean the app finally passes to
///   `BleCharacteristicExtension.write` as **medium** confidence — it could not
///   be proven from the code whether that parameter is named `withoutResponse`
///   (making it inverted). The rule encoded here is the one the code shows being
///   *selected*; if a live capture contradicts it, this is the single
///   function to change.
public enum BLEWritePolicy {

    /// The mode the vendor app would choose for a characteristic advertising
    /// `properties`.
    ///
    /// Returns `nil` when the characteristic advertises neither write property,
    /// i.e. it cannot be written at all — the caller must treat that as an
    /// error rather than guessing a mode.
    public static func mode(
        for properties: GATTCharacteristicProperties
    ) -> BLEWriteMode? {
        if properties.contains(.write) { return .withResponse }
        if properties.contains(.writeWithoutResponse) { return .withoutResponse }
        return nil
    }

    /// Whether a characteristic can carry notifications.
    public static func canNotify(_ properties: GATTCharacteristicProperties) -> Bool {
        !properties.isDisjoint(with: [.notify, .indicate])
    }
}

/// The GATT layout and scan rule for one kind of peripheral.
///
/// The Lita is the only device implemented concretely, but the shape is
/// deliberately device-agnostic: a Bookoo scale is the same three UUIDs and a
/// different name-prefix list, so it needs no new transport code — only a
/// profile value and a codec. Modelled on despresso's `abstract_comm` +
/// per-device drivers split.
public struct BLEDeviceProfile: Sendable, Equatable, Hashable {
    /// Human name for logs and UI.
    public let name: String
    /// Primary GATT service to discover.
    public let serviceUUID: BLEUUID
    /// Characteristic the client writes commands to.
    public let writeCharacteristicUUID: BLEUUID
    /// Characteristic on which replies to our writes arrive.
    ///
    /// Often — on the Lita, always — the **same** characteristic we write to:
    /// `…2B10` advertises `write-without-response` *and* `notify`, and a Modbus
    /// response comes back on it. Keeping this a separate field rather than
    /// assuming either "same as write" or "the other one" is deliberate; the
    /// bug in the notify-subscription fix was exactly a profile that assumed the latter.
    public let replyCharacteristicUUID: BLEUUID
    /// Further characteristics to subscribe to that are *not* the reply channel.
    ///
    /// The Lita's `…2C10` belongs here: it pushes FF55 status frames at ~2 Hz
    /// unsolicited and never answers a Modbus request. A device with
    /// one notifying characteristic leaves this empty.
    public let additionalNotifyCharacteristicUUIDs: [BLEUUID]
    /// Advertised-local-name prefixes that identify this device while scanning.
    public let namePrefixes: [String]
    /// When true the advertised local name *is* the MAC address, so identity
    /// comparisons must strip `:` first. See ``BLEScanMatcher``.
    public let bleMacIsName: Bool

    /// Every characteristic this link subscribes to, reply channel first.
    ///
    /// Deduplicated, because on a full-duplex device the reply channel may also
    /// be named in ``additionalNotifyCharacteristicUUIDs`` by a careless caller,
    /// and subscribing twice to one characteristic would double every frame.
    public var notifyCharacteristicUUIDs: [BLEUUID] {
        var seen: Set<BLEUUID> = [replyCharacteristicUUID]
        var all = [replyCharacteristicUUID]
        for uuid in additionalNotifyCharacteristicUUIDs where seen.insert(uuid).inserted {
            all.append(uuid)
        }
        return all
    }

    public init(
        name: String,
        serviceUUID: BLEUUID,
        writeCharacteristicUUID: BLEUUID,
        replyCharacteristicUUID: BLEUUID,
        additionalNotifyCharacteristicUUIDs: [BLEUUID] = [],
        namePrefixes: [String],
        bleMacIsName: Bool
    ) {
        self.name = name
        self.serviceUUID = serviceUUID
        self.writeCharacteristicUUID = writeCharacteristicUUID
        self.replyCharacteristicUUID = replyCharacteristicUUID
        self.additionalNotifyCharacteristicUUIDs = additionalNotifyCharacteristicUUIDs
        self.namePrefixes = namePrefixes
        self.bleMacIsName = bleMacIsName
    }
}

/// A GATT UUID as a normalised uppercase string.
///
/// Deliberately not `CBUUID`: this type has to exist in a module that does not
/// import CoreBluetooth. 16-bit UUIDs are kept short (`"0FFE"`) because that is
/// how CoreBluetooth reports them.
public struct BLEUUID: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let value: String

    public init(_ value: String) {
        self.value = value.uppercased()
    }

    public var description: String { value }
}

// MARK: - Known profiles

extension BLEDeviceProfile {

    /// The Wendougee Lita espresso machine.
    ///
    /// UUIDs and prefixes from a research note that is not in the public release §1–2,
    /// which recovered them verbatim from the vendor app's Dart object-pool
    /// const device table (entries 6–8). Confidence: high.
    ///
    /// **Both characteristics notify, and they carry different protocols:**
    ///
    /// - `…2B10` (`characteristicUUID`) is the **write** characteristic — the
    ///   default target of `BleActionService.writeData` — and is **full
    ///   duplex**: a Modbus reply comes back on it. So it is also the reply
    ///   channel.
    /// - `…2C10` (`characteristicLinkUUID`) notifies too, but only with FF55
    ///   status heartbeats (~2 Hz, unsolicited) and provisioning traffic. It
    ///   never answers a Modbus request.
    ///
    /// The vendor app agrees: `_discoverServices` probes both characteristics
    /// for notify and subscribes to whichever advertise it, and
    /// `handleWriteNotify` branches on 2C10 first and then **falls through to a
    /// 2B10 branch** (§2c). This profile previously named 2C10 as
    /// the single notify characteristic, which would have dropped every Modbus
    /// reply on real hardware — see the notify-subscription fix and
    /// a research note that is not in the public release §2.
    public static let lita = BLEDeviceProfile(
        name: "Lita",
        serviceUUID: BLEUUID("00010203-0405-0607-0809-0A0B0C0D1910"),
        writeCharacteristicUUID: BLEUUID("00010203-0405-0607-0809-0A0B0C0D2B10"),
        replyCharacteristicUUID: BLEUUID("00010203-0405-0607-0809-0A0B0C0D2B10"),
        additionalNotifyCharacteristicUUIDs: [
            BLEUUID("00010203-0405-0607-0809-0A0B0C0D2C10")
        ],
        namePrefixes: LitaScanTable.litaBearingPrefixes,
        bleMacIsName: true
    )

    /// The Lita's FF55 event channel, named so call sites read as intent.
    ///
    /// consumes this; nothing does yet.
    public static let litaEventCharacteristicUUID =
        BLEUUID("00010203-0405-0607-0809-0A0B0C0D2C10")

    /// The Milo grinder's **own** BLE surface (Run 17).
    ///
    /// Until 2026-09-18 the Milo had only ever been seen as relayed `FF55`
    /// accessory frames inside the machine's stream — six `u16` fields at 2 Hz,
    /// which Run 07 §3 showed carry neither RPM nor dose duration. This is the
    /// direct channel, found by `ble-probe --scan-all` once the machine was
    /// powered off and surveyed with `--gatt --name Milo`:
    ///
    /// ```
    /// service FFF0
    ///   FFF1  [notify]
    ///   FFF2  [writeNoRsp]
    /// ```
    ///
    /// Advertised name `Milo rng1a2b3`. No readable characteristics exist, so
    /// there is nothing to poll — everything must arrive on `FFF1`.
    ///
    /// 🚨 **The write characteristic is named here but MUST NOT be swept.**
    /// The Bookoo's command space contains `calibrate` (`0x09`) and `shutdown`
    /// (`0x15`) with unknown codes between them, and a grinder's equivalent is
    /// a burr-zero calibration — the one failure on this project that is
    /// mechanical rather than inconvenient. Discover this device's commands by
    /// watching the vendor app, never by probing. It is recorded because
    /// `writeCharacteristicUUID` is non-optional, not because it is cleared.
    ///
    /// ⚠️ We have no codec for `FFF1`. Frames will print as raw hex.
    public static let milo = BLEDeviceProfile(
        name: "Milo grinder",
        serviceUUID: BLEUUID("FFF0"),
        writeCharacteristicUUID: BLEUUID("FFF2"),
        replyCharacteristicUUID: BLEUUID("FFF1"),
        // Scans match the ADVERTISED local name "Milo rng1a2b3". The GAP device
        // name is "FR8000" — the BLE module's stock part number — so a
        // post-connect name check warns; CoreBluetooth matched on the service
        // UUID instead. "FR8000" is deliberately NOT a prefix here: it is a
        // generic module identifier and would match unrelated hardware.
        namePrefixes: ["Milo"],
        // The suffix "rng1a2b3" is the grinder's SERIAL NUMBER (owner,
        // 2026-09-18) — not a MAC, which is why identity comparisons must not
        // strip separators out of it. The device announces its MAC on connect
        // as "+STATION:078761A1B2C3" (a placeholder MAC here).
        bleMacIsName: false
    )

    /// The Bookoo Themis scale.
    ///
    /// Not exercised by any code here yet — it exists so the multi-peripheral
    /// shape is proven rather than asserted: the same ``PeripheralLink`` and the
    /// same ``BLEScanMatcher`` serve it with no transport changes. UUIDs from
    /// a research note that is not in the public release §Peripherals; prefixes from the vendor
    /// app's *accessory* table,
    /// which is a different table from the machine's.
    public static let bookooScale = BLEDeviceProfile(
        name: "Bookoo scale",
        serviceUUID: BLEUUID("0FFE"),
        writeCharacteristicUUID: BLEUUID("FF12"),
        // FF11 carries the weight stream and the `03 0F` powder echo.
        //
        // `setDoseWeight` gets that echo ~190 ms later carrying the value
        // applied, and powder frames are never spontaneous. `tare`,
        // `stopTimer` and `resetTimer` get no reply on either characteristic
        // and are confirmed from the data instead — a tare with 202 g on the
        // pan read 202.10 g then 0.00 g in the next frame but one.
        // `withResponse` buys delivery only (docs/11).
        replyCharacteristicUUID: BLEUUID("FF11"),
        // ⚠️ **FF12 notifies too**, and we said for a day that it did not.
        //
        // Three probe runs of *idle listening* saw zero frames on FF12, and
        // that got generalised into "FF12 never notifies". An iOS capture of
        // the vendor app (2026-09-02) shows otherwise: FF12 is a
        // request/response channel. Commands `0x0A`, `0x0F` and `0x14` — none
        // of which we send, and none of which are in `BookooCommand` — each
        // draw a typed, checksum-valid reply on FF12 in ~56–59 ms, and a
        // `03 0E` also arrived **spontaneously** 9.7 s after the last write.
        //
        // The old observation was not wrong, only over-generalised: a tare
        // really does draw nothing here. We were sending none of the commands
        // that answer, which is this project's trap #1 — create the signal
        // before looking for it — for the third time.
        //
        // Subscribed because the frames are real and free. `InboundFrame`
        // carries its source, so nothing conflates the two channels, and
        // `BookooScaleClient` still drives its own logic off `replies()`
        // alone — consuming these types is follow-up on the Bookoo acknowledgement question.
        additionalNotifyCharacteristicUUIDs: [BLEUUID("FF12")],
        namePrefixes: ["BOOKOO"],
        bleMacIsName: false
    )
}

/// The vendor app's scan table, and the matching rule that goes with it.
public enum LitaScanTable {

    /// All eight `withNamePrefix` entries the vendor app scans for.
    ///
    /// From the const table at `pp.txt` line 14061 (`[pp+0x14b60]`), read out in
    /// . Entries 1, 2, 4 and 5 are stock Ai-Thinker / HLK BLE-module
    /// default names — the app picks up modules that were never re-branded, so
    /// a client that wants parity scans for all eight.
    public static let allPrefixes: [String] = [
        "ai-thinker",
        "HLK-BLE_",
        "WENDOUGEE_COFFEE",
        "Ai-Thinker",
        "ai-Thinker",
        "WDG_Data",
        "WDG_DATA",
        "Data_",
    ]

    /// The three entries that carry the Lita service/characteristic UUIDs and
    /// `bleMacIsName: true` inline (table entries 6–8).
    ///
    /// The other five entries reference a `servicesIndex` and are not known to
    /// resolve to the Lita GATT map, so a client that only wants the machine
    /// should prefer these.
    public static let litaBearingPrefixes: [String] = [
        "WDG_Data",
        "WDG_DATA",
        "Data_",
    ]
}

/// Decides whether an advertised peripheral is one we want.
///
/// Two rules, both taken from the vendor app:
///
/// 1. **Name-prefix match, not a service-UUID filter.** `startScan` leaves
///    `withServices`, `withManufacturerData` and `withServiceData` empty and
///    populates only `withNamePrefix`. A service-UUID scan filter
///    would miss the machine, because the Lita does not advertise its 128-bit
///    service.
/// 2. **Identity is the colon-stripped name.** With `bleMacIsName: true` the
///    advertised local name *is* the MAC, and `checkDevice`
///    (@`0x16b5087`) calls `.replaceAll(":", "")` before comparing — so
///    `"AA:BB:CC:DD:EE:FF"` and `"AABBCCDDEEFF"` are the same device.
public enum BLEScanMatcher {

    /// Whether `advertisedName` matches any prefix in `profile`.
    ///
    /// Matching is case-sensitive, because the vendor table lists
    /// `ai-thinker`, `Ai-Thinker` and `ai-Thinker` as three separate entries —
    /// which only makes sense if the comparison is case-sensitive.
    public static func matches(advertisedName: String?, profile: BLEDeviceProfile) -> Bool {
        matches(advertisedName: advertisedName, prefixes: profile.namePrefixes)
    }

    /// Whether `advertisedName` starts with any of `prefixes`.
    public static func matches(advertisedName: String?, prefixes: [String]) -> Bool {
        guard let advertisedName, !advertisedName.isEmpty else { return false }
        return prefixes.contains { !$0.isEmpty && advertisedName.hasPrefix($0) }
    }

    /// The stable identity for a device whose advertised name is its MAC.
    ///
    /// Strips `:` exactly as `checkDevice` does, and uppercases so that a
    /// peripheral re-advertising in a different case still reconnects.
    public static func normalizedIdentity(_ advertisedName: String) -> String {
        advertisedName.replacingOccurrences(of: ":", with: "").uppercased()
    }

    /// Whether two advertised names refer to the same device under `profile`'s
    /// identity rule.
    public static func isSameDevice(
        _ lhs: String,
        _ rhs: String,
        profile: BLEDeviceProfile
    ) -> Bool {
        guard profile.bleMacIsName else { return lhs == rhs }
        return normalizedIdentity(lhs) == normalizedIdentity(rhs)
    }
}
