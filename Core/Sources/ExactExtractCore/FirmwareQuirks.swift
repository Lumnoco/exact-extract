import Foundation

/// What we know about one build of the machine's main-board firmware, and
/// — more usefully — what we do **not** know about it.
///
/// asked for this, and named the reason: the Decent lesson. Every
/// behaviour this project has established was established against **one**
/// image. A research note that is not in the public release closes with the sentence
/// this type exists to enforce: *"All of the above is one firmware version. A
/// limit read here is a limit of v214."*
///
/// ## The failure this prevents
///
/// Not "a quirk fires on the wrong build". That would require us to have
/// per-build quirks, and we have one build. The failure is quieter and has
/// already happened elsewhere in this project: a fact discovered against one
/// artefact gets written down as a fact about the machine, and then nobody can
/// tell which claims would need re-deriving if the machine were updated.
/// is the standing example on the app side and the brew-trigger trace on the firmware
/// side. A version the client reads but never records buys nothing.
///
/// So this is deliberately **not** a behaviour-switch table. It is a record of
/// provenance, keyed by the number the machine reports, with one question it can
/// answer: *is what we believe about this machine actually about this machine?*
public struct FirmwareBuild: Sendable, Equatable, Hashable, Codable {

    /// What ``LitaRegister/firmwareVersion`` reported, verbatim.
    ///
    /// A plain integer because that is what the register holds and what the
    /// vendor's cloud returns (`"newversion": "214"`). Not parsed into
    /// major/minor: 214 is 214, and inventing a dotted structure the vendor does
    /// not use would be making up a versioning scheme.
    public let version: Int

    public init(version: Int) {
        self.version = version
    }

    /// The image this project's firmware findings were derived from.
    ///
    public static let referenceImage = FirmwareBuild(version: 214)

    /// The build on a production Lita, as measured.
    ///
    /// ⚠️ **Not the same as ``referenceImage``**, and that is the whole point
    /// of recording both. The firmware findings are one release behind the metal
    /// they are used against.
    public static let measuredOnOurMachine = FirmwareBuild(version: 215)

    /// The builds this client's writes have been tested against on a real
    /// machine. Anything else gets readings only.
    ///
    /// ⚠️ Not ``referenceImage``: 214 is the image we read, and no write
    /// from this client has ever reached a machine running it. The emulator
    /// and the demo machine report 215 as well, so they need no entry.
    public static let testedForControl: Set<FirmwareBuild> = [.measuredOnOurMachine]

    /// Whether this client may write to a machine running this build.
    public var isTestedForControl: Bool {
        Self.testedForControl.contains(self)
    }

    /// Whether our firmware-derived findings were read from *this* build.
    ///
    /// `false` does not mean a finding is wrong. It means the finding is
    /// evidence about a neighbouring build, which is a weaker claim than the
    /// findings docs make on their own, and a client that can tell the
    /// difference can say so instead of asserting.
    public var matchesTheReferenceImage: Bool {
        self == Self.referenceImage
    }

    /// How far this build is from the one our findings describe. Signed: positive is
    /// newer.
    ///
    /// Offered rather than a boolean because the distance is the interesting
    /// part. One release ahead is the situation we are actually in and is mild;
    /// twenty would mean the findings need re-deriving before anything actuates.
    public var releasesAheadOfTheReferenceImage: Int {
        version - Self.referenceImage.version
    }

    /// A sentence for a diagnostics screen, rather than a bare number.
    ///
    /// Phrased so that the common case — a machine one release ahead of our
    /// image — reads as a known, bounded caveat and not as an error. It is not
    /// an error; it has been the situation since a hardware capture.
    public var provenanceSummary: String {
        switch releasesAheadOfTheReferenceImage {
        case 0:
            "v\(version) — the build our firmware findings were read from."
        case let delta where delta > 0:
            """
            v\(version) — \(delta) release\(delta == 1 ? "" : "s") newer than \
            v\(Self.referenceImage.version), the image our firmware findings \
            were read from. Those findings are evidence about v\
            \(Self.referenceImage.version).
            """
        case let delta:
            """
            v\(version) — \(-delta) release\(delta == -1 ? "" : "s") older than \
            v\(Self.referenceImage.version), the image our firmware findings \
            were read from. A behaviour we found may not exist here yet.
            """
        }
    }
}

/// The quirk table itself: which findings are keyed to a build, and to which.
///
/// ⚠️ **It has no entries that change behaviour, and that is honest rather than
/// unfinished.** A quirk entry is only worth having when two builds have been
/// observed to differ, and we have observed exactly one build's code. Inventing
/// version predicates now — "this applies from v200" — would be asserting
/// boundaries nobody has seen, which is the specific mistake this whole project
/// keeps correcting.
///
/// What it does instead is name the findings whose evidence is
/// **version-scoped**, so that the day a second image is pulled there is a list
/// to re-check rather than a codebase to re-read.
public enum FirmwareQuirks {

    /// One finding, and the build its evidence came from.
    public struct Entry: Sendable, Equatable, Hashable {
        /// What was found, in one line.
        public let finding: String
        /// The build it was read from or executed against.
        public let readFrom: FirmwareBuild

        public init(finding: String, readFrom: FirmwareBuild = .referenceImage) {
            self.finding = finding
            self.readFrom = readFrom
        }
    }

    /// Everything this client believes on the strength of one firmware image.
    ///
    /// Kept in one list rather than spread across the types that use each fact,
    /// because the question it answers is asked all at once: *if the machine is
    /// updated, what stops being evidence?*
    public static let versionScopedFindings: [Entry] = [
        Entry(
            finding: "Stage times are ×1000 into a 16-bit field, so 65 s is the per-stage "
                + "ceiling and an authored 600 s stage runs 10.18 s."),
        Entry(
            finding: "18 authorable stages of the 20 the firmware walks, and a 450 s shot cap."),
        Entry(
            finding: "The machine validates nothing a client writes — no range check on a "
                + "value, no address check on a register."),
        Entry(
            finding: "A mode-2 stage's field +1 is a pump selector: 1 is the brew pump, 2 adds "
                + "the pressure-regulated actuator, anything else runs nothing."),
        Entry(
            finding: "FC01/03/05/06 require a frame of exactly 8 bytes; FC10 requires "
                + "byteCount + 9 == frameLength. Every violation is a silent drop."),
        Entry(
            finding: "FC03 answers at most 64 registers and drops a larger request in silence."),
        Entry(
            finding: "An FC06 to 0xFF00 echoes and then reboots the machine into its "
                + "bootloader."),
        Entry(
            finding: "Each brew channel has two trigger coils, read by number, and every one "
                + "of them is a toggle."),
        Entry(
            finding: "No code anywhere reads coil blocks 0xB6 / 0xC1, so they are not a status "
                + "source."),
        Entry(
            finding: "The scale tare is register 4172; coil 0x9C does nothing."),
    ]

    /// The findings a client should caveat when talking to `build`.
    ///
    /// Returns everything when the build is not the one we reversed, and nothing
    /// when it is. Deliberately all-or-nothing: with one image there is no basis
    /// for saying *which* findings survive a version change, and a filter that
    /// guessed would be worse than a list that admits it cannot tell.
    public static func caveats(for build: FirmwareBuild) -> [Entry] {
        build.matchesTheReferenceImage ? [] : versionScopedFindings
    }
}
