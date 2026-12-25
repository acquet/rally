import CoreGeo
import Foundation

/// OpenStreetMap Overpass API connector extracting road geometry attributes (`surface`, `width`,
/// `lanes`, `bridge`, `tunnel`, `smoothness`, `narrow`, `lit`, forest shading) and point hazards
/// (`traffic_calming`, `level_crossing`, `ford`, surface transitions, abrupt narrowing).
///
/// Respects ODbL attribution and caches responses for 14 days by default to avoid hammering public Overpass endpoints.
public struct OverpassOSMProvider: OSMDataProvider, Sendable {
    public static let defaultAttribution = "© OpenStreetMap contributors (ODbL)"

    public var endpointURL: URL
    public var fallbackEndpointURLs: [URL]
    public var httpClient: any HTTPClient
    public var cache: (any EnrichmentCacheStore)?
    public var cacheTTLSeconds: TimeInterval
    public var timeoutSeconds: TimeInterval

    public init(
        endpointURL: URL = URL(string: "https://overpass-api.de/api/interpreter")!,
        fallbackEndpointURLs: [URL] = [URL(string: "https://overpass.kumi.systems/api/interpreter")!],
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        cache: (any EnrichmentCacheStore)? = nil,
        cacheTTLSeconds: TimeInterval = 14.0 * 86_400.0,
        timeoutSeconds: TimeInterval = 15.0
    ) {
        self.endpointURL = endpointURL
        self.fallbackEndpointURLs = fallbackEndpointURLs
        self.httpClient = httpClient
        self.cache = cache
        self.cacheTTLSeconds = cacheTTLSeconds
        self.timeoutSeconds = timeoutSeconds
    }

    public func enrich(coordinates: [GeoCoordinate], distancesS: [Double]) async -> OSMEnrichmentResult {
        guard !coordinates.isEmpty, coordinates.count == distancesS.count else {
            return unavailableResult(count: coordinates.count, detail: "Tracé vide")
        }

        let cacheKey = EnrichmentCacheKey.make(layer: "osm_overpass", coordinates: coordinates)
        if let cached = await cache?.load(OSMEnrichmentResult.self, forKey: cacheKey, now: Date()) {
            return cached
        }

        let query = buildOverpassQuery(for: coordinates)
        var bodyComponents = URLComponents()
        bodyComponents.queryItems = [URLQueryItem(name: "data", value: query)]
        let formBody = Data((bodyComponents.percentEncodedQuery ?? "").utf8)

        let endpoints = [endpointURL] + fallbackEndpointURLs
        var lastErrorDescription = "Aucune réponse"

        for endpoint in endpoints {
            let request = HTTPRequest(
                url: endpoint,
                method: "POST",
                headers: [
                    "Content-Type": "application/x-www-form-urlencoded; charset=utf-8",
                    "Accept": "application/json",
                    "User-Agent": "RallyCopilot-iOS/1.0 (ODbL compliant)",
                ],
                body: formBody,
                timeoutSeconds: timeoutSeconds
            )

            do {
                let response = try await httpClient.send(request)
                guard response.isSuccess else {
                    lastErrorDescription = "Overpass HTTP \(response.statusCode) (\(endpoint.host ?? "mirror"))"
                    continue
                }
                let parsed = try parseOverpassPayload(
                    data: response.body,
                    coordinates: coordinates,
                    distancesS: distancesS
                )
                await cache?.save(parsed, forKey: cacheKey, ttlSeconds: cacheTTLSeconds, now: Date())
                return parsed
            } catch {
                lastErrorDescription = error.localizedDescription
            }
        }

        return unavailableResult(
            count: coordinates.count,
            detail: "OSM indisponible (\(lastErrorDescription)) — géométrie GPX seule"
        )
    }

    // MARK: - Overpass QL Builder

