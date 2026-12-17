import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractTransport

@Suite("Scale dose confirmation")
struct ScaleDoseTrackerTests {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test("Nothing has been claimed before anything is sent")
    func startsUnset() {
        let tracker = ScaleDoseTracker()

        #expect(tracker.state == .unset)
        #expect(tracker.state.caption == nil)
    }

    @Test("The echo the hardware sends confirms the dose")
    func echoConfirms() {
        // The measured exchange, the scale-dose work: setDoseWeight(18.0) -> powder 18.00 g
        // ~190 ms later.
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.0, at: t0)
        #expect(tracker.state == .pending(grams: 18.0))

        tracker.observed(echo: 18.0)

        #expect(tracker.state == .confirmed(grams: 18.0))
        // A scale that did as it was told says nothing to the user.
        #expect(tracker.state.caption == nil)
    }

    @Test("The echo is compared against what the wire carried, not what was asked")
    func comparesAgainstQuantisedValue() {
        // The frame carries grams x10, so 18.04 g leaves as 18.0 g and the
        // scale echoes 18.00. That is obedience, not disagreement — comparing
        // against the request would report a permanent mismatch on a correct
        // scale.
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.04, at: t0)

        #expect(tracker.state == .pending(grams: 18.0))

        tracker.observed(echo: 18.0)

        #expect(tracker.state == .confirmed(grams: 18.0))
    }

    @Test("A different value coming back is a mismatch, and says both numbers")
    func differentValueMismatches() {
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.0, at: t0)

        tracker.observed(echo: 20.0)

        #expect(tracker.state == .mismatch(sent: 18.0, echoed: 20.0))
        #expect(tracker.state.caption == "scale is holding 20.0 g, not 18.0 g")
    }

    @Test("A 0.1 g disagreement is a mismatch — the wire can express it")
    func onePipDifferenceIsAMismatch() {
        // The tolerance exists for float representation, not for rounding
        // slack. 0.1 g is the finest thing the frame can say, so a scale
        // holding 18.1 when we sent 18.0 is genuinely holding something else.
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.0, at: t0)

        tracker.observed(echo: 18.1)

        #expect(tracker.state == .mismatch(sent: 18.0, echoed: 18.1))
    }

    @Test("Silence past the deadline reads as firmware too old, not as an error")
    func silenceBecomesUnacknowledged() {
        // The failure this exists to catch: setDoseWeight wants firmware
        // >= V3.2.4 beta / V4.0.0, and an older scale ignores it with no error
        // and no echo. Absence is the only signal there is.
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.0, at: t0)

        tracker.tick(now: t0.addingTimeInterval(ScaleDoseTracker.echoDeadline - 0.01))
        #expect(tracker.state == .pending(grams: 18.0))

        tracker.tick(now: t0.addingTimeInterval(ScaleDoseTracker.echoDeadline))

        #expect(tracker.state == .unacknowledged(grams: 18.0))
        #expect(
            tracker.state.caption
                == "the scale did not acknowledge — its firmware may be too old")
    }

    @Test("An echo arriving with nothing outstanding is ignored")
    func unsolicitedEchoIsIgnored() {
        // We have never seen a spontaneous powder frame, but a second app on
        // the same scale would produce one. Treating it as a mismatch would
        // accuse a command we never sent.
        var tracker = ScaleDoseTracker()

        tracker.observed(echo: 25.0)

        #expect(tracker.state == .unset)
    }

    @Test("An echo after the deadline does not resurrect a settled verdict")
    func lateEchoDoesNotOverwrite() {
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.0, at: t0)
        tracker.tick(now: t0.addingTimeInterval(5))
        #expect(tracker.state == .unacknowledged(grams: 18.0))

        tracker.observed(echo: 18.0)

        #expect(tracker.state == .unacknowledged(grams: 18.0))
    }

    @Test("A dropped link forgets the dose rather than asserting it still holds")
    func resetClearsState() {
        // The dose lives inside the scale. A scale that went away and came
        // back has not necessarily kept it, and reporting the old value as
        // confirmed would be a claim about a device we stopped talking to.
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.0, at: t0)
        tracker.observed(echo: 18.0)

        tracker.reset()

        #expect(tracker.state == .unset)
    }

    @Test("A second send supersedes the first")
    func resendReplacesTheOutstandingValue() {
        var tracker = ScaleDoseTracker()
        tracker.sent(grams: 18.0, at: t0)
        tracker.sent(grams: 20.0, at: t0.addingTimeInterval(1))

        // The first command's echo is no longer what we are waiting for.
        tracker.observed(echo: 20.0)

        #expect(tracker.state == .confirmed(grams: 20.0))
    }
}

