import CoreBluetooth
import Foundation
import Observation
import SensorFusion
import SwiftUI

// MARK: - BLE Wearable & External GPS Models

public enum BLESensorKind: String, Codable, Sendable {
    case fitbitOrHRM
    case externalGPS
    case obdII
    case unknown

    public var labelFR: String {
        switch self {
        case .fitbitOrHRM: return "Bracelet / Cardio BLE"
        case .externalGPS: return "GPS Externe 10–25 Hz"
        case .obdII: return "Boîtier OBD-II BLE"
        case .unknown: return "Capteur BLE"
        }
    }

    public var systemImage: String {
        switch self {
        case .fitbitOrHRM: return "heart.fill"
        case .externalGPS: return "antenna.radiowaves.left.and.right"
        case .obdII: return "gauge.with.dots.needle.67percent"
        case .unknown: return "dot.radiowaves.left.and.right"
        }
    }
}

public struct DiscoveredBLEDevice: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let name: String
    public let rssi: Int
    public let kind: BLESensorKind

    public init(id: UUID, name: String, rssi: Int, kind: BLESensorKind) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.kind = kind
    }
}

public enum BLEConnectionState: Equatable, Sendable {
    case disconnected
    case scanning
    case connecting(name: String)
    case connected(name: String, kind: BLESensorKind)
    case bluetoothUnavailable(reason: String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var displayLabel: String {
        switch self {
        case .disconnected: return "Déconnecté"
        case .scanning: return "Recherche en cours..."
        case .connecting(let name): return "Connexion à \(name)..."
        case .connected(let name, _): return "Connecté • \(name)"
        case .bluetoothUnavailable(let reason): return reason
        }
    }
}

public enum HeartRateZone: Int, Codable, Sendable, CaseIterable {
    case z1Recovery = 1
    case z2Endurance = 2
    case z3Tempo = 3
    case z4Threshold = 4
    case z5Peak = 5

    public var shortCode: String { "Z\(rawValue)" }

    public var labelFR: String {
        switch self {
        case .z1Recovery: return "Calme"
        case .z2Endurance: return "Modéré"
        case .z3Tempo: return "Rythme"
        case .z4Threshold: return "Intense"
        case .z5Peak: return "Max"
        }
    }

    public var color: Color {
        switch self {
        case .z1Recovery: return .gray
        case .z2Endurance: return .cyan
        case .z3Tempo: return .green
        case .z4Threshold: return .orange
        case .z5Peak: return .red
        }
    }

