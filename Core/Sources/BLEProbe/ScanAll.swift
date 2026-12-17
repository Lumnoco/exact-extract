import CoreBluetooth
import Foundation

/// List **every** advertising peripheral in range, without connecting to any.
///
/// ### Why this exists
///
/// `CoreBluetoothCentral` and ``GATTSurvey`` both scan for a *name prefix* the
/// profile supplies. That is correct once you know what you are looking for,
/// and useless before then: the Milo grinder has only ever been observed as
/// relayed `FF55` accessory frames inside the machine's stream (the hardware capture sessions
/// Runs 11–16), so there is no Milo profile and therefore no prefix to scan
/// for. You cannot write the profile until you have seen the name.
///
/// It also answers a question nothing else can. `ShotRecorder` records that a
/// Bookoo bound to the Lita as an accessory **does not advertise**. If the Milo
/// behaves the same way, the grinder is invisible while linked and appears only
/// once the link is broken — and a scan before and after is the whole
/// experiment.
///
/// ⚠️ **CoreBluetooth never exposes a peripheral's MAC** — you get an opaque
/// per-host UUID. That is precisely why the vendor puts the MAC in the
/// advertised name, and why one scan is the only way we ever learn it.
///
/// ### Read-only by construction, not by discipline
///
/// This type holds no `connect` call and no `CBPeripheral` write path. It
/// scans, it reports, it stops. It cannot change a device's state even if
/// called wrongly — which matters when the next device we point it at is a
/// grinder whose command space plausibly contains a burr-zero calibration.
final class ScanAll: NSObject, @unchecked Sendable {

    struct Sighting: Sendable {
        let identifier: String
        var name: String?
        /// `CBAdvertisementDataLocalNameKey`, which can differ from
        /// `peripheral.name` — the latter is cached by the OS from a previous
        /// connection and may be stale, the former is what is on the air now.
        var localName: String?
        var rssi: Int
        var services: [String]
        var connectable: Bool?
        /// The manufacturer payload as hex, not just its length. A company ID
        /// plus payload is free identification, and the first version of this
        /// type recorded only the byte count — which identifies nothing.
        var manufacturerData: String?
        /// `CBAdvertisementDataServiceDataKey`: per-service payloads. Some
        /// devices put version or state here and never expose it over GATT.
        var serviceData: [String: String]
        var txPower: Int?
        var overflowServices: [String]
        var solicitedServices: [String]
        var sightings: Int
    }

    private let duration: Duration
    private let log: @Sendable (String) -> Void
    private var central: CBCentralManager?
    private var found: [String: Sighting] = [:]
    private var continuation: CheckedContinuation<[Sighting], Error>?
    private let lock = NSLock()

    init(duration: Duration, log: @escaping @Sendable (String) -> Void) {
        self.duration = duration
        self.log = log
        super.init()
    }

    enum Failure: Error, LocalizedError {
        case bluetoothUnavailable(String)
        var errorDescription: String? {
            switch self {
            case .bluetoothUnavailable(let state): "Bluetooth unavailable: \(state)"
            }
        }
    }

