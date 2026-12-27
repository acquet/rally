import CoreGeo
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

// MARK: - Recorded Drive Session Models (Strava-style Telemetry + Fitbit BPM)

public struct DriveSessionSample: Codable, Hashable, Sendable, Identifiable {
    public var id: Int
    public var timestampOffsetSeconds: Double
    public var distanceMeters: Double
    public var latitude: Double
    public var longitude: Double
    public var altitudeMeters: Double?
    public var speedKmh: Double
    public var lateralG: Double
    public var longitudinalG: Double
    public var combinedG: Double
    public var heartRateBPM: Int?
    public var rpm: Int?
    public var throttlePercent: Double?
    public var coolantTempC: Int?

    public init(
        id: Int,
        timestampOffsetSeconds: Double,
        distanceMeters: Double,
        latitude: Double,
        longitude: Double,
        altitudeMeters: Double? = nil,
        speedKmh: Double,
        lateralG: Double = 0.0,
        longitudinalG: Double = 0.0,
        combinedG: Double = 0.0,
        heartRateBPM: Int? = nil,
        rpm: Int? = nil,
        throttlePercent: Double? = nil,
        coolantTempC: Int? = nil
    ) {
        self.id = id
        self.timestampOffsetSeconds = timestampOffsetSeconds
        self.distanceMeters = distanceMeters
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeMeters = altitudeMeters
        self.speedKmh = speedKmh
        self.lateralG = lateralG
        self.longitudinalG = longitudinalG
        self.combinedG = combinedG
        self.heartRateBPM = heartRateBPM
        self.rpm = rpm
        self.throttlePercent = throttlePercent
        self.coolantTempC = coolantTempC
    }
}

