import ExactExtractCore
import ExactExtractTransport
import Foundation

/// Drives the real ``CoreBluetoothCentral`` against real hardware and reports
/// what only real hardware can tell us.
///
/// The whole test suite runs against ``SimulatedLitaPeripheral``, which we wrote
/// to match our own reading of the protocol — so it agrees with us by
/// construction. It cannot catch a mistake in MTU negotiation, in the
/// with-response / without-response choice, in scan matching against a real
/// advertisement, or in notification delivery. This can.
///
/// Runs on macOS, which means it needs no code signing and no Apple ID — the
/// thing that blocks every iPhone route today.
///
/// **Read-only by default.** It scans, connects, subscribes and listens. It
/// writes nothing unless `--write` is passed, because sending invented bytes to
/// hardware whose protocol we have not confirmed is how you brick something.
@main
struct Probe {

    static func main() async {
        // Line-buffer stdout. A probe is a live log, and if the process is
        // killed — which macOS does to a Bluetooth client with no usage
        // description — a block-buffered stdout takes the entire log with it.
        setvbuf(stdout, nil, _IOLBF, 0)

        let options: Options
        do {
            options = try Options(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n\n".utf8))
            print(Options.usage)
            exit(2)
        }
        if options.showHelp {
            print(Options.usage)
            return
        }

        // Offline: decode frames from the command line and exit, touching no
        // radio. This is how the decode path gets exercised without hardware,
        // and on capture day it is how you read one frame out of a PacketLogger
        // trace without going back to the desk.
        if !options.decodeHex.isEmpty {
            for hex in options.decodeHex {
                let bytes = parseHex(hex)
                guard !bytes.isEmpty else {
                    print("\(hex)  → not valid hex")
                    continue
                }
                let described =
                    options.profile == .bookooScale
                    ? describeBookoo(bytes) : describeLita(bytes, flags: options.flags)
                print("\(hexString(bytes))")
                print("  → \(described)")
            }
            return
        }

        if let logPath = options.logPath {
            // LaunchServices gives the process no usable stdout, so the wrapper
            // reads this file instead.
            freopen(logPath, "w", stdout)
            freopen(logPath, "a", stderr)
            setvbuf(stdout, nil, _IOLBF, 0)
        }

        // Survey before lookup: with no profile there is no name prefix, so the
        // only way to learn an unknown device's name is to list everything on
        // air. Scans only — this path holds no connect call at all.
        if options.scanAll {
            let scanner = ScanAll(duration: .seconds(options.scanSeconds)) { print("[scan] \($0)") }
            do {
                let sightings = try await scanner.run()
                print(ScanAll.format(sightings))
                print("EXIT 0")
            } catch {
                print("scan-all failed: \(error.localizedDescription)")
                print("EXIT 1")
                exit(1)
            }
            return
        }

        // Read-only reconnaissance: dump every service and characteristic the
        // peripheral has, rather than the handful the profile names. Separate
        // from the normal run because `CoreBluetoothCentral` deliberately
        // discovers only what it was told to expect — see `GATTSurvey`.
        if options.surveyGATT {
            let prefixes = options.nameOverride.map { [$0] } ?? options.profile.namePrefixes
            print("gatt survey, name prefixes: \(prefixes.joined(separator: ", "))")
            let survey = GATTSurvey(namePrefixes: prefixes) {
                print("[gatt] \($0)")
            }
            do {
                let (name, entries) = try await survey.run()
                print(GATTSurvey.format(name: name, entries: entries))
                print("EXIT 0")
            } catch {
                print("gatt survey failed: \(error.localizedDescription)")
                print("EXIT 1")
                exit(1)
            }
            return
        }

        let report = await run(options)
        report.print()
        let status: Int32 = report.allPassed ? 0 : 1
        // `open -W` does not surface the app's exit status, so it is written
        // into the log for the wrapper to pick up.
        print("EXIT \(status)")
        fflush(stdout)
        exit(status)
    }

    // MARK: - The run

    private static func run(_ options: Options) async -> Report {
        var report = Report(profile: options.profile)
        let clock = ContinuousClock()
        let started = clock.now

        func log(_ message: String) {
            let elapsed = (clock.now - started).milliseconds
            print(String(format: "[%7.0fms] %@", elapsed, message))
        }

        let link = CoreBluetoothCentral(
            profile: options.profile, scanTimeout: .seconds(options.scanSeconds))

        print("== \(options.profile.name) ==")
        let notifyList = options.profile.notifyCharacteristicUUIDs
            .map(\.description).joined(separator: ", ")
        print(
            "service \(options.profile.serviceUUID)  "
                + "write \(options.profile.writeCharacteristicUUID)  "
                + "notify \(notifyList)")
        print("scanning for name prefixes: \(options.profile.namePrefixes.joined(separator: ", "))")
        if options.profile == .lita {
            // Run 02 of the run-sheet exists to decide whether these are right,
            // so output that hides the assumption is worse than no output.
            // Three of the four cannot be read from the machine at all — they
            // come from the vendor's cloud record — and isFastTime/isFastSpeed
            // are a clean 10x error when wrong.
            print("telemetry flags: \(describe(options.flags))   ← ASSUMED, not read from the machine")
            print("                 every scaled field below depends on them; --flags to change")
        }
        print("")

        // Follow lifecycle transitions as they happen. On a real radio these
        // are the first thing to go wrong, and a bare "it didn't connect" tells
        // you nothing about which step failed.
        let stateStream = await link.stateUpdates()
        let stateWatcher = Task {
            for await state in stateStream {
                log("link → \(state)")
            }
        }

        // Subscribe before connecting: on a peripheral that streams on its own
        // (which a scale does) the first notification can land before a
        // subscription made afterwards would exist.
        let byteStream = await link.notifications()
        let collector = FrameCollector(profile: options.profile)
        let listener = Task {
            for await inbound in byteStream {
                let frame = inbound.bytes
                let index = await collector.record(inbound)
                // The cap exists to stop a 10 Hz weight stream drowning the
                // log. It must never suppress the frames you are *waiting*
                // for: a `03 0D` settlement arrives ~30 s into a pour, tens of
                // seconds past frame 20, and a capped log would count it and
                // show nothing. That is the same failure as printing
                // "unrecognised header" without the payload — the tool
                // withholding exactly what the run was for.
                //
                // So the firehose is capped and everything else always prints.
                let isRoutineWeightStream =
                    options.profile == .bookooScale
                    && frame.count >= 2 && frame[0] == 0x03 && frame[1] == 0x0B
                if !isRoutineWeightStream || index < options.maximumPrintedFrames {
                    // For a profile we have a codec for, print what the bytes
                    // *mean*. A hex dump proves the radio works; a decode proves
                    // the codec does — which is the half no unit test can check,
                    // because the fixtures are our own reading of the protocol.
                    let decoded: String?
                    if options.profile == .bookooScale {
                        decoded = describeBookoo(frame)
                    } else if options.profile == .lita {
                        decoded = describeLita(frame, flags: options.flags)
                    } else {
                        decoded = nil
                    }
                    // Name the channel when the device has more than one.
                    // On the Lita this is the line that shows a human that
                    // `…2B10` answers and `…2C10` chatters on its own — the
                    // fact the notify-subscription fix was wrong about.
                    let channel = options.profile.notifyCharacteristicUUIDs.count > 1
                        ? " [\(channelLabel(inbound.source, in: options.profile))]"
                        : ""
                    log("notify\(channel) \(frame.count)B  \(decoded ?? hexString(frame))")
                } else if index == options.maximumPrintedFrames {
                    log("notify … further weight frames counted but not printed"
                        + " (anything that is not a 03 0B still prints)")
                }
            }
        }

        do {
            try await link.connect()
            report.connected = .passed("link reached .ready")
        } catch let error as LinkError {
            report.connected = .failed(describe(error))
            try? await Task.sleep(for: .milliseconds(50))
            stateWatcher.cancel()
            listener.cancel()
            await link.disconnect()
            return report
        } catch {
            report.connected = .failed(String(describing: error))
            stateWatcher.cancel()
            listener.cancel()
            await link.disconnect()
            return report
        }

        let diagnostics = await link.diagnostics()
        report.diagnostics = diagnostics
        log("connected to \(diagnostics.peripheralName ?? "<unnamed>")")

        report.matchedAdvertisement = diagnostics.peripheralName.map { name in
            BLEScanMatcher.matches(advertisedName: name, profile: options.profile)
                ? .passed("advertised name \"\(name)\" matches a configured prefix")
                : .warned(
                    "connected to \"\(name)\", which no configured prefix matches — "
                        + "CoreBluetooth matched on the service UUID instead")
        } ?? .warned("peripheral reported no name")

        if let mode = diagnostics.writeMode, let properties = diagnostics.writeProperties {
            let expected = BLEWritePolicy.mode(for: properties)
            report.writeMode =
                mode == expected
                ? .passed("\(mode) chosen from advertised [\(properties)]")
                : .failed("chose \(mode) but BLEWritePolicy says \(String(describing: expected))")
        } else {
            report.writeMode = .failed("no write mode was selected")
        }

        if let properties = diagnostics.notifyProperties {
            report.notifyProperties =
                BLEWritePolicy.canNotify(properties)
                ? .passed("notify characteristic advertises [\(properties)]")
                : .failed("notify characteristic advertises [\(properties)] — cannot subscribe")
        } else {
            report.notifyProperties = .failed("notify characteristic was not discovered")
        }

        let negotiated = await link.maximumWriteLength()
        report.negotiatedMTU =
            negotiated > 20
            ? .passed(
                "\(negotiated)B usable payload — above the 23-byte ATT default, so MTU "
                    + "negotiation happened")
            : .warned(
                "\(negotiated)B usable payload — this is the default-MTU fallback. Curve "
                    + "uploads will chunk into many more frames than expected.")

        // The gap between the two write limits is where the CoreBluetooth hardware validation found its first
        // real bug, so it gets its own check rather than being left for someone
        // to notice in the diagnostics dump.
        if let withResponse = diagnostics.maximumWriteWithResponse,
            let withoutResponse = diagnostics.maximumWriteWithoutResponse
        {
            report.longWriteCeiling =
                withResponse > withoutResponse
                ? .warned(
                    "withResponse reports \(withResponse)B but only \(withoutResponse)B fits "
                        + "one ATT packet. \(withResponse)B is the GATT long-write ceiling, not "
                        + "an MTU. We size writes to \(negotiated)B — anything larger becomes a "
                        + "prepare/execute long write, which embedded stacks often do not "
                        + "implement.")
                : .passed(
                    "both write modes agree at \(withoutResponse)B — no long-write ambiguity")
        }

        // A 167-register curve segment is the payload that actually stresses
        // this, so report what it would cost at the negotiated MTU.
        if let chunks = try? ModbusChunker.writeRegisters(
            address: LitaRegister.curveSegmentBases[0],
            values: Array(repeating: 0, count: LitaRegister.curveSegmentRegisterCount),
            maxPayloadBytes: negotiated)
        {
            log("a 167-register curve segment would take \(chunks.count) FC10 frames at this MTU")
        }

        if let hex = options.writeHex {
            // Comma-separated frames are sent in order on ONE connection.
            // Run 03: sweeping the register map means twenty-odd reads,
            // and reconnecting for each costs a second of radio setup, loses the
            // machine's notion of a session, and scatters the results across
            // twenty logs. One connection, one log, one ordering.
            // one parser, shared with the polling loop below, because
            // this string used to be parsed two different ways — see
            // `ModbusFrameList`.
            let malformed = ModbusFrameList.malformedSegments(in: hex)
            let frames = ModbusFrameList.parse(hex)
            guard malformed.isEmpty else {
                // Refuse the whole run rather than send the frames that did
                // parse. A sweep that is missing a frame the operator believes
                // they sent is worse evidence than no sweep — that is the defect
                // that left LITA-COIL62-CLEARS-ON-FAULT unsettleable.
                let list = malformed.joined(separator: ", ")
                log("refusing to send — unparseable frame(s): \(list)")
                report.write = .failed("unparseable frame(s): \(list)")
                return report
            }
            var sent = 0
            for bytes in frames {
                let target = options.eventWrite ? " → 2C10 (module)" : ""
                log("writing \(bytes.count)B\(target)  \(hexString(bytes))")
                do {
                    if options.eventWrite {
                        try await link.write(bytes, to: BLEDeviceProfile.litaEventCharacteristicUUID)
                    } else {
                        try await link.write(bytes)
                    }
                    sent += 1
                } catch {
                    report.write = .failed(describe(error))
                    break
                }
                if frames.count > 1 {
                    // Let the reply land before the next request. The machine
                    // answers a read in ~80ms; crowding it produces interleaved
                    // responses that cannot be matched to their requests.
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
            if sent == frames.count {
                report.write = .passed("\(sent) frame(s) sent, \(frames.count) requested")
            }
        }

        // Run 02: a single read is a snapshot, and a shot is a curve.
        // Polling re-sends the SAME frame on an interval for the whole listen
        // window, so the machine's own timer, pressure and flow can be watched
        // against a filmed display. It sends only what `--write` was given, so
        // with an FC03 request this stays strictly read-only — Modbus function
        // 3 cannot change machine state however many times it is asked.
        if let hex = options.writeHex, let interval = options.pollMilliseconds {
            // . This used to hand the whole string to the hex parser,
            // which filters to hex digits — so the comma was dropped and two
            // 8-byte frames were sent as one 16-byte blob, on repeat, for the
            // entire listen window.
            //
            // It is also why the only 256-coil sweep (run10b) and the only
            // capture containing a water-shortage fault (run10c) are *separate
            // runs*: the instrument could not read coils and the fault register
            // in one pass, so the two halves were never paired, and a claim that
            // needs them paired cannot be settled from anything on disk.
            let frames = ModbusFrameList.parse(hex)
            log(
                "polling \(frames.count) frame(s) every \(interval)ms "
                    + "for \(options.listenSeconds)s …")
            let deadline = ContinuousClock.now + .seconds(options.listenSeconds)
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(interval))
                guard ContinuousClock.now < deadline else { break }
                for (offset, bytes) in frames.enumerated() {
                    try? await link.write(bytes)
                    // The same spacing the send path uses: the machine answers a
                    // read in ~80 ms, and crowding it interleaves responses that
                    // cannot be matched to their requests. Paired samples are the
                    // entire point of polling more than one frame, so they have
                    // to stay attributable.
                    if offset < frames.count - 1, ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(400))
                    }
                }
            }
        } else {
            log("listening for \(options.listenSeconds)s …")
            try? await Task.sleep(for: .seconds(options.listenSeconds))
        }

