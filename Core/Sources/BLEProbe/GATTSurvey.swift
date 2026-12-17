import CoreBluetooth
import Foundation

/// Dump a peripheral's **entire** GATT tree — every service, every
/// characteristic, every property.
///
/// ### Why this is separate from `CoreBluetoothCentral`
///
/// That type discovers exactly one service and exactly the characteristics the
/// profile names. That is right for production — it is faster, and it fails
/// loudly when the device is not what the profile says. But it means the app
/// is *structurally incapable* of seeing anything it was not already told
/// about, which is a fine property for a shipping client and a useless one for
/// reconnaissance.
///
/// Twice in one day the Bookoo turned out richer than our model: `FF12`
/// notifies (we had it as write-only in effect), and it answers three commands
/// that are in neither our codec nor Bookoo's published protocol. Both were
/// found by watching traffic rather than by asking the device what it has.
/// This asks.
///
/// ### Read-only, deliberately
///
/// It discovers and reads; it never writes. Characteristic *values* are read
/// only where the characteristic advertises `read`, because a read of a
/// write-only characteristic is a protocol error rather than a discovery.
/// Nothing here can change the device's state — which matters on a scale whose
/// command space contains `calibrate`.
final class GATTSurvey: NSObject, @unchecked Sendable {

    /// Deliberately holds strings and a raw property mask rather than
    /// `CBUUID`/`CBCharacteristicProperties`: the result crosses out of the
    /// delegate's isolation to the caller, and CoreBluetooth's types are not
    /// `Sendable`. Flattening at the boundary is cheaper than fighting it, and
    /// everything downstream wants the string form anyway.
    struct Entry: Sendable {
        let service: String
        let characteristic: String
        let properties: CBCharacteristicProperties.RawValue
        /// Populated only for readable characteristics.
        var value: Data?
    }

    /// Delegate callbacks land here, and every mutable field above is touched
    /// only from it. A private serial queue rather than `.main`, matching
    /// `CoreBluetoothCentral` — driving CoreBluetooth from the main queue of a
    /// Swift-concurrency `@main` executable does not reliably get callbacks,
    /// which is why the first version of this produced no output at all and
    /// was killed by its own wrapper's timeout.
    private let queue = DispatchQueue(label: "com.exactextract.ble.gatt-survey")
    private let namePrefixes: [String]
    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var entries: [Entry] = []
    private var pendingServices = 0
    private var pendingReads = 0
    private var discoveredName: String?
    private var finished: ((Result<(name: String, entries: [Entry]), Error>) -> Void)?
    private var log: (String) -> Void

    enum SurveyError: Error, LocalizedError {
        case notFound
        case poweredOff

        var errorDescription: String? {
            switch self {
            case .notFound: "no matching peripheral found"
            case .poweredOff: "Bluetooth is off or unavailable"
            }
        }
    }

    init(namePrefixes: [String], log: @escaping (String) -> Void) {
        self.namePrefixes = namePrefixes
        self.log = log
        super.init()
    }

    func run(timeout: TimeInterval = 30) async throws -> (name: String, entries: [Entry]) {
        try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            finished = { result in
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }
            manager = CBCentralManager(delegate: self, queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finished?(.failure(SurveyError.notFound))
            }
        }
    }

    /// Everything found, formatted for a human reading a terminal.
    static func format(name: String, entries: [Entry]) -> String {
        var lines = ["GATT survey of \(name) — \(entries.count) characteristics"]
        var lastService: String?
        for entry in entries.sorted(by: {
            ($0.service, $0.characteristic) < ($1.service, $1.characteristic)
        }) {
            if entry.service != lastService {
                lines.append("  service \(entry.service)")
                lastService = entry.service
            }
            var flags: [String] = []
            let properties = CBCharacteristicProperties(rawValue: entry.properties)
            if properties.contains(.read) { flags.append("read") }
            if properties.contains(.write) { flags.append("write") }
            if properties.contains(.writeWithoutResponse) { flags.append("writeNoRsp") }
            if properties.contains(.notify) { flags.append("notify") }
            if properties.contains(.indicate) { flags.append("indicate") }

            var line = "    \(entry.characteristic)  [\(flags.joined(separator: ", "))]"
            if let value = entry.value, !value.isEmpty {
                let hex = value.map { String(format: "%02X", $0) }.joined(separator: " ")
                line += "  = \(hex)"
                // A readable characteristic whose bytes are printable is
                // almost always a string field — firmware revision, model
                // number, serial — and those are the ones worth having.
                if value.allSatisfy({ (0x20...0x7E).contains($0) || $0 == 0 }) {
                    let text = String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
                    if !text.isEmpty { line += "  \"\(text)\"" }
                }
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

extension GATTSurvey: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            central.scanForPeripherals(withServices: nil)
        case .poweredOff, .unauthorized, .unsupported:
            finished?(.failure(SurveyError.poweredOff))
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover found: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? found.name ?? ""
        guard namePrefixes.contains(where: { name.uppercased().hasPrefix($0.uppercased()) })
        else { return }

        central.stopScan()
        discoveredName = name
        peripheral = found
        found.delegate = self
        log("found \(name), connecting")
        central.connect(found)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("connected, discovering every service")
        // nil = everything. This is the whole point of the type.
        peripheral.discoverServices(nil)
    }

    func centralManager(
        _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
    ) {
        finished?(.failure(error ?? SurveyError.notFound))
    }
}

extension GATTSurvey: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services, !services.isEmpty else {
            finished?(.success((name: discoveredName ?? "?", entries: entries)))
            return
        }
        pendingServices = services.count
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        for characteristic in service.characteristics ?? [] {
            entries.append(
                Entry(
                    service: service.uuid.uuidString,
                    characteristic: characteristic.uuid.uuidString,
                    properties: characteristic.properties.rawValue,
                    value: nil))
            // Read only what advertises `read`. Reading a write-only
            // characteristic is an error, not a discovery, and on a device
            // with a `calibrate` command the rule is to touch nothing that was
            // not offered.
            if characteristic.properties.contains(.read) {
                pendingReads += 1
                peripheral.readValue(for: characteristic)
            }
        }
        pendingServices -= 1
        finishIfDone()
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let index = entries.firstIndex(where: {
            $0.characteristic == characteristic.uuid.uuidString
                && $0.service == characteristic.service?.uuid.uuidString
        }) {
            entries[index].value = characteristic.value
        }
        pendingReads -= 1
        finishIfDone()
    }

    private func finishIfDone() {
        guard pendingServices <= 0, pendingReads <= 0 else { return }
        finished?(.success((name: discoveredName ?? "?", entries: entries)))
    }
}