    public static func zone(for bpm: Int, maxBPM: Int) -> HeartRateZone {
        let ratio = Double(bpm) / Double(max(120, maxBPM))
        if ratio < 0.60 { return .z1Recovery }
        if ratio < 0.70 { return .z2Endurance }
        if ratio < 0.80 { return .z3Tempo }
        if ratio < 0.90 { return .z4Threshold }
        return .z5Peak
    }
}

// MARK: - Non-Isolated CoreBluetooth Pump (Swift 6 Safe)

private final class BLECentralPump: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    private static var hrServiceUUID: CBUUID { CBUUID(string: "180D") }
    private static var hrMeasurementUUID: CBUUID { CBUUID(string: "2A37") }
    private static var batteryServiceUUID: CBUUID { CBUUID(string: "180F") }
    private static var batteryLevelUUID: CBUUID { CBUUID(string: "2A19") }
    private static var locationNavServiceUUID: CBUUID { CBUUID(string: "1819") }
    private static var raceBoxServiceUUID: CBUUID { CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E") }
    private static var raceBoxTxUUID: CBUUID { CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E") }
    // Common BLE OBD-II ELM327 / Veepeak / Vgate / Carista / OBDLink services
    private static var obdServiceUUIDs: [CBUUID] {
        [
            CBUUID(string: "FFF0"),
            CBUUID(string: "FFE0"),
            CBUUID(string: "18F0"),
            CBUUID(string: "E7810A71-73AE-499D-8C15-FAA9AEF0C3F2"),
        ]
    }
    private static var obdKnownWriteUUIDs: Set<CBUUID> {
        [
            CBUUID(string: "FFF2"),
            CBUUID(string: "FFE1"),
            CBUUID(string: "2AF1"),
            CBUUID(string: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F"),
        ]
    }
    private static var obdKnownNotifyUUIDs: Set<CBUUID> {
        [
            CBUUID(string: "FFF1"),
            CBUUID(string: "FFE1"),
            CBUUID(string: "2AF0"),
            CBUUID(string: "BEF8D6C9-9C21-4C9E-B632-BD58C1009F9F"),
        ]
    }

    private let queue = DispatchQueue(label: "com.rallycopilot.ble", qos: .userInitiated)
    private var central: CBCentralManager?
    private var knownPeripherals: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var activeOBDPeripheral: CBPeripheral?
    private var obdWriteChar: CBCharacteristic?
    private var obdNotifyChar: CBCharacteristic?
    private var obdRxBuffer: String = ""
    private var obdPollTimer: DispatchSourceTimer?
    private var obdInitStep: Int = 0
    private var obdPollIndex: Int = 0
    private var pendingAutoConnectID: UUID?
    private var shouldStartScanWhenReady = false

    var onStateChange: (@Sendable (BLEConnectionState) -> Void)?
    var onOBDStateChange: (@Sendable (BLEConnectionState) -> Void)?
    var onDiscoverDevice: (@Sendable (DiscoveredBLEDevice) -> Void)?
    var onHeartRate: (@Sendable (ParsedHeartRatePacket) -> Void)?
    var onBattery: (@Sendable (Int) -> Void)?
    var onRaceBox: (@Sendable (ParsedRaceBoxPacket) -> Void)?
    var onOBDData: (@Sendable (ParsedOBDIIData) -> Void)?

    func ensureInitialized(autoConnectID: UUID?) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingAutoConnectID = autoConnectID
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: self.queue)
            }
        }
    }

    func startScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldStartScanWhenReady = true
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: self.queue)
                return
            }
            guard let central = self.central, central.state == .poweredOn else { return }
            self.shouldStartScanWhenReady = false
            self.onStateChange?(.scanning)
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        }
    }

    func stopScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldStartScanWhenReady = false
            self.central?.stopScan()
            if self.activePeripheral == nil {
                self.onStateChange?(.disconnected)
            }
        }
    }

    func connect(deviceID: UUID, kind: BLESensorKind = .fitbitOrHRM) {
        queue.async { [weak self] in
            guard let self, let central = self.central, central.state == .poweredOn else { return }
            central.stopScan()
            if let peripheral = self.knownPeripherals[deviceID] ?? central.retrievePeripherals(withIdentifiers: [deviceID]).first {
                peripheral.delegate = self
                let name = peripheral.name ?? kind.labelFR
                if kind == .obdII {
                    self.activeOBDPeripheral = peripheral
                    self.onOBDStateChange?(.connecting(name: name))
                } else {
                    self.activePeripheral = peripheral
                    self.onStateChange?(.connecting(name: name))
                }
                central.connect(peripheral, options: nil)
            }
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            if let p = self.activePeripheral {
                self.central?.cancelPeripheralConnection(p)
            }
            self.activePeripheral = nil
            self.onStateChange?(.disconnected)
        }
    }

    func disconnectOBD() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOBDPolling()
            if let p = self.activeOBDPeripheral {
                self.central?.cancelPeripheralConnection(p)
            }
            self.activeOBDPeripheral = nil
            self.obdWriteChar = nil
            self.obdNotifyChar = nil
            self.obdRxBuffer = ""
            self.onOBDStateChange?(.disconnected)
        }
    }

    private func startOBDPolling() {
        stopOBDPolling()
        obdInitStep = 0
        obdPollIndex = 0
        obdRxBuffer = ""
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.35, repeating: .milliseconds(260))
        timer.setEventHandler { [weak self] in
            self?.sendNextOBDCommand()
        }
        timer.resume()
        obdPollTimer = timer
    }

    private func stopOBDPolling() {
        obdPollTimer?.cancel()
        obdPollTimer = nil
    }

    private func sendNextOBDCommand() {
        guard let peripheral = activeOBDPeripheral, let writeChar = obdWriteChar else { return }
        let initCommands = ["ATZ\r", "ATE0\r", "ATL0\r", "ATS0\r", "ATSP0\r"]
        let cmd: String
        if obdInitStep < initCommands.count {
            cmd = initCommands[obdInitStep]
            obdInitStep += 1
        } else {
            let mod = obdPollIndex % 8
            obdPollIndex += 1
            switch mod {
            case 0, 2, 4, 6: cmd = "010D\r" // speed km/h
            case 1, 3, 5: cmd = "010C\r"    // RPM
            default: cmd = (obdPollIndex % 16 == 0) ? "0105\r" : "0111\r" // coolant or throttle
            }
        }
        guard let payload = cmd.data(using: .ascii) else { return }
        let writeType: CBCharacteristicWriteType = writeChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(payload, for: writeChar, type: writeType)
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if shouldStartScanWhenReady {
                shouldStartScanWhenReady = false
                onStateChange?(.scanning)
                central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            } else if let savedID = pendingAutoConnectID,
                      let p = central.retrievePeripherals(withIdentifiers: [savedID]).first {
                pendingAutoConnectID = nil
                knownPeripherals[savedID] = p
                activePeripheral = p
                p.delegate = self
                onStateChange?(.connecting(name: p.name ?? "Capteur BLE"))
                central.connect(p, options: nil)
            } else {
                onStateChange?(.disconnected)
            }
        case .unauthorized:
            onStateChange?(.bluetoothUnavailable(reason: "Bluetooth refusé dans Réglages iOS"))
        case .poweredOff:
            onStateChange?(.bluetoothUnavailable(reason: "Bluetooth désactivé"))
        case .unsupported:
            onStateChange?(.bluetoothUnavailable(reason: "Bluetooth LE indisponible"))
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let lower = localName.lowercased()
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []

        let isRaceBox = serviceUUIDs.contains(Self.raceBoxServiceUUID)
            || lower.contains("racebox") || lower.contains("gps") || lower.contains("ublox") || lower.contains("garmin glo")
        let isOBD = serviceUUIDs.contains(where: { Self.obdServiceUUIDs.contains($0) })
            || lower.contains("obd") || lower.contains("elm") || lower.contains("veepeak")
            || lower.contains("vgate") || lower.contains("icar") || lower.contains("carista")
            || lower.contains("obdlink") || lower.contains("konnwei") || lower.contains("bafx")
        let isHR = serviceUUIDs.contains(Self.hrServiceUUID)
            || serviceUUIDs.contains(Self.locationNavServiceUUID)
            || lower.contains("fitbit") || lower.contains("charge") || lower.contains("inspire")
            || lower.contains("air") || lower.contains("versa") || lower.contains("sense")
            || lower.contains("polar") || lower.contains("wahoo") || lower.contains("hr")

        guard isRaceBox || isOBD || isHR else { return }
        let kind: BLESensorKind = isOBD ? .obdII : (isRaceBox ? .externalGPS : .fitbitOrHRM)
        knownPeripherals[peripheral.identifier] = peripheral
        onDiscoverDevice?(DiscoveredBLEDevice(
            id: peripheral.identifier,
            name: localName.isEmpty ? kind.labelFR : localName,
            rssi: RSSI.intValue,
            kind: kind
        ))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? "Capteur BLE"
        if activeOBDPeripheral?.identifier == peripheral.identifier {
            onOBDStateChange?(.connected(name: name, kind: .obdII))
            peripheral.discoverServices(Self.obdServiceUUIDs)
            return
        }
        let lower = name.lowercased()
        let kind: BLESensorKind = (lower.contains("racebox") || lower.contains("gps")) ? .externalGPS : .fitbitOrHRM
        onStateChange?(.connected(name: name, kind: kind))
        peripheral.discoverServices([
            Self.hrServiceUUID,
            Self.batteryServiceUUID,
            Self.raceBoxServiceUUID,
        ])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if activeOBDPeripheral?.identifier == peripheral.identifier {
            stopOBDPolling()
            activeOBDPeripheral = nil
            obdWriteChar = nil
            obdNotifyChar = nil
            obdRxBuffer = ""
            onOBDStateChange?(.disconnected)
            return
        }
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        onStateChange?(.disconnected)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if activeOBDPeripheral?.identifier == peripheral.identifier {
            stopOBDPolling()
            activeOBDPeripheral = nil
            onOBDStateChange?(.disconnected)
            return
        }
        if activePeripheral?.identifier == peripheral.identifier {
            activePeripheral = nil
        }
        onStateChange?(.disconnected)
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        if activeOBDPeripheral?.identifier == peripheral.identifier {
            for svc in services where Self.obdServiceUUIDs.contains(svc.uuid) {
                peripheral.discoverCharacteristics(nil, for: svc)
            }
            return
        }
        for svc in services {
            if svc.uuid == Self.hrServiceUUID {
                peripheral.discoverCharacteristics([Self.hrMeasurementUUID], for: svc)
            } else if svc.uuid == Self.batteryServiceUUID {
                peripheral.discoverCharacteristics([Self.batteryLevelUUID], for: svc)
            } else if svc.uuid == Self.raceBoxServiceUUID {
                peripheral.discoverCharacteristics([Self.raceBoxTxUUID], for: svc)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        if activeOBDPeripheral?.identifier == peripheral.identifier {
            for ch in chars {
                let canNotify = ch.properties.contains(.notify) || ch.properties.contains(.indicate)
                let canWrite = ch.properties.contains(.write) || ch.properties.contains(.writeWithoutResponse)
                if obdNotifyChar == nil && (Self.obdKnownNotifyUUIDs.contains(ch.uuid) || canNotify) && canNotify {
                    obdNotifyChar = ch
                    peripheral.setNotifyValue(true, for: ch)
                }
                if obdWriteChar == nil && (Self.obdKnownWriteUUIDs.contains(ch.uuid) || canWrite) && canWrite {
                    obdWriteChar = ch
                }
            }
            if obdWriteChar != nil {
                startOBDPolling()
            }
            return
        }
        for ch in chars {
            if ch.uuid == Self.hrMeasurementUUID || ch.uuid == Self.raceBoxTxUUID {
                peripheral.setNotifyValue(true, for: ch)
            } else if ch.uuid == Self.batteryLevelUUID {
                peripheral.readValue(for: ch)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        if activeOBDPeripheral?.identifier == peripheral.identifier {
            if let chunk = String(data: data, encoding: .ascii) ?? String(data: data, encoding: .utf8) {
                obdRxBuffer.append(chunk)
                if obdRxBuffer.count > 1024 {
                    obdRxBuffer = String(obdRxBuffer.suffix(256))
                }
                if obdRxBuffer.contains(">") {
                    let frames = obdRxBuffer.split(separator: ">", omittingEmptySubsequences: true)
                    for frame in frames {
                        if let parsed = ExternalSensorParsers.parseOBDResponse(String(frame)) {
                            onOBDData?(parsed)
                        }
                    }
                    obdRxBuffer = ""
                }
            }
            return
        }
        if characteristic.uuid == Self.hrMeasurementUUID {
            if let parsed = ExternalSensorParsers.parseHeartRateMeasurement(data) {
                onHeartRate?(parsed)
            }
        } else if characteristic.uuid == Self.batteryLevelUUID, let first = data.first {
            onBattery?(Int(first))
        } else if characteristic.uuid == Self.raceBoxTxUUID {
            if let parsed = ExternalSensorParsers.parseRaceBoxLivePacket(data) {
                onRaceBox?(parsed)
            }
        }
    }
}

// MARK: - MainActor Wearable & External GPS Manager

@MainActor
@Observable
public final class WearableAndExternalSensorManager {
    private static let lastDeviceKey = "rally.ble.lastDeviceID"
    private static let maxBPMKey = "rally.ble.maxHeartRateBPM"

    private let pump = BLECentralPump()

    public var connectionState: BLEConnectionState = .disconnected
    public var obdConnectionState: BLEConnectionState = .disconnected
    public var discoveredDevices: [DiscoveredBLEDevice] = []
    public var latestBPM: Int?
    public var latestHRVms: Double?
    public var latestBatteryPercent: Int?
    public var latestSensorContact: Bool?
    public var latestExternalGForce: Vector3D?
    public var latestOBDRPM: Int?
    public var latestOBDSpeedKmh: Int?
    public var latestOBDThrottlePercent: Double?
    public var latestOBDCoolantTempC: Int?
    public var externalFixCount: Int = 0
    public var isDemoBiometricsEnabled: Bool = false
    public var isDemoOBDEnabled: Bool = false

    public var maxHeartRateBPM: Int = {
        let saved = UserDefaults.standard.integer(forKey: maxBPMKey)
        return (120...230).contains(saved) ? saved : 190
    }() {
        didSet {
            UserDefaults.standard.set(maxHeartRateBPM, forKey: Self.maxBPMKey)
        }
    }

    public var currentZone: HeartRateZone? {
        latestBPM.map { HeartRateZone.zone(for: $0, maxBPM: maxHeartRateBPM) }
    }

    public var onBiometricsUpdate: (@MainActor (Int, Double?) -> Void)?
    public var onExternalGPSFix: (@MainActor (GPSFix, Vector3D?) -> Void)?
    public var onOBDSpeedUpdate: (@MainActor (Double, Date) -> Void)?

    public init() {
        pump.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.connectionState = state
            }
        }
        pump.onOBDStateChange = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.obdConnectionState = state
            }
        }
        pump.onDiscoverDevice = { [weak self] device in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let idx = self.discoveredDevices.firstIndex(where: { $0.id == device.id }) {
                    self.discoveredDevices[idx] = device
                } else {
                    self.discoveredDevices.append(device)
                }
            }
        }
        pump.onHeartRate = { [weak self] pkt in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestBPM = pkt.bpm
                self.latestHRVms = pkt.hrvRMSSDms
                self.latestSensorContact = pkt.sensorContactDetected
                self.onBiometricsUpdate?(pkt.bpm, pkt.hrvRMSSDms)
            }
        }
        pump.onBattery = { [weak self] pct in
            Task { @MainActor [weak self] in
                self?.latestBatteryPercent = pct
            }
        }
        pump.onRaceBox = { [weak self] pkt in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestExternalGForce = pkt.gForce
                self.externalFixCount += 1
                self.onExternalGPSFix?(pkt.fix, pkt.gForce)
            }
        }
        pump.onOBDData = { [weak self] pkt in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let rpm = pkt.rpm { self.latestOBDRPM = rpm }
                if let spd = pkt.speedKmh {
                    self.latestOBDSpeedKmh = spd
                    self.onOBDSpeedUpdate?(Double(spd) / 3.6, Date())
                }
                if let thr = pkt.throttlePercent { self.latestOBDThrottlePercent = thr }
                if let tmp = pkt.coolantTempC { self.latestOBDCoolantTempC = tmp }
            }
        }
    }

    public func prepareIfPreviouslyPaired() {
        if let raw = UserDefaults.standard.string(forKey: Self.lastDeviceKey),
           let id = UUID(uuidString: raw) {
            pump.ensureInitialized(autoConnectID: id)
        }
    }

    public func startScanning() {
        discoveredDevices.removeAll()
        pump.startScan()
    }

    public func stopScanning() {
        pump.stopScan()
    }

    public func connect(to device: DiscoveredBLEDevice) {
        if device.kind != .obdII {
            UserDefaults.standard.set(device.id.uuidString, forKey: Self.lastDeviceKey)
        }
        pump.connect(deviceID: device.id, kind: device.kind)
    }

    public func disconnect() {
        UserDefaults.standard.removeObject(forKey: Self.lastDeviceKey)
        latestBPM = nil
        latestHRVms = nil
        latestBatteryPercent = nil
        latestSensorContact = nil
        latestExternalGForce = nil
        pump.disconnect()
    }

    public func disconnectOBD() {
        latestOBDRPM = nil
        latestOBDSpeedKmh = nil
        latestOBDThrottlePercent = nil
        latestOBDCoolantTempC = nil
        pump.disconnectOBD()
    }
}
