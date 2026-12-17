import ExactExtractCore
import Foundation

/// Turns a decoded ``MachineSample`` back into the 22-register `0x057C` block.
///
/// The exact inverse of `ExactExtractCore.LitaTelemetryDecoder.decode`, and the
/// reason scenarios are written in decoded units. Every scaling rule the decoder
/// applies — the `isFastTime` ×10 on register 1, the ×10 on temperatures and
/// pressure, the *absence* of one on registers 7, 13 and 20 — is applied here in
/// reverse, so a scenario author writes `9.0` bar and the emulator produces the
/// bytes a machine reporting 9.0 bar would produce.
///
/// The tests round-trip this through the shipping decoder rather than asserting
/// register values by hand. That is the same trick `SimulatedLitaPeripheral`
/// uses on `ModbusDecoder`: if the two ever disagree about a scale factor, the
/// round trip fails instead of the emulator quietly reporting the wrong number
/// forever.
///
/// - Note: registers 0, 3, 12, 14, 15, 16 and 17 are left at zero. They are not
///   zero on a real machine — they are **unmapped**, and the only honest thing
///   an encoder can do with a register whose meaning is unknown is decline to
///   invent a value for it. A capture is what fills them in.
///
///   Registers **9 and 10 used to be on that list** and are not any more: they
///   are the volume and weight brew targets, read off the firmware and
///   confirmed by executing it. They were in the block we polled the
///   whole time.
public enum TelemetryEncoder {

    /// Encode a sample, plus the elapsed shot time the emulator is keeping.
    ///
    /// - Parameters:
    ///   - sample: the state to report, in decoded units.
    ///   - elapsedSeconds: shot-elapsed time, or `nil` when no shot is running.
    ///     A `nil` writes register 1 as zero, which the decoder reports back as
    ///     `elapsedTime == nil` — the two ends agree that the report carries no
    ///     time rather than a time of zero.
    ///   - flags: the scaling flags to encode for. Must match what the consumer
    ///     will decode with, or the emulator and the app disagree by 10×.
    public static func registers(
        for sample: MachineSample,
        elapsedSeconds: Double?,
        flags: TelemetryFlags = .litaLA
    ) -> [UInt16] {
        func raw(_ value: Double) -> UInt16 {
            UInt16(clamping: Int(value.rounded()))
        }
        func tenths(_ value: Double) -> UInt16 {
            UInt16(clamping: Int((value * 10).rounded()))
        }

        var values = [UInt16](repeating: 0, count: LitaRegister.telemetryBlockCount)

        let elapsed = elapsedSeconds ?? 0
        values[1] = flags.isFastTime ? tenths(elapsed) : raw(elapsed)
        values[2] = raw(Double(sample.warningNumber))
        values[4] = tenths(sample.steamTemperature)
        values[5] = tenths(sample.brewTemperature)
        values[6] = tenths(sample.pressure)
        values[7] = raw(sample.pumpedVolumeMl)
        // Register 8 is the whole-gram reading the vendor's calibration page
        // shows; the decoder floors register 8 ÷ 10, so the same ×10 encoding
        // as register 11 produces it.
        values[8] = tenths(sample.weight)
        values[11] = tenths(sample.weight)
        // The brew targets, the shot state-machine review. Register 9 is plain mL and register 10 is
        // WHOLE GRAMS — the firmware scales that one up (× 10) when it compares
        // against the raw scale reading, rather than storing tenths here.
        values[9] = raw(sample.targetVolumeMl)
        values[10] = raw(sample.targetWeightGrams)
        values[13] = raw(sample.pumpActiveTime)
        values[18] = flags.isFastSpeed ? tenths(sample.flow) : raw(sample.flow)
        values[19] = tenths(sample.scaleFlow)
        values[20] = raw(sample.waterLevel)
        values[21] = tenths(sample.waterTemperature)
        return values
    }
}
