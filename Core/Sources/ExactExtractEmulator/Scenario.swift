import Foundation

/// Where a scenario's numbers came from.
///
/// Not decoration, and not optional: it is the field that keeps this whole
/// module on the right side of the rule `SimulatedLitaPeripheral` states — we
/// have never seen a Lita run, so a plausible-looking pressure curve produced by
/// this package is a fabrication, and a fabrication that is not labelled will
/// eventually be quoted back as evidence. ``ScenarioLoader`` refuses to load a
/// scenario that does not declare one.
public enum ScenarioProvenance: String, Sendable, Equatable, Hashable, Codable {

    /// Invented. Plausible in shape, corresponding to no measurement of
    /// anything. Every scenario in this repository is currently this.
    case fabricated

    /// Resampled from a capture of real hardware. None exist yet; the case is
    /// here so that when the first one lands it does not have to pretend to be
    /// fabricated, and so a reader can tell the two apart at a glance.
    case capturedFromHardware = "captured-from-hardware"

    /// Whether a consumer must label output produced from this as simulated.
    public var requiresSimulatedLabel: Bool { self == .fabricated }
}

/// The machine's observable state at an instant, in decoded units.
///
/// Decoded rather than raw registers on purpose: a scenario author should write
/// `9.0` bar, not `90`, and the register encoding should be exercised by the
/// emulator on every tick rather than baked into a data file where a scaling
/// mistake would be invisible. ``TelemetryEncoder`` performs that encoding and
/// is tested by round-tripping through the shipping `LitaTelemetryDecoder`.
///
/// Every field defaults to zero. A keyframe names only what it is saying
/// something about, and anything it omits is zero at that instant — including
/// temperatures, so a scenario that cares about temperature must state it in
/// every keyframe rather than in the first one only.
public struct MachineSample: Sendable, Equatable, Hashable, Codable {
    public var brewTemperature: Double = 0
    public var steamTemperature: Double = 0
    public var pressure: Double = 0
    public var flow: Double = 0
    public var pumpedVolumeMl: Double = 0
    public var pumpActiveTime: Double = 0
    public var weight: Double = 0
    public var scaleFlow: Double = 0
    public var waterLevel: Double = 0
    public var waterTemperature: Double = 0

    /// The volume target the shot will stop at, mL — telemetry register 9.
    ///
    /// **Not interpolated**, for the same reason ``warningNumber`` is not: it is
    /// a setpoint the machine holds for the whole shot, and a value blended
    /// between keyframes would be a target that never existed.
    public var targetVolumeMl: Double = 0

    /// The weight target the shot will stop at, whole grams — telemetry
    /// register 10. Not interpolated, same reason.
    ///
    /// ⚠️ Exactly one of this and ``targetVolumeMl`` is non-zero on a real
    /// machine; the axis is chosen by a selector register we do not poll
    ///. A scenario setting both is describing a machine that does not
    /// exist.
    public var targetWeightGrams: Double = 0

    /// Index into the vendor's `getWarnList()`; `0` is no warning.
    ///
    /// **Not interpolated.** It is a discrete code, and a linear blend between
    /// warning 2 and warning 6 would report warning 4, which means something
    /// else entirely. Steps at the keyframe instead.
    public var warningNumber: Int = 0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func d(_ key: CodingKeys) throws -> Double {
            try c.decodeIfPresent(Double.self, forKey: key) ?? 0
        }
        brewTemperature = try d(.brewTemperature)
        steamTemperature = try d(.steamTemperature)
        pressure = try d(.pressure)
        flow = try d(.flow)
        pumpedVolumeMl = try d(.pumpedVolumeMl)
        pumpActiveTime = try d(.pumpActiveTime)
        weight = try d(.weight)
        scaleFlow = try d(.scaleFlow)
        waterLevel = try d(.waterLevel)
        waterTemperature = try d(.waterTemperature)
        warningNumber = try c.decodeIfPresent(Int.self, forKey: .warningNumber) ?? 0
        targetVolumeMl = try d(.targetVolumeMl)
        targetWeightGrams = try d(.targetWeightGrams)
    }

    /// Linear blend, except ``warningNumber``, which steps.
    public static func interpolate(
        _ start: MachineSample, _ end: MachineSample, fraction: Double
    ) -> MachineSample {
        func lerp(_ a: Double, _ b: Double) -> Double { a + (b - a) * fraction }
        var result = MachineSample()
        result.brewTemperature = lerp(start.brewTemperature, end.brewTemperature)
        result.steamTemperature = lerp(start.steamTemperature, end.steamTemperature)
        result.pressure = lerp(start.pressure, end.pressure)
        result.flow = lerp(start.flow, end.flow)
        result.pumpedVolumeMl = lerp(start.pumpedVolumeMl, end.pumpedVolumeMl)
        result.pumpActiveTime = lerp(start.pumpActiveTime, end.pumpActiveTime)
        result.weight = lerp(start.weight, end.weight)
        result.scaleFlow = lerp(start.scaleFlow, end.scaleFlow)
        result.waterLevel = lerp(start.waterLevel, end.waterLevel)
        result.waterTemperature = lerp(start.waterTemperature, end.waterTemperature)
        result.warningNumber = start.warningNumber
        result.targetVolumeMl = start.targetVolumeMl
        result.targetWeightGrams = start.targetWeightGrams
        return result
    }
}

/// What the Bookoo scale reads at an instant.
///
/// Separate from ``MachineSample/weight`` because they are different
/// measurements of the same coffee: the machine's is a number the Lita reports
/// over Modbus, and this is what the scale itself streams. Driving both from one
/// scenario keeps them consistent, which is the point of putting the scale on
/// the same harness — a shot where the two disagree is a bug in the app's
/// merging, and it can only be produced if both are being driven.
public struct ScaleSample: Sendable, Equatable, Hashable, Codable {
    public var weight: Double = 0
    public var flow: Double = 0