        let received = await collector.summary()
        let failures = await collector.decodeFailures()
        report.decoding =
            received.count == 0
            ? .skipped
            : (failures == 0
                ? .passed("all \(received.count) frames decoded, checksums valid")
                : .failed("\(failures) of \(received.count) frames failed to decode"))

        report.notifications =
            received.count > 0
            ? .passed(
                "\(received.count) frames, \(received.totalBytes)B, sizes "
                    + "\(received.sizeRange)"
                    + (received.activity.map { "  —  \($0)" } ?? ""))
            : .warned(
                "no notifications in \(options.listenSeconds)s — the peripheral may need a "
                    + "command to start streaming, or may only report on activity")

        listener.cancel()
        await link.disconnect()
        // Let the state watcher print the final transition before the report
        // does, so the log reads in the order things happened.
        try? await Task.sleep(for: .milliseconds(50))
        let after = await link.state()
        report.teardown =
            after == .disconnected
            ? .passed("disconnect() returned the link to .disconnected")
            : .failed("after disconnect() the link is \(after)")
        stateWatcher.cancel()

        return report
    }

    // MARK: - Helpers

    /// Render a Bookoo frame through the shipping decoder.
    ///
    /// Deliberately the real `BookooDecoder`, not a copy: if it disagrees with
    /// hardware, this is where it shows.
    private static func describeBookoo(_ frame: [UInt8]) -> String {
        do {
            switch try BookooDecoder.decode(frame) {
            case .weight(let report):
                let unit = switch report.unit {
                case .grams: "g"
                case .ounces: "oz"
                case .unknown(let raw): "?\(raw)"
                }
                // Buzzer, smoothing and standby are in every weight frame and
                // were never printed. They are the scale's own report of
                // settings we can also set, which makes them free ground truth
                // when working out what an undecoded frame's bytes mean
                //: change a setting, and this line says what the
                // scale thinks it now is, in the same run.
                return String(
                    format: "%6.2f%@  flow %+5.2f g/s  %5.1fs  batt %d%%  bz%d sm%d off%.0fm",
                    report.weight, unit, report.flowRate,
                    report.elapsedSeconds, report.batteryPercent,
                    report.buzzerLevel, report.flowSmoothing ? 1 : 0,
                    Double(report.standby.components.seconds) / 60)
            case .autoMode(let state, let settlement, _):
                guard let settlement else { return "auto-mode \(state)" }
                return String(
                    format: "auto-mode %@  settled %.2f g in %.1fs  result %+.2f",
                    "\(state)", settlement.weight, settlement.elapsedSeconds,
                    settlement.flowOrRatioResult)
            case .powderWeight(let grams, _):
                return String(format: "powder %.2f g", grams)
            case .deviceSerial(let serial, _):
                return "serial \(serial)"
            case .doseSetting(let grams, _):
                return String(format: "dose setting %.2f g", grams)
            case .modeConfiguration(let current, let enabled, _):
                var names: [String] = []
                if enabled.contains(.weighing) { names.append("weighing") }
                if enabled.contains(.flowRate) { names.append("flow") }
                if enabled.contains(.ratio) { names.append("ratio") }
                let extra = enabled.rawValue & ~0b111
                if extra != 0 { names.append(String(format: "+0x%02X", extra)) }
                return "mode \(current)  enabled [\(names.joined(separator: " "))]"
            case .unrecognised(let raw):
                // The WHOLE frame, not just the header.
                //
                // This printed `prefix(2)` until 2026-09-02, which threw away
                // the only part worth having: for a frame we cannot decode,
                // the payload is the entire point. It cost a round trip to the
                // hardware — the probe reported "unrecognised header 03 10"
                // for the reply we were running the experiment to read.
                //
                // Same shape as the PacketLogger capture pipeline's `--raw`, which returned before
                // printing anything in exactly its own use case. A diagnostic
                // that withholds the bytes it cannot explain is not a
                // diagnostic.
                return "unrecognised header \(hexString(Array(raw.prefix(2))))"
                    + "  full frame \(hexString(raw))"
            }
        } catch {
            return "DECODE FAILED: \(error) — \(hexString(frame))"
        }
    }

    /// Render a Lita notification through the shipping decoders.
    ///
    /// Deliberately `ModbusDecoder` and `LitaTelemetryDecoder`, not a copy — if
    /// either disagrees with hardware, Friday is when we want to find out, and
    /// this is the only place that can tell us. Everything printed past the CRC
    /// depends on `flags`, which is why the header states them.
    private static func describeLita(_ frame: [UInt8], flags: TelemetryFlags) -> String {
        // FF55 is the BLE module's own channel, not the machine's —
        // it never carries a Modbus CRC and would otherwise be reported as
        // corruption. Naming it keeps a real CRC failure meaningful.
        //
        // ⚠️ Run 00: this used to match the literal prefix `FF 55 FF FF`,
        // i.e. it hard-coded `standing = 0xFFFF`. The machine's ~2 Hz accessory
        // heartbeat carries `standing = 0x0259`, so every one of those fell
        // through to the Modbus branch and was printed **"CRC INVALID"** —
        // frames whose FF55 checksums are in fact perfectly valid. That is
        // exactly the "two fixed prefixes" mistake `FF55.swift`'s own doc
        // comment warns about, reproduced here in the display layer, and on the
        // first day of hardware capture it read as *the machine disagreeing with
        // our codec*. Match on the magic and let the shipping codec decide.
        if frame.starts(with: FF55.magic) {
            guard let decoded = try? FF55.decode(frame) else {
                return "FF55 frame, MALFORMED — \(hexString(frame))"
            }
            let standing =
                decoded.knownStanding.map { "\($0)" }
                ?? String(format: "%04X", decoded.standing)
            let command =
                decoded.knownCommand.map { "\($0)" }
                ?? String(format: "cmd %02X", decoded.command)
            // Payload as big-endian u16 words as well as bytes: the accessory
            // heartbeat is six u16 fields, and reading it as twelve bytes is
            // what kept that invisible.
            let words = stride(from: 0, to: decoded.payload.count - 1, by: 2)
                .map { UInt16(decoded.payload[$0]) << 8 | UInt16(decoded.payload[$0 + 1]) }
            let asWords = decoded.payload.count % 2 == 0 && !words.isEmpty
                ? "  u16 \(words)" : ""
            return "FF55 \(standing)/\(command) — \(hexString(frame))\(asWords)"
        }

        guard CRC16Modbus.isValid(frame: frame) else {
            return "CRC INVALID — \(hexString(frame))"
        }

        // A telemetry block is the common inbound frame and the one Run 02
        // exists to check, so it is tried first and on its own terms. Note the
        // ambiguity it inherits: any 20- or 22-register read decodes here.
        if LitaTelemetryDecoder.isPlausibleReport(frame: frame),
            let telemetry = try? LitaTelemetryDecoder.decode(frame: frame, flags: flags)
        {
            let time = telemetry.elapsedTime.map { String(format: "%5.1fs", $0) } ?? "   —s"
            let scaleFlow = telemetry.scaleFlow.map { String(format: "%4.1f", $0) } ?? "  —"
            // ⚠️ the hardware capture sessions: print the RAW register vector too, always.
            //
            // Half this block is unmapped, and `LitaTelemetry` keeps
            // `registers` verbatim precisely because a capture showing an
            // unread register move is the evidence that resolves it. The first
            // real telemetry frame this project ever received was rendered as
            // a decoded one-liner and the raw vector was dropped on the floor —
            // the decode is a *reading*, the registers are the *evidence*, and
            // a probe that shows only the reading cannot correct the reading.
            let raw = telemetry.registers.enumerated()
                .map { "\($0.offset):\($0.element)" }
                .joined(separator: " ")
            return String(
                format:
                    "telemetry %@ brew %5.1f  steam %5.1f  %4.1fbar  flow %4.1f  "
                    + "w %5.1fg  sflow %@  lvl %3.0f%@",
                time, telemetry.brewTemperature, telemetry.steamTemperature,
                telemetry.pressure, telemetry.flow, telemetry.weight, scaleFlow,
                telemetry.waterLevel,
                telemetry.hasWarning ? "  ⚠️ warn \(telemetry.warningNumber)" : "")
                + "\n              hex  \(hexString(frame))"
                + "\n              reg  \(raw)"
        }

        do {
            switch try ModbusDecoder.parseResponse(frame) {
            case .coils(let coils):
                let bits = coils.map { $0 ? "1" : "0" }.joined()
                return "FC01 \(coils.count) coils  \(bits)"
            case .holdingRegisters(let registers):
                // Not a telemetry block, so we cannot name the address — an
                // FC03 response does not echo it. Print raw and let the
                // operator match it against the request.
                //
                // ⚠️ Run 03: print EVERY register, indexed, never a
                // truncated prefix. This is the branch a settings-block read
                // lands in, and the whole point of that read is to store the
                // factory configuration verbatim before anything changes it —
                // a baseline ending in "…" is not a baseline. It also carries
                // the hex, because the decode is a reading and the bytes are
                // the evidence.
                let indexed = registers.enumerated()
                    .map { "\($0.offset):\($0.element)" }
                let lines = stride(from: 0, to: indexed.count, by: 10).map {
                    indexed[$0..<min($0 + 10, indexed.count)].joined(separator: " ")
                }
                return "FC03 \(registers.count) regs"
                    + "\n              hex  \(hexString(frame))"
                    + lines.map { "\n              reg  \($0)" }.joined()
            case .coilWritten(let address, let on):
                return String(format: "FC05 coil 0x%04X ← %@", address, on ? "ON" : "OFF")
            case .registerWritten(let address, let value):
                return String(format: "FC06 reg 0x%04X ← %d", address, value)
            case .registersWritten(let address, let quantity):
                return String(format: "FC10 %d regs from 0x%04X", quantity, address)
            case .moduleFrameWritten:
                return "FF55 frame written"
            }
        } catch {
            return "DECODE FAILED: \(error) — \(hexString(frame))"
        }
    }

    /// One-line rendering of the four scaling flags, for the header.
    private static func describe(_ flags: TelemetryFlags) -> String {
        let names = [
            ("fast-time", flags.isFastTime),
            ("fast-speed", flags.isFastSpeed),
            ("scale", flags.hasScale),
            ("cleaning", flags.isCleaning),
        ]
        return names.map { "\($0.0)=\($0.1 ? "on" : "off")" }.joined(separator: " ")
    }

    private static func describe(_ error: any Error) -> String {
        guard let link = error as? LinkError else { return String(describing: error) }
        switch link {
        case .bluetoothUnavailable(let reason):
            // By far the most likely first-run failure on macOS, and the least
            // self-explanatory, so it gets the remediation inline.
            return """
                Bluetooth unavailable: \(reason)
                     If this says unauthorised: macOS gates Bluetooth per-application, and a
                     SwiftPM binary inherits the permission of whatever launched it. Grant the
                     terminal app Bluetooth access in System Settings → Privacy & Security →
                     Bluetooth, then run this again.
                """
        case .peripheralNotFound:
            return
                "no peripheral matched within the scan window — is the device awake and not "
                + "already connected to a phone?"
        default:
            return String(describing: link)
        }
    }
}

