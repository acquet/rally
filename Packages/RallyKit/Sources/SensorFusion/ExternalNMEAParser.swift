import CoreGeo
import Foundation

/// NMEA 0183 sentence parser supporting 10–25 Hz external Bluetooth LE GPS receivers
/// (RaceBox Mini, u-blox, Dual XGPS, Garmin GLO) via `$GPRMC`/`$GNRMC` and `$GPGGA`/`$GNGGA`.
public struct NMEA0183Parser: Sendable {
    private var lastAltitudeMeters: Double?
    private var lastHDOP: Double = 1.5

    public init() {}

    /// Parses a single NMEA sentence line (validates `*XX` XOR checksum) and returns a `GPSFix`
    /// when a valid `$xxRMC` navigation fix is received.
    public mutating func parseLine(_ rawLine: String, receivedAt: Date = Date()) -> GPSFix? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("$"), verifyChecksum(line) else { return nil }

        let body: Substring
        if let starIdx = line.firstIndex(of: "*") {
            body = line[line.index(after: line.startIndex)..<starIdx]
        } else {
            body = line[line.index(after: line.startIndex)...]
        }
        let fields = body.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard let talkerSentence = fields.first, talkerSentence.count >= 5 else { return nil }
        let sentenceType = String(talkerSentence.suffix(3))

        switch sentenceType {
        case "GGA":
            // $GNGGA,time,lat,N,lon,E,fixQuality,numSats,hdop,alt,M,...
            if fields.count >= 10 {
                if let hdop = Double(fields[8]), hdop > 0.1 {
                    lastHDOP = hdop
                }
                if let alt = Double(fields[9]) {
                    lastAltitudeMeters = alt
                }
            }
            return nil

        case "RMC":
            // $GNRMC,time,status(A/V),lat,N,lon,E,speedKnots,courseDeg,date,...
            guard fields.count >= 9, fields[2] == "A" else { return nil }
            guard let lat = parseNMEACoordinate(fields[3], hemisphere: fields[4]),
                  let lon = parseNMEACoordinate(fields[5], hemisphere: fields[6]) else { return nil }

            let knots = Double(fields[7]) ?? 0.0
            let speedMPS = max(0.0, knots * 0.514444)
            let course = Double(fields[8]) ?? -1.0
            let horizAcc = max(1.0, lastHDOP * 2.2)

            return GPSFix(
                coordinate: GeoCoordinate(latitude: lat, longitude: lon, altitude: lastAltitudeMeters),
                horizontalAccuracyMeters: horizAcc,
                speedMPS: speedMPS,
                speedAccuracyMPS: 0.2,
                courseDegrees: course,
                courseAccuracyDegrees: speedMPS > 2.0 ? 2.5 : 15.0,
                timestamp: receivedAt,
                source: .externalBLE_NMEA
            )

        default:
            return nil
        }
    }

    /// Verifies NMEA XOR checksum between `$` and `*`.
    public func verifyChecksum(_ line: String) -> Bool {
        guard let dollarIdx = line.firstIndex(of: "$"),
              let starIdx = line.firstIndex(of: "*"),
              starIdx > dollarIdx else {
            return false
        }
        let payload = line[line.index(after: dollarIdx)..<starIdx]
        let checksumHex = line[line.index(after: starIdx)...]
        guard checksumHex.count >= 2,
              let expected = UInt8(checksumHex.prefix(2), radix: 16) else {
            return false
        }
        var computed: UInt8 = 0
        for byte in payload.utf8 {
            computed ^= byte
        }
        return computed == expected
    }

    private func parseNMEACoordinate(_ raw: String, hemisphere: String) -> Double? {
        guard let val = Double(raw), !raw.isEmpty else { return nil }
        let degrees = floor(val / 100.0)
        let minutes = val - degrees * 100.0
        var decimal = degrees + minutes / 60.0
        if hemisphere == "S" || hemisphere == "W" {
            decimal = -decimal
        }
        return decimal
    }
}
