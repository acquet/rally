import CoreGeo
import Foundation

// MARK: - Street-Level Freshness Decay Policy

/// Enforces strict image-age discounting so stale street-level photos (e.g. > 4 years old)
/// are never presented as high-confidence current road conditions.
public struct VisionFreshnessPolicy: Codable, Hashable, Sendable {
    /// Age (in days) below which imagery keeps 100% confidence weight (default 365 days).
    public var fullWeightMaxAgeDays: Double
    /// Age (in days) beyond which imagery is discarded completely (default 1460 days = 4 years).
    public var maxAcceptableAgeDays: Double
    /// Minimum weight floor right before `maxAcceptableAgeDays` (default 0.25).
    public var minAgeWeight: Double

    public init(
        fullWeightMaxAgeDays: Double = 365.0,
        maxAcceptableAgeDays: Double = 4.0 * 365.0,
        minAgeWeight: Double = 0.25
    ) {
        self.fullWeightMaxAgeDays = max(1.0, fullWeightMaxAgeDays)
        self.maxAcceptableAgeDays = max(fullWeightMaxAgeDays + 1.0, maxAcceptableAgeDays)
        self.minAgeWeight = min(1.0, max(0.05, minAgeWeight))
    }

    public static let `default` = VisionFreshnessPolicy()

    /// Returns confidence multiplier in `[0, 1]`; returns `0.0` when image is too old and must be rejected.
    public func weight(forCapturedAt capturedAt: Date, referenceDate: Date = Date()) -> Double {
        let ageDays = max(0.0, referenceDate.timeIntervalSince(capturedAt) / 86_400.0)
        if ageDays <= fullWeightMaxAgeDays {
            return 1.0
        }
        if ageDays > maxAcceptableAgeDays {
            return 0.0
        }
        let t = (ageDays - fullWeightMaxAgeDays) / (maxAcceptableAgeDays - fullWeightMaxAgeDays)
        return 1.0 - t * (1.0 - minAgeWeight)
    }
}

// MARK: - Street-Level Frame & Pluggable Detector Interface

public struct StreetLevelFrame: Codable, Hashable, Sendable {
    public var id: String
    public var coordinate: GeoCoordinate
    public var headingDegrees: Double?
    public var capturedAt: Date
    public var imageURL: URL
    public var source: DataSourceKind

    public init(
        id: String,
        coordinate: GeoCoordinate,
        headingDegrees: Double? = nil,
        capturedAt: Date,
        imageURL: URL,
        source: DataSourceKind = .panoramax
    ) {
        self.id = id
        self.coordinate = coordinate
        self.headingDegrees = headingDegrees
        self.capturedAt = capturedAt
        self.imageURL = imageURL
        self.source = source
    }
}

public struct VisionDetection: Codable, Hashable, Sendable {
    public var hazardType: HazardType
    public var severity: HazardSeverity
    public var rawConfidence: Double
    public var note: String?

    public init(
        hazardType: HazardType,
        severity: HazardSeverity,
        rawConfidence: Double,
        note: String? = nil
    ) {
        self.hazardType = hazardType
        self.severity = severity
        self.rawConfidence = min(1.0, max(0.0, rawConfidence))
        self.note = note
    }
}

/// Pluggable CV / VLM backend (on-device CoreML detector or Tier-2 Python server worker).
public protocol StreetImageryAnalyzer: Sendable {
    func detectHazards(in frame: StreetLevelFrame) async throws -> [VisionDetection]
}

// MARK: - Default Tier-1 No-Op Vision Provider

public struct NoOpVisionProvider: VisionHazardProvider, Sendable {
    public init() {}

    public func analyze(
        coordinates: [GeoCoordinate],
        distancesS: [Double],
        referenceDate: Date = Date()
    ) async -> VisionEnrichmentResult {
        VisionEnrichmentResult(
            hazards: [],
            framesAnalyzed: 0,
            staleFramesRejected: 0,
            status: SourceStatus(
                layer: "vision",
                primarySource: .panoramax,
                activeSource: nil,
                state: .unavailable,
                coverageRatio: 0.0,
                detail: "Analyse street-level optionnelle désactivée (mode autonome iPhone)"
            )
        )
    }
}

// MARK: - Panoramax STAC Street-Level Vision Provider (Tier 2 / Pluggable)

/// Fetches geolocated street-level frames from Panoramax STAC (`api.panoramax.xyz`),
/// applies mandatory freshness weighting (`VisionFreshnessPolicy`), runs the injected
/// `StreetImageryAnalyzer`, and produces provenance-tagged `Hazard`s.
public struct PanoramaxVisionProvider: VisionHazardProvider, Sendable {
    public var stacSearchURL: URL
    public var httpClient: any HTTPClient
    public var analyzer: any StreetImageryAnalyzer
    public var freshnessPolicy: VisionFreshnessPolicy
    public var maxFramesPerRoute: Int

