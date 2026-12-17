import Testing

@testable import ExactExtractTransport

/// ``NotifySubscriptionGate`` is the pure decision core of the ready-before-subscription fix: whether
/// `connect()` may report `.ready` once `setNotifyValue` has been issued for
/// every resolved characteristic.
///
/// `CoreBluetoothCentral` itself stays untestable here — `CBCharacteristic`
/// and `CBPeripheral` have no public initialiser, so `didUpdateNotificationStateFor`
/// cannot be driven from a test without real hardware (see that type's "Why
/// this file is not unit tested"). Keying the gate on ``BLEUUID`` instead of
/// `CBCharacteristic` is what makes the acknowledgement-counting logic itself
/// testable, and these are the three behaviours the ready-before-subscription fix requires of it:
///
/// - `.ready` is not reached until every resolved characteristic has
///   acknowledged, however the acknowledgements are interleaved ("delayed").
/// - A failed acknowledgement fails the gate and names the characteristic
///   that refused, and latches — it is not overwritten by acknowledgements
///   that arrive after it.
/// - A characteristic that never acknowledges leaves the gate `.pending`
///   forever: the gate has no clock of its own, which is exactly why
///   `CoreBluetoothCentral.subscriptionTimeoutTask` exists — nothing in this
///   type will ever resolve that case on its own.
@Suite("NotifySubscriptionGate — CCCD acknowledgement counting")
struct NotifySubscriptionGateTests {

    static let modbus = BLEUUID("00010203-0405-0607-0809-0A0B0C0D2B10")
    static let events = BLEUUID("00010203-0405-0607-0809-0A0B0C0D2C10")

    // MARK: - Reaching `.ready`

    @Test("Not ready until both characteristics have acknowledged")
    func notReadyUntilAllAcknowledge() {
        var gate = NotifySubscriptionGate(awaiting: [Self.modbus, Self.events])
        #expect(gate.outcome == .pending)

        _ = gate.acknowledge(Self.modbus)
        #expect(gate.outcome == .pending)  // events channel hasn't answered yet

        _ = gate.acknowledge(Self.events)
        #expect(gate.outcome == .ready)
    }

    @Test("A delayed acknowledgement still reaches ready, in either order")
    func delayedAcknowledgementStillReachesReady() {
        // "Delayed" here means the two CCCD writes' acknowledgements can
        // arrive in either order — CoreBluetooth gives no ordering guarantee
        // across characteristics — and the gate must not care which.
        var gate = NotifySubscriptionGate(awaiting: [Self.modbus, Self.events])
        _ = gate.acknowledge(Self.events)
        #expect(gate.outcome == .pending)
        _ = gate.acknowledge(Self.modbus)
        #expect(gate.outcome == .ready)
    }

    @Test("An empty set of characteristics starts ready")
    func emptySetStartsReady() {
        let gate = NotifySubscriptionGate(awaiting: [])
        #expect(gate.outcome == .ready)
    }

    @Test("Re-acknowledging the same characteristic does not double-count")
    func duplicateAcknowledgementDoesNotDoubleCount() {
        var gate = NotifySubscriptionGate(awaiting: [Self.modbus, Self.events])
        _ = gate.acknowledge(Self.modbus)
        _ = gate.acknowledge(Self.modbus)
        #expect(gate.outcome == .pending)
        _ = gate.acknowledge(Self.events)
        #expect(gate.outcome == .ready)
    }

    // MARK: - Failure, named and latched

    @Test("A failed characteristic fails the gate and names which one")
    func failureNamesTheCharacteristic() {
        var gate = NotifySubscriptionGate(awaiting: [Self.modbus, Self.events])
        let outcome = gate.fail(Self.events, message: "CBATTError: request not supported")
        #expect(
            outcome
                == .failed(
                    characteristic: Self.events,
                    message: "CBATTError: request not supported"))
        #expect(gate.outcome == outcome)
    }

    @Test("A failure latches: a later acknowledgement cannot undo it")
    func failureLatchesAgainstLaterAcknowledgement() {
        var gate = NotifySubscriptionGate(awaiting: [Self.modbus, Self.events])
        _ = gate.fail(Self.events, message: "refused")
        _ = gate.acknowledge(Self.modbus)
        #expect(gate.outcome == .failed(characteristic: Self.events, message: "refused"))
    }

    @Test("The first failure wins over a second")
    func firstFailureWins() {
        var gate = NotifySubscriptionGate(awaiting: [Self.modbus, Self.events])
        _ = gate.fail(Self.modbus, message: "first")
        _ = gate.fail(Self.events, message: "second")
        #expect(gate.outcome == .failed(characteristic: Self.modbus, message: "first"))
    }

    // MARK: - Never delivered

    @Test("A characteristic that never acknowledges leaves the gate pending forever")
    func neverAcknowledgingStaysPending() {
        // The gate has no notion of time — nothing here ever moves it out of
        // `.pending` on its own. That absence is precisely the bug the ready-before-subscription fix
        // fixes: `CoreBluetoothCentral` pairs this gate with
        // `subscriptionTimeoutTask` so a peripheral that silently drops the
        // CCCD write surfaces as `LinkError.timedOut` instead of hanging
        // `connect()` forever.
        var gate = NotifySubscriptionGate(awaiting: [Self.modbus, Self.events])
        _ = gate.acknowledge(Self.modbus)
        #expect(gate.outcome == .pending)
        // events never acknowledges — no amount of re-inspection changes that.
        #expect(gate.outcome == .pending)
    }
}
