import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Planned Route Candidate & Result

public struct PlannedRouteCandidate: Hashable, Sendable, Identifiable {
    public var id: UUID
    public var label: String
    public var sourceRouter: String
    public var points: [RawTrackPoint]
    public var navigationSteps: [NavigationStep]
    public var distanceMeters: Double
    public var durationSeconds: Double
    /// Cumulative turning degrees per kilometer (higher = more winding scenic backroads!).
    public var sinuosityDegPerKm: Double
    public var isSmallRoadsChoice: Bool

    public init(
        id: UUID = UUID(),
        label: String,
        sourceRouter: String,
        points: [RawTrackPoint],
        navigationSteps: [NavigationStep],
        distanceMeters: Double,
        durationSeconds: Double,
        sinuosityDegPerKm: Double,
        isSmallRoadsChoice: Bool
    ) {
        self.id = id
        self.label = label
        self.sourceRouter = sourceRouter
        self.points = points
        self.navigationSteps = navigationSteps
        self.distanceMeters = distanceMeters
        self.durationSeconds = durationSeconds
        self.sinuosityDegPerKm = sinuosityDegPerKm
        self.isSmallRoadsChoice = isSmallRoadsChoice
    }
}

public enum RoutePlannerError: Error, LocalizedError, Sendable, Equatable {
    case insufficientStops
    case routingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .insufficientStops:
            return "Définis au moins un point de départ et une destination."
        case .routingFailed(let msg):
            return "Calcul d'itinéraire impossible : \(msg)"
        }
    }
}

// MARK: - Encoded Polyline Decoder (Valhalla Precision 6 & Google/OSRM Precision 5)

public enum PolylineCodec {
    public static func decode(_ encoded: String, precision: Int = 6) -> [GeoCoordinate] {
        let factor = pow(10.0, Double(precision))
        let bytes = Array(encoded.utf8)
        var index = 0
        var lat = 0
        var lon = 0
        var coords: [GeoCoordinate] = []

        while index < bytes.count {
            guard let dLat = decodeNextDelta(bytes, index: &index),
                  let dLon = decodeNextDelta(bytes, index: &index) else { break }
            lat += dLat
            lon += dLon
            coords.append(GeoCoordinate(
                latitude: Double(lat) / factor,
                longitude: Double(lon) / factor
            ))
        }
        return coords
    }

    private static func decodeNextDelta(_ bytes: [UInt8], index: inout Int) -> Int? {
        var result = 0
        var shift = 0
        while index < bytes.count {
            let b = Int(bytes[index]) - 63
            index += 1
            result |= (b & 0x1F) << shift
            shift += 5
            if b < 0x20 {
                return (result & 1) != 0 ? ~(result >> 1) : (result >> 1)
            }
        }
        return nil
    }
}

// MARK: - A -> B (+ Detours) Route Planner with "Petites Routes" Engine

/// Plans multi-stop driving routes (Start -> Detours -> Destination) using:
/// 1. **Valhalla OpenStreetMap Router** (primary: true `use_highways` / `use_tolls` small-road costing + French maneuvers + alternates)
/// 2. **OSRM Public Router** (automatic fallback if Valhalla is unreachable)
///
/// When `options.preferSmallRoads == true`, requests both scenic small-road routes and a direct baseline,
/// scores candidates by road sinuosity (`deg/km`), and selects the best winding backroad whose travel time
/// remains within `options.maxReasonableDetourRatio` (e.g. +30% max vs direct route).
public struct RoutePlannerService: Sendable {
    public var valhallaURL: URL
    public var osrmBaseURL: URL
    public var httpClient: any HTTPClient

    public init(
        valhallaURL: URL = URL(string: "https://valhalla1.openstreetmap.de/route")!,
        osrmBaseURL: URL = URL(string: "https://router.project-osrm.org/route/v1/driving")!,
        httpClient: any HTTPClient = URLSessionHTTPClient()
    ) {
        self.valhallaURL = valhallaURL
        self.osrmBaseURL = osrmBaseURL
        self.httpClient = httpClient
    }

