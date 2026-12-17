import Testing

@testable import ExactExtractCore

/// . Every frame here is a literal from the vendor capture
/// `samples/samples:vendor bookoo on off on.pklg`, decoded to
/// `research/captures/2026-09-26-vendor-bookoo-on-off-on.txt` (timestamps are
/// that file's). n = 1, so these pin the decoder to what one capture showed,
/// not to a confirmed meaning.
@Suite("FF55 accessory links")
struct AccessoryLinkTests {

    static let listMilo = "ff55ffff8b000f00014d696c6f20726e6731613262333f"  // 1.239
    static let listAutoLinkOff = "ff55ffff8b00020100e1"  // 1.240
    static let listBookooLinked = "ff55ffff8b00140201424f4f4b4f4f5f53435f5520313233343536bc"  // 1.240
    static let listBookooOff = "ff55ffff8b00020200e2"  // 28.990
    static let bookooDisconnected = "ff55ffff880012424f4f4b4f4f5f53435f5520313233343536b4"  // 23.852
    static let bookooConnected = "ff55ffff860012424f4f4b4f4f5f53435f5520313233343536b2"  // 66.378

    private func event(_ frame: String) throws -> AccessoryLinkEvent? {
        AccessoryLinkEvent(try FF55.decode(hex(frame)))
    }

    @Test("The query is the vendor's frame, byte for byte")
    func queryIsTheVendorsFrame() {
        #expect(FF55.encode(FF55.accessoryListQuery) == hex("ff55ffff8b000100df"))
    }

    @Test("List entries decode to kind, linked and name")
    func listEntriesDecode() throws {
        #expect(try event(Self.listMilo) == .listed(kind: 0, linked: true, name: "Milo rng1a2b3"))
        #expect(try event(Self.listAutoLinkOff) == .listed(kind: 1, linked: false, name: nil))
        #expect(
            try event(Self.listBookooLinked)
                == .listed(kind: 2, linked: true, name: "BOOKOO_SC_U 123456"))
        #expect(try event(Self.listBookooOff) == .listed(kind: 2, linked: false, name: nil))
    }

    @Test("88 and 86 carry the accessory's name")
    func connectAndDisconnectDecode() throws {
        #expect(try event(Self.bookooDisconnected) == .disconnected(name: "BOOKOO_SC_U 123456"))
        #expect(try event(Self.bookooConnected) == .connected(name: "BOOKOO_SC_U 123456"))
    }

    @Test("Other module frames, and our own query, are not link events")
    func otherFramesAreNotLinkEvents() throws {
        #expect(try event("ff55ffff83000101d8") == nil)  // scan start
        #expect(try event("ff55ffff8b000100df") == nil)  // the host's query
        #expect(try event("ff55ffff800012424f4f4b4f4f5f53435f5520313233343536ac") == nil)  // ack
    }

    @Test("Folded in capture order, the Bookoo goes linked, off, off, back")
    func captureSequence() throws {
        var links = AccessoryLinks()
        #expect(links.scale.status == .unknown)
        for frame in [Self.listMilo, Self.listAutoLinkOff, Self.listBookooLinked] {
            links.apply(try #require(try event(frame)))
        }
        #expect(links.scale == AccessoryLink(status: .linked, name: "BOOKOO_SC_U 123456"))
        #expect(links.grinder == AccessoryLink(status: .linked, name: "Milo rng1a2b3"))

        links.apply(try #require(try event(Self.bookooDisconnected)))
        #expect(links.scale.status == .unlinked)
        #expect(links.grinder.isLinked, "a scale going away says nothing about the grinder")

        links.apply(try #require(try event(Self.listBookooOff)))
        #expect(links.scale == AccessoryLink(status: .unlinked, name: "BOOKOO_SC_U 123456"))

        links.apply(try #require(try event(Self.bookooConnected)))
        #expect(links.scale.isLinked)
    }

    @Test("A name that matches no known accessory changes nothing")
    func unknownNameIsIgnored() {
        var links = AccessoryLinks()
        links.apply(.listed(kind: 2, linked: true, name: "BOOKOO_SC_U 123456"))
        links.apply(.disconnected(name: "SOMETHING ELSE"))
        #expect(links.scale.isLinked)
    }

    @Test("A dropped machine link forgets the status and keeps the names")
    func forgetKeepsNames() {
        var links = AccessoryLinks()
        links.apply(.listed(kind: 2, linked: true, name: "BOOKOO_SC_U 123456"))
        links.forgetStatus()
        #expect(links.scale == AccessoryLink(status: .unknown, name: "BOOKOO_SC_U 123456"))
    }
}