    func run() async throws -> [Sighting] {
        let queue = DispatchQueue(label: "ble-probe.scan-all")
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            central = CBCentralManager(delegate: self, queue: queue)
        }
    }

    private func finish(_ result: Result<[Sighting], Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        guard let c else { return }
        central?.stopScan()
        c.resume(with: result)
    }

    static func format(_ sightings: [Sighting]) -> String {
        guard !sightings.isEmpty else {
            return "\nno advertising peripherals seen.\n"
                + "⚠️ A null here is only evidence about this moment and this room — a bound\n"
                + "   accessory does not advertise, and a sleeping one does not either."
        }
        var out = "\n\(sightings.count) advertising peripheral(s), strongest first:\n"
        // Unknown-RSSI rows sort last rather than first.
        for s in sightings.sorted(by: {
            ($0.rssi == 127 ? -999 : $0.rssi) > ($1.rssi == 127 ? -999 : $1.rssi)
        }) {
            let name = s.localName ?? s.name ?? "(no name)"
            out += "\n  \(name)\n"
            let rssi = s.rssi == 127 ? "n/a" : "\(s.rssi) dBm"
            out += "    id \(s.identifier)   rssi \(rssi)   seen \(s.sightings)x\n"
            if let n = s.name, let l = s.localName, n != l {
                out += "    ⚠️ cached name \"\(n)\" differs from advertised \"\(l)\"\n"
            }
            if !s.services.isEmpty {
                out += "    services  \(s.services.joined(separator: ", "))\n"
            }
            if let c = s.connectable { out += "    connectable \(c)\n" }
            if let m = s.manufacturerData { out += "    mfr data  \(m)\n" }
            for (uuid, hex) in s.serviceData.sorted(by: { $0.key < $1.key }) {
                out += "    svc data  \(uuid): \(hex)\n"
            }
            if let t = s.txPower { out += "    tx power  \(t) dBm\n" }
            if !s.overflowServices.isEmpty {
                out += "    overflow  \(s.overflowServices.joined(separator: ", "))\n"
            }
            if !s.solicitedServices.isEmpty {
                out += "    solicited \(s.solicitedServices.joined(separator: ", "))\n"
            }
        }
        return out
    }
}

extension ScanAll: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            if central.state != .unknown && central.state != .resetting {
                finish(.failure(Failure.bluetoothUnavailable("\(central.state.rawValue)")))
            }
            return
        }
        log("scanning for ALL advertisers — no connect, no writes")
        // `withServices: nil` is what makes this a survey rather than a lookup.
        // AllowDuplicates keeps the sighting count meaningful: one hit is a
        // device that blinked, twenty is a device that is really there.
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        let deadline = duration
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(Int(deadline.components.seconds))) {
            [weak self] in
            guard let self else { return }
            self.lock.lock()
            let all = Array(self.found.values)
            self.lock.unlock()
            self.finish(.success(all))
        }
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        let id = peripheral.identifier.uuidString
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?
            .map(\.uuidString) ?? []
        let local = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?
            .boolValue
        let mfr = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
            .map { $0.map { b in String(format: "%02X", b) }.joined(separator: " ") }
        var svcData: [String: String] = [:]
        if let raw = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            for (uuid, data) in raw {
                svcData[uuid.uuidString] = data.map { String(format: "%02X", $0) }
                    .joined(separator: " ")
            }
        }
        let tx = (advertisementData[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue
        let overflow = (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey]
            as? [CBUUID])?.map(\.uuidString) ?? []
        let solicited = (advertisementData[CBAdvertisementDataSolicitedServiceUUIDsKey]
            as? [CBUUID])?.map(\.uuidString) ?? []

        lock.lock()
        defer { lock.unlock() }
        if var existing = found[id] {
            existing.sightings += 1
            // 127 is CoreBluetooth's "RSSI unavailable" sentinel, not a
            // screaming-loud device. Taking max() over it silently pins every
            // row to 127 and destroys the ordering, which is the one thing the
            // summary is for.
            if RSSI.intValue != 127 {
                existing.rssi = existing.rssi == 127 ? RSSI.intValue
                    : max(existing.rssi, RSSI.intValue)
            }
            if existing.localName == nil { existing.localName = local }
            if existing.name == nil { existing.name = peripheral.name }
            if existing.services.isEmpty { existing.services = services }
            if existing.connectable == nil { existing.connectable = connectable }
            if existing.manufacturerData == nil { existing.manufacturerData = mfr }
            if existing.serviceData.isEmpty { existing.serviceData = svcData }
            if existing.txPower == nil { existing.txPower = tx }
            if existing.overflowServices.isEmpty { existing.overflowServices = overflow }
            if existing.solicitedServices.isEmpty { existing.solicitedServices = solicited }
            found[id] = existing
        } else {
            found[id] = Sighting(
                identifier: id, name: peripheral.name, localName: local,
                rssi: RSSI.intValue, services: services, connectable: connectable,
                manufacturerData: mfr, serviceData: svcData, txPower: tx,
                overflowServices: overflow, solicitedServices: solicited, sightings: 1)
            let shown = local ?? peripheral.name ?? "(no name)"
            log("discovered \(shown)  rssi \(RSSI.intValue)")
        }
    }
}
