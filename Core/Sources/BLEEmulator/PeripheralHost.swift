import CoreBluetooth
import ExactExtractCore
import ExactExtractEmulator
import ExactExtractTransport
import Foundation

/// Stands an ``EmulatedLita`` up as a real GATT peripheral.
///
/// Everything above ``PeripheralLink`` is already covered in process. This
/// covers what is below it: advertising, discovery, characteristic properties,
/// notification subscription, and the ATT MTU the central negotiates. Those are
/// exactly the layers the notify-subscription fix got wrong — a client subscribed to one notify
/// characteristic when the Lita has two, which would have written commands
/// successfully and received a reply never — and no in-process test can see
/// them, because in process there is no GATT table to get wrong.
///
/// ## Advertising
///
/// Local name only, no service UUID. That is not a shortcut: The scan-prefix and characteristic check found the
/// vendor app scans with `withNamePrefix` and an empty `withServices`, because
/// **the Lita does not advertise its 128-bit service**. Advertising ours would
/// let a client that filters by service UUID work here and fail on the machine,
/// which is the precise failure this executable exists to prevent.
///
/// The name is a `WDG_Data` prefix so ``BLEScanMatcher`` matches it. A real
/// machine advertises its MAC as its name (`bleMacIsName: true`); the suffix
/// here is not MAC-shaped, so a client that parses the name as a MAC will
/// notice — deliberately, since that parse is untested against hardware.
final class PeripheralHost: NSObject, CBPeripheralManagerDelegate, @unchecked Sendable {

    private let bench: EmulatorBench
    private let machine: EmulatedLita
    private let logger: EmulatorLog

    private var manager: CBPeripheralManager?
    /// Delegate callbacks are delivered here rather than on the main queue.
    ///
    /// Passing `nil` for the queue means the main one, and under Swift's async
    /// `main.swift` the main thread is owned by the concurrency executor — the
    /// first run of this advertised nothing and logged no Bluetooth state at all
    /// because `peripheralManagerDidUpdateState` was never delivered. A private
    /// serial queue removes the dependency on main-queue draining entirely;
    /// everything the callbacks touch is either lock-protected or only ever
    /// touched from this queue.
    private let callbackQueue = DispatchQueue(label: "com.lumnoco.ble-emulator.cb")
    private var commandCharacteristic: CBMutableCharacteristic?
    private var eventCharacteristic: CBMutableCharacteristic?

    private let lock = NSLock()
    /// Frames the ATT queue was too full to take, oldest first.
    private var pending: [(characteristic: CBMutableCharacteristic, bytes: [UInt8])] = []
    private var isServiceAdded = false
    private var subscriberCount = 0

    /// Advertised local name. Must keep a ``LitaScanTable/litaBearingPrefixes``
    /// prefix or the app will not look at it.
    static let advertisedName = "WDG_Data_EMU"

    init(scenario: Scenario, logger: EmulatorLog) {
        self.bench = EmulatorBench(scenario: scenario)
        self.machine = bench.machine
        self.logger = logger
        super.init()
    }

    /// Advertise, serve, and drive the scenario for `seconds`.
    func serve(seconds: Double) async {
        manager = CBPeripheralManager(delegate: self, queue: callbackQueue)
        // The emulator's own notification stream is the source of truth for what
        // goes out; this relays it onto ATT rather than duplicating the decision
        // of what to send, so the over-the-air path and the in-process path emit
        // the same bytes by construction.
        let relay = Task { [weak self] in
            guard let self else { return }
            for await frame in await machine.notifications() {
                self.send(frame)
            }
        }
        defer { relay.cancel() }

        try? await machine.connect()

        // Say out loud when the radio has not come up, because the usual reason
        // is invisible: macOS raises a one-time Bluetooth permission prompt for
        // this bundle id (`kTCCServiceBluetoothAlways`) and holds the manager at
        // `.unknown` until it is answered. Nothing else reports that — the
        // emulator simply advertises nothing, forever, and looks like it is
        // waiting for a central that never comes.
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, let manager = self.manager, manager.state != .poweredOn else {
                return
            }
            self.logger.write(
                """
                the radio is still \(manager.state.rawValue) (not powered on) after 4s.
                If this is the first run of this build, macOS is asking for Bluetooth
                permission — click Allow. Otherwise: System Settings → Privacy &
                Security → Bluetooth, and enable ble-emulator.
                """)
        }
        defer { watchdog.cancel() }