    public func buildOverpassQuery(for coordinates: [GeoCoordinate]) -> String {
        var minLat = Double.greatestFiniteMagnitude
        var maxLat = -Double.greatestFiniteMagnitude
        var minLon = Double.greatestFiniteMagnitude
        var maxLon = -Double.greatestFiniteMagnitude
        for c in coordinates {
            minLat = min(minLat, c.latitude)
            maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude)
            maxLon = max(maxLon, c.longitude)
        }
        let pad = 0.0018 // ~200 m margin
        let bbox = String(
            format: "%.5f,%.5f,%.5f,%.5f",
            minLat - pad, minLon - pad, maxLat + pad, maxLon + pad
        )
        return """
        [out:json][timeout:15];
        (
          way["highway"](\(bbox));
          node["traffic_calming"](\(bbox));
          node["railway"="level_crossing"](\(bbox));
          node["ford"](\(bbox));
          node["hazard"](\(bbox));
          node["mountain_pass"="yes"](\(bbox));
          way["landuse"="forest"](\(bbox));
          way["natural"="wood"](\(bbox));
        );
        out tags geom;
        """
    }

    // MARK: - Overpass JSON Parsing & Attribute Projection

    private struct OverpassResponse: Decodable {
        let elements: [OverpassElement]
    }

    private struct OverpassGeomPoint: Decodable {
        let lat: Double
        let lon: Double
    }

    private struct OverpassElement: Decodable {
        let type: String
        let lat: Double?
        let lon: Double?
        let tags: [String: String]?
        let geometry: [OverpassGeomPoint]?
    }

    private func parseOverpassPayload(
        data: Data,
        coordinates: [GeoCoordinate],
        distancesS: [Double]
    ) throws -> OSMEnrichmentResult {
        let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
        let origin = coordinates[0]
        let proj = LocalENUProjection(origin: origin)
        let routeENU = coordinates.map { proj.toENU($0) }

        var attrs = [SampleRoadAttributes](repeating: SampleRoadAttributes(), count: coordinates.count)
        var matchedMask = [Bool](repeating: false, count: coordinates.count)
        var hazards: [Hazard] = []

        let osmProv = [
            Provenance(
                source: .osm,
                capturedAt: Date(),
                resolutionMeters: 5.0,
                confidence: 0.84,
                attribution: Self.defaultAttribution
            ),
        ]

        // Separate highway ways, forest polygons/ways, and point hazard nodes
        var roadWays: [(pts: [ENUCoordinate], tags: [String: String])] = []
        var forestPoints: [ENUCoordinate] = []

        for el in decoded.elements {
            guard let tags = el.tags, !tags.isEmpty else { continue }

            if el.type == "node", let lat = el.lat, let lon = el.lon {
                let nodeENU = proj.toENU(GeoCoordinate(latitude: lat, longitude: lon))
                if let (nearestIdx, dist) = nearestSampleIndex(to: nodeENU, in: routeENU), dist <= 22.0 {
                    let s = distancesS[nearestIdx]
                    if let tc = tags["traffic_calming"], !tc.isEmpty, tc != "no" {
                        let sev: HazardSeverity = (tc == "bump" || tc == "hump" || tc == "cushion") ? .medium : .low
                        hazards.append(Hazard(
                            type: .speedBump,
                            severity: sev,
                            s: s,
                            length: 6.0,
                            latitude: lat,
                            longitude: lon,
                            sources: osmProv,
                            confidence: 0.88
                        ))
                    }
                    if tags["railway"] == "level_crossing" {
                        hazards.append(Hazard(
                            type: .levelCrossing,
                            severity: .high,
                            s: s,
                            length: 12.0,
                            latitude: lat,
                            longitude: lon,
                            sources: osmProv,
                            confidence: 0.92
                        ))
                    }
                    if let ford = tags["ford"], ford != "no" {
                        hazards.append(Hazard(
                            type: .wetRisk,
                            severity: .high,
                            s: s,
                            length: 10.0,
                            latitude: lat,
                            longitude: lon,
                            sources: osmProv,
                            confidence: 0.86,
                            userNote: "Gué (ford)"
                        ))
                    }
                    if let hzTag = tags["hazard"], !hzTag.isEmpty {
                        let mappedType: HazardType = hzTag.contains("bump") ? .bump : .blindHazard
                        hazards.append(Hazard(
                            type: mappedType,
                            severity: .medium,
                            s: s,
                            latitude: lat,
                            longitude: lon,
                            sources: osmProv,
                            confidence: 0.78
                        ))
                    }
                }
            } else if el.type == "way", let geom = el.geometry, !geom.isEmpty {
                let enuPts = geom.map { proj.toENU(GeoCoordinate(latitude: $0.lat, longitude: $0.lon)) }
                if tags["highway"] != nil {
                    roadWays.append((enuPts, tags))
                } else if tags["landuse"] == "forest" || tags["natural"] == "wood" {
                    forestPoints.append(contentsOf: enuPts)
                }
            }
        }

        // Project road way attributes onto each route sample
        for i in 0..<routeENU.count {
            let pt = routeENU[i]
            var bestDist = 25.0
            var bestTags: [String: String]?

            for way in roadWays {
                let d = minDistanceToPolyline(pt, polyline: way.pts)
                if d < bestDist {
                    bestDist = d
                    bestTags = way.tags
                }
            }

            if let tags = bestTags {
                matchedMask[i] = true
                attrs[i] = parseRoadAttributes(from: tags)
            }

            // Check nearby forest/wood boundary (< 45 m) for shade estimation
            if !forestPoints.isEmpty {
                for fpt in forestPoints where hypot(pt.east - fpt.east, pt.north - fpt.north) <= 45.0 {
                    attrs[i].isForestShaded = true
                    break
                }
            }
        }

        // Detect structural hazards along matched ways: bridges, surface changes, narrowing, rough smoothness
        hazards.append(contentsOf: deriveWayHazards(
            coordinates: coordinates,
            distancesS: distancesS,
            attrs: attrs,
            roadWays: roadWays,
            routeENU: routeENU,
            provenance: osmProv
        ))

        let matchedCount = matchedMask.filter { $0 }.count
        let coverage = Double(matchedCount) / Double(max(1, coordinates.count))
        let state: SourceCompletenessState = coverage >= 0.85 ? .ok : (coverage > 0.0 ? .partial : .fallback)
        let pct = Int((coverage * 100.0).rounded())

        return OSMEnrichmentResult(
            sampleAttributes: attrs,
            hazards: hazards.sorted { $0.s < $1.s },
            status: SourceStatus(
                layer: "osm",
                primarySource: .osm,
                activeSource: coverage > 0 ? .osm : nil,
                state: state,
                coverageRatio: coverage,
                detail: "OSM attributs routiers : \(pct) % couvert (\(Self.defaultAttribution))"
            )
        )
    }

    private func deriveWayHazards(
        coordinates: [GeoCoordinate],
        distancesS: [Double],
        attrs: [SampleRoadAttributes],
        roadWays: [(pts: [ENUCoordinate], tags: [String: String])],
        routeENU: [ENUCoordinate],
        provenance: [Provenance]
    ) -> [Hazard] {
        var result: [Hazard] = []
        let n = attrs.count

        var inBridge = false
        var bridgeStart = 0
        for i in 0..<n {
            // Bridge entry/span detection
            if attrs[i].isBridge && !inBridge {
                inBridge = true
                bridgeStart = i
            } else if (!attrs[i].isBridge || i == n - 1) && inBridge {
                inBridge = false
                let span = max(8.0, distancesS[i] - distancesS[bridgeStart])
                let c = coordinates[bridgeStart]
                result.append(Hazard(
                    type: .bridge,
                    severity: span > 25.0 ? .medium : .low,
                    s: distancesS[bridgeStart],
                    length: span,
                    latitude: c.latitude,
                    longitude: c.longitude,
                    sources: provenance,
                    confidence: 0.86
                ))
            }

            if i > 0 {
                // Surface downgrade transition (asphalt/concrete -> gravel/dirt/cobblestone)
                let prev = attrs[i - 1].surface
                let cur = attrs[i].surface
                if (prev == .asphalt || prev == .concrete) && (cur == .gravel || cur == .dirt || cur == .cobblestone) {
                    let c = coordinates[i]
                    result.append(Hazard(
                        type: .gravel,
                        severity: cur == .cobblestone ? .medium : .high,
                        s: distancesS[i],
                        latitude: c.latitude,
                        longitude: c.longitude,
                        sources: provenance,
                        confidence: 0.85,
                        userNote: "Changement revêtement : \(cur.rawValue)"
                    ))
                }

                // Abrupt road narrowing (width drops >= 1.5 m into < 5.0 m, or lanes drop)
                if let wPrev = attrs[i - 1].widthMeters, let wCur = attrs[i].widthMeters,
                   (wPrev - wCur) >= 1.5 && wCur < 5.0 {
                    let c = coordinates[i]
                    result.append(Hazard(
                        type: .narrow,
                        severity: wCur < 3.8 ? .high : .medium,
                        s: distancesS[i],
                        latitude: c.latitude,
                        longitude: c.longitude,
                        sources: provenance,
                        confidence: 0.82
                    ))
                }
            }
        }

        // Check `narrow=yes` or poor `smoothness` tags on matched ways
        for way in roadWays {
            let isNarrow = way.tags["narrow"] == "yes"
            let smooth = way.tags["smoothness"] ?? ""
            let isRough = smooth == "bad" || smooth == "very_bad" || smooth == "horrible" || smooth == "very_horrible"
            guard isNarrow || isRough, let midPt = way.pts[safe: way.pts.count / 2] else { continue }
            if let (idx, dist) = nearestSampleIndex(to: midPt, in: routeENU), dist <= 22.0 {
                let c = coordinates[idx]
                if isNarrow {
                    result.append(Hazard(
                        type: .narrow,
                        severity: .medium,
                        s: distancesS[idx],
                        latitude: c.latitude,
                        longitude: c.longitude,
                        sources: provenance,
                        confidence: 0.80
                    ))
                }
                if isRough {
                    result.append(Hazard(
                        type: .roughRoad,
                        severity: (smooth == "horrible" || smooth == "very_horrible") ? .high : .medium,
                        s: distancesS[idx],
                        length: 60.0,
                        latitude: c.latitude,
                        longitude: c.longitude,
                        sources: provenance,
                        confidence: 0.78
                    ))
                }
            }
        }

        return result
    }

    private func parseRoadAttributes(from tags: [String: String]) -> SampleRoadAttributes {
        let surface = mapSurface(tags["surface"])
        let width = parseMeters(tags["width"])
        let lanes = tags["lanes"].flatMap(Int.init)
        let maxSpeed = parseSpeedKmh(tags["maxspeed"])
        let isBridge = (tags["bridge"] != nil && tags["bridge"] != "no")
        let isTunnel = (tags["tunnel"] != nil && tags["tunnel"] != "no")
        let isLit: Bool? = tags["lit"].map { $0 == "yes" }
        return SampleRoadAttributes(
            surface: surface,
            widthMeters: width,
            lanes: lanes,
            maxSpeedKmh: maxSpeed,
            isBridge: isBridge,
            isTunnel: isTunnel,
            isForestShaded: false,
            isLit: isLit
        )
    }

    private func mapSurface(_ raw: String?) -> SurfaceType {
        guard let s = raw?.lowercased() else { return .asphalt }
        switch s {
        case "asphalt", "paved", "chipseal", "bitumen": return .asphalt
        case "concrete", "concrete:plates", "concrete:lanes": return .concrete
        case "cobblestone", "sett", "paving_stones", "unhewn_cobblestone": return .cobblestone
        case "gravel", "fine_gravel", "compacted", "pebblestone": return .gravel
        case "dirt", "earth", "ground", "mud", "unpaved", "grass": return .dirt
        case "sand": return .sand
        case "snow": return .snow
        case "ice": return .ice
        default: return .unknown
        }
    }

    private func parseMeters(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let cleaned = raw
            .lowercased()
            .replacingOccurrences(of: "meters", with: "")
            .replacingOccurrences(of: "m", with: "")
            .replacingOccurrences(of: ",", with: ".")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(cleaned)
    }

    private func parseSpeedKmh(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("mph") {
            let num = trimmed.replacingOccurrences(of: "mph", with: "").trimmingCharacters(in: .whitespaces)
            return Double(num).map { $0 * 1.60934 }
        }
        return Double(trimmed.replacingOccurrences(of: "km/h", with: "").trimmingCharacters(in: .whitespaces))
    }

    private func minDistanceToPolyline(_ pt: ENUCoordinate, polyline: [ENUCoordinate]) -> Double {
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

    private func nearestSampleIndex(to pt: ENUCoordinate, in route: [ENUCoordinate]) -> (Int, Double)? {
        guard !route.isEmpty else { return nil }
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for i in 0..<route.count {
            let d = hypot(pt.east - route[i].east, pt.north - route[i].north)
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        return (bestIdx, bestDist)
    }

    private func unavailableResult(count: Int, detail: String) -> OSMEnrichmentResult {
        OSMEnrichmentResult(
            sampleAttributes: [SampleRoadAttributes](repeating: SampleRoadAttributes(), count: count),
            hazards: [],
            status: SourceStatus(
                layer: "osm",
                primarySource: .osm,
                activeSource: nil,
                state: .unavailable,
                coverageRatio: 0.0,
                detail: detail
            )
        )
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