// MARK: - Options

private struct Options {
    var profile: BLEDeviceProfile = .bookooScale
    var scanSeconds: Int = 15
    var listenSeconds: Int = 10
    var writeHex: String?
    /// Send `--write` to the module's FF55 event characteristic (`…2C10`)
    /// instead of the Modbus write char (`…2B10`). The module's own queries —
    /// link mode, accessory list, and the `F7` BLE-module version — live on
    /// 2C10, not the Modbus channel (FF55.swift). Uses the central's
    /// existing `write(_:to:)`.
    var eventWrite = false
    /// Re-send `--write` on this interval for the whole listen window.
    var pollMilliseconds: Int?
    var decodeHex: [String] = []
    var logPath: String?
    var scanAll = false
    /// Overrides the profile's name prefixes for --gatt. A device we have no
    /// profile for has no prefix, and --scan-all is how you learn its name.
    var nameOverride: String?
    var showHelp = false
    var surveyGATT = false
    var maximumPrintedFrames = 20
    /// What we believe a Lita LA reports. Three of the four cannot be read over
    /// BLE at all, so this is an assumption the operator must be able to change
    /// on the spot — Run 02 of the run-sheet is the exercise of deciding it.
    var flags: TelemetryFlags = .litaLA

    static let usage = """
        ble-probe — drive the real CoreBluetooth transport against real hardware

        USAGE
          swift run ble-probe [options]

        OPTIONS
          --profile <bookoo|lita|milo>
                                    which BLEDeviceProfile to use (default: bookoo).
                                    ⚠️ milo has NO codec — frames print as raw hex.
          --flags <spec>            telemetry scaling flags for the lita profile. Comma-
                                    separated from fast-time, fast-speed, scale, cleaning;
                                    or "default" (= fast-time,fast-speed,scale) or "none".
                                    Anything omitted is off. These are NOT readable from
                                    the machine — three come from the vendor's cloud record
                                    — and getting fast-time or fast-speed wrong is a clean
                                    10x error in time and flow. Run the same capture both
                                    ways and compare against the machine's own display.
          --scan <seconds>          scan window before giving up (default: 15)
          --listen <seconds>        how long to sit and collect notifications (default: 10)
          --poll <ms>               re-send --write every <ms> for the whole listen
                                    window, turning a snapshot into a time series.
                                    Read-only as long as --write is a read (FC01/FC03).
          --write <hex>             send one frame after connecting. NOT done by default:
                                    inventing bytes at hardware we have not confirmed is
                                    how you brick something.
          --event-write             route --write to the Lita's FF55 module channel
                                    (…2C10) instead of the Modbus write char (…2B10).
                                    Needed for the module's own queries — link mode,
                                    accessory list, and the F7 BLE-module version.
          --decode <hex>            decode one frame and exit. No radio, no connection —
                                    works with no hardware present. Repeatable. Honours
                                    --profile and --flags, so it is also the quickest way
                                    to see what a flag change does to the same bytes.
          --name <prefix>           scan for this advertised-name prefix instead of the
                                    profile's. Needed with --gatt for any device we have no
                                    profile for.
          --scan-all                list EVERY advertising peripheral and exit. Does not
                                    connect and cannot write. Use it when you do not yet know
                                    what you are looking for: a device with no profile has no
                                    name prefix to scan for. Honours --scan for the window.
                                    ⚠️ A bound accessory does not advertise, so a null here is
                                    not "absent" — it is "not advertising right now".
          --log <path>              redirect all output to a file, and append an "EXIT <n>"
                                    line. Used by tools/ble-probe.sh, which has to launch
                                    this through LaunchServices (see NOTE) and so cannot
                                    read stdout directly.
          --help

        NOTE  Run it via tools/ble-probe.sh, not directly. macOS attributes Bluetooth
              access to the *responsible* process; launched from a shell that is the
              shell, which has no usage description, and the kernel SIGABRTs us before
              main() runs. Launched through LaunchServices the .app bundle is its own
              responsible process and its Info.plist is honoured. The wrapper builds the
              bundle and does that.

        Exit code is 0 only if every check passed.
        """