    /// Computes the optimal route (and available alternates) between `start`, optional `detours`, and `destination`.
    public func planRoute(
        start: RoutePlanStop,
        detours: [RoutePlanStop] = [],
        destination: RoutePlanStop,
        options: RoutePlanOptions = .standard
    ) async throws -> [PlannedRouteCandidate] {
        let allStops = [start] + detours + [destination]
        guard allStops.count >= 2 else { throw RoutePlannerError.insufficientStops }

        // 1. Try Valhalla first (supports true `use_highways` small-roads costing + native French maneuvers)
        if let valhallaCandidates = await planViaValhalla(stops: allStops, options: options),
           !valhallaCandidates.isEmpty {
            return rankCandidates(valhallaCandidates, options: options)
        }

        // 2. Automatic fallback to OSRM
        if let osrmCandidates = await planViaOSRM(stops: allStops, options: options),
           !osrmCandidates.isEmpty {
            return rankCandidates(osrmCandidates, options: options)
        }

        throw RoutePlannerError.routingFailed("Serveurs de routage temporairement indisponibles.")
    }

    /// Computes road sinuosity in cumulative turning degrees per kilometer (`sum |Δθ| / km`).
    public static func computeSinuosityDegPerKm(coords: [GeoCoordinate]) -> Double {
        guard coords.count >= 4 else { return 0.0 }
        let proj = LocalENUProjection(origin: coords[0])
        let pts = coords.map { proj.toENU($0) }
        var totalDist = 0.0
        var totalTurnRad = 0.0
        var prevAngle: Double?

        for i in 1..<pts.count {
            let de = pts[i].east - pts[i - 1].east
            let dn = pts[i].north - pts[i - 1].north
            let segLen = hypot(de, dn)
            guard segLen >= 3.0 else { continue }
            totalDist += segLen
            let angle = atan2(dn, de)
            if let prev = prevAngle {
                let d = abs(GeoMath.wrapRadians(angle - prev))
                if d < 2.6 { // ignore 180° digitization glitches
                    totalTurnRad += d
                }
            }
            prevAngle = angle
        }
        guard totalDist >= 50.0 else { return 0.0 }
        let km = totalDist / 1000.0
        return (totalTurnRad * 180.0 / .pi) / km
    }

    /// Selects and orders route candidates: when `preferSmallRoads` is active, promotes the most
    /// winding small-road option as #1 ONLY IF its duration stays within `maxReasonableDetourRatio`
    /// of the fastest route.
    public func rankCandidates(
        _ candidates: [PlannedRouteCandidate],
        options: RoutePlanOptions
    ) -> [PlannedRouteCandidate] {
        guard candidates.count > 1 else { return candidates }
        let fastestDuration = candidates.map(\.durationSeconds).min() ?? 1.0

        if !options.preferSmallRoads {
            return candidates.sorted { $0.durationSeconds < $1.durationSeconds }
        }

        let maxAllowedDuration = fastestDuration * options.maxReasonableDetourRatio
        return candidates.sorted { lhs, rhs in
            let lReasonable = lhs.durationSeconds <= maxAllowedDuration
            let rReasonable = rhs.durationSeconds <= maxAllowedDuration
            if lReasonable != rReasonable { return lReasonable }

            // Among reasonable routes, reward small-road preference + sinuosity penalized mildly by extra time
            let lDetour = max(1.0, lhs.durationSeconds / max(1.0, fastestDuration))
            let rDetour = max(1.0, rhs.durationSeconds / max(1.0, fastestDuration))
            let lScore = (lhs.sinuosityDegPerKm + (lhs.isSmallRoadsChoice ? 90.0 : 0.0)) / pow(lDetour, 1.35)
            let rScore = (rhs.sinuosityDegPerKm + (rhs.isSmallRoadsChoice ? 90.0 : 0.0)) / pow(rDetour, 1.35)
            return lScore > rScore
        }
    }

    // MARK: - Valhalla Router Implementation