        logger.write("advertising as \(Self.advertisedName) — waiting for a central")
        await bench.run(seconds: seconds)
        logger.write("scenario finished after \(seconds)s")
    }

    // MARK: - Outbound

    private func send(_ frame: InboundFrame) {
        let target: CBMutableCharacteristic?
        if frame.source == BLEDeviceProfile.litaEventCharacteristicUUID {
            target = eventCharacteristic
        } else {
            target = commandCharacteristic
        }
        guard let target else { return }
        lock.lock()
        pending.append((target, frame.bytes))
        lock.unlock()
        flush()
    }

    /// Push as much of the backlog as ATT will take.
    ///
    /// `updateValue` returning false means the transmit queue is full; the
    /// remainder waits for `peripheralManagerIsReady`. Dropping instead would
    /// make the over-the-air emulator lossy in a way the in-process one is not,
    /// and every fault this thing injects is supposed to be deliberate.
    private func flush() {
        guard let manager else { return }
        while true {
            lock.lock()
            guard let next = pending.first else {
                lock.unlock()
                return
            }
            lock.unlock()
            let sent = manager.updateValue(
                Data(next.bytes), for: next.characteristic, onSubscribedCentrals: nil)
            guard sent else { return }
            lock.lock()
            if !pending.isEmpty { pending.removeFirst() }
            lock.unlock()
        }
    }

    // MARK: - CBPeripheralManagerDelegate

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            addServiceIfNeeded(peripheral)
        case .unauthorized:
            logger.write(
                "Bluetooth unauthorised — run through tools/ble-emulator.sh, not `swift run`")
        case .poweredOff:
            logger.write("Bluetooth is off")
        default:
            logger.write("Bluetooth state: \(peripheral.state.rawValue)")
        }
    }

    private func addServiceIfNeeded(_ peripheral: CBPeripheralManager) {
        guard !isServiceAdded else { return }
        isServiceAdded = true

        let profile = BLEDeviceProfile.lita
        // `…2B10` is full duplex: the client writes commands here and Modbus
        // replies notify back on the same characteristic. That is why the
        // profile's write and reply UUIDs are equal, and why this one
        // characteristic carries write, write-without-response and notify.
        let command = CBMutableCharacteristic(
            type: CBUUID(string: profile.writeCharacteristicUUID.value),
            properties: [.write, .writeWithoutResponse, .notify],
            value: nil,
            permissions: [.writeable])
        // `…2C10` pushes FF55 status frames at ~2 Hz with nobody asking. Notify
        // only — nothing is ever written here.
        let event = CBMutableCharacteristic(
            type: CBUUID(string: BLEDeviceProfile.litaEventCharacteristicUUID.value),
            properties: [.notify],
            value: nil,
            permissions: [])

        let service = CBMutableService(
            type: CBUUID(string: profile.serviceUUID.value), primary: true)
        service.characteristics = [command, event]
        commandCharacteristic = command
        eventCharacteristic = event
        peripheral.add(service)
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?
    ) {
        if let error {
            logger.write("could not publish the service: \(error.localizedDescription)")
            return
        }
        peripheral.startAdvertising([CBAdvertisementDataLocalNameKey: Self.advertisedName])
    }

    func peripheralManagerDidStartAdvertising(
        _ peripheral: CBPeripheralManager, error: Error?
    ) {
        if let error {
            logger.write("advertising failed: \(error.localizedDescription)")
        } else {
            logger.write("advertising started")
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager, central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        subscriberCount += 1
        logger.write(
            "central subscribed to \(characteristic.uuid) (ATT payload \(central.maximumUpdateValueLength))"
        )
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager, central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        subscriberCount = max(0, subscriberCount - 1)
        logger.write("central unsubscribed from \(characteristic.uuid)")
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]
    ) {
        for request in requests {
            guard let data = request.value else { continue }
            let bytes = [UInt8](data)
            logger.write("← \(bytes.map { String(format: "%02X", $0) }.joined())")
            Task { [machine] in
                try? await machine.write(bytes)
            }
        }
        if let first = requests.first {
            peripheral.respond(to: first, withResult: .success)
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flush()
    }
}