public struct DriveSessionRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var startedAt: Date
    public var endedAt: Date
    public var durationSeconds: Double
    public var distanceMeters: Double
    public var averageSpeedKmh: Double
    public var maxSpeedKmh: Double
    public var maxLateralG: Double
    public var maxBrakingG: Double
    public var maxAccelG: Double
    public var maxCombinedG: Double
    public var elevationGainMeters: Int
    public var elevationLossMeters: Int
    public var averageBPM: Int?
    public var maxBPM: Int?
    public var minBPM: Int?
    public var averageRPM: Int?
    public var maxRPM: Int?
    public var cornersCount: Int
    public var sensorSourceLabel: String
    public var notes: String?
    public var isFavorite: Bool?
    public var drivingScore: Int?
    public var weatherLabel: String?
    public var detectedBumpsCount: Int?
    public var samples: [DriveSessionSample]

    public var effectiveDrivingScore: Int {
        if let saved = drivingScore { return min(100, max(10, saved)) }
        return Self.computeDrivingScore(samples: samples, maxLateralG: maxLateralG, maxBrakingG: maxBrakingG, averageSpeedKmh: averageSpeedKmh, maxSpeedKmh: maxSpeedKmh)
    }

    public var speedZonePercentages: (low: Double, medium: Double, fast: Double, attack: Double) {
        guard !samples.isEmpty else { return (1.0, 0.0, 0.0, 0.0) }
        var low = 0, med = 0, fast = 0, atk = 0
        for s in samples {
            if s.speedKmh < 50.0 { low += 1 }
            else if s.speedKmh < 80.0 { med += 1 }
            else if s.speedKmh < 110.0 { fast += 1 }
            else { atk += 1 }
        }
        let n = Double(samples.count)
        return (Double(low) / n, Double(med) / n, Double(fast) / n, Double(atk) / n)
    }

    public static func computeDrivingScore(
        samples: [DriveSessionSample],
        maxLateralG: Double,
        maxBrakingG: Double,
        averageSpeedKmh: Double,
        maxSpeedKmh: Double
    ) -> Int {
        guard samples.count >= 2 else { return 70 }
        // Smoothness score: reward consistent inputs & clean G buildup
        var jerkSum = 0.0
        for i in 1..<samples.count {
            jerkSum += abs(samples[i].longitudinalG - samples[i - 1].longitudinalG)
            jerkSum += abs(samples[i].lateralG - samples[i - 1].lateralG)
        }
        let avgJerk = jerkSum / Double(max(1, samples.count - 1))
        let smoothness = max(0.0, min(1.0, 1.0 - (avgJerk / 0.55)))
        let rhythm = maxSpeedKmh > 10.0 ? max(0.0, min(1.0, averageSpeedKmh / maxSpeedKmh)) : 0.5
        let gBalance = max(0.0, min(1.0, min(maxLateralG, 1.1) * 0.65 + min(maxBrakingG, 1.0) * 0.35))
        let raw = 58.0 + smoothness * 20.0 + rhythm * 12.0 + gBalance * 10.0
        return Int(max(45.0, min(99.0, raw)).rounded())
    }

    public init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date,
        endedAt: Date,
        durationSeconds: Double,
        distanceMeters: Double,
        averageSpeedKmh: Double,
        maxSpeedKmh: Double,
        maxLateralG: Double,
        maxBrakingG: Double,
        maxAccelG: Double,
        maxCombinedG: Double,
        elevationGainMeters: Int,
        elevationLossMeters: Int,
        averageBPM: Int?,
        maxBPM: Int?,
        minBPM: Int?,
        averageRPM: Int? = nil,
        maxRPM: Int? = nil,
        cornersCount: Int,
        sensorSourceLabel: String,
        notes: String? = nil,
        isFavorite: Bool? = nil,
        drivingScore: Int? = nil,
        weatherLabel: String? = nil,
        detectedBumpsCount: Int? = nil,
        samples: [DriveSessionSample]
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.distanceMeters = distanceMeters
        self.averageSpeedKmh = averageSpeedKmh
        self.maxSpeedKmh = maxSpeedKmh
        self.maxLateralG = maxLateralG
        self.maxBrakingG = maxBrakingG
        self.maxAccelG = maxAccelG
        self.maxCombinedG = maxCombinedG
        self.elevationGainMeters = elevationGainMeters
        self.elevationLossMeters = elevationLossMeters
        self.averageBPM = averageBPM
        self.maxBPM = maxBPM
        self.minBPM = minBPM
        self.averageRPM = averageRPM
        self.maxRPM = maxRPM
        self.cornersCount = cornersCount
        self.sensorSourceLabel = sensorSourceLabel
        self.notes = notes
        self.isFavorite = isFavorite
        self.drivingScore = drivingScore
        self.weatherLabel = weatherLabel
        self.detectedBumpsCount = detectedBumpsCount
        self.samples = samples
    }

    public static func build(
        title: String,
        startedAt: Date,
        endedAt: Date,
        cornersCount: Int,
        sensorSourceLabel: String,
        weatherLabel: String? = nil,
        detectedBumpsCount: Int? = nil,
        samples: [DriveSessionSample]
    ) -> DriveSessionRecord? {
        guard samples.count >= 2 else { return nil }
        let dist = samples.last?.distanceMeters ?? 0.0
        let sampleDuration = samples.last?.timestampOffsetSeconds ?? 0.0
        let duration = max(1.0, sampleDuration > 0.5 ? sampleDuration : endedAt.timeIntervalSince(startedAt))
        let maxSpeed = samples.map(\.speedKmh).max() ?? 0.0
        let movingSamples = samples.dropFirst().map(\.speedKmh)
        let sampleAvgSpeed = movingSamples.isEmpty ? 0.0 : (movingSamples.reduce(0.0, +) / Double(movingSamples.count))
        let rawDistAvg = dist > 1.0 ? (dist / duration) * 3.6 : sampleAvgSpeed
        // Guard against wall-clock vs simulation-multiplier skew (avg can never physically exceed max)
        let avgSpeed = min(maxSpeed, rawDistAvg > maxSpeed * 1.01 ? sampleAvgSpeed : rawDistAvg)
        let maxLatG = samples.map { abs($0.lateralG) }.max() ?? 0.0
        let maxBrakeG = samples.compactMap { $0.longitudinalG < 0 ? -$0.longitudinalG : nil }.max() ?? 0.0
        let maxAccelG = samples.compactMap { $0.longitudinalG > 0 ? $0.longitudinalG : nil }.max() ?? 0.0
        let maxCombG = samples.map(\.combinedG).max() ?? hypot(maxLatG, max(maxBrakeG, maxAccelG))

        var gain = 0.0
        var loss = 0.0
        var prevAlt: Double?
        for s in samples {
            if let a = s.altitudeMeters {
                if let p = prevAlt {
                    let delta = a - p
                    if delta > 0.5 { gain += delta }
                    else if delta < -0.5 { loss += -delta }
                }
                prevAlt = a
            }
        }

        let bpms = samples.compactMap(\.heartRateBPM)
        let avgBPM = bpms.isEmpty ? nil : Int((Double(bpms.reduce(0, +)) / Double(bpms.count)).rounded())
        let maxBPM = bpms.max()
        let minBPM = bpms.min()

        let rpms = samples.compactMap(\.rpm)
        let avgRPM = rpms.isEmpty ? nil : Int((Double(rpms.reduce(0, +)) / Double(rpms.count)).rounded())
        let maxRPM = rpms.max()

        let score = computeDrivingScore(
            samples: samples,
            maxLateralG: maxLatG,
            maxBrakingG: maxBrakeG,
            averageSpeedKmh: avgSpeed,
            maxSpeedKmh: maxSpeed
        )

        return DriveSessionRecord(
            title: title,
            startedAt: startedAt,
            endedAt: endedAt,
            durationSeconds: duration,
            distanceMeters: dist,
            averageSpeedKmh: avgSpeed,
            maxSpeedKmh: maxSpeed,
            maxLateralG: maxLatG,
            maxBrakingG: maxBrakeG,
            maxAccelG: maxAccelG,
            maxCombinedG: maxCombG,
            elevationGainMeters: Int(gain.rounded()),
            elevationLossMeters: Int(loss.rounded()),
            averageBPM: avgBPM,
            maxBPM: maxBPM,
            minBPM: minBPM,
            averageRPM: avgRPM,
            maxRPM: maxRPM,
            cornersCount: cornersCount,
            sensorSourceLabel: sensorSourceLabel,
            drivingScore: score,
            weatherLabel: weatherLabel,
            detectedBumpsCount: detectedBumpsCount,
            samples: samples
        )
    }
}