    public init(weight: Double = 0, flow: Double = 0) {
        self.weight = weight
        self.flow = flow
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        weight = try c.decodeIfPresent(Double.self, forKey: .weight) ?? 0
        flow = try c.decodeIfPresent(Double.self, forKey: .flow) ?? 0
    }

    public static func interpolate(
        _ start: ScaleSample, _ end: ScaleSample, fraction: Double
    ) -> ScaleSample {
        ScaleSample(
            weight: start.weight + (end.weight - start.weight) * fraction,
            flow: start.flow + (end.flow - start.flow) * fraction)
    }
}

/// One instant on a timeline.
public struct Keyframe: Sendable, Equatable, Hashable, Codable {
    /// Seconds from the start of the timeline this keyframe belongs to.
    public let t: Double
    public let machine: MachineSample
    public let scale: ScaleSample

    public init(t: Double, machine: MachineSample = MachineSample(), scale: ScaleSample = ScaleSample()) {
        self.t = t
        self.machine = machine
        self.scale = scale
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        t = try c.decode(Double.self, forKey: .t)
        machine = try c.decodeIfPresent(MachineSample.self, forKey: .machine) ?? MachineSample()
        scale = try c.decodeIfPresent(ScaleSample.self, forKey: .scale) ?? ScaleSample()
    }
}

/// A timeline: keyframes in time order, sampled by interpolation.
///
/// Sampling before the first keyframe returns the first; after the last,
/// the last. Holding rather than extrapolating is deliberate — a linear
/// extrapolation of a pressure ramp reaches 40 bar in a minute, and the emulator
/// should sit still at the end of a script rather than invent an ending.
public struct Timeline: Sendable, Equatable, Hashable, Codable {
    public let keyframes: [Keyframe]

    public init(keyframes: [Keyframe]) {
        self.keyframes = keyframes
    }

    /// The last keyframe's time, or 0 for an empty timeline.
    public var duration: Double { keyframes.last?.t ?? 0 }

    public func sample(at time: Double) -> Keyframe {
        guard let first = keyframes.first else { return Keyframe(t: time) }
        guard time > first.t else { return Keyframe(t: time, machine: first.machine, scale: first.scale) }
        guard let last = keyframes.last, time < last.t else {
            let end = keyframes[keyframes.count - 1]
            return Keyframe(t: time, machine: end.machine, scale: end.scale)
        }
        var index = 0
        while index + 1 < keyframes.count, keyframes[index + 1].t <= time { index += 1 }
        let start = keyframes[index]
        let end = keyframes[index + 1]
        let span = end.t - start.t
        let fraction = span > 0 ? (time - start.t) / span : 0
        return Keyframe(
            t: time,
            machine: MachineSample.interpolate(start.machine, end.machine, fraction: fraction),
            scale: ScaleSample.interpolate(start.scale, end.scale, fraction: fraction))
    }
}

/// A scripted run of the machine, grinder and scale.
///
/// Two timelines rather than one, because the two clocks are different things.
/// ``idle`` is indexed by wall time since the emulator started; ``brew`` is
/// indexed by *shot-elapsed* time and starts when the client writes coil
/// `0x0096`. That split is what makes the round trip real: the app's own start
/// command is what advances the brew timeline, so a test that never sends one
/// never sees a shot, and a test that sends a stop mid-curve gets a shot that
/// really stops there.
public struct Scenario: Sendable, Equatable, Hashable, Codable {

    public let schemaVersion: Int
    public let name: String
    public let provenance: ScenarioProvenance

    /// Where the numbers came from, in prose. Required and non-empty.
    ///
    /// For a fabricated scenario this says what was invented and on what
    /// reasoning; for a captured one it cites the capture. A reader who finds
    /// this file in six months must not have to guess.
    public let basis: String

    /// Sampled while no shot is running.
    public let idle: Timeline

    /// Sampled from shot start, in shot-elapsed seconds.
    public let brew: Timeline

    /// How long a single-dose grind takes, in seconds.
    ///
    /// Applies from the moment an `FF55` `0x20` frame arrives (the grinder link-register map: that
    /// command sets grind size and RPM *and* runs a dose). Fabricated like
    /// everything else here — no Milo has been timed.
    public let grindSeconds: Double

    public init(
        schemaVersion: Int = 1,
        name: String,
        provenance: ScenarioProvenance,
        basis: String,
        idle: Timeline,
        brew: Timeline,
        grindSeconds: Double = 8
    ) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.provenance = provenance
        self.basis = basis
        self.idle = idle
        self.brew = brew
        self.grindSeconds = grindSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        name = try c.decode(String.self, forKey: .name)
        provenance = try c.decode(ScenarioProvenance.self, forKey: .provenance)
        basis = try c.decode(String.self, forKey: .basis)
        idle = Timeline(keyframes: try c.decodeIfPresent([Keyframe].self, forKey: .idle) ?? [])
        brew = Timeline(keyframes: try c.decodeIfPresent([Keyframe].self, forKey: .brew) ?? [])
        grindSeconds = try c.decodeIfPresent(Double.self, forKey: .grindSeconds) ?? 8
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(name, forKey: .name)
        try c.encode(provenance, forKey: .provenance)
        try c.encode(basis, forKey: .basis)
        try c.encode(idle.keyframes, forKey: .idle)
        try c.encode(brew.keyframes, forKey: .brew)
        try c.encode(grindSeconds, forKey: .grindSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case name, provenance, basis, idle, brew
        case grindSeconds = "grind_seconds"
    }
}