    /// Parse `--flags`. Every flag defaults to off, so the spec is a
    /// whitelist: what is not named is not assumed.
    static func parseFlags(_ spec: String) throws -> TelemetryFlags {
        let tokens = spec.lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        if tokens == ["default"] { return .litaLA }
        if tokens == ["none"] {
            return TelemetryFlags(
                isFastTime: false, isFastSpeed: false, hasScale: false, isCleaning: false)
        }
        var flags = TelemetryFlags(
            isFastTime: false, isFastSpeed: false, hasScale: false, isCleaning: false)
        for token in tokens {
            switch token {
            case "fast-time": flags.isFastTime = true
            case "fast-speed": flags.isFastSpeed = true
            case "scale": flags.hasScale = true
            case "cleaning": flags.isCleaning = true
            default: throw OptionError.unknownFlagName(token)
            }
        }
        return flags
    }

    init(arguments: [String]) throws {
        var index = 0
        func next(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw OptionError.missingValue(flag) }
            return arguments[index]
        }
        func nextInt(_ flag: String) throws -> Int {
            let raw = try next(flag)
            guard let value = Int(raw), value > 0 else { throw OptionError.notANumber(flag) }
            return value
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--help", "-h":
                showHelp = true
            case "--profile":
                let name = try next(argument)
                switch name.lowercased() {
                case "bookoo", "scale": profile = .bookooScale
                case "lita", "machine": profile = .lita
                case "milo", "grinder": profile = .milo
                default: throw OptionError.unknownProfile(name)
                }
            case "--flags":
                flags = try Options.parseFlags(try next(argument))
            case "--scan":
                scanSeconds = try nextInt(argument)
            case "--listen":
                listenSeconds = try nextInt(argument)
            case "--write":
                writeHex = try next(argument)
            case "--event-write":
                eventWrite = true
            case "--poll":
                pollMilliseconds = Int(try next(argument))
            case "--decode":
                decodeHex.append(try next(argument))
            case "--name":
                nameOverride = try next(argument)
            case "--scan-all":
                scanAll = true
            case "--gatt":
                surveyGATT = true
            case "--log":
                logPath = try next(argument)
            default:
                throw OptionError.unknownFlag(argument)
            }
            index += 1
        }
    }
}

