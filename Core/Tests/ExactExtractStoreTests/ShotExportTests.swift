import ExactExtractCore
import Foundation
import Testing

@testable import ExactExtractStore

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private let registers: [UInt16] = [
    0, 275, 0, 0, 1234, 932, 90, 20, 361, 0, 0, 360,
    0, 0, 0, 2, 3, 0, 21, 18, 320, 925,
]

private let exampleScaleSamples = [
    ScaleSample(time: 0.9, weight: 0.4, flowRate: 0.5, raw: [0x03, 0x0B, 0x00, 0x2B]),
    ScaleSample(time: 27.1, weight: 36.4, flowRate: 1.9, raw: [0x03, 0x0B, 0x1B, 0x2B]),
]

/// One extraction stopped for three minutes and resumed. The axis
/// runs 1…27.5 either way; only these say the machine stood idle in the middle.
private let pausedSegments = [
    ShotSegment(startedAt: t0, endedAt: t0.addingTimeInterval(12), axisOffset: 0),
    ShotSegment(
        startedAt: t0.addingTimeInterval(192), endedAt: t0.addingTimeInterval(207.5),
        axisOffset: 12),
]

/// Two readings shaped like the ones the recorder actually makes: every field
/// the current schema has, populated.
///
/// `pumpActiveTime` and `pumpedVolumeMl` used to be left `nil` here, and that
/// was the whole of the export-field fix. Both registers (1417 and 1411) sit inside the
/// 22-register block we already poll, so a sample the recorder built always
/// carries them — they are `nil` only for a sample read back from an archive
/// written before schema 4 / 6. A fixture that omitted them therefore described
/// a shot the app cannot record, and "JSON round-trips a shot exactly" passed
/// for four schema versions while the encoder silently wrote neither field and
/// the decoder silently discarded both. The assertion was right; the fixture
/// was too weak to make it mean anything.
private let exampleSamples = [
    ShotSample(
        time: 1.0, pressure: 3.2, flow: 0.4, weight: 0.5,
        brewTemperature: 93.2, pumpActiveTime: 0.6, pumpedVolumeMl: 2.4,
        registers: registers),
    ShotSample(
        time: 27.5, pressure: 9.0, flow: 2.1, weight: 36.0,
        brewTemperature: 92.4, pumpActiveTime: 24.8, pumpedVolumeMl: 61.5,
        registers: registers),
]

/// The same two readings as an archive written before schema 4 holds them:
/// no pump-active time, no pumped volume.
///
/// Kept as its own fixture rather than by weakening ``exampleSamples``, because
/// "absent" and "present" are two different things the export has to render
/// differently — an empty CSV cell versus a number — and only a fixture that is
/// genuinely missing the values can prove the empty cell.
private let legacySamples = [
    ShotSample(
        time: 1.0, pressure: 3.2, flow: 0.4, weight: 0.5,
        brewTemperature: 93.2, registers: registers),
    ShotSample(
        time: 27.5, pressure: 9.0, flow: 2.1, weight: 36.0,
        brewTemperature: 92.4, registers: registers),
]

private func exampleShot(
    note: String = "", flags: TelemetryFlags = .litaLA,
    samples: [ShotSample] = exampleSamples,
    scaleSamples: [ScaleSample] = [],
    segments: [ShotSegment] = []
) -> RecordedShot {
    RecordedShot(
        startedAt: t0,
        endedAt: t0.addingTimeInterval(27.5),
        flags: flags,
        note: note,
        samples: samples,
        scaleSamples: scaleSamples,
        segments: segments)
}

@Suite("Shot export")
struct ShotExportTests {

    // MARK: CSV

    @Test("CSV has one header row and one row per sample")
    func csvShape() {
        let csv = ShotExport.csv(exampleShot())
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.isEmpty }
        let dataLines = lines.filter { !$0.hasPrefix("#") }

