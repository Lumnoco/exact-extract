import ExactExtractCore
import Foundation

/// Turns a stored shot into something the user can take elsewhere.
///
/// a research note that is not in the public release: "All shot logs / curves / telemetry in a local
/// SQLite file the user can export." An archive you cannot get out of the app
/// is not really the user's, whatever the storage location says.
///
/// Both formats carry the **raw registers and the decode flags**, not just the
/// decoded values. Someone re-analysing an export a year from now — after the
/// flags have been confirmed against hardware, or after more of the block has
/// been mapped — needs the bytes, not our interpretation of them.
public enum ShotExport {

    // MARK: CSV

    /// One row per sample, with the shot's metadata repeated in a header block.
    ///
    /// Plain RFC-4180-ish CSV: comma-separated, quoted only where needed. Meant
    /// to open in a spreadsheet without ceremony.
    /// - Parameter bean: the shot's coffee, when the caller has it. Passed in
    ///   rather than looked up because ``RecordedShot`` holds only a
    ///   ``RecordedShot/beanID`` — and an export carrying a bare row id would
    ///   be meaningless the moment it left this app, which is the one place an
    ///   export is guaranteed to end up.
    public static func csv(_ shot: RecordedShot, bean: BeanRecord? = nil) -> String {
        var lines: [String] = []

        // A leading comment block rather than extra columns: repeating the
        // flags on all 300 rows would make the file harder to read and no more
        // truthful. `#` is ignored by every spreadsheet importer worth using.
        lines.append("# Exact Extract shot export")
        lines.append("# started_at,\(ISO8601.string(shot.startedAt))")
        if let endedAt = shot.endedAt {
            lines.append("# ended_at,\(ISO8601.string(endedAt))")
        }
        // Three clocks, each named. `duration_s` used to be here on
        // its own and meant wall-clock, which no reader could have known.
        lines.append(
            "# wall_clock_duration_s,\(shot.wallClockDuration.map { format($0) } ?? "")")
        lines.append(
            "# pump_active_duration_s,\(shot.pumpActiveDuration.map { format($0) } ?? "")")
        lines.append(
            "# first_drop_scale_time_s,\(shot.firstDropScaleTime.map { format($0) } ?? "")")
        lines.append(
            "# extraction_duration_s,\(shot.extractionDuration.map { format($0) } ?? "")")
        // Water through the pump, not yield. Named so no
        // spreadsheet reader mistakes it for the drink.
        lines.append(
            "# total_water_ml,\(shot.totalWaterMl.map { format($0) } ?? "")")
        // Only for an extraction that was actually interrupted. Every
        // other shot would carry `segment_count,1` and `paused_time_s,0` on
        // every export, which is a line of noise on the overwhelming majority of
        // files to say that the ordinary thing happened. The segment boundaries
        // themselves are in the JSON export, which is the round-trippable one;
        // this block is here so a spreadsheet reader can see at a glance that
        // the sample axis has a hole in it.
        if shot.segments.count > 1 {
            lines.append("# segment_count,\(shot.segments.count)")
            lines.append("# paused_time_s,\(shot.pausedTime.map { format($0) } ?? "")")
            lines.append(
                "# elapsed_including_pauses_s,"
                    + "\(shot.elapsedIncludingPauses.map { format($0) } ?? "")")
        }
        lines.append("# peak_pressure_bar,\(shot.peakPressure.map { format($0) } ?? "")")
        lines.append("# final_weight_g,\(shot.finalWeight.map { format($0) } ?? "")")
        lines.append(
            "# final_scale_weight_g,\(shot.finalScaleWeight.map { format($0) } ?? "")")
        // The flags are the difference between a 27.5-second shot and a
        // 275-second one. An export without them cannot be re-derived.
        lines.append("# flag_is_fast_time,\(shot.flags.isFastTime)")
        lines.append("# flag_is_fast_speed,\(shot.flags.isFastSpeed)")
        lines.append("# flag_has_scale,\(shot.flags.hasScale)")
        lines.append("# flag_is_cleaning,\(shot.flags.isCleaning)")
        // Only when it is one; most shots are not.
        if shot.isManualRun {
            lines.append("# manual_run,true")
        }

        // what went in, and how it turned out. Emitted only when
        // recorded — a block of empty `# rating_*,` lines on every unrated shot
        // would be noise, and most shots are unrated.
        if let dose = shot.dose {
            lines.append("# dose_g,\(format(dose))")
        }
        if let ratio = shot.brewRatio {
            lines.append("# brew_ratio,1:\(format(ratio))")
        }
        if let value = shot.grind.value {
            lines.append("# grind_setting,\(format(value))")
        }
        if let label = shot.grind.label, !label.isEmpty {
            lines.append("# grind_label,\(escape(label))")
        }
        if let bean {
            lines.append("# bean_name,\(escape(bean.name))")
            if !bean.roaster.isEmpty { lines.append("# bean_roaster,\(escape(bean.roaster))") }
            if !bean.origin.isEmpty { lines.append("# bean_origin,\(escape(bean.origin))") }
            if !bean.process.isEmpty { lines.append("# bean_process,\(escape(bean.process))") }
            if let level = bean.roastLevel {
                lines.append("# bean_roast_level,\(level.rawValue) (\(level.label))")
            }
            if let roastedOn = bean.roastedOn {
                lines.append("# bean_roasted_on,\(ISO8601.string(roastedOn))")
                if let days = bean.daysOffRoast(at: shot.startedAt) {
                    lines.append("# bean_days_off_roast,\(days)")
                }
            }
        } else if let beanID = shot.beanID {
            // The id alone, so a re-import into this same archive can still
            // find the coffee even though the details were not supplied.
            lines.append("# bean_id,\(beanID)")
        }
        // The axes are deviations from ideal, so a `0` is meaningful and must
        // not be confused with "unrated" — hence the explicit optional checks.
        if let overall = shot.rating.overall { lines.append("# rating_overall,\(overall)") }
        if let value = shot.rating.acidity { lines.append("# rating_acidity,\(value)") }
        if let value = shot.rating.bitterness { lines.append("# rating_bitterness,\(value)") }
        if let value = shot.rating.sweetness { lines.append("# rating_sweetness,\(value)") }
        if let value = shot.rating.body { lines.append("# rating_body,\(value)") }

        if !shot.note.isEmpty {
            lines.append("# note,\(escape(shot.note))")
        }

        // `time_s` keeps its name — it is the series' own axis — but the header
        // now says which clock it is, and carries the second one beside it.
        lines.append(
            "wall_clock_time_s,pressure_bar,flow_per_s,weight_g,brew_temp_c,"
                + "pump_active_time_s,pumped_volume_ml,raw_registers_hex")
        for sample in shot.samples {
            lines.append(
                [
                    format(sample.time),
                    format(sample.pressure),
                    format(sample.flow),
                    format(sample.weight),
                    format(sample.brewTemperature),
                    // Empty, not 0, for a sample archived before schema 4. A
                    // zero here would read as "the pump never ran".
                    sample.pumpActiveTime.map { format($0) } ?? "",
                    sample.pumpedVolumeMl.map { format($0) } ?? "",
                    hex(sample.registers),
                ].joined(separator: ","))
        }

        // The scale series goes below the machine series as its own block, not
        // as extra columns. The two are sampled independently, on
        // different links, against different clocks; putting them side by side
        // would require padding one to the other's length, and every padded
        // cell would be a reading nobody took.
        if !shot.scaleSamples.isEmpty {
            lines.append("")
            lines.append("# scale series — Bookoo, on the scale's own timer")
            lines.append("scale_time_s,scale_weight_g,scale_flow_g_per_s,raw_frame_hex")
            for sample in shot.scaleSamples {
                lines.append(
                    [
                        format(sample.time),
                        format(sample.weight),
                        format(sample.flowRate),
                        hexBytes(sample.raw),
                    ].joined(separator: ","))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: JSON

    /// A round-trippable JSON document.
    ///
    /// Keys are snake_case to match the vector files in `tests/vectors/`, so an
    /// export can be diffed against one without a translation step.
    public static func json(_ shot: RecordedShot, bean: BeanRecord? = nil) throws -> Data {
        let document = ShotDocument(shot, bean: bean)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(document)
    }

    /// Decode a document produced by ``json(_:bean:)``.
    ///
    /// Round-tripping is tested. An export format that cannot be read back is a
    /// one-way door, and the whole point is that the data stays the user's.
    ///
    /// Documents written by older builds still decode: every field the bean, dose and rating schema
    /// added is optional here, so a v2 document (no bean, no rating) reads back
    /// as a shot with an empty rating rather than failing.
    public static func decodeJSON(_ data: Data) throws -> RecordedShot {
        try decode(data).shot
    }

    /// A decoded export, including the embedded coffee when the document
    /// carried one.
    public struct Decoded: Sendable, Equatable {
        public let shot: RecordedShot
        public let bean: BeanRecord?
    }

    /// Decode a document, keeping the embedded bean.
    ///
    /// ``decodeJSON(_:)`` throws it away, which is right for callers that only
    /// want the series. Anything re-importing an archive wants this one — the
    /// bean is the part that cannot be reconstructed from the samples.
    public static func decode(_ data: Data) throws -> Decoded {
        let document = try JSONDecoder().decode(ShotDocument.self, from: data)
        return Decoded(shot: try document.asRecordedShot(), bean: document.bean?.asBeanRecord())
    }

    // MARK: Formatting helpers

    /// Fixed precision, `.` decimal separator, locale-independent.
    ///
    /// `String(describing:)` on a Double would emit `9.300000000000001` for a
    /// value that is conceptually 9.3, and a locale-aware formatter would emit
    /// `9,3` in half of Europe — which silently breaks the CSV's own field
    /// separator.
    private static func format(_ value: Double) -> String {
        String(format: "%.4g", value)
    }

    private static func hex(_ registers: [UInt16]) -> String {
        registers.map { String(format: "%04X", $0) }.joined()
    }

    private static func hexBytes(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    private static func escape(_ text: String) -> String {
        guard text.contains(",") || text.contains("\"") || text.contains("\n") else {
            return text
        }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

// MARK: - JSON shape

/// The on-disk JSON shape, kept separate from ``RecordedShot`` so the export
/// format is a deliberate decision rather than a side effect of how the model
/// happens to be spelled today.
private struct ShotDocument: Codable {

    struct Flags: Codable {
        var is_fast_time: Bool
        var is_fast_speed: Bool
        var has_scale: Bool
        var is_cleaning: Bool
    }

    struct Sample: Codable {
        /// Wall-clock seconds since brew start (register 1405). The series'
        /// own axis.
        var time_s: Double
        var pressure_bar: Double
        var flow_per_s: Double
        var weight_g: Double
        var brew_temp_c: Double
        /// Pump-active seconds, excluding inter-stage dwell (register 1417).
        /// Absent for samples archived before schema 4.
        var pump_active_time_s: Double?
        /// Accumulated pump volume, millilitres (register 1411). **Not yield.**
        /// Absent for samples archived before schema 6.
        var pumped_volume_ml: Double?
        /// Big-endian hex, byte-identical to the Modbus payload.
        var raw_registers_hex: String

        /// Explicit, and **every parameter is required**.
        ///
        /// Without this the compiler synthesises a memberwise `init` in which
        /// each optional parameter defaults to `nil`, so a call site that
        /// forgets one compiles cleanly and silently writes nothing. That is
        /// not hypothetical: it is exactly how `pump_active_time_s` and
        /// `pumped_volume_ml` went unwritten from schema 4 through 6 while CSV
        /// wrote them the whole time.
        ///
        /// Requiring every argument turns the next such omission into a build
        /// failure. Adding a field to this type will now break its call sites,
        /// which is the point — a new archive field that nobody wired up is the
        /// bug this prevents.
        init(
            time_s: Double,
            pressure_bar: Double,
            flow_per_s: Double,
            weight_g: Double,
            brew_temp_c: Double,
            pump_active_time_s: Double?,
            pumped_volume_ml: Double?,
            raw_registers_hex: String
        ) {
            self.time_s = time_s
            self.pressure_bar = pressure_bar
            self.flow_per_s = flow_per_s
            self.weight_g = weight_g
            self.brew_temp_c = brew_temp_c
            self.pump_active_time_s = pump_active_time_s
            self.pumped_volume_ml = pumped_volume_ml
            self.raw_registers_hex = raw_registers_hex
        }

    }

    struct ScaleSampleDocument: Codable {
        /// Seconds on the scale's own timer, not the machine's shot clock.
        var time_s: Double
        var weight_g: Double
        var flow_g_per_s: Double
        /// The 20-byte `03 0B` frame, verbatim.
        var raw_frame_hex: String
    }

    /// One press-to-stop stretch of the extraction.
    ///
    /// Wall-clock timestamps rather than offsets into the series, because the
    /// gap between two segments is the one thing the series cannot express —
    /// the machine reports nothing while it is stopped.
    struct SegmentDocument: Codable {
        /// When we first saw this segment running, ISO-8601 on our clock.
        var started_at: String
        /// When we last saw its clock move. Absent for a segment that never
        /// got an end, which is not something a filed shot should contain.
        var ended_at: String?
        /// Where this segment's samples begin on `samples[].time_s`. Zero for
        /// the first segment; this is the join between the two lists.
        var axis_offset_s: Double

        /// Explicit, and **every parameter is required**.
        ///
        /// Without this the compiler synthesises a memberwise `init` in which
        /// each optional parameter defaults to `nil`, so a call site that
        /// forgets one compiles cleanly and silently writes nothing. That is
        /// not hypothetical: it is exactly how `pump_active_time_s` and
        /// `pumped_volume_ml` went unwritten from schema 4 through 6 while CSV
        /// wrote them the whole time.
        ///
        /// Requiring every argument turns the next such omission into a build
        /// failure. Adding a field to this type will now break its call sites,
        /// which is the point — a new archive field that nobody wired up is the
        /// bug this prevents.
        init(
            started_at: String,
            ended_at: String?,
            axis_offset_s: Double
        ) {
            self.started_at = started_at
            self.ended_at = ended_at
            self.axis_offset_s = axis_offset_s
        }

    }

    /// The coffee, embedded rather than referenced. An export has to
    /// stand on its own outside this database.
    struct BeanDocument: Codable {
        var id: Int64?
        var name: String
        var roaster: String
        var origin: String
        var process: String
        /// The ``RoastLevel`` raw value, 0...4. Stored as the number, not the
        /// label, so a renamed label never invalidates an archive.
        var roast_level: Int?
        var roasted_on: String?
        var notes: String

        /// Explicit, and **every parameter is required**.
        ///
        /// Without this the compiler synthesises a memberwise `init` in which
        /// each optional parameter defaults to `nil`, so a call site that
        /// forgets one compiles cleanly and silently writes nothing. That is
        /// not hypothetical: it is exactly how `pump_active_time_s` and
        /// `pumped_volume_ml` went unwritten from schema 4 through 6 while CSV
        /// wrote them the whole time.
        ///
        /// Requiring every argument turns the next such omission into a build
        /// failure. Adding a field to this type will now break its call sites,
        /// which is the point — a new archive field that nobody wired up is the
        /// bug this prevents.
        init(
            id: Int64?,
            name: String,
            roaster: String,
            origin: String,
            process: String,
            roast_level: Int?,
            roasted_on: String?,
            notes: String
        ) {
            self.id = id
            self.name = name
            self.roaster = roaster
            self.origin = origin
            self.process = process
            self.roast_level = roast_level
            self.roasted_on = roasted_on
            self.notes = notes
        }


        func asBeanRecord() -> BeanRecord {
            BeanRecord(
                id: id,
                name: name,
                roaster: roaster,
                origin: origin,
                process: process,
                // An unknown raw value decodes to nil rather than throwing: a
                // future build adding a sixth roast level should not make this
                // build refuse the whole file.
                roastLevel: roast_level.flatMap(RoastLevel.init(rawValue:)),
                roastedOn: roasted_on.flatMap(ISO8601.date),
                notes: notes)
        }
    }

    /// Deviation axes, −2...+2 with 0 meaning "this was right". Absent keys
    /// mean unrated, which is not the same as 0.
    struct RatingDocument: Codable {
        var overall: Int?
        var acidity: Int?
        var bitterness: Int?
        var sweetness: Int?
        var body: Int?

        /// Explicit, and **every parameter is required**.
        ///
        /// Without this the compiler synthesises a memberwise `init` in which
        /// each optional parameter defaults to `nil`, so a call site that
        /// forgets one compiles cleanly and silently writes nothing. That is
        /// not hypothetical: it is exactly how `pump_active_time_s` and
        /// `pumped_volume_ml` went unwritten from schema 4 through 6 while CSV
        /// wrote them the whole time.
        ///
        /// Requiring every argument turns the next such omission into a build
        /// failure. Adding a field to this type will now break its call sites,
        /// which is the point — a new archive field that nobody wired up is the
        /// bug this prevents.
        init(
            overall: Int?,
            acidity: Int?,
            bitterness: Int?,
            sweetness: Int?,
            body: Int?
        ) {
            self.overall = overall
            self.acidity = acidity
            self.bitterness = bitterness
            self.sweetness = sweetness
            self.body = body
        }

    }

    var schema_version: Int
    var started_at: String
    var ended_at: String?
    /// Wall-clock seconds since brew start (register 1405).
    ///
    /// Replaces v3's `duration_s`, which held this same number under a name
    /// that did not say which of a shot's three clocks it was.
    var wall_clock_duration_s: Double?

    /// Pump-active seconds, excluding inter-stage dwell (register 1417).
    /// `nil` for a shot archived before schema 4.
    var pump_active_duration_s: Double?

    /// The scale-timer instant the puck first yielded. `nil` without a scale.
    var first_drop_scale_time_s: Double?

    /// First drop to the last scale reading — the *recipe* clock. `nil`
    /// without a scale.
    var extraction_duration_s: Double?

    /// Water through the pump, in millilitres — **not** yield.
    /// `nil` for a shot archived before schema 6.
    var total_water_ml: Double?

    var peak_pressure_bar: Double?
    var final_weight_g: Double?
    var final_scale_weight_g: Double?
    var note: String
    var flags: Flags
    var samples: [Sample]
    /// Optional so a v1 document — written before the scale existed — still
    /// decodes. An export format that cannot read its own older files is a
    /// one-way door.
    var scale_samples: [ScaleSampleDocument]?

    /// The press-to-stop stretches, and so the pauses between them.
    ///
    /// Optional, and absent rather than empty when the shot carried none, for
    /// the same reason as `scale_samples`: a document written before schema 6
    /// of this format has to keep decoding. Absent means the segments were not
    /// recorded — never that the extraction ran unbroken.
    var segments: [SegmentDocument]?

    /// Seconds the extraction spent stopped. Derived from `segments` and
    /// written anyway, like `brew_ratio`: it is the number a person opening the
    /// file wants, and re-deriving it means knowing that the gaps are between
    /// segments rather than inside them.
    var paused_time_s: Double?

    /// First press to last reading, pauses included, on our clock. The other
    /// honest answer to "how long did that take" — `wall_clock_duration_s` is
    /// the machine's, and it does not see the gaps.
    var elapsed_including_pauses_s: Double?

    // All optional so a v2 document — written before any of this
    // existed — decodes unchanged.
    var bean: BeanDocument?
    var bean_id: Int64?
    var dose_g: Double?
    var grind_setting: Double?
    var grind_label: String?
    var brew_ratio: Double?
    var rating: RatingDocument?

    /// The curve Start sent for this shot, in the same versioned
    /// shape a profile file uses. Absent when none was recorded — never a
    /// guess from the profile, which may have been edited since.
    var curve_as_run: BrewCurveDocument?

    /// The machine's settings blocks and firmware release as last read before
    /// the shot. Absent when none was read.
    var machine_configuration: MachineConfigurationDocument?

    /// Present, and `true`, only for a run started at the machine's M button
    ///. Absent otherwise and in every older document, which reads as
    /// an ordinary shot.
    var is_manual_run: Bool?

    init(_ shot: RecordedShot, bean beanRecord: BeanRecord? = nil) {
        // 9 with the M-button marker; 8 added the machine
        // configuration; 7 added the curve as run
        //, 6 the segment list. This is the *export
        // format's* own version and it tracks the store's schema only loosely —
        // it is bumped when the shape of this document changes, which not every
        // store migration does.
        schema_version = 9
        is_manual_run = shot.isManualRun ? true : nil
        started_at = ISO8601.string(shot.startedAt)
        ended_at = shot.endedAt.map(ISO8601.string)
        wall_clock_duration_s = shot.wallClockDuration
        pump_active_duration_s = shot.pumpActiveDuration
        first_drop_scale_time_s = shot.firstDropScaleTime
        extraction_duration_s = shot.extractionDuration
        total_water_ml = shot.totalWaterMl
        peak_pressure_bar = shot.peakPressure
        final_weight_g = shot.finalWeight
        final_scale_weight_g = shot.finalScaleWeight
        note = shot.note
        flags = Flags(
            is_fast_time: shot.flags.isFastTime,
            is_fast_speed: shot.flags.isFastSpeed,
            has_scale: shot.flags.hasScale,
            is_cleaning: shot.flags.isCleaning)
        samples = shot.samples.map { sample in
            Sample(
                time_s: sample.time,
                pressure_bar: sample.pressure,
                flow_per_s: sample.flow,
                weight_g: sample.weight,
                brew_temp_c: sample.brewTemperature,
                // Passed explicitly, and they must stay that way. `Sample` has
                // no hand-written `init`, so this is the memberwise one, and an
                // omitted optional parameter defaults to `nil` without any
                // diagnostic — which is exactly how both of these went
                // unwritten from schema 4 through 6. The CSV branch
                // wrote them the whole time, so the two formats disagreed about
                // what a shot contains.
                pump_active_time_s: sample.pumpActiveTime,
                pumped_volume_ml: sample.pumpedVolumeMl,
                raw_registers_hex: sample.registers
                    .map { String(format: "%04X", $0) }.joined())
        }
        scale_samples =
            shot.scaleSamples.isEmpty
            ? nil
            : shot.scaleSamples.map { sample in
                ScaleSampleDocument(
                    time_s: sample.time,
                    weight_g: sample.weight,
                    flow_g_per_s: sample.flowRate,
                    raw_frame_hex: sample.raw.map { String(format: "%02X", $0) }.joined())
            }

        segments =
            shot.segments.isEmpty
            ? nil
            : shot.segments.map { segment in
                SegmentDocument(
                    started_at: ISO8601.string(segment.startedAt),
                    ended_at: segment.endedAt.map(ISO8601.string),
                    axis_offset_s: segment.axisOffset)
            }
        paused_time_s = shot.pausedTime
        elapsed_including_pauses_s = shot.elapsedIncludingPauses

        bean_id = shot.beanID
        bean = beanRecord.map { record in
            BeanDocument(
                id: record.id,
                name: record.name,
                roaster: record.roaster,
                origin: record.origin,
                process: record.process,
                roast_level: record.roastLevel?.rawValue,
                roasted_on: record.roastedOn.map(ISO8601.string),
                notes: record.notes)
        }
        dose_g = shot.dose
        grind_setting = shot.grind.value
        grind_label = shot.grind.label
        // Derived, and written anyway: it is the number a person reading the
        // file actually wants, and re-deriving it needs the dose *and* the
        // knowledge that the scale's weight wins over the machine's.
        brew_ratio = shot.brewRatio
        curve_as_run = shot.curveAsRun.map { BrewCurveIO.document(.slot($0)) }
        machine_configuration = shot.machineConfiguration.map(MachineConfigurationDocument.init)
        rating =
            shot.rating.isEmpty
            ? nil
            : RatingDocument(
                overall: shot.rating.overall,
                acidity: shot.rating.acidity,
                bitterness: shot.rating.bitterness,
                sweetness: shot.rating.sweetness,
                body: shot.rating.body)
    }

    func asRecordedShot() throws -> RecordedShot {
        guard let startedAt = ISO8601.date(started_at) else {
            throw StoreError.corruptRow("started_at is not an ISO-8601 date: \(started_at)")
        }
        return RecordedShot(
            startedAt: startedAt,
            endedAt: ended_at.flatMap(ISO8601.date),
            flags: TelemetryFlags(
                isFastTime: flags.is_fast_time,
                isFastSpeed: flags.is_fast_speed,
                hasScale: flags.has_scale,
                isCleaning: flags.is_cleaning),
            note: note,
            // Prefer the embedded bean's own id over the loose `bean_id`; they
            // agree in anything we wrote, and the embedded record is the more
            // specific statement.
            beanID: bean?.id ?? bean_id,
            dose: dose_g,
            grind: GrindSetting(value: grind_setting, label: grind_label),
            // A curve that no longer reads is dropped, not fatal: the series
            // are the part that cannot be reconstructed, same as the store.
            curveAsRun: curve_as_run.flatMap {
                guard case .slot(let recipe) = try? BrewCurveIO.curve(from: $0) else { return nil }
                return recipe
            },
            machineConfiguration: machine_configuration?.asMachineConfiguration(),
            rating: ShotRating(
                overall: rating?.overall,
                acidity: rating?.acidity,
                bitterness: rating?.bitterness,
                sweetness: rating?.sweetness,
                body: rating?.body),
            samples: try samples.map { sample in
                ShotSample(
                    time: sample.time_s,
                    pressure: sample.pressure_bar,
                    flow: sample.flow_per_s,
                    weight: sample.weight_g,
                    brewTemperature: sample.brew_temp_c,
                    // The other half of the export-field fix. These were omitted here too,
                    // so a document that *did* carry them — one written by a
                    // build with the encode side fixed, or by hand — still lost
                    // them on import. Passed straight through: absent in the
                    // document stays absent in the sample, which is the honest
                    // reading of a pre-schema-4/6 archive and is what
                    // ``ShotSample/pumpActiveTime`` documents `nil` to mean.
                    pumpActiveTime: sample.pump_active_time_s,
                    pumpedVolumeMl: sample.pumped_volume_ml,
                    registers: try parseHex(sample.raw_registers_hex))
            },
            scaleSamples: try (scale_samples ?? []).map { sample in
                ScaleSample(
                    time: sample.time_s,
                    weight: sample.weight_g,
                    flowRate: sample.flow_g_per_s,
                    raw: try parseByteHex(sample.raw_frame_hex))
            },
            // `paused_time_s` and `elapsed_including_pauses_s` are deliberately
            // not read back: they are derived from these boundaries, and a
            // re-import that trusted the document's copy over its own arithmetic
            // would let a hand-edited file assert a pause the segments do not
            // show.
            segments: try (segments ?? []).map { segment in
                guard let startedAt = ISO8601.date(segment.started_at) else {
                    throw StoreError.corruptRow(
                        "segment started_at is not an ISO-8601 date: \(segment.started_at)")
                }
                return ShotSegment(
                    startedAt: startedAt,
                    endedAt: segment.ended_at.flatMap(ISO8601.date),
                    axisOffset: segment.axis_offset_s)
            },
            isManualRun: is_manual_run ?? false)
    }

    private func parseByteHex(_ text: String) throws -> [UInt8] {
        guard text.count % 2 == 0 else {
            throw StoreError.corruptRow("raw_frame_hex length is not a multiple of 2")
        }
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: 2)
            guard let value = UInt8(text[index..<end], radix: 16) else {
                throw StoreError.corruptRow("raw_frame_hex has non-hex digits")
            }
            bytes.append(value)
            index = end
        }
        return bytes
    }

    private func parseHex(_ text: String) throws -> [UInt16] {
        guard text.count % 4 == 0 else {
            throw StoreError.corruptRow("raw_registers_hex length is not a multiple of 4")
        }
        var registers: [UInt16] = []
        var index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: 4)
            guard let value = UInt16(text[index..<end], radix: 16) else {
                throw StoreError.corruptRow("raw_registers_hex has non-hex digits")
            }
            registers.append(value)
            index = end
        }
        return registers
    }
}


// MARK: - Dates

/// ISO-8601 conversion, to **millisecond** resolution.
///
/// `.withFractionalSeconds` is not optional here. Plain `.withInternetDateTime`
/// truncates to whole seconds, so a shot that ended 27.5 s in exports as 27 —
/// which round-trips wrong and, worse, quietly destroys the sub-second
/// precision needed to align this series against a scale's (Decent's
/// "normalise every time series to espresso start to the millisecond").
///
/// A formatter is built per call rather than cached in a `static let`:
/// `ISO8601DateFormatter` is not `Sendable`, and a shared mutable instance
/// across concurrent exports is a real data race, not just a Swift 6
/// complaint. Exports format two dates per shot, not per sample, so the
/// allocation is irrelevant.
/// A shot's machine configuration: the register words exactly as
/// read, and when each part was read.
private struct MachineConfigurationDocument: Codable {
    var main_block: [UInt16]?
    var main_block_read_at: String?
    var settings_block: [UInt16]?
    var settings_block_read_at: String?
    var firmware_version: Int?
    var firmware_version_read_at: String?

    init(_ configuration: MachineConfiguration) {
        main_block = configuration.mainBlock
        main_block_read_at = configuration.mainBlockReadAt.map(ISO8601.string)
        settings_block = configuration.settingsBlock
        settings_block_read_at = configuration.settingsBlockReadAt.map(ISO8601.string)
        firmware_version = configuration.firmwareVersion
        firmware_version_read_at = configuration.firmwareVersionReadAt.map(ISO8601.string)
    }

    func asMachineConfiguration() -> MachineConfiguration? {
        let configuration = MachineConfiguration(
            mainBlock: main_block,
            mainBlockReadAt: main_block_read_at.flatMap(ISO8601.date),
            settingsBlock: settings_block,
            settingsBlockReadAt: settings_block_read_at.flatMap(ISO8601.date),
            firmwareVersion: firmware_version,
            firmwareVersionReadAt: firmware_version_read_at.flatMap(ISO8601.date))
        return configuration.isEmpty ? nil : configuration
    }
}

enum ISO8601 {
    private static func formatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions =
            fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter
    }

    /// Always written with fractional seconds. Shot timing is sub-second, and
    /// truncating it in the export would lose real precision.
    static func string(_ date: Date) -> String {
        formatter(fractionalSeconds: true).string(from: date)
    }

    /// Accepts a timestamp **with or without** fractional seconds.
    ///
    /// `ISO8601DateFormatter` treats `.withFractionalSeconds` as a requirement
    /// rather than a permission, so a formatter configured to write
    /// `…:20.000Z` rejects `…:20Z` outright. Everything we write has the
    /// fraction; almost nothing anyone else writes does. Since the entire point
    /// of the export is that the data stays the user's — editable, scriptable,
    /// re-importable — refusing the more common spelling of a valid ISO-8601
    /// timestamp would make that claim false in practice.
    static func date(_ text: String) -> Date? {
        formatter(fractionalSeconds: true).date(from: text)
            ?? formatter(fractionalSeconds: false).date(from: text)
    }
}
