import ExactExtractCore
import Foundation
import OSLog

/// Speaks Modbus to a Lita over any ``PeripheralLink``.
///
/// This is the layer app code actually uses. It turns "read the telemetry
/// block" into a write, a wait, and a parsed answer — and because it takes a
/// ``PeripheralLink`` rather than a concrete central, the same client drives a
/// real machine or a ``SimulatedLitaPeripheral`` with no change.
///
/// ### Correlation
///
/// An FC03 response does not echo the register address, so a reply cannot say
/// which request it belongs to. The vendor app resolves this by branching on
/// `_data.length ∈ {20, 22}` — meaning *any* 20- or 22-register read is
/// misparsed as telemetry. We do not copy that. Instead requests
/// are **serialised**: one is in flight at a time, and the reply is matched to
/// it by function code, and — for FC03 — by register count, within a deadline.
///
/// That register-count check matters because a machine that pushed unsolicited
/// FC03 frames would do so on the same characteristic as ordinary replies (the
/// real one does not, the telemetry-polling fix, but the emulators can). Function code alone cannot tell such a
/// report apart from the answer to a *different* FC03 read outstanding at the
/// same time — both are function code 0x03. Requiring the register count to
/// match what was asked for rejects a same-length-but-wrong report; it does
/// not, and cannot, catch a stray report whose register count happens to equal
/// the pending request's (as the one telemetry read this client issues today,
/// for `0x057C`, coincidentally always does). This is still not a true
/// transaction ID — Modbus RTU has none — only a stronger coincidence filter.
///
/// Notifications that arrive with no request outstanding — an unsolicited
/// report, should one ever arrive — are left on the ``PeripheralLink``
/// notification stream for a poller to consume.
public actor LitaClient {

    /// The link this client talks over.
    public let link: any PeripheralLink

    /// How long to wait for a reply before giving up.
    public var requestTimeout: Duration

    /// Serialises requests so only one frame is ever outstanding.
    ///
    /// An actor is not enough on its own: `LitaClient` releases its isolation at
    /// every `await`, so two concurrent callers would otherwise interleave a
    /// write with another request's reply-wait and could match the wrong frame.
    /// `isBusy` plus a FIFO of waiters is a real mutual-exclusion lock across
    /// suspension points, and it preserves call order.
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Whether a request is in flight and waiting for its reply.
    ///
    /// `LitaSession` needs this because it subscribes to the reply stream
    /// independently of the client, and a frame arriving while a request is
    /// outstanding is very likely that request's answer — not an unsolicited
    /// telemetry report, whatever its shape suggests.
    public var hasOutstandingRequest: Bool { isBusy }

    private var outstandingRead: UInt16?

    /// The base address of the holding-register read currently in flight, if
    /// any.
    ///
    /// `LitaSession` subscribes to the reply stream independently, so it needs
    /// to know not merely *that* a request is outstanding but *which block* it
    /// asked for: the reply to its own telemetry poll must reach the telemetry
    /// path, and the reply to a read of any other block must not.
    public var outstandingReadAddress: UInt16? { outstandingRead }

    /// Attach or replace the journal. Actor-isolated, so callers outside cannot
    /// assign the property directly.
    public func setJournal(_ journal: FrameJournal?) {
        self.journal = journal
    }

    /// Where discarded and unmatched frames go.
    ///
    /// Optional because most tests do not care, and because a journal must
    /// never be load-bearing: if it is absent the client behaves exactly as it
    /// did before it existed.
    public var journal: FrameJournal?

    public init(
        link: any PeripheralLink,
        requestTimeout: Duration = .seconds(2),
        journal: FrameJournal? = nil
    ) {
        self.journal = journal
        self.link = link
        self.requestTimeout = requestTimeout
    }

    /// Connect the underlying link.
    /// Classify a decoder error for the journal.
    ///
    /// The buckets are chosen for what they point at during a hardware
    /// session, not for fidelity to the error enum: a CRC failure blames the
    /// radio or the framing, a short frame blames fragmentation (the frame-reassembly seam —
    /// the machine's radio is a UART bridge that may not respect frame
    /// boundaries), and everything else is a disagreement between our decoder
    /// and the machine, which is the interesting one.
    static func outcome(for error: any Error) -> FrameJournal.Outcome {
        guard let modbus = error as? ModbusError else { return .parseFailed }
        switch modbus {
        case .crcMismatch: return .crcFailed
        case .frameTooShort, .byteCountMismatch, .oddRegisterByteCount: return .shortRead
        case .exception: return .exceptionResponse
        default: return .parseFailed
        }
    }

    public func connect() async throws {
        try await link.connect()
    }

    /// Disconnect the underlying link.
    public func disconnect() async {
        await link.disconnect()
    }

    // MARK: - Core request/response

    /// Send one request frame and wait for its matching response.
    ///
    /// - Parameters:
    ///   - frame: a complete RTU request frame, CRC included.
    ///   - expecting: the function code the reply must carry.
    ///   - coilCount: for FC01, the quantity requested, so padding is trimmed.
    ///   - registerCount: for FC03, the quantity requested. A holding-register
    ///     reply whose register count differs is not the answer to this
    ///     request — most likely an unsolicited telemetry report arriving
    ///     while this read is outstanding — and is ignored like any other
    ///     non-matching frame, not thrown.
    /// - Throws: ``LinkError/timedOut`` if nothing matching arrives in time, or
    ///   a `ModbusError` if the machine answered with an exception.
    public func request(
        _ frame: [UInt8],
        expecting: ModbusFunctionCode,
        coilCount: Int? = nil,
        registerCount: Int? = nil
    ) async throws -> ModbusResponse {
        await acquire()
        defer { release() }

        // Bound once, before the group: the child tasks must not reach back
        // into actor state, and the journal a request writes to should be the
        // one it started with.
        let journal = self.journal

        return try await withThrowingTaskGroup(of: ModbusResponse?.self) { group in
            // Subscribe *before* writing. Subscribing afterwards is a race: on a
            // fast link the reply can land before the stream exists.
            //
            // `replies()` and not `notifications()`: the Lita notifies on two
            // characteristics and only one of them answers a Modbus request.
            // The other pushes FF55 heartbeats at ~2 Hz, which would arrive
            // here as a stream of frames that fail to parse — cheap, but it
            // would also mean the *first* frame after a write is usually not
            // the reply.
            let stream = await link.replies()

            group.addTask { [requestTimeout] in
                try await Task.sleep(for: requestTimeout)
                return nil
            }

            group.addTask {
                for await payload in stream {
                    // Ignore anything that is not the answer we are waiting
                    // for: a wrong-length frame, a CRC failure, or an
                    // unsolicited telemetry report that happens to be in
                    // flight. Only a clean parse with the right function code
                    // resolves the request.
                    do {
                        let parsed = try ModbusDecoder.parseResponse(
                            payload, expecting: expecting, coilCount: coilCount)
                        if let registerCount,
                            case .holdingRegisters(let values) = parsed,
                            values.count != registerCount
                        {
                            await journal?.record(
                                payload, characteristic: "reply",
                                outcome: .registerCountMismatch,
                                detail: "wanted \(registerCount) registers, got \(values.count)")
                            // Right function code, wrong register count: most
                            // likely an unsolicited telemetry report landing
                            // while a different FC03 read is outstanding.
                            // Not our answer — keep waiting for it.
                            continue
                        }
                        await journal?.record(
                            payload, characteristic: "reply", outcome: .matchedRequest)
                        return parsed
                    } catch ModbusError.exception(let function, let code) {
                        // An exception response *is* an answer. Surface it.
                        await journal?.record(
                            payload, characteristic: "reply", outcome: .exceptionResponse,
                            detail: "function \(function), code \(code)")
                        throw ModbusError.exception(function: function, code: code)
                    } catch {
                        // this used to be a bare `continue`, and every
                        // bad CRC, truncated frame and decoder disagreement
                        // died here without trace — leaving `timedOut` as the
                        // only thing the caller could ever be told. The frame
                        // and its error are recorded before the control flow
                        // continues exactly as it did before.
                        await journal?.record(
                            payload, characteristic: "reply",
                            outcome: Self.outcome(for: error),
                            detail: String(describing: error))
                        continue
                    }
                }
                return nil
            }

            await journal?.record(frame, characteristic: "write", outcome: .outbound)
            // Every frame that reaches the wire, at `.debug` so the raw traffic
            // is inspectable in Console during a hardware session without the
            // volume (2–5 Hz polling) ever reaching the persisted log. The
            // actuation audit that *is* persisted lives one layer up, in
            // `LitaSession.sendControl`.
            ExactExtractLog.client.debug(
                "→ \(frame.map { String(format: "%02X", $0) }.joined(), privacy: .public)")
            try await link.write(frame)

            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw LinkError.timedOut
            }
            guard let response = result else {
                throw LinkError.timedOut
            }
            return response
        }
    }

    /// Take the request lock, queueing behind anyone already holding it.
    private func acquire() async {
        while isBusy {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters.append(continuation)
            }
        }
        isBusy = true
    }

    /// Release the request lock and wake the longest-waiting caller.
    private func release() {
        isBusy = false
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }

    // MARK: - Reads

    /// FC03 — read the `0x057C` live-telemetry block.
    ///
    /// - Parameter quantity: 22 (full) or 20 (legacy firmware, which omits the
    ///   water-level and water-temperature registers). Both are documented in
    ///   a research note that is not in the public release.
    public func readTelemetry(quantity: Int = LitaRegister.telemetryBlockCount) async throws
        -> [UInt16]
    {
        let frame = try ModbusEncoder.readHoldingRegisters(
            address: LitaRegister.telemetryBlock, quantity: quantity)
        let response = try await request(
            frame, expecting: .readHoldingRegisters, registerCount: quantity)
        guard case .holdingRegisters(let values) = response else {
            throw LinkError.underlying("expected holding registers, got \(response)")
        }
        return values
    }

    /// FC01 — read the seven-coil status block at `0x00B6` that the vendor
    /// app's monitor loop polls.
    public func readStatusBlockA() async throws -> [Bool] {
        let frame = try ModbusEncoder.readCoils(
            address: LitaCoil.statusBlockA, quantity: LitaCoil.statusBlockACount)
        let response = try await request(
            frame, expecting: .readCoils, coilCount: LitaCoil.statusBlockACount)
        guard case .coils(let values) = response else {
            throw LinkError.underlying("expected coils, got \(response)")
        }
        return values
    }

    /// FC03 — read an arbitrary register block.
    public func readRegisters(address: UInt16, quantity: Int) async throws -> [UInt16] {
        let frame = try ModbusEncoder.readHoldingRegisters(
            address: address, quantity: quantity)
        // Recorded so `LitaSession` can tell its own telemetry poll apart from
        // a read of some other block. Cleared on the way out however
        // the request ends.
        outstandingRead = address
        defer { outstandingRead = nil }
        let response = try await request(
            frame, expecting: .readHoldingRegisters, registerCount: quantity)
        guard case .holdingRegisters(let values) = response else {
            throw LinkError.underlying("expected holding registers, got \(response)")
        }
        return values
    }

    /// FC03 — read the main board's firmware version.
    ///
    /// One register, and the *first* thing worth asking a machine, because every
    /// firmware-derived claim this client holds was read from one image
    /// (`FirmwareQuirks.versionScopedFindings`) and this is the only way to know
    /// whether the machine in front of us is that image.
    ///
    /// A **read**, so it needs no safety gate and is safe on first contact:
    /// `SafetyPolicy` governs writes, and this address is refused for writing
    /// (`safeRangeUnknown`) — nothing here changes that.
    ///
    /// ⚠️ Not folded into the telemetry poll. The version does not change while
    /// a machine is connected, and adding a register to a 250 ms hot path to
    /// re-read a constant would be spending a round trip per second on it. Read
    /// it once, on connect.
    public func readFirmwareBuild() async throws -> FirmwareBuild {
        let values = try await readRegisters(address: LitaRegister.firmwareVersion, quantity: 1)
        guard let version = values.first else {
            throw LinkError.underlying("the firmware version read came back empty")
        }
        return FirmwareBuild(version: Int(version))
    }

    // MARK: - Writes

    /// FC05 — set a coil and wait for the machine's echo.
    ///
    /// No clamping or interlocks are applied here on purpose: this is the
    /// transport, and a safety layer that lives in the transport is a safety
    /// layer that can be bypassed by anything that holds the link. Interlocks
    /// belong above, in the control layer, where they can see machine state.
    @discardableResult
    public func writeCoil(address: UInt16, on: Bool) async throws -> ModbusResponse {
        let frame = ModbusEncoder.writeCoil(address: address, on: on)
        return try await request(frame, expecting: .writeSingleCoil)
    }

    /// Press a coil — `FF00`, then `0000` — and wait for both echoes.
    ///
    /// . The action coils toggle on the edge, so this pair *is* the
    /// command; a lone `FF00` is a button still held down and a lone `0000` is
    /// nothing at all. The returned response is the **first** echo, because that
    /// is the one whose acknowledgement means the machine saw the press.
    ///
    /// Both halves are awaited. If the release fails the caller is told, because
    /// a machine left holding a button is a state worth surfacing rather than
    /// swallowing.
    @discardableResult
    public func pressCoil(address: UInt16) async throws -> ModbusResponse {
        let pressed = try await request(
            ModbusEncoder.writeCoil(address: address, on: true),
            expecting: .writeSingleCoil)
        _ = try await request(
            ModbusEncoder.writeCoil(address: address, on: false),
            expecting: .writeSingleCoil)
        return pressed
    }

    /// FC06 — set a single register and wait for the echo.
    @discardableResult
    public func writeRegister(address: UInt16, value: UInt16) async throws -> ModbusResponse {
        let frame = ModbusEncoder.writeRegister(address: address, value: value)
        return try await request(frame, expecting: .writeSingleRegister)
    }

    /// FC10 — write a register block, splitting it across as many frames as the
    /// link's MTU requires.
    ///
    /// Curve segments are 167 registers and fit in no single BLE write, so this
    /// goes through `ModbusChunker`. Each chunk is a complete Modbus
    /// transaction: written, echoed, confirmed, before the next is sent. A
    /// half-uploaded curve is worse than a failed one, so the first failure
    /// aborts rather than pressing on.
    @discardableResult
    public func writeRegisters(address: UInt16, values: [UInt16]) async throws -> Int {
        let maxPayload = await link.maximumWriteLength()
        let chunks = try ModbusChunker.writeRegisters(
            address: address, values: values, maxPayloadBytes: maxPayload)
        for chunk in chunks {
            let response = try await request(chunk.frame, expecting: .writeMultipleRegisters)
            guard case .registersWritten(let echoedAddress, let echoedQuantity) = response,
                echoedAddress == chunk.address,
                Int(echoedQuantity) == chunk.values.count
            else {
                throw LinkError.underlying(
                    "FC10 echo did not match chunk at \(chunk.address): got \(response)")
            }
        }
        return chunks.count
    }
}