private enum OptionError: Error, CustomStringConvertible {
    case unknownFlag(String)
    case missingValue(String)
    case notANumber(String)
    case unknownProfile(String)
    case unknownFlagName(String)

    var description: String {
        switch self {
        case .unknownFlag(let flag): "unknown option \(flag)"
        case .missingValue(let flag): "\(flag) needs a value"
        case .notANumber(let flag): "\(flag) needs a number"
        case .unknownProfile(let name): "unknown profile \"\(name)\" — use bookoo or lita"
        case .unknownFlagName(let name):
            "unknown telemetry flag \"\(name)\" — use fast-time, fast-speed, scale, "
                + "cleaning, default or none"
        }
    }
}

// MARK: - Report

/// One check's result. `warned` is deliberately distinct from `failed`: "the
/// scale sent nothing while sitting still" is expected behaviour, not a defect,
/// and collapsing the two would train us to ignore the output.
private enum Check {
    case passed(String)
    case warned(String)
    case failed(String)
    case skipped

    var isFailure: Bool { if case .failed = self { true } else { false } }

    var line: String {
        switch self {
        case .passed(let detail): "PASS  \(detail)"
        case .warned(let detail): "WARN  \(detail)"
        case .failed(let detail): "FAIL  \(detail)"
        case .skipped: "----  not run"
        }
    }
}

