import CoreGeo
import Foundation

// MARK: - Parsed External BLE Sensor Packets (Pure Swift, Zero CoreBluetooth Coupling)

public struct ParsedHeartRatePacket: Hashable, Sendable {
    public var bpm: Int
    public var sensorContactDetected: Bool?
    public var rrIntervalsMs: [Double]
    /// Root mean square of successive RR-interval differences (HRV RMSSD) in milliseconds.
    public var hrvRMSSDms: Double?

    public init(
        bpm: Int,
        sensorContactDetected: Bool? = nil,
        rrIntervalsMs: [Double] = [],
        hrvRMSSDms: Double? = nil
    ) {
        self.bpm = bpm
        self.sensorContactDetected = sensorContactDetected
        self.rrIntervalsMs = rrIntervalsMs
        self.hrvRMSSDms = hrvRMSSDms
    }
}

public struct ParsedRaceBoxPacket: Hashable, Sendable {
    public var fix: GPSFix
    /// 3-axis acceleration in G (x = forward, y = right/lateral, z = up).
    public var gForce: Vector3D

    public init(fix: GPSFix, gForce: Vector3D) {
        self.fix = fix
        self.gForce = gForce
    }
}

public struct ParsedOBDIIData: Hashable, Sendable {
    public var rpm: Int?
    public var speedKmh: Int?
    public var engineLoadPercent: Double?
    public var throttlePercent: Double?
    public var coolantTempC: Int?
    public var oilTempC: Int?
    public var intakeTempC: Int?

    public init(
        rpm: Int? = nil,
        speedKmh: Int? = nil,
        engineLoadPercent: Double? = nil,
        throttlePercent: Double? = nil,
        coolantTempC: Int? = nil,
        oilTempC: Int? = nil,
        intakeTempC: Int? = nil
    ) {
        self.rpm = rpm
        self.speedKmh = speedKmh
        self.engineLoadPercent = engineLoadPercent
        self.throttlePercent = throttlePercent
        self.coolantTempC = coolantTempC
        self.oilTempC = oilTempC
        self.intakeTempC = intakeTempC
    }

    public var hasAnyValue: Bool {
        rpm != nil || speedKmh != nil || engineLoadPercent != nil ||
        throttlePercent != nil || coolantTempC != nil || oilTempC != nil || intakeTempC != nil
    }
}

public enum ExternalSensorParsers {
    /// Decodes a standard Bluetooth SIG Heart Rate Measurement characteristic (`0x2A37`).
    /// Compatible with Google Fitbit (Charge 6 / Air when HR broadcast enabled), Polar, Garmin, Wahoo, etc.
    public static func parseHeartRateMeasurement(_ data: Data) -> ParsedHeartRatePacket? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2 else { return nil }

        let flags = bytes[0]
        let is16Bit = (flags & 0x01) != 0
        let contactStatus = (flags & 0x06)
        let contactDetected: Bool? = switch contactStatus {
        case 0x04: false
        case 0x06: true
        default: nil
        }
        let hasEnergyExpended = (flags & 0x08) != 0
        let hasRRIntervals = (flags & 0x10) != 0

