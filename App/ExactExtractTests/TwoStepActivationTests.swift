import Testing

@testable import ExactExtract

/// The assistive-technology path's safety property.
///
/// Before this, `HoldToConfirmButton` published a single accessibility
/// activation that ran confirm *and* send. So a sighted touch user could not
/// start a pressurised extraction with one gesture and a VoiceOver user could,
/// which is the wrong way round and worse than a uniform rule.
///
/// These assert the property directly rather than trusting the comment above
/// the action closure, which is the part a future edit would leave behind.
@Suite("Two-step activation")
struct TwoStepActivationTests {

    /// **The one that matters.** A single activation must never fire.
    @Test("One activation arms and does not fire")
    func oneActivationDoesNotFire() {
        var activation = TwoStepActivation()
        #expect(!activation.isArmed)
        #expect(activation.activate() == .armed)
        #expect(activation.isArmed)
    }

    @Test("The second activation fires and disarms")
    func secondActivationFires() {
        var activation = TwoStepActivation()
        _ = activation.activate()
        #expect(activation.activate() == .fired)
        #expect(!activation.isArmed, "firing must leave the control disarmed")
    }

    /// A fired control is back to needing two activations. Otherwise every
    /// activation after the first would fire, which is the hole reopened one
    /// step later.
    @Test("After firing, it takes two activations again")
    func firingResetsTheCycle() {
        var activation = TwoStepActivation()
        _ = activation.activate()
        #expect(activation.activate() == .fired)
        #expect(activation.activate() == .armed, "a fired control must re-arm, not re-fire")
        #expect(activation.activate() == .fired)
    }

    /// The armed state expires, so a stray activation minutes later lands on a
    /// disarmed control rather than starting a shot.
    @Test("Expiring disarms without firing")
    func disarmDoesNotFire() {
        var activation = TwoStepActivation()
        #expect(activation.activate() == .armed)
        activation.disarm()
        #expect(!activation.isArmed)
        // And the next activation arms rather than firing — the expiry must not
        // leave the control one activation away from acting.
        #expect(activation.activate() == .armed)
    }

    @Test("Disarming an unarmed control is inert")
    func disarmIsIdempotent() {
        var activation = TwoStepActivation()
        activation.disarm()
        activation.disarm()
        #expect(!activation.isArmed)
        #expect(activation.activate() == .armed)
    }

    /// Whatever the sequence, the number of fires can never exceed half the
    /// activations — the property stated as arithmetic rather than as cases.
    @Test("Fires never outnumber activation pairs")
    func firesNeverExceedHalfTheActivations() {
        var activation = TwoStepActivation()
        var fires = 0
        let activations = 101
        for _ in 0..<activations where activation.activate() == .fired { fires += 1 }
        #expect(fires == activations / 2)
    }
}
