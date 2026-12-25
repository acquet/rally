import CoreGeo
import Foundation

// MARK: - Official French Fixed Radars Open-Data Record

public struct OfficialRadarRecord: Codable, Hashable, Sendable {
    public let id: String
    public let typeCode: String
    public let typeLabel: String
    public let maxSpeedKmh: Int?
    public let latitude: Double
    public let longitude: Double

    public init(
        id: String,
        typeCode: String,
        typeLabel: String,
        maxSpeedKmh: Int?,
        latitude: Double,
        longitude: Double
    ) {
        self.id = id
        self.typeCode = typeCode
        self.typeLabel = typeLabel
        self.maxSpeedKmh = maxSpeedKmh
        self.latitude = latitude
        self.longitude = longitude
    }
}

// MARK: - Official French Ministry of Interior Radars Service (data.gouv.fr)

/// Downloads, parses, and caches locally for 7 days the official French fixed radars dataset
/// published by the Ministère de l'Intérieur on data.gouv.fr (Licence Ouverte 2.0).
public actor OfficialRadarsService {
    private let datasetAPIURL = URL(string: "https://www.data.gouv.fr/api/1/datasets/6712583387af110196942793/")!
    private let fallbackCSVURL = URL(string: "https://static.data.gouv.fr/resources/liste-des-radars-fixes-en-france/20251230-134204/jeu-de-donnees-liste-des-radars-fixes-en-france-12-2025.csv")!
    private let cacheTTLSeconds: TimeInterval = 7 * 86_400

    private let session: URLSession
    private let cacheFileURL: URL
    private var cachedRadars: [OfficialRadarRecord] = []
    private var loadedFromDisk = false
    private var lastRefreshAttempt: Date = .distantPast

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12.0
        cfg.timeoutIntervalForResource = 18.0
        self.session = URLSession(configuration: cfg)

        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheFileURL = base
            .appendingPathComponent("RallyCopilot", isDirectory: true)
            .appendingPathComponent("official_fr_radars_v1.json")
    }

    public func ensureLoaded() async -> [OfficialRadarRecord] {
        if !loadedFromDisk {
            loadedFromDisk = true
            if let disk = loadFromDisk() {
                cachedRadars = disk.records
                if Date().timeIntervalSince(disk.fetchedAt) < cacheTTLSeconds, !cachedRadars.isEmpty {
                    return cachedRadars
                }
            }
        }

        let now = Date()
        if !cachedRadars.isEmpty && now.timeIntervalSince(lastRefreshAttempt) < 3600 {
            return cachedRadars
        }
        if now.timeIntervalSince(lastRefreshAttempt) < 120 {
            return cachedRadars
        }
        lastRefreshAttempt = now

        let csvURL = await discoverLatestCSVURL() ?? fallbackCSVURL
        if let records = await fetchAndParseCSV(from: csvURL), !records.isEmpty {
            cachedRadars = records
            saveToDisk(records: records, fetchedAt: now)
        }
        return cachedRadars
    }

    public func radarsAlongRoute(
        samples: [RoadSample],
        origin: GeoCoordinate,
        maxLateralMeters: Double = 55.0
    ) async -> [SpeedCameraAlert] {
        guard !samples.isEmpty else { return [] }
        let all = await ensureLoaded()
        guard !all.isEmpty else { return [] }

        var minLat = Double.greatestFiniteMagnitude
        var maxLat = -Double.greatestFiniteMagnitude
        var minLon = Double.greatestFiniteMagnitude
        var maxLon = -Double.greatestFiniteMagnitude
        for s in samples {
            minLat = min(minLat, s.latitude)
            maxLat = max(maxLat, s.latitude)
            minLon = min(minLon, s.longitude)
            maxLon = max(maxLon, s.longitude)
        }
        let pad = 0.0025
        let latLo = minLat - pad
        let latHi = maxLat + pad
        let lonLo = minLon - pad
        let lonHi = maxLon + pad

        let inBBox = all.filter {
            $0.latitude >= latLo && $0.latitude <= latHi && $0.longitude >= lonLo && $0.longitude <= lonHi
        }
        guard !inBBox.isEmpty else { return [] }

        let proj = LocalENUProjection(origin: origin)
        var alerts: [SpeedCameraAlert] = []
        for rec in inBBox {
            let coord = GeoCoordinate(latitude: rec.latitude, longitude: rec.longitude)
            let enu = proj.toENU(coord)
            var bestDist = maxLateralMeters
            var bestS: Double?
            for sPt in samples {
                let d = hypot(enu.east - sPt.east, enu.north - sPt.north)
                if d < bestDist {
                    bestDist = d
                    bestS = sPt.s
                }
            }
            if let snappedS = bestS {
                let label = rec.maxSpeedKmh.map { "\(rec.typeLabel) • \($0) km/h" } ?? rec.typeLabel
                alerts.append(SpeedCameraAlert(
                    id: "fr-\(rec.id)",
                    coordinate: coord,
                    maxSpeedKmh: rec.maxSpeedKmh,
                    snappedRouteS: snappedS,
                    label: label,
                    radarTypeLabel: rec.typeLabel,
                    sourceName: "Officiel FR"
                ))
            }
        }
        return alerts.sorted { ($0.snappedRouteS ?? 0) < ($1.snappedRouteS ?? 0) }
    }

    public func radarsNear(_ coord: GeoCoordinate, radiusMeters: Double = 1200.0) async -> [SpeedCameraAlert] {
        let all = await ensureLoaded()
        guard !all.isEmpty else { return [] }

        let latPad = radiusMeters / 111_000.0 + 0.002
        let lonPad = radiusMeters / max(20_000.0, 111_000.0 * cos(coord.latitude * .pi / 180.0)) + 0.002
        var alerts: [SpeedCameraAlert] = []

        for rec in all {
            guard abs(rec.latitude - coord.latitude) <= latPad,
                  abs(rec.longitude - coord.longitude) <= lonPad else { continue }
            let target = GeoCoordinate(latitude: rec.latitude, longitude: rec.longitude)
            let d = GeoMath.haversineDistance(from: coord, to: target)
            if d <= radiusMeters {
                let label = rec.maxSpeedKmh.map { "\(rec.typeLabel) • \($0) km/h" } ?? rec.typeLabel
                alerts.append(SpeedCameraAlert(
                    id: "fr-\(rec.id)",
                    coordinate: target,
                    maxSpeedKmh: rec.maxSpeedKmh,
                    snappedRouteS: nil,
                    label: label,
                    radarTypeLabel: rec.typeLabel,
                    sourceName: "Officiel FR"
                ))
            }
        }
        return alerts
    }

    // MARK: - Networking & Parsing

    private struct DatasetMeta: Decodable {
        struct Resource: Decodable {
            let format: String?
            let url: String
            let title: String?
        }
        let resources: [Resource]
    }

    private func discoverLatestCSVURL() async -> URL? {
        var req = URLRequest(url: datasetAPIURL)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("RallyCopilot-iOS/0.9", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let meta = try? JSONDecoder().decode(DatasetMeta.self, from: data) else {
            return nil
        }
        let csv = meta.resources.first { ($0.format?.lowercased() == "csv") || $0.url.lowercased().hasSuffix(".csv") }
        return csv.flatMap { URL(string: $0.url) }
    }

    private func fetchAndParseCSV(from url: URL) async -> [OfficialRadarRecord]? {
        var req = URLRequest(url: url)
        req.setValue("RallyCopilot-iOS/0.9", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        guard let content else { return nil }

        let lines = content.split(whereSeparator: { $0.isNewline })
        guard lines.count > 1 else { return nil }

        var records: [OfficialRadarRecord] = []
        records.reserveCapacity(lines.count)
        for line in lines.dropFirst() {
            let cols = line.split(separator: ";", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard cols.count >= 6 else { continue }
            let id = cols[0]
            let typeCode = cols[1].uppercased()
            let vmaStr = cols[3].replacingOccurrences(of: "km/h", with: "").trimmingCharacters(in: .whitespaces)
            let latStr = cols[4].replacingOccurrences(of: ",", with: ".")
            let lonStr = cols[5].replacingOccurrences(of: ",", with: ".")
            guard let lat = Double(latStr), let lon = Double(lonStr),
                  lat >= 40.0 && lat <= 52.0 && lon >= -6.0 && lon <= 10.5 else { continue }
            let vma = Int(vmaStr).flatMap { ($0 >= 10 && $0 <= 150) ? $0 : nil }
            records.append(OfficialRadarRecord(
                id: id.isEmpty ? "\(lat)_\(lon)" : id,
                typeCode: typeCode,
                typeLabel: Self.mapTypeLabel(typeCode),
                maxSpeedKmh: vma,
                latitude: lat,
                longitude: lon
            ))
        }
        return records
    }

    private static func mapTypeLabel(_ code: String) -> String {
        switch code {
        case "ETD": return "Radar discriminant"
        case "ETF": return "Radar fixe"
        case "ETT": return "Radar tourelle"
        case "ETU": return "Radar urbain"
        case "ETVM": return "Radar tronçon"
        case "FR": return "Radar feu rouge"
        case "PN": return "Radar passage à niveau"
        case "EC", "ETA": return "Radar chantier"
        default: return "Radar fixe"
        }
    }

    // MARK: - Atomic Disk Cache

    private struct DiskCacheEnvelope: Codable {
        let fetchedAt: Date
        let records: [OfficialRadarRecord]
    }

    private func loadFromDisk() -> DiskCacheEnvelope? {
        guard let data = try? Data(contentsOf: cacheFileURL) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(DiskCacheEnvelope.self, from: data)
    }

    private func saveToDisk(records: [OfficialRadarRecord], fetchedAt: Date) {
        let dir = cacheFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(DiskCacheEnvelope(fetchedAt: fetchedAt, records: records)) {
            try? data.write(to: cacheFileURL, options: [.atomic])
        }
    }
}