        var offset = 1
        let bpm: Int
        if is16Bit {
            guard bytes.count >= offset + 2 else { return nil }
            bpm = Int(UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8))
            offset += 2
        } else {
            bpm = Int(bytes[offset])
            offset += 1
        }
        guard bpm >= 25 && bpm <= 245 else { return nil }

        if hasEnergyExpended {
            guard bytes.count >= offset + 2 else { return nil }
            offset += 2
        }

        var rrIntervalsMs: [Double] = []
        if hasRRIntervals {
            while bytes.count >= offset + 2 {
                let raw = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                let ms = Double(raw) * (1000.0 / 1024.0)
                if ms >= 250.0 && ms <= 2500.0 {
                    rrIntervalsMs.append(ms)
                }
                offset += 2
            }
        }

        return ParsedHeartRatePacket(
            bpm: bpm,
            sensorContactDetected: contactDetected,
            rrIntervalsMs: rrIntervalsMs,
            hrvRMSSDms: computeRMSSD(rrIntervalsMs: rrIntervalsMs)
        )
    }

    /// Computes RMSSD heart-rate variability (ms) from consecutive RR-intervals.
    public static func computeRMSSD(rrIntervalsMs: [Double]) -> Double? {
        guard rrIntervalsMs.count >= 2 else { return nil }
        var sumSq = 0.0
        var count = 0
        for i in 1..<rrIntervalsMs.count {
            let diff = rrIntervalsMs[i] - rrIntervalsMs[i - 1]
            sumSq += diff * diff
            count += 1
        }
        guard count > 0 else { return nil }
        return sqrt(sumSq / Double(count))
    }

    /// Decodes an 88-byte RaceBox Mini / Mini S UBX live telemetry packet (`0xB5 0x62 0xFF 0x01`).
    public static func parseRaceBoxLivePacket(_ data: Data, timestamp: Date = Date()) -> ParsedRaceBoxPacket? {
        let b = [UInt8](data)
        guard b.count >= 86 else { return nil }
        guard b[0] == 0xB5, b[1] == 0x62, b[2] == 0xFF, b[3] == 0x01 else { return nil }

        let p = 6 // payload start offset
        let fixStatus = b[p + 20]
        guard fixStatus >= 2 else { return nil }

        let lonRaw = readInt32LE(b, at: p + 24)
        let latRaw = readInt32LE(b, at: p + 28)
        let altMM = readInt32LE(b, at: p + 32)
        let hAccMM = readUInt32LE(b, at: p + 40)
        let speedMMS = readInt32LE(b, at: p + 48)
        let headingRaw = readInt32LE(b, at: p + 52)
        let gXRaw = readInt16LE(b, at: p + 68)
        let gYRaw = readInt16LE(b, at: p + 70)
        let gZRaw = readInt16LE(b, at: p + 72)

        let lat = Double(latRaw) * 1e-7
        let lon = Double(lonRaw) * 1e-7
        guard lat >= -90.0 && lat <= 90.0 && lon >= -180.0 && lon <= 180.0 else { return nil }

        let altMeters = Double(altMM) / 1000.0
        let hAccMeters = max(0.5, Double(hAccMM) / 1000.0)
        let speedMPS = max(0.0, Double(speedMMS) / 1000.0)
        var headingDeg = Double(headingRaw) * 1e-5
        if headingDeg < 0.0 || headingDeg >= 360.0 {
            headingDeg = headingDeg.truncatingRemainder(dividingBy: 360.0)
            if headingDeg < 0.0 { headingDeg += 360.0 }
        }

        let fix = GPSFix(
            coordinate: GeoCoordinate(latitude: lat, longitude: lon, altitude: altMeters),
            horizontalAccuracyMeters: hAccMeters,
            speedMPS: speedMPS,
            speedAccuracyMPS: 0.15,
            courseDegrees: speedMPS >= 0.8 ? headingDeg : -1.0,
            courseAccuracyDegrees: 2.5,
            timestamp: timestamp,
            source: .externalBLE_UBX
        )
        let gForce = Vector3D(
            x: Double(gXRaw) / 1000.0,
            y: Double(gYRaw) / 1000.0,
            z: Double(gZRaw) / 1000.0
        )
        return ParsedRaceBoxPacket(fix: fix, gForce: gForce)
    }

    /// Parses an ELM327 / OBD-II ASCII Mode 01 response (supports single or concatenated frames like `41 0C 1A F8`).
    public static func parseOBDResponse(_ rawASCII: String) -> ParsedOBDIIData? {
        let upper = rawASCII.uppercased()
        if upper.contains("NO DATA")
            || upper.contains("UNABLE")
            || upper.contains("ERROR")
            || upper.contains("SEARCHING")
            || upper.contains("STOPPED")
            || upper.contains("?") {
            return nil
        }

        let hexOnly = upper.filter { ($0 >= "0" && $0 <= "9") || ($0 >= "A" && $0 <= "F") }
        let chars = Array(hexOnly)
        guard chars.count >= 6, chars.count % 2 == 0 else { return nil }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var idx = 0
        while idx + 1 < chars.count {
            let pair = String([chars[idx], chars[idx + 1]])
            guard let b = UInt8(pair, radix: 16) else { return nil }
            bytes.append(b)
            idx += 2
        }

        var result = ParsedOBDIIData()
        var i = 0
        while i + 2 < bytes.count {
            guard bytes[i] == 0x41 else {
                i += 1
                continue
            }
            let pid = bytes[i + 1]
            switch pid {
            case 0x0C: // Engine RPM (2 bytes)
                if i + 3 < bytes.count {
                    let rpm = (Int(bytes[i + 2]) * 256 + Int(bytes[i + 3])) / 4
                    if rpm >= 0 && rpm <= 16_000 {
                        result.rpm = rpm
                    }
                    i += 4
                } else {
                    i += 2
                }
            case 0x0D: // Vehicle Speed km/h (1 byte)
                let spd = Int(bytes[i + 2])
                if spd >= 0 && spd <= 360 {
                    result.speedKmh = spd
                }
                i += 3
            case 0x04: // Calculated engine load %
                result.engineLoadPercent = Double(bytes[i + 2]) * 100.0 / 255.0
                i += 3
            case 0x11: // Throttle position %
                result.throttlePercent = Double(bytes[i + 2]) * 100.0 / 255.0
                i += 3
            case 0x05: // Coolant temperature °C
                let temp = Int(bytes[i + 2]) - 40
                if temp >= -40 && temp <= 215 {
                    result.coolantTempC = temp
                }
                i += 3
            case 0x0F: // Intake air temperature °C
                let temp = Int(bytes[i + 2]) - 40
                if temp >= -40 && temp <= 215 {
                    result.intakeTempC = temp
                }
                i += 3
            case 0x5C: // Engine oil temperature °C
                let temp = Int(bytes[i + 2]) - 40
                if temp >= -40 && temp <= 215 {
                    result.oilTempC = temp
                }
                i += 3
            default:
                i += 2
            }
        }
        return result.hasAnyValue ? result : nil
    }

    // MARK: - Little-Endian Helpers

    private static func readInt16LE(_ b: [UInt8], at idx: Int) -> Int16 {
        let u = UInt16(b[idx]) | (UInt16(b[idx + 1]) << 8)
        return Int16(bitPattern: u)
    }

    private static func readUInt32LE(_ b: [UInt8], at idx: Int) -> UInt32 {
        UInt32(b[idx])
            | (UInt32(b[idx + 1]) << 8)
            | (UInt32(b[idx + 2]) << 16)
            | (UInt32(b[idx + 3]) << 24)
    }

    private static func readInt32LE(_ b: [UInt8], at idx: Int) -> Int32 {
        Int32(bitPattern: readUInt32LE(b, at: idx))
    }
}