    public init(
        stacSearchURL: URL = URL(string: "https://api.panoramax.xyz/api/search")!,
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        analyzer: any StreetImageryAnalyzer,
        freshnessPolicy: VisionFreshnessPolicy = .default,
        maxFramesPerRoute: Int = 80
    ) {
        self.stacSearchURL = stacSearchURL
        self.httpClient = httpClient
        self.analyzer = analyzer
        self.freshnessPolicy = freshnessPolicy
        self.maxFramesPerRoute = max(1, maxFramesPerRoute)
    }

    private struct STACFeatureCollection: Decodable {
        struct Feature: Decodable {
            struct Geometry: Decodable {
                let coordinates: [Double] // [lon, lat]
            }
            struct Properties: Decodable {
                let datetime: String?
            }
            struct Asset: Decodable {
                let href: String
            }
            let id: String
            let geometry: Geometry
            let properties: Properties
            let assets: [String: Asset]
        }
        let features: [Feature]
    }

    public func analyze(
        coordinates: [GeoCoordinate],
        distancesS: [Double],
        referenceDate: Date = Date()
    ) async -> VisionEnrichmentResult {
        guard !coordinates.isEmpty, coordinates.count == distancesS.count else {
            return VisionEnrichmentResult(
                hazards: [],
                status: SourceStatus(layer: "vision", primarySource: .panoramax, state: .unavailable, coverageRatio: 0.0)
            )
        }

        let bbox = boundingBoxString(coordinates)
        var comps = URLComponents(url: stacSearchURL, resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "bbox", value: bbox),
            URLQueryItem(name: "limit", value: "\(maxFramesPerRoute)"),
        ]
        guard let url = comps?.url else {
            return VisionEnrichmentResult(
                hazards: [],
                status: SourceStatus(layer: "vision", primarySource: .panoramax, state: .unavailable, coverageRatio: 0.0)
            )
        }

        do {
            let response = try await httpClient.send(HTTPRequest(url: url, timeoutSeconds: 10.0))
            guard response.isSuccess else {
                return VisionEnrichmentResult(
                    hazards: [],
                    status: SourceStatus(layer: "vision", primarySource: .panoramax, state: .unavailable, coverageRatio: 0.0, detail: "Panoramax HTTP \(response.statusCode)")
                )
            }

            let collection = try JSONDecoder().decode(STACFeatureCollection.self, from: response.body)
            let iso = ISO8601DateFormatter()
            let proj = LocalENUProjection(origin: coordinates[0])
            let routeENU = coordinates.map { proj.toENU($0) }

            var hazards: [Hazard] = []
            var analyzedCount = 0
            var staleRejected = 0

            for feature in collection.features {
                guard feature.geometry.coordinates.count >= 2,
                      let assetHref = feature.assets["sd"]?.href ?? feature.assets["hd"]?.href ?? feature.assets.values.first?.href,
                      let imgURL = URL(string: assetHref) else { continue }

                let coord = GeoCoordinate(
                    latitude: feature.geometry.coordinates[1],
                    longitude: feature.geometry.coordinates[0]
                )
                let enu = proj.toENU(coord)
                guard let (nearestIdx, dist) = nearestPoint(enu, in: routeENU), dist <= 25.0 else { continue }

                let capturedAt = feature.properties.datetime.flatMap { iso.date(from: $0) }
                    ?? referenceDate.addingTimeInterval(-5.0 * 365.0 * 86_400.0)
                let ageWeight = freshnessPolicy.weight(forCapturedAt: capturedAt, referenceDate: referenceDate)
                if ageWeight <= 0.0 {
                    staleRejected += 1
                    continue
                }

                let frame = StreetLevelFrame(
                    id: feature.id,
                    coordinate: coord,
                    capturedAt: capturedAt,
                    imageURL: imgURL,
                    source: .panoramax
                )
                analyzedCount += 1

                if let detections = try? await analyzer.detectHazards(in: frame) {
                    for det in detections {
                        let adjustedConfidence = det.rawConfidence * ageWeight
                        guard adjustedConfidence >= 0.20 else { continue }
                        let prov = Provenance(
                            source: .panoramax,
                            capturedAt: capturedAt,
                            confidence: adjustedConfidence,
                            attribution: "Panoramax (imagerie libre)"
                        )
                        hazards.append(Hazard(
                            type: det.hazardType,
                            severity: det.severity,
                            s: distancesS[nearestIdx],
                            latitude: coord.latitude,
                            longitude: coord.longitude,
                            sources: [prov],
                            confidence: adjustedConfidence,
                            userNote: det.note
                        ))
                    }
                }
            }

            let cov = analyzedCount > 0 ? min(1.0, Double(analyzedCount) / Double(max(1, Int((distancesS.last ?? 100.0) / 80.0)))) : 0.0
            let state: SourceCompletenessState = analyzedCount > 0 ? (cov >= 0.7 ? .ok : .partial) : .unavailable
            return VisionEnrichmentResult(
                hazards: hazards.sorted { $0.s < $1.s },
                framesAnalyzed: analyzedCount,
                staleFramesRejected: staleRejected,
                status: SourceStatus(
                    layer: "vision",
                    primarySource: .panoramax,
                    activeSource: analyzedCount > 0 ? .panoramax : nil,
                    state: state,
                    coverageRatio: cov,
                    detail: "Panoramax : \(analyzedCount) images analysées, \(staleRejected) trop anciennes rejetées"
                )
            )
        } catch {
            return VisionEnrichmentResult(
                hazards: [],
                status: SourceStatus(layer: "vision", primarySource: .panoramax, state: .unavailable, coverageRatio: 0.0, detail: "Panoramax indisponible")
            )
        }
    }

    private func boundingBoxString(_ coords: [GeoCoordinate]) -> String {
        var minLat = Double.greatestFiniteMagnitude
        var maxLat = -Double.greatestFiniteMagnitude
        var minLon = Double.greatestFiniteMagnitude
        var maxLon = -Double.greatestFiniteMagnitude
        for c in coords {
            minLat = min(minLat, c.latitude)
            maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude)
            maxLon = max(maxLon, c.longitude)
        }
        return String(format: "%.5f,%.5f,%.5f,%.5f", minLon - 0.001, minLat - 0.001, maxLon + 0.001, maxLat + 0.001)
    }

    private func nearestPoint(_ pt: ENUCoordinate, in route: [ENUCoordinate]) -> (Int, Double)? {
        guard !route.isEmpty else { return nil }
        var bestIdx = 0
        var bestD = Double.greatestFiniteMagnitude
        for i in 0..<route.count {
            let d = hypot(pt.east - route[i].east, pt.north - route[i].north)
            if d < bestD {
                bestD = d
                bestIdx = i
            }
        }
        return (bestIdx, bestD)
    }
}

