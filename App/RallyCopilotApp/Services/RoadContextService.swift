import CoreGeo
import CoreLocation
import Foundation
import MapKit

// MARK: - Road Context Models (Speed Limits, Radars & Live Traffic)

public struct SpeedCameraAlert: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let coordinate: GeoCoordinate
    public let maxSpeedKmh: Int?
    public let snappedRouteS: Double?
    public let label: String
    public let radarTypeLabel: String
    public let sourceName: String

    public init(
        id: String,
        coordinate: GeoCoordinate,
        maxSpeedKmh: Int? = nil,
        snappedRouteS: Double? = nil,
        label: String = "Zone radar",
        radarTypeLabel: String = "Zone radar",
        sourceName: String = "OSM"
    ) {
        self.id = id
        self.coordinate = coordinate
        self.maxSpeedKmh = maxSpeedKmh
        self.snappedRouteS = snappedRouteS
        self.label = label
        self.radarTypeLabel = radarTypeLabel
        self.sourceName = sourceName
    }

    private enum CodingKeys: String, CodingKey {
        case id, coordinate, maxSpeedKmh, snappedRouteS, label, radarTypeLabel, sourceName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        coordinate = try c.decode(GeoCoordinate.self, forKey: .coordinate)
        maxSpeedKmh = try c.decodeIfPresent(Int.self, forKey: .maxSpeedKmh)
        snappedRouteS = try c.decodeIfPresent(Double.self, forKey: .snappedRouteS)
        label = try c.decode(String.self, forKey: .label)
        radarTypeLabel = try c.decodeIfPresent(String.self, forKey: .radarTypeLabel) ?? "Zone radar"
        sourceName = try c.decodeIfPresent(String.self, forKey: .sourceName) ?? "OSM"
    }
}

public enum TrafficStatus: Equatable, Sendable {
    case unknown
    case fluid
    case moderate(delayMinutes: Int)
    case heavy(delayMinutes: Int)

    public var shortLabel: String? {
        switch self {
        case .unknown: return nil
        case .fluid: return "Trafic fluide"
        case .moderate(let delay): return "+\(delay) min"
        case .heavy(let delay): return "+\(delay) min"
        }
    }
}

public struct RouteRoadContext: Sendable {
    public let sampleSpeedLimitsKmh: [Int?]
    public let speedCameras: [SpeedCameraAlert]

    public init(sampleSpeedLimitsKmh: [Int?], speedCameras: [SpeedCameraAlert]) {
        self.sampleSpeedLimitsKmh = sampleSpeedLimitsKmh
        self.speedCameras = speedCameras
    }
}

public struct NearbyRoadContext: Sendable {
    public let speedLimitKmh: Int?
    public let nearbyCameras: [SpeedCameraAlert]

    public init(speedLimitKmh: Int?, nearbyCameras: [SpeedCameraAlert]) {
        self.speedLimitKmh = speedLimitKmh
        self.nearbyCameras = nearbyCameras
    }
}

public struct LiveWeatherBadgeData: Codable, Equatable, Sendable {
    public let temperatureC: Double
    public let humidityPercent: Int
    public let currentRainMM: Double
    public let recentRain6hMM: Double
    public let weatherCode: Int
    public let observedAt: Date

    public init(
        temperatureC: Double,
        humidityPercent: Int,
        currentRainMM: Double,
        recentRain6hMM: Double,
        weatherCode: Int,
        observedAt: Date = Date()
    ) {
        self.temperatureC = temperatureC
        self.humidityPercent = humidityPercent
        self.currentRainMM = currentRainMM
        self.recentRain6hMM = recentRain6hMM
        self.weatherCode = weatherCode
        self.observedAt = observedAt
    }

    public var isRainingNow: Bool {
        currentRainMM >= 0.1 || (51...67).contains(weatherCode) || (80...82).contains(weatherCode) || (95...99).contains(weatherCode)
    }

    public var hadRecentRain: Bool {
        isRainingNow || recentRain6hMM >= 0.2
    }

    public var rainShortLabel: String? {
        if isRainingNow {
            return "Pluie"
        }
        if recentRain6hMM >= 0.2 {
            return String(format: "Pluie %.1fmm", recentRain6hMM)
        }
        return nil
    }

    public var sfSymbolName: String {
        switch weatherCode {
        case 0: return "sun.max.fill"
        case 1, 2: return "cloud.sun.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51...67, 80...82: return "cloud.rain.fill"
        case 71...77, 85, 86: return "cloud.snow.fill"
        case 95...99: return "cloud.bolt.rain.fill"
        default: return hadRecentRain ? "cloud.drizzle.fill" : "cloud.sun.fill"
        }
    }
}

