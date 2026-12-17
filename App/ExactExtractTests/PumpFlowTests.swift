import ExactExtractCore
import Testing

@testable import ExactExtract

/// the machine's flow register is whole mL/s, so live pump flow is
/// the pumped-volume rise, on the dashboard tile and in free run alike.
@Suite("Live pump flow")
struct PumpFlowTests {

    /// Shot 175's extraction: the register holds 1 while the pump moves 1.75
    /// mL/s, and the volume counter itself only counts whole millilitres.
    @Test("Pump flow follows the pumped volume, not the whole-number register")
    func followsVolume() throws {
        let samples = stride(from: 0.0, through: 17, by: 0.5).map { t in
            ShotSample(
                time: t, pressure: 8, flow: 1, weight: 0, brewTemperature: 93,
                pumpedVolumeMl: (35 + 1.75 * t).rounded(.down))
        }
        let rate = try #require(ChartSeries.latestPumpFlow(samples))
        #expect(abs(rate - 1.75) < 0.5)
        #expect(rate > 1.2)
    }

    @Test("With no volume reported, the register is all there is")
    func fallsBackToRegister() {
        let samples = (0..<6).map {
            ShotSample(time: Double($0), pressure: 8, flow: 2, weight: 0, brewTemperature: 93)
        }
        #expect(ChartSeries.latestPumpFlow(samples) == 2)
    }
}
