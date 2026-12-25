import CoreGeo
import Foundation
import SensorFusion

// MARK: - Live OSM Local Road Graph Service (Free Ride & Waze-Class Snap-to-Road)

/// Fetches a 2.2 km radius drivable road graph around the vehicle from OpenStreetMap Overpass,
/// splits every way at shared intersection nodes so `LocalRoadGraph.outgoingCandidates` connects
/// junctions accurately, and caches tiles cleanly to minimize network traffic while driving.
public actor LocalRoadGraphService {
    private let overpassURL = URL(string: "https://overpass-api.de/api/interpreter")!
    private let session: URLSession

    private var cachedCenter: GeoCoordinate?
    private var cachedGraph: LocalRoadGraph?
    private var cachedAt: Date = .distantPast
    private let reuseDistanceMeters: Double = 900.0
    private let cacheMaxAgeSeconds: TimeInterval = 600.0

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 12.0
        self.session = URLSession(configuration: cfg)
    }

    /// Returns a cached or freshly fetched `LocalRoadGraph` covering ~2.2 km around `center`.
    public func graph(around center: GeoCoordinate, forceRefresh: Bool = false) async -> LocalRoadGraph? {
        let now = Date()
        if !forceRefresh,
           let cached = cachedGraph,
           let prevCenter = cachedCenter,
           now.timeIntervalSince(cachedAt) < cacheMaxAgeSeconds,
           GeoMath.haversineDistance(from: prevCenter, to: center) < reuseDistanceMeters {
            return cached
        }

        let query = String(
            format: """
            [out:json][timeout:10];
            way["highway"~"motorway|trunk|primary|secondary|tertiary|unclassified|residential|living_street|service"](around:2200,%.5f,%.5f);
            (._;>;);
            out body;
            """,
            center.latitude,
            center.longitude
        )

        var comps = URLComponents()
        comps.queryItems = [URLQueryItem(name: "data", value: query)]
        guard let encoded = comps.percentEncodedQuery else { return cachedGraph }

        var req = URLRequest(url: overpassURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("RallyCopilot-iOS/0.9 (ODbL compliant)", forHTTPHeaderField: "User-Agent")
        req.httpBody = Data(encoded.utf8)

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return cachedGraph
            }
            let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
            let built = Self.buildGraph(from: decoded.elements)
            if !built.edges.isEmpty {
                cachedCenter = center
                cachedGraph = built
                cachedAt = now
                return built
            }
            return cachedGraph
        } catch {
            return cachedGraph
        }
    }

    /// Builds an offline connected demo `LocalRoadGraph` from a GPX/track polyline by splitting it
    /// into ~350 m connected road edges so Free Ride simulation & `-UITestMode` exercise the exact
    /// same MPP prediction, orthogonal snap-to-road, and curve compilation pipeline.
    public static func buildDemoGraph(
        from points: [RawTrackPoint],
        roadRef: String = "D2566",
        roadName: String = "Route du Col de Turini",
        maxSpeedKmh: Int = 70
    ) -> LocalRoadGraph {
        guard points.count >= 2 else { return LocalRoadGraph() }
        var edges: [RoadGraphEdge] = []
        var segmentCoords: [GeoCoordinate] = [points[0].coordinate]
        var segDist = 0.0
        var nodeCounter = 0

        for i in 1..<points.count {
            let prev = points[i - 1].coordinate
            let curr = points[i].coordinate
            segDist += GeoMath.haversineDistance(from: prev, to: curr)
            segmentCoords.append(curr)

            if segDist >= 350.0 || i == points.count - 1 {
                let startNode = "demo_n_\(nodeCounter)"
                let endNode = "demo_n_\(nodeCounter + 1)"
                edges.append(RoadGraphEdge(
                    id: "demo_e_\(nodeCounter)",
                    startNodeId: startNode,
                    endNodeId: endNode,
                    coordinates: segmentCoords,
                    roadClass: .secondary,
                    refCode: roadRef,
                    name: roadName,
                    isOneWay: false,
                    isRoundabout: false,
                    surface: .asphalt,
                    maxSpeedKmh: maxSpeedKmh
                ))
                nodeCounter += 1
                segmentCoords = [curr]
                segDist = 0.0
            }
        }
        return LocalRoadGraph(edges: edges)
    }

    // MARK: - Overpass Intersection Splitting & Decoding

    private struct OverpassResponse: Decodable {
        let elements: [OverpassElement]
    }

    private struct OverpassElement: Decodable {
        let type: String
        let id: Int64
        let lat: Double?
        let lon: Double?
        let nodes: [Int64]?
        let tags: [String: String]?
    }

    private static func buildGraph(from elements: [OverpassElement]) -> LocalRoadGraph {
        var nodeCoords: [Int64: GeoCoordinate] = [:]
        var ways: [(id: Int64, nodes: [Int64], tags: [String: String])] = []
        var nodeRefCounts: [Int64: Int] = [:]

        for el in elements {
            if el.type == "node", let lat = el.lat, let lon = el.lon {
                nodeCoords[el.id] = GeoCoordinate(latitude: lat, longitude: lon)
            } else if el.type == "way", let nodes = el.nodes, nodes.count >= 2, let tags = el.tags, tags["highway"] != nil {
                ways.append((el.id, nodes, tags))
                for nid in nodes {
                    nodeRefCounts[nid, default: 0] += 1
                }
            }
        }

        var edges: [RoadGraphEdge] = []
        edges.reserveCapacity(ways.count * 2)

        for way in ways {
            guard let hw = way.tags["highway"] else { continue }
            let roadClass = mapRoadClass(hw)
            let isOneWay = way.tags["oneway"] == "yes" || way.tags["oneway"] == "1" || way.tags["junction"] == "roundabout"
            let isRoundabout = way.tags["junction"] == "roundabout" || way.tags["junction"] == "circular"
            let surface = mapSurface(way.tags["surface"])
            let maxSpeed = resolveSpeedLimit(maxspeedTag: way.tags["maxspeed"], highwayClass: hw)
            let refCode = way.tags["ref"]?.split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) }
            let name = way.tags["name"]

            // Split way into clean sub-edges at every interior node shared by >= 2 ways
            var startIdx = 0
            let nodeIds = way.nodes
            for i in 1..<nodeIds.count {
                let isEnd = (i == nodeIds.count - 1)
                let isIntersection = (nodeRefCounts[nodeIds[i], default: 0] >= 2)
                if isEnd || isIntersection {
                    let subNodeIds = Array(nodeIds[startIdx...i])
                    let coords = subNodeIds.compactMap { nodeCoords[$0] }
                    if coords.count >= 2, let firstNode = subNodeIds.first, let lastNode = subNodeIds.last {
                        edges.append(RoadGraphEdge(
                            id: "\(way.id)_\(startIdx)_\(i)",
                            startNodeId: String(firstNode),
                            endNodeId: String(lastNode),
                            coordinates: coords,
                            roadClass: roadClass,
                            refCode: refCode,
                            name: name,
                            isOneWay: isOneWay,
                            isRoundabout: isRoundabout,
                            surface: surface,
                            maxSpeedKmh: maxSpeed
                        ))
                    }
                    startIdx = i
                }
            }
        }

        return LocalRoadGraph(edges: edges)
    }

    private static func mapRoadClass(_ highway: String) -> RoadClass {
        switch highway {
        case "motorway", "motorway_link", "trunk", "trunk_link": return .trunk
        case "primary", "primary_link": return .primary
        case "secondary", "secondary_link": return .secondary
        case "tertiary", "tertiary_link": return .tertiary
        case "unclassified": return .unclassified
        case "residential", "living_street": return .residential
        default: return .serviceOrParking
        }
    }

    private static func mapSurface(_ raw: String?) -> SurfaceType {
        guard let s = raw?.lowercased() else { return .asphalt }
        if s.contains("asphalt") || s.contains("tarmac") || s.contains("paved") { return .asphalt }
        if s.contains("concrete") { return .concrete }
        if s.contains("cobble") || s.contains("sett") { return .cobblestone }
        if s.contains("gravel") || s.contains("fine_gravel") || s.contains("compacted") { return .gravel }
        if s.contains("dirt") || s.contains("earth") || s.contains("unpaved") { return .dirt }
        return .unknown
    }

    private static func resolveSpeedLimit(maxspeedTag: String?, highwayClass: String) -> Int? {
        if let raw = maxspeedTag?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
            switch raw {
            case "fr:urban": return 50
            case "fr:rural": return 80
            case "fr:motorway": return 130
            case "fr:trunk": return 110
            case "fr:zone30": return 30
            default:
                let digits = raw.replacingOccurrences(of: "km/h", with: "").trimmingCharacters(in: .whitespaces)
                if let val = Int(digits), val >= 10 && val <= 150 {
                    return val
                }
            }
        }
        switch highwayClass {
        case "motorway": return 130
        case "motorway_link", "trunk_link": return 70
        case "trunk": return 110
        case "primary", "secondary", "tertiary", "unclassified": return 80
        case "residential": return 50
        case "living_street": return 30
        default: return nil
        }
    }
}