// MARK: - Swift 6 Road Context Service (Zero API Keys: OSM Overpass + Apple MapKit ETA)

/// Fetches French road speed limits, fixed speed cameras (`highway=speed_camera`), and live
/// Apple MapKit traffic delays completely off the main actor.
public actor RoadContextService {
    private let overpassURL = URL(string: "https://overpass-api.de/api/interpreter")!
    private let session: URLSession
    private let officialRadars = OfficialRadarsService()

    private struct CachedNearbyEntry {
        let context: NearbyRoadContext
        let fetchedAt: Date
    }
    private struct CachedWeatherEntry {
        let weather: LiveWeatherBadgeData
        let fetchedAt: Date
    }
    private var nearbyCache: [String: CachedNearbyEntry] = [:]
    private var weatherCache: [String: CachedWeatherEntry] = [:]

    public init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10.0
        config.timeoutIntervalForResource = 12.0
        self.session = URLSession(configuration: config)
    }

    /// Queries OpenStreetMap Overpass once for the entire route bounding box to extract
    /// per-sample `maxspeed` limits (with French road-class fallback) and fixed radar zones.
    public func fetchRouteContext(samples: [RoadSample], origin: GeoCoordinate) async -> RouteRoadContext {
        guard !samples.isEmpty else {
            return RouteRoadContext(sampleSpeedLimitsKmh: [], speedCameras: [])
        }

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
        let pad = 0.004
        let bbox = String(format: "%.5f,%.5f,%.5f,%.5f", minLat - pad, minLon - pad, maxLat + pad, maxLon + pad)
        let query = """
        [out:json][timeout:10];
        (
          way["highway"](\(bbox));
          node["highway"="speed_camera"](\(bbox));
          node["enforcement"="maxspeed"](\(bbox));
          node["enforcement"="average_speed"](\(bbox));
          node["enforcement"="traffic_signals"](\(bbox));
          node["man_made"="surveillance"]["surveillance:type"="camera"](\(bbox));
        );
        out tags geom;
        """

        async let officialTask = officialRadars.radarsAlongRoute(samples: samples, origin: origin, maxLateralMeters: 55.0)
        guard let body = encodeFormQuery(query),
              let data = await postOverpass(body: body),
              let decoded = try? JSONDecoder().decode(OverpassResponse.self, from: data) else {
            let officialOnly = await officialTask
            return RouteRoadContext(
                sampleSpeedLimitsKmh: Array(repeating: nil, count: samples.count),
                speedCameras: officialOnly
            )
        }

        let proj = LocalENUProjection(origin: origin)
        let routeENU = samples.map { ENUCoordinate(east: $0.east, north: $0.north, up: 0.0) }

        var wayEntries: [(pts: [ENUCoordinate], limit: Int)] = []
        var cameras: [SpeedCameraAlert] = []
        var seenCamIds: Set<String> = []

        for el in decoded.elements {
            guard let tags = el.tags else { continue }
            if el.type == "node", let lat = el.lat, let lon = el.lon {
                let isCam = tags["highway"] == "speed_camera"
                    || tags["enforcement"] == "maxspeed"
                    || tags["enforcement"] == "average_speed"
                    || tags["enforcement"] == "traffic_signals"
                    || (tags["man_made"] == "surveillance" && tags["surveillance:type"] == "camera")
                guard isCam else { continue }
                let camId = "osm-\(el.id ?? Int64(lat * 1_000_000))"
                guard !seenCamIds.contains(camId) else { continue }

                let coord = GeoCoordinate(latitude: lat, longitude: lon)
                let enu = proj.toENU(coord)
                var bestDist = 45.0
                var snappedS: Double?
                for i in 0..<routeENU.count {
                    let d = hypot(enu.east - routeENU[i].east, enu.north - routeENU[i].north)
                    if d < bestDist {
                        bestDist = d
                        snappedS = samples[i].s
                    }
                }
                if let snappedS {
                    seenCamIds.insert(camId)
                    let limit = Self.parseMaxSpeedKmh(tags["maxspeed"])
                    let rType: String = if tags["enforcement"] == "average_speed" {
                        "Radar tronçon"
                    } else if tags["enforcement"] == "traffic_signals" {
                        "Radar feu rouge"
                    } else {
                        "Radar fixe"
                    }
                    cameras.append(SpeedCameraAlert(
                        id: camId,
                        coordinate: coord,
                        maxSpeedKmh: limit,
                        snappedRouteS: snappedS,
                        label: limit.map { "\(rType) • \($0) km/h" } ?? rType,
                        radarTypeLabel: rType,
                        sourceName: "OSM"
                    ))
                }
            } else if el.type == "way", let geom = el.geometry, geom.count >= 2, let hw = tags["highway"] {
                guard let limit = Self.resolveSpeedLimit(maxspeedTag: tags["maxspeed"], highwayClass: hw) else {
                    continue
                }
                let pts = geom.map { proj.toENU(GeoCoordinate(latitude: $0.lat, longitude: $0.lon)) }
                wayEntries.append((pts, limit))
            }
        }

        // Fast stride-4 projection filled smoothly across neighbors
        let count = samples.count
        var limits = [Int?](repeating: nil, count: count)
        let strideStep = max(1, count > 600 ? 4 : 2)

        for i in stride(from: 0, to: count, by: strideStep) {
            let pt = routeENU[i]
            var bestDist = 32.0
            var bestLimit: Int?
            for way in wayEntries {
                let d = Self.minDistanceToPolyline(pt, polyline: way.pts)
                if d < bestDist {
                    bestDist = d
                    bestLimit = way.limit
                }
            }
            if let bestLimit {
                let endIdx = min(count, i + strideStep)
                for j in i..<endIdx {
                    limits[j] = bestLimit
                }
            }
        }

        let official = await officialTask
        let merged = Self.mergeAndDeduplicateCameras(official: official, osm: cameras)
        return RouteRoadContext(sampleSpeedLimitsKmh: limits, speedCameras: merged)
    }

    /// Lightweight idle lookup around the user's current coordinate (~800 m box), cached by ~1.5 km cell for 5 minutes.
    public func fetchNearbyContext(around center: GeoCoordinate) async -> NearbyRoadContext? {
        let cellLat = Int((center.latitude * 75.0).rounded())
        let cellLon = Int((center.longitude * 75.0).rounded())
        let key = "\(cellLat)_\(cellLon)"

        if let entry = nearbyCache[key], Date().timeIntervalSince(entry.fetchedAt) < 300.0 {
            return entry.context
        }

        let pad = 0.007 // ~780 m
        let bbox = String(
            format: "%.5f,%.5f,%.5f,%.5f",
            center.latitude - pad, center.longitude - pad,
            center.latitude + pad, center.longitude + pad
        )
        let query = """
        [out:json][timeout:8];
        (
          way["highway"](around:90,\(String(format: "%.5f,%.5f", center.latitude, center.longitude)));
          node["highway"="speed_camera"](\(bbox));
          node["enforcement"="maxspeed"](\(bbox));
          node["enforcement"="average_speed"](\(bbox));
          node["enforcement"="traffic_signals"](\(bbox));
        );
        out tags geom;
        """

        async let officialNearTask = officialRadars.radarsNear(center, radiusMeters: 1200.0)
        guard let body = encodeFormQuery(query),
              let data = await postOverpass(body: body),
              let decoded = try? JSONDecoder().decode(OverpassResponse.self, from: data) else {
            let officialOnly = await officialNearTask
            return officialOnly.isEmpty ? nil : NearbyRoadContext(speedLimitKmh: nil, nearbyCameras: officialOnly)
        }

        let proj = LocalENUProjection(origin: center)
        let originPt = ENUCoordinate(east: 0.0, north: 0.0, up: 0.0)
        var bestDist = 40.0
        var bestLimit: Int?
        var cameras: [SpeedCameraAlert] = []

        for el in decoded.elements {
            guard let tags = el.tags else { continue }
            if el.type == "way", let geom = el.geometry, geom.count >= 2, let hw = tags["highway"] {
                guard let limit = Self.resolveSpeedLimit(maxspeedTag: tags["maxspeed"], highwayClass: hw) else { continue }
                let pts = geom.map { proj.toENU(GeoCoordinate(latitude: $0.lat, longitude: $0.lon)) }
                let d = Self.minDistanceToPolyline(originPt, polyline: pts)
                if d < bestDist {
                    bestDist = d
                    bestLimit = limit
                }
            } else if el.type == "node", let lat = el.lat, let lon = el.lon {
                let isCam = tags["highway"] == "speed_camera"
                    || tags["enforcement"] == "maxspeed"
                    || tags["enforcement"] == "average_speed"
                    || tags["enforcement"] == "traffic_signals"
                guard isCam else { continue }
                let limit = Self.parseMaxSpeedKmh(tags["maxspeed"])
                let rType: String = if tags["enforcement"] == "average_speed" {
                    "Radar tronçon"
                } else if tags["enforcement"] == "traffic_signals" {
                    "Radar feu rouge"
                } else {
                    "Radar fixe"
                }
                cameras.append(SpeedCameraAlert(
                    id: "osm-\(el.id ?? Int64(lat * 1_000_000))",
                    coordinate: GeoCoordinate(latitude: lat, longitude: lon),
                    maxSpeedKmh: limit,
                    snappedRouteS: nil,
                    label: limit.map { "\(rType) • \($0) km/h" } ?? rType,
                    radarTypeLabel: rType,
                    sourceName: "OSM"
                ))
            }
        }

        let officialNear = await officialNearTask
        let merged = Self.mergeAndDeduplicateCameras(official: officialNear, osm: cameras)
        let ctx = NearbyRoadContext(speedLimitKmh: bestLimit, nearbyCameras: merged)
        nearbyCache[key] = CachedNearbyEntry(context: ctx, fetchedAt: Date())
        return ctx
    }

    /// Fetches hyperlocal live weather (temp, humidity, current/6h rain) from Open-Meteo, cached 15 min per ~5 km cell.
    public func fetchLiveWeather(at coord: GeoCoordinate) async -> LiveWeatherBadgeData? {
        let cellLat = Int((coord.latitude * 22.0).rounded())
        let cellLon = Int((coord.longitude * 22.0).rounded())
        let key = "w_\(cellLat)_\(cellLon)"

        if let entry = weatherCache[key], Date().timeIntervalSince(entry.fetchedAt) < 900.0 {
            return entry.weather
        }

        var comps = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        comps?.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", coord.latitude)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", coord.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,relative_humidity_2m,rain,weather_code"),
            URLQueryItem(name: "hourly", value: "rain"),
            URLQueryItem(name: "past_hours", value: "6"),
            URLQueryItem(name: "forecast_hours", value: "1"),
        ]
        guard let url = comps?.url else { return nil }

        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("RallyCopilot-iOS/0.9", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            let decoded = try JSONDecoder().decode(OpenMeteoWeatherResponse.self, from: data)
            let pastRain = decoded.hourly?.rain.compactMap { $0 }.reduce(0.0, +) ?? 0.0
            let badge = LiveWeatherBadgeData(
                temperatureC: decoded.current.temperature_2m,
                humidityPercent: Int(decoded.current.relative_humidity_2m.rounded()),
                currentRainMM: decoded.current.rain,
                recentRain6hMM: pastRain,
                weatherCode: decoded.current.weather_code,
                observedAt: Date()
            )
            weatherCache[key] = CachedWeatherEntry(weather: badge, fetchedAt: Date())
            return badge
        } catch {
            return nil
        }
    }

    /// Queries Apple MapKit's live traffic ETA and compares it against the baseline route duration.
    public func fetchLiveTrafficStatus(
        from start: GeoCoordinate,
        to destination: GeoCoordinate,
        baselineDurationSeconds: Double,
        avoidHighways: Bool,
        avoidTolls: Bool
    ) async -> TrafficStatus {
        guard let liveETA = await Self.computeAppleLiveETA(
            from: start,
            to: destination,
            avoidHighways: avoidHighways,
            avoidTolls: avoidTolls
        ) else {
            return .unknown
        }

        guard baselineDurationSeconds > 30.0 else {
            return .fluid
        }
        let delayMinutes = Int(((liveETA - baselineDurationSeconds) / 60.0).rounded())
        if delayMinutes <= 1 {
            return .fluid
        } else if delayMinutes <= 8 {
            return .moderate(delayMinutes: delayMinutes)
        } else {
            return .heavy(delayMinutes: delayMinutes)
        }
    }

    // MARK: - Swift 6 Sendable Apple MKDirections ETA Wrapper

    private nonisolated static func computeAppleLiveETA(
        from start: GeoCoordinate,
        to destination: GeoCoordinate,
        avoidHighways: Bool,
        avoidTolls: Bool
    ) async -> Double? {
        await withCheckedContinuation { continuation in
            let req = MKDirections.Request()
            req.source = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: start.latitude, longitude: start.longitude)))
            req.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: destination.latitude, longitude: destination.longitude)))
            req.transportType = .automobile
            if #available(iOS 18.0, *) {
                req.highwayPreference = avoidHighways ? .avoid : .any
                req.tollPreference = avoidTolls ? .avoid : .any
            }
            let directions = MKDirections(request: req)
            directions.calculateETA { response, _ in
                continuation.resume(returning: response?.expectedTravelTime)
            }
        }
    }

    // MARK: - Overpass Networking & Parsing Helpers

    private struct OverpassResponse: Decodable {
        let elements: [OverpassElement]
    }

    private struct OpenMeteoWeatherResponse: Decodable {
        struct Current: Decodable {
            let temperature_2m: Double
            let relative_humidity_2m: Double
            let rain: Double
            let weather_code: Int
        }
        struct Hourly: Decodable {
            let rain: [Double?]
        }
        let current: Current
        let hourly: Hourly?
    }

    private struct OverpassGeomPoint: Decodable {
        let lat: Double
        let lon: Double
    }

    private struct OverpassElement: Decodable {
        let id: Int64?
        let type: String
        let lat: Double?
        let lon: Double?
        let tags: [String: String]?
        let geometry: [OverpassGeomPoint]?
    }

    private func encodeFormQuery(_ query: String) -> Data? {
        var comps = URLComponents()
        comps.queryItems = [URLQueryItem(name: "data", value: query)]
        return comps.percentEncodedQuery.map { Data($0.utf8) }
    }

    private func postOverpass(body: Data) async -> Data? {
        var req = URLRequest(url: overpassURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("RallyCopilot-iOS/0.9 (ODbL compliant)", forHTTPHeaderField: "User-Agent")
        req.httpBody = body
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private static func resolveSpeedLimit(maxspeedTag: String?, highwayClass: String) -> Int? {
        if let parsed = parseMaxSpeedKmh(maxspeedTag) {
            return parsed
        }
        switch highwayClass {
        case "motorway": return 130
        case "motorway_link": return 70
        case "trunk": return 110
        case "trunk_link": return 70
        case "primary", "secondary", "tertiary", "unclassified": return 80
        case "residential": return 50
        case "living_street": return 30
        default: return nil
        }
    }

    private static func parseMaxSpeedKmh(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch s {
        case "fr:urban": return 50
        case "fr:rural": return 80
        case "fr:motorway": return 130
        case "fr:trunk": return 110
        case "fr:zone30": return 30
        default: break
        }
        if s.hasSuffix("mph") {
            let num = s.replacingOccurrences(of: "mph", with: "").trimmingCharacters(in: .whitespaces)
            return Double(num).map { Int(($0 * 1.60934).rounded()) }
        }
        let digits = s.replacingOccurrences(of: "km/h", with: "").trimmingCharacters(in: .whitespaces)
        if let val = Int(digits), val >= 10 && val <= 150 {
            return val
        }
        return nil
    }

    private static func mergeAndDeduplicateCameras(
        official: [SpeedCameraAlert],
        osm: [SpeedCameraAlert]
    ) -> [SpeedCameraAlert] {
        var result: [SpeedCameraAlert] = official
        for cam in osm {
            if let dupIdx = result.firstIndex(where: {
                GeoMath.haversineDistance(from: $0.coordinate, to: cam.coordinate) <= 75.0
            }) {
                // Keep official FR entry unless it lacks speed limit and OSM has it
                if result[dupIdx].maxSpeedKmh == nil, let osmLimit = cam.maxSpeedKmh {
                    result[dupIdx] = SpeedCameraAlert(
                        id: result[dupIdx].id,
                        coordinate: result[dupIdx].coordinate,
                        maxSpeedKmh: osmLimit,
                        snappedRouteS: result[dupIdx].snappedRouteS ?? cam.snappedRouteS,
                        label: "\(result[dupIdx].radarTypeLabel) • \(osmLimit) km/h",
                        radarTypeLabel: result[dupIdx].radarTypeLabel,
                        sourceName: result[dupIdx].sourceName
                    )
                }
            } else {
                result.append(cam)
            }
        }
        return result.sorted { ($0.snappedRouteS ?? 0) < ($1.snappedRouteS ?? 0) }
    }

    private static func minDistanceToPolyline(_ pt: ENUCoordinate, polyline: [ENUCoordinate]) -> Double {
        guard !polyline.isEmpty else { return .greatestFiniteMagnitude }
        if polyline.count == 1 {
            return hypot(pt.east - polyline[0].east, pt.north - polyline[0].north)
        }
        var best = Double.greatestFiniteMagnitude
        for i in 0..<(polyline.count - 1) {
            let a = polyline[i]
            let b = polyline[i + 1]
            let vx = b.east - a.east
            let vy = b.north - a.north
            let lenSq = vx * vx + vy * vy
            let t = lenSq > 1e-9
                ? max(0.0, min(1.0, ((pt.east - a.east) * vx + (pt.north - a.north) * vy) / lenSq))
                : 0.0
            let projX = a.east + t * vx
            let projY = a.north + t * vy
            best = min(best, hypot(pt.east - projX, pt.north - projY))
        }
        return best
    }
}
