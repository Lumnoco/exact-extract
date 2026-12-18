import ExactExtractCore
import Foundation

/// A Bookoo scale that exists only in memory.
///
/// The scale's sibling to ``SimulatedLitaPeripheral``, and it earns its keep the
/// same way: it conforms to ``PeripheralLink``, so ``BookooScaleClient`` cannot
/// tell it from the real thing.
///
/// Unlike the Lita simulator this one *does* model a little behaviour — a tare
/// zeroes the weight, the timer commands start and stop the clock — because
/// unlike the machine, that behaviour is documented, confirmed, and carries no
/// risk of inventing physics. It still models no load cell: weight is whatever
/// a test sets.
public actor SimulatedBookooScale: PeripheralLink {

    public nonisolated let profile: BLEDeviceProfile

    private let notifications_ = InboundFrameBroadcaster()
    private let states = LinkStateBroadcaster()
    private var connected = false

    /// Every command frame received, in order.
    public private(set) var commandLog: [[UInt8]] = []

    // Modelled state.
    private var weightGrams = 0.0
    private var flowGramsPerSecond = 0.0
    private var elapsedMilliseconds: UInt32 = 0
    private var timerRunning = false
    private var batteryPercent: UInt8 = 80
    private var buzzerLevel: UInt8 = 2
    private var flowSmoothing = false
    private var doseGrams = 0.0

    /// Whether this scale knows `setDoseWeight` (`0x0D`).
    ///
    /// `true` matches the Themis Ultra we tested, where the command works and
    /// echoes. Set it `false` to model a scale below the V3.2.4 beta / V4.0.0
    /// firmware floor: the command is then accepted by the radio and ignored
    /// by the firmware, with **no error and no echo**, which is the whole
    /// reason ``ScaleDoseTracker`` has a deadline. Without a way to simulate
    /// this, the only untested path would be the one failure that is expected
    /// to actually happen in the field.
    private var respondsToDose = true

    public init(profile: BLEDeviceProfile = .bookooScale) {
        self.profile = profile
    }

    // MARK: PeripheralLink

    public func state() async -> LinkState { states.state }

    public func connect() async throws {
        states.update(.scanning)
        states.update(.connecting)
        connected = true
        states.update(.ready)
    }

    public func disconnect() async {
        connected = false
        states.update(.disconnected)
        notifications_.finish()
    }

    public func notifications() async -> AsyncStream<InboundFrame> { notifications_.stream() }
    public func stateUpdates() async -> AsyncStream<LinkState> { states.stream() }

    /// The real scale negotiated 247 (244 usable) in the CoreBluetooth hardware validation.
    public func maximumWriteLength() async -> Int { 244 }

    public func write(_ bytes: [UInt8]) async throws {
        guard connected else { throw LinkError.notConnected }
        commandLog.append(bytes)
        guard bytes.count == 6, bytes[0] == 0x03, bytes[1] == 0x0A,
            BookooChecksum.isValid(frame: bytes)
        else {
            // A real device ignores a frame whose checksum fails; reproducing
            // that means a client with a checksum bug sees silence, which is
            // the symptom it would see on hardware.
            return
        }
        apply(command: bytes[2], d2: bytes[3], d3: bytes[4])
    }

    private func apply(command: UInt8, d2: UInt8, d3: UInt8) {
        switch command {
        case 0x01: weightGrams = 0
        case 0x02: buzzerLevel = d3
        case 0x04: timerRunning = true
        case 0x05: timerRunning = false
        case 0x06: elapsedMilliseconds = 0; timerRunning = false
        case 0x07: weightGrams = 0; elapsedMilliseconds = 0; timerRunning = true
        case 0x08: flowSmoothing = d2 != 0
        case 0x0D:
            // Measured on hardware: the scale applies grams ×10 and
            // answers with a `03 0F` powder frame echoing the value it applied
            // — the same notify characteristic, a different message type. The
            // echo carries what the scale *holds*, so it is re-derived from
            // `doseGrams` rather than from the bytes that arrived.
            guard respondsToDose else { break }
            doseGrams = Double(UInt16(d2) << 8 | UInt16(d3)) / 10
            emitPowderWeight(grams: doseGrams)
        default: break
        }
    }

    // MARK: Test control surface

    public func setWeight(_ grams: Double, flow: Double = 0) {
        weightGrams = grams
        flowGramsPerSecond = flow
    }

    public func advanceTimer(milliseconds: UInt32) {
        guard timerRunning else { return }
        elapsedMilliseconds += milliseconds
    }

    public func setBattery(percent: UInt8) { batteryPercent = percent }

    public var isTimerRunning: Bool { timerRunning }
    public var currentWeight: Double { weightGrams }

    /// Publish one `03 0B` weight frame reflecting current state.
    @discardableResult
    public func emitWeightReport() -> [UInt8] {
        let frame = Self.weightFrame(
            milliseconds: elapsedMilliseconds,
            weight: weightGrams,
            flow: flowGramsPerSecond,
            battery: batteryPercent,
            buzzer: buzzerLevel,
            flowSmoothing: flowSmoothing)
        notifications_.broadcast(frame, from: profile.replyCharacteristicUUID)
        return frame
    }

    /// Publish a `03 0F` powder-weight frame.
    ///
    /// Twenty bytes, because that is the length observed on hardware, even
    /// though the decoder only needs seven — a simulator that emitted the
    /// minimum would let a length assumption pass here and fail on the scale.
    @discardableResult
    public func emitPowderWeight(grams: Double) -> [UInt8] {
        let hundredths = UInt32(clamping: Int((abs(grams) * 100).rounded()))
        var frame: [UInt8] = [
            0x03, 0x0F,
            grams < 0 ? 0x2D : 0x2B,
            UInt8(truncatingIfNeeded: hundredths >> 16),
            UInt8(truncatingIfNeeded: hundredths >> 8),
            UInt8(truncatingIfNeeded: hundredths),
        ]
        frame.append(contentsOf: [UInt8](repeating: 0, count: 13))
        let complete = BookooChecksum.appending(to: frame)
        notifications_.broadcast(complete, from: profile.replyCharacteristicUUID)
        return complete
    }

    /// Model a scale whose firmware predates `setDoseWeight`: the command is
    /// swallowed with no echo and no error.
    public func setRespondsToDose(_ responds: Bool) { respondsToDose = responds }

    /// The dose the scale is holding.
    public var currentDose: Double { doseGrams }

    /// Publish an auto-mode event.
    @discardableResult
    public func emitAutoMode(state: UInt8) -> [UInt8] {
        let frame = BookooChecksum.appending(to: [0x03, 0x0D, state, 0, 0, 0])
        notifications_.broadcast(frame, from: profile.replyCharacteristicUUID)
        return frame
    }

    /// Publish arbitrary bytes, bypassing the encoder — for testing how a client
    /// handles corrupt traffic.
    public func injectNotification(_ bytes: [UInt8]) {
        notifications_.broadcast(bytes, from: profile.replyCharacteristicUUID)
    }

    public func resetLog() { commandLog.removeAll() }

    /// Build a `03 0B` frame to the documented layout.
    ///
    /// Signs are ASCII `+`/`-`, matching hardware — encoding them as
    /// 0/1 here would make the simulator agree with a *broken* decoder and hide
    /// exactly the bug that matters.
    static func weightFrame(
        milliseconds: UInt32, weight: Double, flow: Double,
        battery: UInt8, buzzer: UInt8, flowSmoothing: Bool
    ) -> [UInt8] {
        let weightRaw = UInt32(abs(weight) * 100)
        let flowRaw = UInt16(clamping: Int(abs(flow) * 100))
        var body: [UInt8] = [0x03, 0x0B]
        body += [
            UInt8(truncatingIfNeeded: milliseconds >> 16),
            UInt8(truncatingIfNeeded: milliseconds >> 8),
            UInt8(truncatingIfNeeded: milliseconds),
        ]
        body.append(0x01)  // grams
        body.append(weight < 0 ? 0x2D : 0x2B)
        body += [
            UInt8(truncatingIfNeeded: weightRaw >> 16),
            UInt8(truncatingIfNeeded: weightRaw >> 8),
            UInt8(truncatingIfNeeded: weightRaw),
        ]
        body.append(flow < 0 ? 0x2D : 0x2B)
        body += [UInt8(truncatingIfNeeded: flowRaw >> 8), UInt8(truncatingIfNeeded: flowRaw)]
        body.append(battery)
        body += [0x00, 0x96]  // standby: 150 tenths of a minute
        body.append(buzzer)
        body.append(flowSmoothing ? 1 : 0)
        body.append(0x00)
        return BookooChecksum.appending(to: body)
    }
}