public struct SessionsLifetimeSummary: Sendable {
    public let totalSessions: Int
    public let totalDistanceKm: Double
    public let totalDurationSeconds: Double
    public let totalElevationGainM: Int
    public let bestMaxSpeedKmh: Double
    public let bestCombinedG: Double
    public let averageDrivingScore: Int
    public let favoriteCount: Int
    public let peakBPM: Int?
}

public struct ShareableSessionDocument: Transferable, Sendable {
    public let data: Data
    public let suggestedFilename: String

    public init(data: Data, suggestedFilename: String) {
        self.data = data
        self.suggestedFilename = suggestedFilename
    }

    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .xml) { doc in
            doc.data
        }
        .suggestedFileName { doc in
            doc.suggestedFilename
        }
    }
}

// MARK: - Atomic JSON Store + GPX / Fitbit TCX Import-Export

public final class SessionsStore: @unchecked Sendable {
    private let directoryURL: URL
    private let ioQueue = DispatchQueue(label: "com.rallycopilot.sessions.io", qos: .utility)
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directoryURL = base
            .appendingPathComponent("RallyCopilot", isDirectory: true)
            .appendingPathComponent("Sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    public func loadAll() -> [DriveSessionRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var list: [DriveSessionRecord] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let session = try? decoder.decode(DriveSessionRecord.self, from: data) {
                list.append(session)
            }
        }
        return list.sorted { $0.startedAt > $1.startedAt }
    }

    public func save(_ session: DriveSessionRecord) {
        let dir = directoryURL
        let fileURL = dir.appendingPathComponent("\(session.id.uuidString).json")
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(session) else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: [.atomic])
        }
    }

    public func delete(id: UUID) {
        let fileURL = directoryURL.appendingPathComponent("\(id.uuidString).json")
        ioQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    public func exportGPXDocument(for session: DriveSessionRecord) -> ShareableSessionDocument {
        let iso = ISO8601DateFormatter()
        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="RallyCopilot iOS" xmlns="http://www.topografix.com/GPX/1/1" xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">"#,
            "  <trk>",
            "    <name>\(session.title)</name>",
            "    <trkseg>",
        ]
        for s in session.samples {
            let ts = iso.string(from: session.startedAt.addingTimeInterval(s.timestampOffsetSeconds))
            let ele = s.altitudeMeters.map { String(format: "<ele>%.1f</ele>", $0) } ?? ""
            let hrExt = s.heartRateBPM.map { "<extensions><gpxtpx:TrackPointExtension><gpxtpx:hr>\($0)</gpxtpx:hr></gpxtpx:TrackPointExtension></extensions>" } ?? ""
            lines.append(String(
                format: "      <trkpt lat=\"%.7f\" lon=\"%.7f\">%@<time>%@</time>%@</trkpt>",
                s.latitude, s.longitude, ele, ts, hrExt
            ))
        }
        lines.append("    </trkseg>")
        lines.append("  </trk>")
        lines.append("</gpx>")
        let safeName = session.title
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        return ShareableSessionDocument(data: data, suggestedFilename: "\(safeName.isEmpty ? "session" : safeName).gpx")
    }

    // MARK: - Import GPX / Fitbit TCX & Merge Heart Rate

    public static func parseImportedTrackOrFitbitTCX(data: Data, defaultTitle: String) -> DriveSessionRecord? {
        guard let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()

        func parseDate(_ str: String?) -> Date? {
            guard let s = str?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            return iso.date(from: s) ?? isoPlain.date(from: s)
        }

        var rawPts: [(date: Date?, lat: Double, lon: Double, alt: Double?, hr: Int?)] = []

        if xml.contains("<Trackpoint>") {
            // Fitbit / Garmin TCX
            var range = xml.startIndex..<xml.endIndex
            while let start = xml.range(of: "<Trackpoint>", range: range),
                  let end = xml.range(of: "</Trackpoint>", range: start.upperBound..<xml.endIndex) {
                let block = xml[start.upperBound..<end.lowerBound]
                range = end.upperBound..<xml.endIndex
                guard let latStr = extractTag("LatitudeDegrees", in: block),
                      let lonStr = extractTag("LongitudeDegrees", in: block),
                      let lat = Double(latStr), let lon = Double(lonStr) else { continue }
                let alt = extractTag("AltitudeMeters", in: block).flatMap(Double.init)
                let hrBlock = extractTag("HeartRateBpm", in: block)
                let hr = hrBlock.flatMap { extractTag("Value", in: $0) }.flatMap(Int.init)
                let dt = parseDate(extractTag("Time", in: block))
                rawPts.append((dt, lat, lon, alt, hr))
            }
        } else if let track = try? GPXParser.parse(xml: xml) {
            // Extract optional <hr> or <gpxtpx:hr> alongside GPXParser coordinates
            let hrValues = extractAllHRValues(fromGPX: xml)
            for (idx, pt) in track.points.enumerated() {
                let hr = idx < hrValues.count ? hrValues[idx] : nil
                rawPts.append((nil, pt.coordinate.latitude, pt.coordinate.longitude, pt.coordinate.altitude, hr))
            }
        }

        guard rawPts.count >= 2 else { return nil }
        let startDate = rawPts.first?.date ?? Date()
        var samples: [DriveSessionSample] = []
        var cumDist = 0.0
        for i in 0..<rawPts.count {
            let p = rawPts[i]
            let prev = i > 0 ? rawPts[i - 1] : p
            let stepD = i > 0 ? GeoMath.haversineDistance(
                from: GeoCoordinate(latitude: prev.lat, longitude: prev.lon),
                to: GeoCoordinate(latitude: p.lat, longitude: p.lon)
            ) : 0.0
            cumDist += stepD
            let tOff: Double
            if let d = p.date {
                tOff = max(0.0, d.timeIntervalSince(startDate))
            } else {
                tOff = Double(i) * 1.0
            }
            let dt = i > 0 ? max(0.2, tOff - (samples.last?.timestampOffsetSeconds ?? 0.0)) : 1.0
            let speedKmh = i > 0 ? min(260.0, (stepD / dt) * 3.6) : 0.0
            samples.append(DriveSessionSample(
                id: i,
                timestampOffsetSeconds: tOff,
                distanceMeters: cumDist,
                latitude: p.lat,
                longitude: p.lon,
                altitudeMeters: p.alt,
                speedKmh: speedKmh,
                heartRateBPM: p.hr
            ))
        }
        let endDate = startDate.addingTimeInterval(samples.last?.timestampOffsetSeconds ?? Double(rawPts.count))
        let hasHR = samples.contains { $0.heartRateBPM != nil }
        return DriveSessionRecord.build(
            title: defaultTitle,
            startedAt: startDate,
            endedAt: endDate,
            cornersCount: 0,
            sensorSourceLabel: hasHR ? "Import + Cardio" : "Import GPX",
            samples: samples
        )
    }

    /// Merges Fitbit TCX/GPX heart-rate BPM samples onto an existing session by normalized timeline progress.
    public static func mergeFitbitBPM(from data: Data, into session: DriveSessionRecord) -> DriveSessionRecord? {
        guard let imported = parseImportedTrackOrFitbitTCX(data: data, defaultTitle: "Fitbit") else { return nil }
        let hrSeries = imported.samples.compactMap { s -> (frac: Double, bpm: Int)? in
            guard let bpm = s.heartRateBPM else { return nil }
            let total = max(1.0, imported.durationSeconds)
            return (s.timestampOffsetSeconds / total, bpm)
        }
        guard !hrSeries.isEmpty else { return nil }

        var updated = session
        let total = max(1.0, session.durationSeconds)
        for i in 0..<updated.samples.count {
            let frac = updated.samples[i].timestampOffsetSeconds / total
            if let nearest = hrSeries.min(by: { abs($0.frac - frac) < abs($1.frac - frac) }) {
                updated.samples[i].heartRateBPM = nearest.bpm
            }
        }
        let rebuilt = DriveSessionRecord.build(
            title: updated.title,
            startedAt: updated.startedAt,
            endedAt: updated.endedAt,
            cornersCount: updated.cornersCount,
            sensorSourceLabel: "Fitbit importé",
            samples: updated.samples
        )
        var out = rebuilt ?? updated
        out.id = session.id
        return out
    }

    private static func extractTag<S: StringProtocol>(_ tag: String, in text: S) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let s = text.range(of: open),
              let e = text.range(of: close, range: s.upperBound..<text.endIndex) else {
            return nil
        }
        return String(text[s.upperBound..<e.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractAllHRValues(fromGPX xml: String) -> [Int?] {
        var result: [Int?] = []
        var range = xml.startIndex..<xml.endIndex
        while let open = xml.range(of: "<trkpt", range: range),
              let endTag = xml.range(of: "</trkpt>", range: open.upperBound..<xml.endIndex) {
            let block = xml[open.upperBound..<endTag.lowerBound]
            range = endTag.upperBound..<xml.endIndex
            let hr = extractTag("gpxtpx:hr", in: block) ?? extractTag("hr", in: block)
            result.append(hr.flatMap(Int.init))
        }
        return result
    }
}