@Suite("Dose quantisation")
struct DoseQuantisationTests {

    @Test("The wire carries tenths, so the applied dose is the request rounded")
    func quantisesToTenths() {
        #expect(BookooCommand.quantisedDoseGrams(18.0) == 18.0)
        #expect(BookooCommand.quantisedDoseGrams(18.04) == 18.0)
        #expect(BookooCommand.quantisedDoseGrams(18.06) == 18.1)
    }

    @Test("A negative dose clamps to zero, as the encoder does")
    func negativesClamp() {
        #expect(BookooCommand.quantisedDoseGrams(-5) == 0)
    }

    @Test("Quantisation and the frame agree — they share one implementation")
    func quantisationMatchesTheFrame() {
        // If these ever disagree the echo compares against a value we never
        // sent, and a correct scale reports a permanent mismatch.
        for request in [0.0, 0.04, 17.95, 18.0, 18.04, 18.06, 20.0, 30.0] {
            let frame = BookooCommand.setDoseWeight(grams: request).frame
            let onTheWire = Double(UInt16(frame[3]) << 8 | UInt16(frame[4])) / 10

            #expect(onTheWire == BookooCommand.quantisedDoseGrams(request))
        }
    }

    @Test("The golden frame from hardware still encodes byte for byte")
    func goldenFrame() {
        // Captured from the Themis Ultra, the scale-dose work.
        #expect(BookooCommand.setDoseWeight(grams: 18.0).frame == [0x03, 0x0A, 0x0D, 0x00, 0xB4, 0xB0])
        #expect(BookooCommand.setDoseWeight(grams: 20.0).frame == [0x03, 0x0A, 0x0D, 0x00, 0xC8, 0xCC])
    }
}

@Suite("Simulated scale: dose")
struct SimulatedScaleDoseTests {

    @Test("Setting a dose echoes a powder frame carrying the applied value")
    func doseEchoesPowderFrame() async throws {
        let scale = SimulatedBookooScale()
        let client = BookooScaleClient(link: scale)
        await client.start()
        var messages = await client.messages().makeAsyncIterator()
        try await client.connect()

        try await client.send(.setDoseWeight(grams: 18.0))

        let message = await messages.next()
        #expect(message == .powderWeight(grams: 18.0, raw: {
            var frame: [UInt8] = [0x03, 0x0F, 0x2B, 0x00, 0x07, 0x08]
            frame.append(contentsOf: [UInt8](repeating: 0, count: 13))
            return BookooChecksum.appending(to: frame)
        }()))
        #expect(await scale.currentDose == 18.0)
    }

    @Test("The echo is 20 bytes, the length the hardware sends")
    func echoLengthMatchesHardware() async throws {
        let scale = SimulatedBookooScale()

        let frame = await scale.emitPowderWeight(grams: 18.0)

        #expect(frame.count == 20)
        #expect(try BookooDecoder.decode(frame) == .powderWeight(grams: 18.0, raw: frame))
    }

    @Test("A scale below the firmware floor swallows the command silently")
    func oldFirmwareIsSilent() async throws {
        // No error, no echo, and the command still reaches the radio — which
        // is precisely why ScaleDoseTracker needs a deadline rather than an
        // error path.
        let scale = SimulatedBookooScale()
        await scale.setRespondsToDose(false)
        let client = BookooScaleClient(link: scale)
        await client.start()
        try await client.connect()

        try await client.send(.setDoseWeight(grams: 18.0))

        #expect(await scale.commandLog.count == 1)
        #expect(await scale.currentDose == 0)
    }
}