        #expect(dataLines.count == 3)  // header + 2 samples
        #expect(
            dataLines.first
                == "wall_clock_time_s,pressure_bar,flow_per_s,weight_g,brew_temp_c,pump_active_time_s,pumped_volume_ml,raw_registers_hex")
    }

    @Test("CSV carries the decode flags, without which it cannot be re-derived")
    func csvCarriesFlags() {
        let csv = ShotExport.csv(exampleShot())

        // The difference between a 27.5-second shot and a 275-second one. An
        // export that omits these is not reproducible.
        #expect(csv.contains("# flag_is_fast_time,true"))
        // Follows `TelemetryFlags.litaLA`, which Run 02 corrected to
        // clear after measuring register 18 raw on hardware. This test is about
        // the flags being *carried* in the export at all — without them a CSV
        // cannot be re-derived — so it tracks the default deliberately.
        #expect(csv.contains("# flag_is_fast_speed,false"))
        #expect(csv.contains("# flag_has_scale,true"))
        #expect(csv.contains("# flag_is_cleaning,false"))
    }

    @Test("CSV carries the raw registers as wire-order hex")
    func csvCarriesRawRegisters() {
        let csv = ShotExport.csv(exampleShot())
        // Same bytes as the Modbus payload, so this pastes straight into
        // tools/decode_telemetry.py.
        #expect(csv.contains("0000011300000000"))
    }

    @Test("Numbers use a dot, whatever the machine's locale")
    func csvIsLocaleIndependent() {
        let csv = ShotExport.csv(exampleShot())

        // A locale-aware formatter would write "9,0" in much of Europe, which
        // silently breaks the file's own field separator.
        #expect(csv.contains("27.5,9,2.1,36,92.4"))
        #expect(!csv.contains("9,0,"))
    }

    @Test("A note containing a comma is quoted rather than breaking the row")
    func csvEscapesNotes() {
        let csv = ShotExport.csv(exampleShot(note: "18g in, 36g out"))
        #expect(csv.contains("\"18g in, 36g out\""))
    }

    @Test("A note containing a quote doubles it")
    func csvEscapesQuotes() {
        let csv = ShotExport.csv(exampleShot(note: "tasted \"sour\""))
        #expect(csv.contains("\"tasted \"\"sour\"\"\""))
    }

    @Test("An empty shot still exports a well-formed file")
    func csvEmptyShot() {
        let csv = ShotExport.csv(
            RecordedShot(startedAt: t0, flags: .litaLA, samples: []))
        #expect(csv.contains("time_s,pressure_bar"))
        #expect(csv.hasSuffix("\n"))
    }

    // MARK: JSON

    @Test("Timestamps keep sub-second precision")
    func timestampsKeepMilliseconds() throws {
        let data = try ShotExport.json(exampleShot())
        let decoded = try ShotExport.decodeJSON(data)

        // Whole-second ISO-8601 would land this on …:47Z and lose the .5.
        // Sub-second precision is what makes this series alignable against a
        // scale's.
        #expect(decoded.endedAt == t0.addingTimeInterval(27.5))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains(".500"))
    }

    @Test("JSON round-trips a shot exactly")
    func jsonRoundTrip() throws {
        let original = exampleShot(note: "round trip")
        let data = try ShotExport.json(original)

        let decoded = try ShotExport.decodeJSON(data)

        // An export format that cannot be read back is a one-way door, and the
        // entire premise is that the data stays the user's.
        #expect(decoded.startedAt == original.startedAt)
        #expect(decoded.endedAt == original.endedAt)
        #expect(decoded.flags == original.flags)
        #expect(decoded.note == original.note)
        #expect(decoded.samples == original.samples)
    }

    // MARK: Per-sample pump clock and pumped volume

    @Test("JSON writes the per-sample pump clock and pumped volume")
    func jsonCarriesPerSamplePumpFields() throws {
        let text = String(decoding: try ShotExport.json(exampleShot()), as: UTF8.self)

        // Asserted against the text rather than only through the round trip,
        // because the round trip would also pass if both sides dropped the
        // fields symmetrically — which is very nearly what happened. CSV has
        // written these two columns since schema 6; a JSON export that did not
        // meant the app's two export formats disagreed about what a shot is.
        #expect(text.contains("\"pump_active_time_s\" : 0.6"))
        #expect(text.contains("\"pump_active_time_s\" : 24.8"))
        #expect(text.contains("\"pumped_volume_ml\" : 2.4"))
        #expect(text.contains("\"pumped_volume_ml\" : 61.5"))
    }

    @Test("A document carrying the pump fields keeps them on import")
    func jsonDecodesPerSamplePumpFields() throws {
        // Hand-written rather than produced by `ShotExport.json`, so this pins
        // the decode side on its own. The two omissions in the export-field fix were
        // independent, and a test that only round-trips cannot tell a working
        // pair from a matched pair of bugs.
        let document = """
            {
              "schema_version": 6,
              "started_at": "\(ISO8601.string(t0))",
              "note": "",
              "flags": {
                "is_fast_time": true, "is_fast_speed": true,
                "has_scale": true, "is_cleaning": false
              },
              "samples": [
                {
                  "time_s": 27.5, "pressure_bar": 9.0, "flow_per_s": 2.1,
                  "weight_g": 36.0, "brew_temp_c": 92.4,
                  "pump_active_time_s": 24.8, "pumped_volume_ml": 61.5,
                  "raw_registers_hex": ""
                }
              ]
            }
            """

        let decoded = try ShotExport.decodeJSON(Data(document.utf8))

        #expect(decoded.samples.first?.pumpActiveTime == 24.8)
        #expect(decoded.samples.first?.pumpedVolumeMl == 61.5)
        // The shot-level clocks read off the last sample, so dropping the
        // per-sample field quietly emptied these too.
        #expect(decoded.pumpActiveDuration == 24.8)
        #expect(decoded.totalWaterMl == 61.5)
    }

    @Test("A pre-schema-4 document decodes with the pump fields absent, not zero")
    func jsonDecodesLegacySamplesAsAbsent() throws {
        // The keys were legitimately missing before schema 4 and 6. Reading
        // them back as 0 would assert that the pump never ran, which is a
        // measurement nobody took — and would be indistinguishable from a real
        // zero. The raw block is exported either way, so registers 7 and 13 are
        // still in the file: an old archive is re-derivable, not lost.
        let decoded = try ShotExport.decodeJSON(
            try ShotExport.json(exampleShot(samples: legacySamples)))

        #expect(decoded.samples.first?.pumpActiveTime == nil)
        #expect(decoded.samples.first?.pumpedVolumeMl == nil)
        #expect(decoded.samples == legacySamples)
    }

    // MARK: The scale series

    @Test("The scale series exports as its own block, below the machine's")
    func csvCarriesScaleSeries() {
        let csv = ShotExport.csv(exampleShot(scaleSamples: exampleScaleSamples))
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: false)

        #expect(lines.contains("scale_time_s,scale_weight_g,scale_flow_g_per_s,raw_frame_hex"))
        #expect(lines.contains("27.1,36.4,1.9,030B1B2B"))
        #expect(csv.contains("# final_scale_weight_g,36.4"))
        // The machine's own header row is untouched: two series, two blocks,
        // no padded cells.
        #expect(
            lines.contains(
                "wall_clock_time_s,pressure_bar,flow_per_s,weight_g,brew_temp_c,pump_active_time_s,pumped_volume_ml,raw_registers_hex"))
    }

    // MARK: The three clocks

    @Test("The CSV header names each clock rather than exporting a bare duration")
    func csvNamesEveryClock() {
        let csv = ShotExport.csv(
            exampleShot(scaleSamples: [
                ScaleSample(time: 0, weight: 0, flowRate: 0),
                ScaleSample(time: 5, weight: 0.4, flowRate: 0.4),
                ScaleSample(time: 6, weight: 0.9, flowRate: 0.5),
                ScaleSample(time: 7, weight: 1.6, flowRate: 0.7),
                ScaleSample(time: 25, weight: 36.0, flowRate: 1.8),
            ]).resolved())

        #expect(csv.contains("# wall_clock_duration_s,27.5"))
        #expect(csv.contains("# first_drop_scale_time_s,5"))
        // 5 s to 25 s on the scale's timer.
        #expect(csv.contains("# extraction_duration_s,20"))
        // `duration_s` was the old unqualified name and must not come back.
        #expect(!csv.contains("# duration_s,"))
    }

    @Test("A shot with no scale exports empty recipe-clock fields, not zeros")
    func csvOmitsRecipeClockWithoutAScale() {
        let csv = ShotExport.csv(exampleShot().resolved())

        #expect(csv.contains("# first_drop_scale_time_s,\n"))
        #expect(csv.contains("# extraction_duration_s,\n"))
        // The wall clock is still there — it is the one every shot has.
        #expect(csv.contains("# wall_clock_duration_s,27.5"))
    }

    @Test("A sample with no pump-active time exports an empty cell, not a zero")
    func csvLeavesAbsentPumpTimeEmpty() throws {
        // Explicitly the pre-schema-4 shape. The ordinary fixture now carries
        // both pump fields, so this test brings its own shot rather
        // than relying on the shared one happening to be missing them — which
        // is how the field went unexported for four schema versions.
        let csv = ShotExport.csv(exampleShot(samples: legacySamples))
        // The formatter trims trailing zeros, so the first sample's row starts
        // "1," not "1.0,".
        let row = try #require(
            csv.split(separator: "\n").first { $0.hasPrefix("1,3.2,") })

        // An empty cell between brew_temp_c and the register hex. A zero here
        // would read as "the pump never ran".
        #expect(row.contains("93.2,,"))
    }

    @Test("A sample with a pump clock and pumped volume writes both CSV cells")
    func csvCarriesPumpTimeAndVolume() throws {
        // CSV has always written these two columns correctly — the export-field fix bug
        // was JSON's alone. But the CSV tests only ever asserted the *header*
        // names and the *absent* case, so nothing here would have caught the
        // same omission had it happened on this side instead. Same
        // false-confidence shape, other format.
        let csv = ShotExport.csv(exampleShot())
        let row = try #require(
            csv.split(separator: "\n").first { $0.hasPrefix("27.5,") })

        // Between brew_temp_c and the register hex, in header order.
        #expect(row.hasPrefix("27.5,9,2.1,36,92.4,24.8,61.5,"))
        // And the two are distinct numbers, not one value written twice: pumped
        // volume is water through the pump, not seconds and not yield.
        #expect(csv.contains("# pump_active_duration_s,24.8"))
        #expect(csv.contains("# total_water_ml,61.5"))
    }

    @Test("A shot with no scale exports no scale block at all")
    func csvOmitsAnAbsentScale() {
        let csv = ShotExport.csv(exampleShot())

        // The block's own header row, not a bare `scale_time_s` substring:
        // 's `# first_drop_scale_time_s` metadata line contains that
        // substring while being nothing to do with the scale block.
        #expect(!csv.contains("scale_time_s,scale_weight_g,scale_flow_g_per_s,raw_frame_hex"))
        #expect(!csv.contains("# scale series"))
        // The metadata line is still present and empty, which says "no scale"
        // rather than "the scale read zero".
        #expect(csv.contains("# final_scale_weight_g,\n"))
    }

    @Test("JSON round-trips the scale series")
    func jsonRoundTripsScaleSeries() throws {
        let original = exampleShot(scaleSamples: exampleScaleSamples)

        let decoded = try ShotExport.decodeJSON(try ShotExport.json(original))

        #expect(decoded.scaleSamples == original.scaleSamples)
        #expect(decoded.finalScaleWeight == 36.4)
    }

    // MARK: Segment boundaries

    @Test("JSON round-trips the segment boundaries, pause and all")
    func jsonRoundTripsSegments() throws {
        let original = exampleShot(segments: pausedSegments)

        let decoded = try ShotExport.decodeJSON(try ShotExport.json(original))

        // An export that dropped these would be a lossy copy of the archive,
        // which is the one thing `docs/08`'s "my data is my data" rules out.
        #expect(decoded.segments == original.segments)
        #expect(decoded.pausedTime == 180)
    }

    @Test("A document with no segment list decodes as unrecorded, not unpaused")
    func jsonWithoutSegments() throws {
        let decoded = try ShotExport.decodeJSON(try ShotExport.json(exampleShot()))

        #expect(decoded.segments.isEmpty)
        #expect(decoded.pausedTime == nil)
    }

    @Test("The pause is written out as well as derivable")
    func jsonCarriesThePause() throws {
        let text = String(
            decoding: try ShotExport.json(exampleShot(segments: pausedSegments)), as: UTF8.self)

        // Derived and written anyway, like `brew_ratio`: it is the number a
        // person opening the file is looking for.
        #expect(text.contains("\"paused_time_s\" : 180"))
        #expect(text.contains("\"elapsed_including_pauses_s\" : 207.5"))
        #expect(text.contains("\"axis_offset_s\""))
    }

    @Test("A re-imported document cannot claim a pause its segments do not show")
    func jsonIgnoresAContradictoryPause() throws {
        // A hand-edited file: the boundaries say twelve seconds, the summary
        // says an hour. The summary is derived, so the boundaries win.
        let text = """
            {
              "schema_version": 6,
              "started_at": "\(ISO8601.string(t0))",
              "paused_time_s": 3600,
              "note": "",
              "flags": {
                "is_fast_time": true, "is_fast_speed": true,
                "has_scale": true, "is_cleaning": false
              },
              "segments": [
                { "started_at": "\(ISO8601.string(t0))",
                  "ended_at": "\(ISO8601.string(t0.addingTimeInterval(12)))",
                  "axis_offset_s": 0 }
              ],
              "samples": []
            }
            """

        let decoded = try ShotExport.decodeJSON(Data(text.utf8))

        #expect(decoded.segments.count == 1)
        #expect(decoded.pausedTime == 0)
    }

    @Test("A paused shot says so in the CSV header block")
    func csvNotesThePause() {
        let csv = ShotExport.csv(exampleShot(segments: pausedSegments))

        #expect(csv.contains("# segment_count,2"))
        #expect(csv.contains("# paused_time_s,180"))
        // The sample axis has a hole in it, and a spreadsheet reader plotting
        // `wall_clock_time_s` has no other way to know that.
        #expect(csv.contains("# elapsed_including_pauses_s,207.5"))
    }

    @Test("An ordinary shot carries no pause block")
    func csvOmitsThePauseForAnUnpausedShot() {
        let csv = ShotExport.csv(
            exampleShot(segments: [
                ShotSegment(startedAt: t0, endedAt: t0.addingTimeInterval(27.5), axisOffset: 0)
            ]))

        // Every shot would otherwise carry two lines saying the ordinary thing
        // happened.
        #expect(!csv.contains("# segment_count"))
        #expect(!csv.contains("# paused_time_s"))
    }

    @Test("A v1 document, written before the scale existed, still decodes")
    func jsonDecodesV1() throws {
        // Byte-for-byte what an older build wrote: no `scale_samples` key.
        let v1 = """
            {
              "schema_version": 1,
              "started_at": "\(ISO8601.string(t0))",
              "note": "",
              "flags": {
                "is_fast_time": true, "is_fast_speed": true,
                "has_scale": true, "is_cleaning": false
              },
              "samples": [
                {
                  "time_s": 1.0, "pressure_bar": 3.2, "flow_per_s": 0.4,
                  "weight_g": 0.5, "brew_temp_c": 93.2, "raw_registers_hex": ""
                }
              ]
            }
            """

        let decoded = try ShotExport.decodeJSON(Data(v1.utf8))

        #expect(decoded.samples.count == 1)
        #expect(decoded.scaleSamples.isEmpty)
    }

    @Test("JSON round-trips the legacy flag set too")
    func jsonRoundTripsFlags() throws {
        let legacy = TelemetryFlags(
            isFastTime: false, isFastSpeed: false, hasScale: false, isCleaning: true)
        let data = try ShotExport.json(exampleShot(flags: legacy))

        #expect(try ShotExport.decodeJSON(data).flags == legacy)
    }

    @Test("JSON keys are snake_case, matching tests/vectors")
    func jsonKeyStyle() throws {
        let text = String(decoding: try ShotExport.json(exampleShot()), as: UTF8.self)

        // So an export can be diffed against a vector file with no translation.
        #expect(text.contains("\"raw_registers_hex\""))
        #expect(text.contains("\"peak_pressure_bar\""))
        #expect(text.contains("\"is_fast_time\""))
        #expect(text.contains("\"schema_version\""))
    }

    @Test("Derived summary values are exported, not left for the reader to compute")
    func jsonCarriesDerivedValues() throws {
        let text = String(decoding: try ShotExport.json(exampleShot()), as: UTF8.self)
        #expect(text.contains("\"wall_clock_duration_s\" : 27.5"))
        #expect(text.contains("\"peak_pressure_bar\" : 9"))
        #expect(text.contains("\"final_weight_g\" : 36"))
    }

    @Test("A malformed register hex string is rejected, not truncated")
    func jsonRejectsBadHex() throws {
        var text = String(decoding: try ShotExport.json(exampleShot()), as: UTF8.self)
        text = text.replacingOccurrences(
            of: "\"raw_registers_hex\" : \"0000011300000000",
            with: "\"raw_registers_hex\" : \"ZZZ")

        #expect(throws: StoreError.self) {
            _ = try ShotExport.decodeJSON(Data(text.utf8))
        }
    }

    @Test("A malformed date is rejected rather than defaulting to now")
    func jsonRejectsBadDate() throws {
        var text = String(decoding: try ShotExport.json(exampleShot()), as: UTF8.self)
        text = text.replacingOccurrences(of: ISO8601.string(t0), with: "not-a-date")

        // Defaulting to `Date()` would silently re-date someone's archive.
        #expect(throws: StoreError.self) {
            _ = try ShotExport.decodeJSON(Data(text.utf8))
        }
    }

    // MARK: Store integration

    @Test("A shot exports the same whether built in memory or loaded from the store")
    func exportMatchesStoredShot() async throws {
        let store = try ShotStore(.memory)
        let original = exampleShot(note: "stored")
        let id = try await store.save(original)

        let loaded = try #require(try await store.shot(id: id))

        #expect(ShotExport.csv(loaded) == ShotExport.csv(original))
        #expect(try ShotExport.json(loaded) == (try ShotExport.json(original)))
    }
}