// MARK: - Default In-Memory / Local Recce Hazard Provider

public struct StaticRecceHazardProvider: RecceHazardProvider, Sendable {
    public var storedHazards: [Hazard]
    public var matchRadiusMeters: Double

    public init(storedHazards: [Hazard] = [], matchRadiusMeters: Double = 22.0) {
        self.storedHazards = storedHazards
        self.matchRadiusMeters = matchRadiusMeters
    }

    public func fetchHazards(
        near coordinates: [GeoCoordinate],
        distancesS: [Double]
    ) async -> (hazards: [Hazard], status: SourceStatus) {
        guard !coordinates.isEmpty, !storedHazards.isEmpty else {
            return ([], SourceStatus(
                layer: "recce",
                primarySource: .recceIMU,
                activeSource: nil,
                state: .unavailable,
                coverageRatio: 0.0,
                detail: "Aucun passage Recce IMU enregistré sur cet axe"
            ))
        }

        let proj = LocalENUProjection(origin: coordinates[0])
        let routeENU = coordinates.map { proj.toENU($0) }
        var matched: [Hazard] = []

        for hz in storedHazards {
            let hENU = proj.toENU(GeoCoordinate(latitude: hz.latitude, longitude: hz.longitude))
            var bestIdx = -1
            var bestDist = matchRadiusMeters
            for i in 0..<routeENU.count {
                let d = hypot(hENU.east - routeENU[i].east, hENU.north - routeENU[i].north)
                if d <= bestDist {
                    bestDist = d
                    bestIdx = i
                }
            }
            if bestIdx >= 0 {
                var projected = hz
                projected.s = distancesS[bestIdx]
                matched.append(projected)
            }
        }

        return (matched, SourceStatus(
            layer: "recce",
            primarySource: .recceIMU,
            activeSource: matched.isEmpty ? nil : .recceIMU,
            state: matched.isEmpty ? .unavailable : .ok,
            coverageRatio: matched.isEmpty ? 0.0 : 1.0,
            detail: matched.isEmpty
                ? "Aucun danger Recce sur ce tracé"
                : "Recce perso : \(matched.count) danger(s) fusionné(s)"
        ))
    }
}
