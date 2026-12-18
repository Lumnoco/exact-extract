import Testing

@testable import ExactExtractCore

/// 's last item: read the firmware version, and keep a per-build record.
///
/// The interesting assertions here are about **honesty**, not behaviour. The
/// quirk table has no behaviour-switching entries, deliberately, and these tests
/// are what stop someone adding one on a guess.
@Suite("Firmware build and quirk table")
struct FirmwareQuirksTests {

    @Test("The version register is 0x05A1 — the address four sources agree on")
    func theVersionRegisterAddress() {
        // Hardware (a hardware capture read 215), the image (executed: it stores 214 here),
        // the vendor's cloud ("newversion": "214"), and a tool that is not in the public release's own
        // label for the same frame.
        #expect(LitaRegister.firmwareVersion == 0x05A1)
        #expect(LitaRegister.firmwareVersion == 1441)
    }

    @Test("The build we reversed and the build we measured are NOT the same")
    func theTwoBuildsDiffer() {
        // This is the fact the whole type exists to carry. If these ever became
        // equal by an edit rather than by pulling a new image, every finding
        // would silently acquire a stronger provenance than it has.
        #expect(FirmwareBuild.referenceImage.version == 214)
        #expect(FirmwareBuild.measuredOnOurMachine.version == 215)
        #expect(FirmwareBuild.referenceImage != FirmwareBuild.measuredOnOurMachine)
        #expect(FirmwareBuild.measuredOnOurMachine.releasesAheadOfTheReferenceImage == 1)
    }

    @Test("Our own machine's build does NOT match the image our findings came from")
    func ourMachineIsAheadOfOurEvidence() {
        #expect(!FirmwareBuild.measuredOnOurMachine.matchesTheReferenceImage)
        #expect(FirmwareBuild.referenceImage.matchesTheReferenceImage)
    }

    @Test("A build that is not the reversed one caveats every version-scoped finding")
    func caveatsAreAllOrNothing() {
        // All-or-nothing on purpose. With one image reversed there is no basis
        // for saying which findings survive a version change, and a filter that
        // guessed would be worse than a list admitting it cannot tell.
        #expect(FirmwareQuirks.caveats(for: .referenceImage).isEmpty)
        #expect(
            FirmwareQuirks.caveats(for: .measuredOnOurMachine).count
                == FirmwareQuirks.versionScopedFindings.count)
        #expect(!FirmwareQuirks.versionScopedFindings.isEmpty)
    }

    @Test("Every version-scoped finding names the build it was read from")
    func everyFindingIsAttributed() {
        for entry in FirmwareQuirks.versionScopedFindings {
            #expect(!entry.finding.isEmpty)
            // Everything in the table so far came from the one image. When a
            // second is pulled this stops being true, and that is the point at
            // which the table starts earning its keep.
            #expect(entry.readFrom == .referenceImage)
        }
    }

    @Test("The provenance summary says which way the gap runs")
    func provenanceReadsAsACaveatNotAnError() {
        // A machine one release ahead of our image is not an error — it has been
        // the situation since a hardware capture — so the wording has to carry that without
        // alarming anyone, while still naming the limit.
        let ours = FirmwareBuild.measuredOnOurMachine.provenanceSummary
        #expect(ours.contains("v215"))
        #expect(ours.contains("newer"))
        #expect(ours.contains("214"))

        #expect(FirmwareBuild.referenceImage.provenanceSummary.contains("read from"))

        let older = FirmwareBuild(version: 200).provenanceSummary
        #expect(older.contains("older"))
        #expect(older.contains("14 releases"))
    }

    @Test("The version is carried as the integer the machine reports, not parsed")
    func versionIsNotParsedIntoADottedScheme() {
        // 214 is 214. The vendor's cloud returns the string "214" and the
        // register holds 214; inventing major/minor would be making up a
        // versioning scheme the vendor does not use.
        #expect(FirmwareBuild(version: 215).version == 215)
        #expect(FirmwareBuild(version: 0).releasesAheadOfTheReferenceImage == -214)
    }
}