    private struct ValhallaResponse: Decodable {
        struct Trip: Decodable {
            struct Summary: Decodable {
                let length: Double // km
                let time: Double   // seconds
            }
            struct Leg: Decodable {
                struct Maneuver: Decodable {
                    let type: Int
                    let instruction: String
                    let length: Double // km
                    let time: Double   // seconds
                    let begin_shape_index: Int
                    let street_names: [String]?
                    let roundabout_exit_count: Int?
                }
                let shape: String
                let maneuvers: [Maneuver]
            }
            let summary: Summary
            let legs: [Leg]
        }
        struct AlternateWrapper: Decodable {
            let trip: Trip
        }
        let trip: Trip
        let alternates: [AlternateWrapper]?
    }

    private func planViaValhalla(
        stops: [RoutePlanStop],
        options: RoutePlanOptions
    ) async -> [PlannedRouteCandidate]? {
        // When preferSmallRoads is ON, query BOTH a scenic small-road route AND a fast direct baseline
        // in parallel so we can enforce `maxReasonableDetourRatio` rigorously!
        if options.preferSmallRoads {
            async let smallTask = queryValhallaSingle(
                stops: stops,
                useHighways: 0.04,
                useTolls: 0.0,
                alternates: 2,
                language: options.languageCode,
                label: "Petites routes",
                isSmallRoads: true
            )
            async let directTask = queryValhallaSingle(
                stops: stops,
                useHighways: options.avoidMotorways ? 0.15 : 0.90,
                useTolls: options.avoidTolls ? 0.0 : 0.85,
                alternates: 0,
                language: options.languageCode,
                label: "Itinéraire direct",
                isSmallRoads: false
            )
            let (smallList, directList) = await (smallTask, directTask)
            let combined = (smallList ?? []) + (directList ?? [])
            return combined.isEmpty ? nil : deduplicateCandidates(combined)
        } else {
            return await queryValhallaSingle(
                stops: stops,
                useHighways: options.avoidMotorways ? 0.10 : 0.95,
                useTolls: options.avoidTolls ? 0.0 : 0.90,
                alternates: 1,
                language: options.languageCode,
                label: "Itinéraire principal",
                isSmallRoads: false
            )
        }
    }

    private func queryValhallaSingle(
        stops: [RoutePlanStop],
        useHighways: Double,
        useTolls: Double,
        alternates: Int,
        language: String,
        label: String,
        isSmallRoads: Bool
    ) async -> [PlannedRouteCandidate]? {
        let locations: [[String: Any]] = stops.enumerated().map { idx, stop in
            let isTerminal = (idx == 0 || idx == stops.count - 1)
            return [
                "lat": stop.coordinate.latitude,
                "lon": stop.coordinate.longitude,
                "type": isTerminal ? "break" : "through",
            ]
        }
        let payload: [String: Any] = [
            "locations": locations,
            "costing": "auto",
            "costing_options": [
                "auto": [
                    "use_highways": useHighways,
                    "use_tolls": useTolls,
                    "use_tracks": 0.0,
                    "use_ferry": 0.0,
                ],
            ],
            "directions_options": [
                "units": "kilometers",
                "language": language,
            ],
            "alternates": alternates,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }

        let req = HTTPRequest(
            url: valhallaURL,
            method: "POST",
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json",
                "User-Agent": "RallyCopilot-iOS/0.8",
            ],
            body: body,
            timeoutSeconds: 12.0
        )

