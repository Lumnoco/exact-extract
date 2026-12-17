import Testing

@testable import ExactExtractTransport

/// The scan rule and the GATT map, checked against
/// a research note that is not in the public release. These are the facts a client gets
/// wrong silently — a service-UUID scan filter simply never finds the machine,
/// with no error to debug — so they are pinned here.
@Suite("BLE device profiles and scan matching")
struct BLEProfileTests {

    // MARK: - GATT map

    @Test("Lita GATT UUIDs match ")
    func litaUUIDs() {
        let lita = BLEDeviceProfile.lita
        #expect(lita.serviceUUID.value == "00010203-0405-0607-0809-0A0B0C0D1910")
        #expect(lita.writeCharacteristicUUID.value == "00010203-0405-0607-0809-0A0B0C0D2B10")
    }

    @Test("The Lita answers on the characteristic it is written to")
    func litaIsFullDuplex() {
        // . The earlier version of this test asserted `write != notify`
        // and said out loud that getting them the wrong way round was "the
        // single most likely way to build a client that connects and then
        // never talks" — while pinning exactly that arrangement. 2B10 is full
        // duplex: the Modbus reply comes back on the characteristic the
        // command went out on.
        let lita = BLEDeviceProfile.lita
        #expect(lita.replyCharacteristicUUID == lita.writeCharacteristicUUID)
    }

    @Test("The Lita subscribes to the FF55 event channel as well as Modbus")
    func litaSubscribesToBothChannels() {
        // Both characteristics notify and they carry different protocols. A
        // client that subscribes to only one of them either loses every Modbus
        // reply or never sees the machine's own 2 Hz status push.
        let lita = BLEDeviceProfile.lita
        #expect(
            lita.notifyCharacteristicUUIDs == [
                BLEUUID("00010203-0405-0607-0809-0A0B0C0D2B10"),
                BLEUUID("00010203-0405-0607-0809-0A0B0C0D2C10"),
            ])
    }

    @Test("A characteristic named twice is subscribed to once")
    func notifyListIsDeduplicated() {
        // Subscribing twice to one characteristic would double every frame,
        // and on a full-duplex device naming the reply channel again in the
        // additional list is an easy mistake to make.
        let profile = BLEDeviceProfile(
            name: "duplicated",
            serviceUUID: BLEUUID("AA00"),
            writeCharacteristicUUID: BLEUUID("AA01"),
            replyCharacteristicUUID: BLEUUID("AA01"),
            additionalNotifyCharacteristicUUIDs: [BLEUUID("AA01"), BLEUUID("AA02")],
            namePrefixes: ["x"],
            bleMacIsName: false)
        #expect(profile.notifyCharacteristicUUIDs == [BLEUUID("AA01"), BLEUUID("AA02")])
    }

    @Test("The advertised name is the MAC for the Lita")
    func litaMacIsName() {
        #expect(BLEDeviceProfile.lita.bleMacIsName)
    }

    @Test("Bookoo profile carries the documented 0FFE/FF11/FF12 map")
    func bookooUUIDs() {
        let scale = BLEDeviceProfile.bookooScale
        #expect(scale.serviceUUID.value == "0FFE")
        #expect(scale.replyCharacteristicUUID.value == "FF11")
        #expect(scale.writeCharacteristicUUID.value == "FF12")
        // ⚠️ We subscribe to BOTH, and this assertion used to say FF11 only.
        //
        // The old reason was ten seconds of *idle* listening with FF12
        // subscribed, which produced zero frames. That is a true observation
        // and a false generalisation: an iOS capture of the vendor app
        // (2026-09-02) shows FF12 is a request/response channel, answering
        // commands 0x0A / 0x0F / 0x14 in ~56-59 ms — none of which we send —
        // and pushing a `03 0E` unsolicited 9.7 s after the last write.
        //
        // We were idle-listening on a channel that only speaks when spoken to,
        // which is trap #1 in this project for the third time: create the
        // signal before looking for it.
        #expect(scale.notifyCharacteristicUUIDs == [BLEUUID("FF11"), BLEUUID("FF12")])
        // Order matters: the reply characteristic comes first, so `replies()`
        // and `notifications(from:)` cannot be silently swapped.
        #expect(scale.notifyCharacteristicUUIDs.first == scale.replyCharacteristicUUID)
        // The scale advertises a friendly name, not a MAC.
        #expect(!scale.bleMacIsName)
    }

    @Test("The Bookoo profile cannot reach the DFU characteristic")
    func bookooProfileExcludesDFU() {
        // A GATT survey (2026-09-02) found a second service on the scale:
        // FE59, Nordic's DFU service, carrying the Buttonless DFU
        // characteristic 8EC90003-…. One byte written there reboots the scale
        // into its bootloader, where it stops being a scale.
        //
        // `CoreBluetoothCentral` discovers only the profile's own service and
        // only the characteristics it names, so the app is structurally
        // incapable of touching this — the narrow profile is the safety
        // mechanism. This test exists so that stays true if someone later
        // widens the profile for convenience.
        let scale = BLEDeviceProfile.bookooScale
        let everyUUID =
            [scale.serviceUUID, scale.writeCharacteristicUUID] + scale.notifyCharacteristicUUIDs

        #expect(!everyUUID.contains { $0.value.uppercased().contains("FE59") })
        #expect(!everyUUID.contains { $0.value.uppercased().hasPrefix("8EC9") })
    }

    @Test("UUIDs normalise case so a lowercase advertisement still matches")
    func uuidNormalisation() {
        #expect(BLEUUID("00010203-0405-0607-0809-0a0b0c0d1910") == BLEUUID(
            "00010203-0405-0607-0809-0A0B0C0D1910"))
    }

    // MARK: - The scan table

    @Test("All eight vendor scan prefixes are present, in table order")
    func scanTable() {
        #expect(
            LitaScanTable.allPrefixes == [
                "ai-thinker", "HLK-BLE_", "WENDOUGEE_COFFEE", "Ai-Thinker",
                "ai-Thinker", "WDG_Data", "WDG_DATA", "Data_",
            ])
    }

    @Test("Only entries 6-8 carry the Lita GATT map")
    func litaBearingPrefixes() {
        #expect(LitaScanTable.litaBearingPrefixes == ["WDG_Data", "WDG_DATA", "Data_"])
        #expect(BLEDeviceProfile.lita.namePrefixes == LitaScanTable.litaBearingPrefixes)
    }

    // MARK: - Prefix matching

    @Test(
        "Names carrying a Lita prefix match",
        arguments: [
            "WDG_Data", "WDG_DataAABBCC", "WDG_DATA_01", "Data_112233",
        ])
    func matchingNames(_ name: String) {
        #expect(BLEScanMatcher.matches(advertisedName: name, profile: .lita))
    }

    @Test(
        "Names without a Lita prefix do not match",
        arguments: [
            "", "WDG", "wdg_data", "BOOKOO_A1", "ai-thinker", "Random",
        ])
    func nonMatchingNames(_ name: String) {
        // Note `ai-thinker`: it is in the vendor's full table but is *not* a
        // Lita-bearing entry, so the Lita profile must reject it.
        #expect(!BLEScanMatcher.matches(advertisedName: name, profile: .lita))
    }

    @Test("A nil advertised name never matches")
    func nilName() {
        #expect(!BLEScanMatcher.matches(advertisedName: nil, profile: .lita))
    }

    @Test("Matching is case-sensitive, as the three ai-thinker spellings imply")
    func caseSensitivity() {
        // The vendor table lists `ai-thinker`, `Ai-Thinker` and `ai-Thinker`
        // separately. Three entries that differ only in case are only
        // meaningful if the comparison is case-sensitive.
        let prefixes = LitaScanTable.allPrefixes
        #expect(BLEScanMatcher.matches(advertisedName: "Ai-Thinker01", prefixes: prefixes))
        #expect(!BLEScanMatcher.matches(advertisedName: "AI-THINKER01", prefixes: prefixes))
    }

    @Test("The full table matches devices the Lita-only profile rejects")
    func fullTableIsWider() {
        #expect(
            BLEScanMatcher.matches(
                advertisedName: "HLK-BLE_2233", prefixes: LitaScanTable.allPrefixes))
        #expect(!BLEScanMatcher.matches(advertisedName: "HLK-BLE_2233", profile: .lita))
    }

    // MARK: - Identity under bleMacIsName

    @Test("Colons are stripped before comparing identity, as checkDevice does")
    func identityStripsColons() {
        #expect(BLEScanMatcher.normalizedIdentity("AA:BB:CC:DD:EE:FF") == "AABBCCDDEEFF")
    }

    @Test("A MAC with and without colons is the same device")
    func sameDeviceAcrossFormatting() {
        #expect(
            BLEScanMatcher.isSameDevice(
                "AA:BB:CC:DD:EE:FF", "aabbccddeeff", profile: .lita))
    }

    @Test("Different MACs are different devices")
    func differentDevices() {
        #expect(
            !BLEScanMatcher.isSameDevice(
                "AA:BB:CC:DD:EE:FF", "AA:BB:CC:DD:EE:00", profile: .lita))
    }

    @Test("Without bleMacIsName, identity is an exact name match")
    func identityWhenNameIsNotMac() {
        #expect(!BLEScanMatcher.isSameDevice("BOOKOO:1", "BOOKOO1", profile: .bookooScale))
        #expect(BLEScanMatcher.isSameDevice("BOOKOO1", "BOOKOO1", profile: .bookooScale))
    }
}