private struct Report {
    let profile: BLEDeviceProfile
    var connected: Check = .skipped
    var matchedAdvertisement: Check = .skipped
    var writeMode: Check = .skipped
    var notifyProperties: Check = .skipped
    var negotiatedMTU: Check = .skipped
    var longWriteCeiling: Check = .skipped
    var decoding: Check = .skipped
    var notifications: Check = .skipped
    var write: Check = .skipped
    var teardown: Check = .skipped
    var diagnostics: LinkDiagnostics?

    var checks: [(String, Check)] {
        [
            ("connect", connected),
            ("scan match", matchedAdvertisement),
            ("write mode", writeMode),
            ("notify properties", notifyProperties),
            ("negotiated MTU", negotiatedMTU),
            ("long-write gap", longWriteCeiling),
            ("notifications", notifications),
            ("codec vs hardware", decoding),
            ("write", write),
            ("teardown", teardown),
        ]
    }

    var allPassed: Bool { !checks.contains { $0.1.isFailure } }

    func print() {
        Swift.print("\n== results: \(profile.name) ==")
        if let diagnostics {
            Swift.print("  peripheral   \(diagnostics.peripheralName ?? "<unnamed>")")
            Swift.print("  identifier   \(diagnostics.peripheralIdentifier ?? "—")")
            Swift.print("  write char   [\(diagnostics.writeProperties?.description ?? "—")]")
            Swift.print("  notify char  [\(diagnostics.notifyProperties?.description ?? "—")]")
            Swift.print(
                "  max write    withResponse \(diagnostics.maximumWriteWithResponse.map(String.init) ?? "—")B, "
                    + "withoutResponse \(diagnostics.maximumWriteWithoutResponse.map(String.init) ?? "—")B")
        }
        Swift.print("")
        for (name, check) in checks {
            Swift.print("  \(name.padding(toLength: 18, withPad: " ", startingAt: 0))\(check.line)")
        }
        Swift.print("")
        Swift.print(allPassed ? "no failures" : "FAILURES — see above")
    }
}