        do {
            let res = try await httpClient.send(req)
            guard res.isSuccess else { return nil }
            let decoded = try JSONDecoder().decode(ValhallaResponse.self, from: res.body)
            var out: [PlannedRouteCandidate] = []
            out.append(convertValhallaTrip(decoded.trip, label: label, isSmallRoads: isSmallRoads))
            if let alts = decoded.alternates {
                for (i, alt) in alts.enumerated() {
                    out.append(convertValhallaTrip(
                        alt.trip,
                        label: isSmallRoads ? "Petites routes (alt. \(i + 1))" : "Alternative \(i + 1)",
                        isSmallRoads: isSmallRoads
                    ))
                }
            }
            return out
        } catch {
            return nil
        }
    }

    private func convertValhallaTrip(
        _ trip: ValhallaResponse.Trip,
        label: String,
        isSmallRoads: Bool
    ) -> PlannedRouteCandidate {
        var allCoords: [GeoCoordinate] = []
        var steps: [NavigationStep] = []
        var cumulativeS = 0.0

        for leg in trip.legs {
            let legCoords = PolylineCodec.decode(leg.shape, precision: 6)
            // Compute cumulative distances along legCoords for exact maneuver distanceS
            var legCum = [Double](repeating: 0.0, count: legCoords.count)
            for i in 1..<legCoords.count {
                legCum[i] = legCum[i - 1] + GeoMath.haversineDistance(from: legCoords[i - 1], to: legCoords[i])
            }

            for m in leg.maneuvers {
                let idx = min(max(0, m.begin_shape_index), max(0, legCoords.count - 1))
                let coord = legCoords.isEmpty ? GeoCoordinate(latitude: 0, longitude: 0) : legCoords[idx]
                let stepS = cumulativeS + (idx < legCum.count ? legCum[idx] : 0.0)
                steps.append(NavigationStep(
                    distanceS: stepS,
                    maneuver: mapValhallaManeuver(m.type),
                    instructionText: m.instruction,
                    streetName: m.street_names?.first,
                    exitNumber: m.roundabout_exit_count,
                    lengthMeters: m.length * 1000.0,
                    durationSeconds: m.time,
                    coordinate: coord
                ))
            }

            if allCoords.isEmpty {
                allCoords.append(contentsOf: legCoords)
            } else {
                allCoords.append(contentsOf: legCoords.dropFirst())
            }
            cumulativeS += legCum.last ?? 0.0
        }

        let sinuosity = Self.computeSinuosityDegPerKm(coords: allCoords)
        return PlannedRouteCandidate(
            label: label,
            sourceRouter: "Valhalla OSM",
            points: allCoords.map { RawTrackPoint(coordinate: $0) },
            navigationSteps: steps,
            distanceMeters: trip.summary.length * 1000.0,
            durationSeconds: trip.summary.time,
            sinuosityDegPerKm: sinuosity,
            isSmallRoadsChoice: isSmallRoads
        )
    }

    private func mapValhallaManeuver(_ code: Int) -> NavigationManeuverType {
        switch code {
        case 1, 2, 3: return .depart
        case 4, 5, 6: return .arrive
        case 7, 8: return .straight
        case 9: return .slightRight
        case 10: return .turnRight
        case 11: return .sharpRight
        case 12, 13: return .uTurn
        case 14: return .sharpLeft
        case 15: return .turnLeft
        case 16: return .slightLeft
        case 23, 25: return .keepRight
        case 24: return .keepLeft
        case 26, 27: return .roundabout
        default: return .straight
        }
    }

    // MARK: - OSRM Fallback Implementation

    private struct OSRMResponse: Decodable {
        struct Route: Decodable {
            struct Leg: Decodable {
                struct Step: Decodable {
                    struct Maneuver: Decodable {
                        let type: String
                        let modifier: String?
                        let location: [Double]
                        let exit: Int?
                    }
                    let name: String?
                    let distance: Double
                    let duration: Double
                    let maneuver: Maneuver
                }
                let steps: [Step]
            }
            let geometry: String
            let distance: Double
            let duration: Double
            let legs: [Leg]
        }
        let routes: [Route]
    }

    private func planViaOSRM(
        stops: [RoutePlanStop],
        options: RoutePlanOptions
    ) async -> [PlannedRouteCandidate]? {
        let coordStr = stops.map { String(format: "%.6f,%.6f", $0.coordinate.longitude, $0.coordinate.latitude) }.joined(separator: ";")
        guard let url = URL(string: "\(osrmBaseURL.absoluteString)/\(coordStr)?overview=full&geometries=polyline6&steps=true&alternatives=true") else {
            return nil
        }

        do {
            let res = try await httpClient.send(HTTPRequest(url: url, timeoutSeconds: 10.0))
            guard res.isSuccess else { return nil }
            let decoded = try JSONDecoder().decode(OSRMResponse.self, from: res.body)

            return decoded.routes.enumerated().map { idx, route in
                let coords = PolylineCodec.decode(route.geometry, precision: 6)
                var steps: [NavigationStep] = []
                var runningS = 0.0
                for leg in route.legs {
                    for st in leg.steps {
                        let lat = st.maneuver.location.count >= 2 ? st.maneuver.location[1] : 0.0
                        let lon = st.maneuver.location.count >= 2 ? st.maneuver.location[0] : 0.0
                        let mType = mapOSRMManeuver(type: st.maneuver.type, modifier: st.maneuver.modifier)
                        let text = formatFrenchOSRMStep(type: mType, street: st.name, exit: st.maneuver.exit)
                        steps.append(NavigationStep(
                            distanceS: runningS,
                            maneuver: mType,
                            instructionText: text,
                            streetName: st.name,
                            exitNumber: st.maneuver.exit,
                            lengthMeters: st.distance,
                            durationSeconds: st.duration,
                            coordinate: GeoCoordinate(latitude: lat, longitude: lon)
                        ))
                        runningS += st.distance
                    }
                }
                let sinuosity = Self.computeSinuosityDegPerKm(coords: coords)
                return PlannedRouteCandidate(
                    label: idx == 0 ? "Itinéraire principal" : "Alternative \(idx)",
                    sourceRouter: "OSRM OSM",
                    points: coords.map { RawTrackPoint(coordinate: $0) },
                    navigationSteps: steps,
                    distanceMeters: route.distance,
                    durationSeconds: route.duration,
                    sinuosityDegPerKm: sinuosity,
                    isSmallRoadsChoice: idx > 0 && options.preferSmallRoads
                )
            }
        } catch {
            return nil
        }
    }

    private func mapOSRMManeuver(type: String, modifier: String?) -> NavigationManeuverType {
        if type == "depart" { return .depart }
        if type == "arrive" { return .arrive }
        if type == "roundabout" || type == "rotary" { return .roundabout }
        switch modifier {
        case "left": return .turnLeft
        case "right": return .turnRight
        case "slight left": return .slightLeft
        case "slight right": return .slightRight
        case "sharp left": return .sharpLeft
        case "sharp right": return .sharpRight
        case "uturn": return .uTurn
        default: return .straight
        }
    }

    private func formatFrenchOSRMStep(type: NavigationManeuverType, street: String?, exit: Int?) -> String {
        let road = (street?.isEmpty == false) ? " sur \(street!)" : ""
        switch type {
        case .depart: return "Départ\(road)"
        case .arrive: return "Vous êtes arrivé à destination"
        case .turnLeft: return "Tournez à gauche\(road)"
        case .turnRight: return "Tournez à droite\(road)"
        case .slightLeft: return "Serrez légèrement à gauche\(road)"
        case .slightRight: return "Serrez légèrement à droite\(road)"
        case .sharpLeft: return "Tournez fortement à gauche\(road)"
        case .sharpRight: return "Tournez fortement à droite\(road)"
        case .keepLeft: return "Restez à gauche\(road)"
        case .keepRight: return "Restez à droite\(road)"
        case .uTurn: return "Faites demi-tour"
        case .roundabout:
            if let exit { return "Au rond-point, prenez la \(exit == 1 ? "première" : "\(exit)e") sortie\(road)" }
            return "Prenez le rond-point\(road)"
        case .straight: return "Continuez tout droit\(road)"
        }
    }

    private func deduplicateCandidates(_ list: [PlannedRouteCandidate]) -> [PlannedRouteCandidate] {
        var unique: [PlannedRouteCandidate] = []
        for cand in list {
            let isDup = unique.contains { existing in
                abs(existing.distanceMeters - cand.distanceMeters) < 150.0
                    && abs(existing.durationSeconds - cand.durationSeconds) < 25.0
            }
            if !isDup {
                unique.append(cand)
            }
        }
        return unique
    }
}
