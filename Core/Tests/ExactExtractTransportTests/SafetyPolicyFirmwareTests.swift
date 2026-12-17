import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// The firmware gate: every write was tested on one release, 215,
/// so nothing else is written to.
@Suite("Safety gate — firmware release")
struct SafetyPolicyFirmwareTests {

    /// Every other gate open, so the release is the only thing left to refuse.
    private func open(on firmware: FirmwareBuild?) -> SafetyPolicy {
        SafetyPolicy(
            allowsControl: true,
            confirmedActions: [LitaCoil.make, LitaRegister.hotWaterToggle],
            firmware: firmware)
    }

    /// One write of each kind the app sends, each allowed on 215.
    private static let writes: [LitaOperation] = [
        .pressCoil(address: LitaCoil.make),
        .writeRegister(address: LitaRegister.hotWaterToggle, value: 1),
        .ff55(FF55.miloLinkedGrind(microns: 234, rpm: 888)),
    ]

    @Test("Every write is refused while the release is unread")
    func refusedWhileUnread() {
        for write in Self.writes {
            #expect(throws: SafetyDenial.firmwareUnread) { try open(on: nil).authorize(write) }
        }
    }

    @Test("Every write is refused on a release nobody tested, including the one we reversed")
    func refusedOnAnUntestedRelease() {
        // 214 is the image our findings were read from; no write of ours has
        // ever reached a machine running it.
        for build in [FirmwareBuild.referenceImage, FirmwareBuild(version: 216)] {
            for write in Self.writes {
                #expect(throws: SafetyDenial.firmwareUntested(build)) {
                    try open(on: build).authorize(write)
                }
            }
        }
    }

    @Test("The release our machine reported lets every write through")
    func allowedOnOurRelease() throws {
        for write in Self.writes {
            _ = try open(on: .measuredOnOurMachine).authorize(write)
        }
    }

    @Test("Reads and stops still work on an untested release (owner, 2026-11-02)")
    func readsAndStopsSurvive() throws {
        var policy = open(on: FirmwareBuild(version: 216))
        policy.brew = SafetyPolicy.BrewObservation(
            isRunning: true, lastAdvancedAt: Date().addingTimeInterval(-0.5))
        _ = try policy.authorize(
            .readRegisters(address: LitaRegister.telemetryBlock, quantity: 22))
        // The shot a person started at the machine's own button.
        _ = try policy.authorize(.pressCoil(address: LitaCoil.make))
        // The Stop button's second step: hot water off, a verified stop.
        _ = try policy.authorize(.writeRegister(address: LitaRegister.hotWaterToggle, value: 0))
    }
}