/// The runtime write-mode choice — the scan-prefix and characteristic check's correction to `docs/04`.
@Suite("Write mode is chosen from advertised properties")
struct BLEWritePolicyTests {

    @Test("A characteristic advertising `write` gets write-with-response")
    func prefersWithResponse() {
        #expect(BLEWritePolicy.mode(for: [.write]) == .withResponse)
    }

    @Test("Advertising both, `write` still wins — with-response is preferred")
    func bothPropertiesPrefersWithResponse() {
        // This is the case `docs/04-protocol.md` got wrong by asserting
        // write-without-response unconditionally.
        #expect(
            BLEWritePolicy.mode(for: [.write, .writeWithoutResponse]) == .withResponse)
    }

    @Test("Only write-without-response falls back to it")
    func fallsBackToWithoutResponse() {
        #expect(BLEWritePolicy.mode(for: [.writeWithoutResponse]) == .withoutResponse)
    }

    @Test("A non-writable characteristic yields no mode rather than a guess")
    func notWritable() {
        #expect(BLEWritePolicy.mode(for: [.read, .notify]) == nil)
        #expect(BLEWritePolicy.mode(for: []) == nil)
    }

    @Test("Notify and indicate both count as notifiable")
    func notifiable() {
        #expect(BLEWritePolicy.canNotify([.notify]))
        #expect(BLEWritePolicy.canNotify([.indicate]))
        #expect(!BLEWritePolicy.canNotify([.read, .write]))
    }
}
