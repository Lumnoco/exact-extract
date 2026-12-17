import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

/// FF55 is the second characteristic — the one that carries grind size, RPM and
/// every pair/unpair operation. It had no representation in `LitaOperation` at
/// all, so `SafetyPolicy` could not refuse an FF55 write because it could not
/// see one. These pin that the gate is now closed *before* the grinder work
/// opens a send path.
@Suite("Safety gate — FF55")
struct SafetyPolicyFF55Tests {

    private static func unlocked() -> SafetyPolicy {
        SafetyPolicy(allowsControl: true, firmware: .measuredOnOurMachine)
    }

    @Test("An unlisted FF55 sub-code is refused even with everything unlocked")
    func unlistedIsRefused() throws {
        let policy = Self.unlocked()
        let frame = FF55.Frame(standing: 0x0001, command: 0x20, payload: [0x05])
        #expect(throws: SafetyDenial.self) {
            _ = try policy.authorize(.ff55(frame))
        }
    }

    /// The provisioning sub-codes are refused *ahead of* the control switch, so
    /// unlocking control cannot reach them and there is no override to find.
    /// `FF55.swift`: a wrong guess here "is not recoverable over the air".
    @Test("Provisioning sub-codes are blocked with no override")
    func provisioningIsPermanentlyBlocked() throws {
        for command: UInt8 in [0x82, 0x87, 0x89] {
            let frame = FF55.Frame(standing: 0x0001, command: command, payload: [])
            for policy in [SafetyPolicy.readOnly, Self.unlocked()] {
                do {
                    _ = try policy.authorize(.ff55(frame))
                    Issue.record("FF55 0x\(String(command, radix: 16)) was authorised")
                } catch let denial as SafetyDenial {
                    guard case .permanentlyBlocked = denial else {
                        Issue.record("expected permanentlyBlocked, got \(denial)")
                        continue
                    }
                } catch {
                    Issue.record("unexpected error \(error)")
                }
            }
        }
    }

    @Test("A locked policy refuses FF55 before asking anything else")
    func lockedRefuses() throws {
        #expect(throws: SafetyDenial.self) {
            _ = try SafetyPolicy.readOnly.authorize(
                .ff55(FF55.Frame(standing: 0x0001, command: 0x20, payload: [])))
        }
    }
}

@Suite("Safety gate — the one FF55 frame the owner approved")
struct AccessoryQueryGateTests {

    @Test("The vendor's accessory-list query passes even a read-only policy")
    func queryPassesReadOnly() {
        #expect(throws: Never.self) {
            try SafetyPolicy.readOnly.authorize(.ff55(FF55.accessoryListQuery))
        }
    }

    @Test("Anything else on FF55 is still refused, even with control on")
    func otherFramesStillRefused() {
        let unlocked = permissive()
        for frame in [
            FF55.Frame(standing: .module, command: .refreshLinkIds, payload: [0x01]),
            FF55.Frame(standing: .module, command: .refreshLinkIds, payload: []),
            FF55.Frame(standing: .module, command: .getSetName, payload: [0x00]),
        ] {
            #expect(throws: SafetyDenial.self) { try unlocked.authorize(.ff55(frame)) }
        }
    }
}

// MARK: - The Milo linked grind

@Suite("Safety gate — the Milo linked grind")
struct MiloGrindGateTests {

    @Test("The approved push passes with control on, and not with it off")
    func pushNeedsControl() throws {
        let push = LitaOperation.ff55(FF55.miloLinkedGrind(microns: 234, rpm: 888))
        _ = try SafetyPolicy(allowsControl: true, firmware: .measuredOnOurMachine).authorize(push)
        #expect(throws: SafetyDenial.controlDisabled) { try SafetyPolicy.readOnly.authorize(push) }
    }

    @Test("Out of range, or not the vendor's shape, is refused")
    func outOfShapeIsRefused() {
        let policy = SafetyPolicy(allowsControl: true, firmware: .measuredOnOurMachine)
        for frame in [
            FF55.miloLinkedGrind(microns: 700, rpm: 888),
            FF55.miloLinkedGrind(microns: 234, rpm: 100),
            FF55.Frame(standing: .accessory, command: .accessoryData, payload: [0, 0, 0, 0, 0, 0, 0, 0xEA]),
        ] {
            #expect(throws: SafetyDenial.self) { try policy.authorize(.ff55(frame)) }
        }
    }
}
