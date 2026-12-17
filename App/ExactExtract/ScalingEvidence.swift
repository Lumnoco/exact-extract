import ExactExtractCore
import Observation

/// Which telemetry fields hit the decoder's clamp during the current
/// extraction, and the live chart's axis ceiling that follows from it
///, extracted from ``DashboardModel``.
///
/// The scaling flags themselves are settled for this machine (the telemetry-scaling work,
/// ), so nothing here judges the decode any more; the clamp record only
/// keeps a railed trace from being drawn as a flat measurement.
@MainActor
@Observable
final class ScalingEvidence {

    /// Which fields have hit the clamp at any point in the current extraction.
    ///
    /// Kept per extraction rather than per report: a trace that railed for
    /// three seconds and then came off the ceiling still has a clamped section,
    /// and if the axis relaxed the moment the live sample dropped below the
    /// clamp, that section would silently turn back into a plateau.
    private(set) var saturatedThisShot: LitaTelemetry.Saturation = []

    /// Fold in the fields the latest report clamped.
    func observeSaturation(_ saturated: LitaTelemetry.Saturation?) {
        if let saturated { saturatedThisShot.formUnion(saturated) }
    }

    /// A new extraction opened; its clamp record starts from the current
    /// report. Per *extraction*, not per segment: a resume is the same
    /// extraction, and relaxing the chart's axis halfway through one would turn
    /// a section that railed into a section that looks flat.
    func extractionOpened(saturatedNow: LitaTelemetry.Saturation?) {
        saturatedThisShot = saturatedNow ?? []
    }

    /// The extraction on screen was ended or dropped.
    func extractionDiscarded() {
        saturatedThisShot = []
    }

    /// The live chart's y-axis ceiling.
    ///
    /// The same idea `ShotChart` uses for recorded shots: never below the
    /// clamp, and 15% above the tallest thing plotted, so a railed trace is
    /// drawn below the top of the axis with headroom above it rather than as a
    /// measurement that happens to be flat. The floor rises on saturation too,
    /// so the headroom is there even when the clamped series is not the
    /// tallest one on screen.
    func chartCeiling(for samples: [ShotSample]) -> Double {
        let clamp = LitaTelemetry.clampCeiling
        var peak = 0.0
        for sample in samples {
            peak = max(peak, sample.pressure, sample.flow)
        }
        var ceiling = max(clamp, peak * 1.15)
        if !saturatedThisShot.isEmpty {
            ceiling = max(ceiling, clamp * 1.15)
        }
        return ceiling
    }
}
