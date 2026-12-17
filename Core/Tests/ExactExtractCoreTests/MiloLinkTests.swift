import Testing

@testable import ExactExtractCore

/// . Literals from `samples/milo linked 123-777 then 234-888.pklg`
/// (2026-09-27): the vendor's pushes, and the Milo's heartbeats around them.
@Suite("Milo linked grind")
struct MiloLinkTests {

    @Test("The push encodes to the vendor's captured frames, byte for byte")
    func pushMatchesTheVendor() {
        #expect(FF55.encode(FF55.miloLinkedGrind(microns: 234, rpm: 888))
            == hex("ff55025920000a00000000000000ea03783f"))  // t = 2.120, 29.706
        #expect(FF55.encode(FF55.miloLinkedGrind(microns: 123, rpm: 777))
            == hex("ff55025920000a000000000000007b030961"))  // t = 10.514
    }

    @Test("A heartbeat decodes gap, mode, motor bits and speed")
    func heartbeatDecodes() throws {
        // Mid-travel after the 234/888 push: burr motor on, Linked, speed taken.
        let moving = try #require(MiloHeartbeat(try FF55.decode(
            FF55.encode(FF55.Frame(
                standing: .accessory, command: .accessoryData,
                payload: hex("00c2000300000258020a0378"))))))
        #expect(moving.gapMicrons == 194)
        #expect(moving.modeIndex == 10)
        #expect(moving.isLinked)
        #expect(moving.isAdjusting)
        #expect(moving.speed == 888)
        #expect(moving.maxGapMicrons == 600)
        // Our own app's journal, 2026-09-27 morning: 90 µm, mode 11, 500.
        let journal = try #require(MiloHeartbeat(try FF55.decode(
            hex("FF55025920000C005A000300000258000B01F493"))))
        #expect(journal.gapMicrons == 90)
        #expect(journal.modeIndex == 11)
        #expect(journal.isLinked, "11 is a state within Linked")
        #expect(!journal.isAdjusting)
    }

    @Test("Only the approved shape, in range, counts as a push")
    func shapeAndRange() {
        #expect(FF55.isMiloLinkedGrind(FF55.miloLinkedGrind(microns: 0, rpm: 200)))
        #expect(FF55.isMiloLinkedGrind(FF55.miloLinkedGrind(microns: 600, rpm: 1200)))
        #expect(!FF55.isMiloLinkedGrind(FF55.miloLinkedGrind(microns: 601, rpm: 888)))
        #expect(!FF55.isMiloLinkedGrind(FF55.miloLinkedGrind(microns: 234, rpm: 199)))
        // The leading fields are zero in every vendor push; anything else is not this command.
        #expect(!FF55.isMiloLinkedGrind(FF55.Frame(
            standing: .accessory, command: .accessoryData,
            payload: [0, 1, 0, 0, 0, 0, 0, 0xEA, 0x03, 0x78])))
        // Same payload to the module rather than the grinder.
        #expect(!FF55.isMiloLinkedGrind(FF55.Frame(
            standing: .module, command: .accessoryData,
            payload: [0, 0, 0, 0, 0, 0, 0, 0xEA, 0x03, 0x78])))
    }
}