/// Counts inbound frames without letting the print path slow the radio down.
/// A short human name for a notify channel, for probe output.
///
/// The reply channel is only "modbus" on the Lita. Naming it that for every
/// device was a bug in the notify-subscription fix output — a Bookoo frame is not Modbus, and a
/// probe that says it is undoes the point of labelling channels at all.
private func channelLabel(_ uuid: BLEUUID, in profile: BLEDeviceProfile) -> String {
    if uuid == BLEDeviceProfile.litaEventCharacteristicUUID { return "ff55" }
    if uuid == profile.replyCharacteristicUUID {
        return profile == .lita ? "modbus" : "reply"
    }
    // Last 4 hex digits are what distinguishes these UUIDs from each other.
    return String(uuid.value.suffix(4)).lowercased()
}

private actor FrameCollector {
    private var frames: [InboundFrame] = []
    private let profile: BLEDeviceProfile

    init(profile: BLEDeviceProfile) {
        self.profile = profile
    }

    func record(_ frame: InboundFrame) -> Int {
        frames.append(frame)
        return frames.count - 1
    }

    struct Summary {
        let count: Int
        let totalBytes: Int
        let sizeRange: String
        /// What actually happened on the pan, for a Bookoo.
        ///
        /// A run that watches for an event nobody triggered looks identical to
        /// a run where the event does not exist, and this session lost two
        /// experiments to exactly that. The weight range makes the stimulus
        /// visible in the summary without printing a 10 Hz firehose: if
        /// nothing was poured, this says so, and the null result can be read
        /// as "not tested" rather than "does not happen".
        let activity: String?
    }

    /// How many collected frames the shipping decoder rejected.
    ///
    /// Only frames from the **reply** channel are Modbus-decoded. Frames from
    /// any other subscribed characteristic are a different protocol by
    /// definition — on the Lita that is the FF55 event channel, which belongs
    /// to the BLE module rather than the machine and carries no
    /// Modbus CRC — so counting them would bury genuine corruption in noise.
    ///
    /// This used to sniff for an `FF55FFFF` magic on a single mixed stream.
    /// That worked only for Variant-A frames and would have counted every
    /// Variant-B heartbeat as a decode failure. Routing by source is both
    /// simpler and right.
    func decodeFailures() -> Int {
        frames.filter { inbound in
            guard inbound.source == profile.replyCharacteristicUUID else { return false }
            let frame = inbound.bytes
            if profile == .bookooScale {
                return (try? BookooDecoder.decode(frame)) == nil
            }
            if profile == .lita {
                return (try? ModbusDecoder.parseResponse(frame)) == nil
            }
            return false
        }.count
    }

    func summary() -> Summary {
        let sizes = frames.map(\.bytes.count)
        let range =
            sizes.isEmpty
            ? "—"
            : (sizes.min()! == sizes.max()!
                ? "\(sizes.min()!)B" : "\(sizes.min()!)–\(sizes.max()!)B")
        return Summary(
            count: frames.count, totalBytes: sizes.reduce(0, +), sizeRange: range,
            activity: activityDescription())
    }

    /// Weight range and non-weight message types seen, for a Bookoo.
    ///
    /// `nil` for any other profile — the machine's telemetry has no equivalent
    /// single number, and inventing one would be worse than saying nothing.
    private func activityDescription() -> String? {
        guard profile == .bookooScale else { return nil }

        var weights: [Double] = []
        var otherTypes: Set<String> = []
        for frame in frames {
            let bytes = frame.bytes
            guard bytes.count >= 2, bytes[0] == 0x03 else { continue }
            if bytes[1] == 0x0B, bytes.count == 20,
                case let report?? = try? BookooDecoder.decodeWeight(bytes)
            {
                weights.append(report.weight)
            } else if bytes[1] != 0x0B {
                otherTypes.insert(String(format: "03 %02X", bytes[1]))
            }
        }

        var parts: [String] = []
        if let low = weights.min(), let high = weights.max() {
            parts.append(String(format: "weight %.2f…%.2f g", low, high))
            // The distinction the operator actually needs: was anything done
            // to the scale during this run?
            parts.append(high - low < 1.0 ? "PAN UNDISTURBED" : "pan active")
        }
        parts.append(
            otherTypes.isEmpty
                ? "no non-weight frames"
                : "also \(otherTypes.sorted().joined(separator: ", "))")
        return parts.joined(separator: "  ")
    }
}

// MARK: - Byte formatting

private func hexString(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789ABCDEF")
    return bytes.map { String([digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]]) }
        .joined(separator: " ")
}

private func parseHex(_ string: String) -> [UInt8] {
    let digits = string.filter { $0.isHexDigit }
    guard digits.count % 2 == 0 else { return [] }
    return stride(from: 0, to: digits.count, by: 2).compactMap { offset in
        let start = digits.index(digits.startIndex, offsetBy: offset)
        let end = digits.index(start, offsetBy: 2)
        return UInt8(digits[start..<end], radix: 16)
    }
}

extension Duration {
    fileprivate var milliseconds: Double {
        Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15
    }
}
