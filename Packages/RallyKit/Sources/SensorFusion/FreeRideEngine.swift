import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Mode 2 Route HMM / Viterbi 1D Map-Matcher (Switchback-Safe)

public struct RouteMatchResult: Hashable, Sendable {
    public var matchedS: Double
    public var lateralOffsetMeters: Double
    public var routeHeadingDegrees: Double
    public var isOffRoute: Bool
    /// Sub-meter continuously interpolated point snapped onto the route polyline segment.
    public var snappedCoordinate: GeoCoordinate?
    /// Absolute heading mismatch (degrees in 0...180) between vehicle heading and matched route tangent.
    public var routeHeadingAlignmentDegrees: Double

    public init(
        matchedS: Double,
        lateralOffsetMeters: Double,
        routeHeadingDegrees: Double,
        isOffRoute: Bool,
        snappedCoordinate: GeoCoordinate? = nil,
        routeHeadingAlignmentDegrees: Double = 0.0
    ) {
        self.matchedS = matchedS
        self.lateralOffsetMeters = lateralOffsetMeters
        self.routeHeadingDegrees = routeHeadingDegrees
        self.isOffRoute = isOffRoute
        self.snappedCoordinate = snappedCoordinate
        self.routeHeadingAlignmentDegrees = routeHeadingAlignmentDegrees
    }
}

/// Continuity-constrained probabilistic map-matcher for Mode 2 routes.
/// Uses an HMM emission score (spatial distance + heading alignment) combined with a
/// forward progression transition score so stacked switchbacks/hairpins never jump tiers.
public struct RouteMapMatcher: Sendable {
    private var lastMatchedS: Double?
    private var lastMatchedIndex: Int?
    private var lastTimestamp: Date?
    public var offRouteThresholdMeters: Double

    public init(offRouteThresholdMeters: Double = 55.0) {
        self.offRouteThresholdMeters = offRouteThresholdMeters
    }

    public mutating func reset() {
        lastMatchedS = nil
        lastMatchedIndex = nil
        lastTimestamp = nil
    }

    public mutating func match(
        pose: FusedVehicleState,
        origin: GeoCoordinate,
        samples: [RoadSample]
    ) -> RouteMatchResult? {
        guard !samples.isEmpty else { return nil }
        let proj = LocalENUProjection(origin: origin)
        let enu = proj.toENU(pose.coordinate)

        let expectedAdvance: Double?
        if let prevS = lastMatchedS, let prevT = lastTimestamp {
            let dt = max(0.0, pose.timestamp.timeIntervalSince(prevT))
            expectedAdvance = prevS + max(0.0, pose.speedMPS) * dt
        } else {
            expectedAdvance = nil
        }

        var bestIdx = 0
        var bestScore = -Double.greatestFiniteMagnitude
        var bestLateral = Double.greatestFiniteMagnitude

        let sigmaDist = max(8.0, pose.positionStdDevMeters * 1.5)
        let sigmaHeading = 38.0

        func scanRange(_ lo: Int, _ hi: Int) -> (idx: Int, score: Double, lateral: Double) {
            var localBestIdx = lo
            var localBestScore = -Double.greatestFiniteMagnitude
            var localBestLateral = Double.greatestFiniteMagnitude

            let invTwoSigmaDistSq = 1.0 / (2.0 * sigmaDist * sigmaDist)
            let invTwoSigmaHdgSq = 1.0 / (2.0 * sigmaHeading * sigmaHeading)

            for i in lo...hi {
                let s = samples[i]
                let de = enu.east - s.east
                let dn = enu.north - s.north
                let distSq = de * de + dn * dn
                if distSq > 32_400.0 && localBestScore > -1e8 { continue }

                var dHdg = (pose.headingDegrees - s.headingDegrees).truncatingRemainder(dividingBy: 360.0)
                if dHdg > 180.0 { dHdg -= 360.0 }
                if dHdg < -180.0 { dHdg += 360.0 }

                let emissionSpatial = -distSq * invTwoSigmaDistSq
                let emissionHeading = pose.speedMPS >= 2.0 ? -(dHdg * dHdg) * invTwoSigmaHdgSq : 0.0

                let transition: Double
                if let expS = expectedAdvance {
                    let dsErr = s.s - expS
                    let sigmaTrans = dsErr < -10.0 ? 12.0 : 35.0
                    transition = -(dsErr * dsErr) / (2.0 * sigmaTrans * sigmaTrans)
                } else {
                    transition = 0.0
                }

                let score = emissionSpatial + emissionHeading + transition
                if score > localBestScore {
                    localBestScore = score
                    localBestIdx = i
                    localBestLateral = distSq.squareRoot()
                }
            }
            return (localBestIdx, localBestScore, localBestLateral)
        }

        if let prevIdx = lastMatchedIndex, prevIdx >= 0 && prevIdx < samples.count {
            let winLo = max(0, prevIdx - 80)
            let winHi = min(samples.count - 1, prevIdx + 250)
            let windowed = scanRange(winLo, winHi)
            bestIdx = windowed.idx
            bestScore = windowed.score
            bestLateral = windowed.lateral
            if bestLateral > 40.0 {
                let full = scanRange(0, samples.count - 1)
                bestIdx = full.idx
                bestScore = full.score
                bestLateral = full.lateral
            }
        } else {
            let full = scanRange(0, samples.count - 1)
            bestIdx = full.idx
            bestScore = full.score
            bestLateral = full.lateral
        }

        let matched = samples[bestIdx]
        var finalS = matched.s
        var finalLateral = bestLateral
        var finalHeading = matched.headingDegrees
        var snappedCoord: GeoCoordinate? = GeoCoordinate(
            latitude: matched.latitude,
            longitude: matched.longitude,
            altitude: matched.elevation
        )

        // Sub-meter orthogonal projection onto the two adjacent segments around bestIdx
        let originAlt = origin.altitude ?? 0.0
        func projectOntoSegment(_ a: RoadSample, _ b: RoadSample) -> (s: Double, latDist: Double, heading: Double, coord: GeoCoordinate) {
            let vx = b.east - a.east
            let vy = b.north - a.north
            let lenSq = vx * vx + vy * vy
            let t = lenSq > 1e-9
                ? max(0.0, min(1.0, ((enu.east - a.east) * vx + (enu.north - a.north) * vy) / lenSq))
                : 0.0
            let pe = a.east + t * vx
            let pn = a.north + t * vy
            let pEle = a.elevation + t * (b.elevation - a.elevation)
            let ps = a.s + t * (b.s - a.s)
            let d = hypot(enu.east - pe, enu.north - pn)

            var dHdg = (b.headingDegrees - a.headingDegrees).truncatingRemainder(dividingBy: 360.0)
            if dHdg > 180.0 { dHdg -= 360.0 }
            if dHdg < -180.0 { dHdg += 360.0 }
            var h = (a.headingDegrees + t * dHdg).truncatingRemainder(dividingBy: 360.0)
            if h < 0.0 { h += 360.0 }

            let geo = proj.toGeodetic(ENUCoordinate(east: pe, north: pn, up: pEle - originAlt))
            return (ps, d, h, geo)
        }

        if samples.count >= 2 {
            var bestSeg: (s: Double, latDist: Double, heading: Double, coord: GeoCoordinate)?
            if bestIdx > 0 {
                bestSeg = projectOntoSegment(samples[bestIdx - 1], samples[bestIdx])
            }
            if bestIdx + 1 < samples.count {
                let fwd = projectOntoSegment(samples[bestIdx], samples[bestIdx + 1])
                if bestSeg == nil || fwd.latDist < bestSeg!.latDist {
                    bestSeg = fwd
                }
            }
            if let seg = bestSeg {
                finalS = seg.s
                finalLateral = seg.latDist
                finalHeading = seg.heading
                snappedCoord = seg.coord
            }
        }

        let effectiveOffRoute = min(75.0, max(offRouteThresholdMeters, pose.positionStdDevMeters * 2.5 + 24.0))
        let offRoute = finalLateral > effectiveOffRoute
        let headingAlignment = angularDiffDegrees(pose.headingDegrees, finalHeading)
        if !offRoute {
            lastMatchedS = finalS
            lastMatchedIndex = bestIdx
            lastTimestamp = pose.timestamp
        }

        return RouteMatchResult(
            matchedS: finalS,
            lateralOffsetMeters: finalLateral,
            routeHeadingDegrees: finalHeading,
            isOffRoute: offRoute,
            snappedCoordinate: snappedCoord,
            routeHeadingAlignmentDegrees: headingAlignment
        )
    }

    private func angularDiffDegrees(_ a: Double, _ b: Double) -> Double {
        var d = (a - b).truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        return abs(d)
    }
}

// MARK: - Mode 1 Free Ride Road Graph & Most Probable Path (MPP) Engine

public enum RoadClass: Int, Codable, Hashable, Sendable, Comparable {
    case serviceOrParking = 0
    case residential = 1
    case unclassified = 2
    case tertiary = 3
    case secondary = 4
    case primary = 5
    case trunk = 6

    public static func < (lhs: RoadClass, rhs: RoadClass) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct RoadGraphEdge: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var startNodeId: String
    public var endNodeId: String
    public var coordinates: [GeoCoordinate]
    public var roadClass: RoadClass
    public var refCode: String?
    public var name: String?
    public var isOneWay: Bool
    public var isRoundabout: Bool
    public var surface: SurfaceType
    public var maxSpeedKmh: Int?

    public init(
        id: String,
        startNodeId: String,
        endNodeId: String,
        coordinates: [GeoCoordinate],
        roadClass: RoadClass = .secondary,
        refCode: String? = nil,
        name: String? = nil,
        isOneWay: Bool = false,
        isRoundabout: Bool = false,
        surface: SurfaceType = .asphalt,
        maxSpeedKmh: Int? = nil
    ) {
        self.id = id
        self.startNodeId = startNodeId
        self.endNodeId = endNodeId
        self.coordinates = coordinates
        self.roadClass = roadClass
        self.refCode = refCode
        self.name = name
        self.isOneWay = isOneWay
        self.isRoundabout = isRoundabout
        self.surface = surface
        self.maxSpeedKmh = maxSpeedKmh
    }
}

public struct LocalRoadGraph: Codable, Hashable, Sendable {
    public var edges: [RoadGraphEdge]
    /// Edge IDs previously driven by the user (boosts MPP branch score).
    public var userHistoryEdgeIds: Set<String>

    public init(edges: [RoadGraphEdge] = [], userHistoryEdgeIds: Set<String> = []) {
        self.edges = edges
        self.userHistoryEdgeIds = userHistoryEdgeIds
    }

    public func outgoingCandidates(fromNodeId nodeId: String, excludingEdgeId: String) -> [(edge: RoadGraphEdge, reversed: Bool)] {
        var result: [(RoadGraphEdge, Bool)] = []
        for edge in edges where edge.id != excludingEdgeId {
            if edge.startNodeId == nodeId {
                result.append((edge, false))
            } else if !edge.isOneWay && edge.endNodeId == nodeId {
                result.append((edge, true))
            }
        }
        return result
    }
}

public struct RoadSnapResult: Hashable, Sendable {
    public var edgeId: String
    public var snappedCoordinate: GeoCoordinate
    public var snappedHeadingDegrees: Double
    public var lateralOffsetMeters: Double
    public var roadName: String?
    public var roadRef: String?
    public var roadClass: RoadClass
    public var maxSpeedKmh: Int?
    public var isParkingOrService: Bool

    public init(
        edgeId: String,
        snappedCoordinate: GeoCoordinate,
        snappedHeadingDegrees: Double,
        lateralOffsetMeters: Double,
        roadName: String?,
        roadRef: String?,
        roadClass: RoadClass,
        maxSpeedKmh: Int?,
        isParkingOrService: Bool
    ) {
        self.edgeId = edgeId
        self.snappedCoordinate = snappedCoordinate
        self.snappedHeadingDegrees = snappedHeadingDegrees
        self.lateralOffsetMeters = lateralOffsetMeters
        self.roadName = roadName
        self.roadRef = roadRef
        self.roadClass = roadClass
        self.maxSpeedKmh = maxSpeedKmh
        self.isParkingOrService = isParkingOrService
    }
}

public struct FreeRideHorizon: Hashable, Sendable {
    public var predictedEdgeIds: [String]
    public var predictedHorizonMeters: Double
    public var hasAmbiguousForkAhead: Bool
    public var upcomingRoundaboutDistanceMeters: Double?
    public var isPausedOnParkingOrOffRoad: Bool
    public var paceNotes: [PaceNote]
    public var triggeredCustomCalls: [TriggeredCustomCall]
    public var horizonSamples: [RoadSample]
    public var snappedCoordinate: GeoCoordinate?
    public var snappedHeadingDegrees: Double?
    public var lateralOffsetMeters: Double?
    public var currentRoadName: String?
    public var currentRoadRef: String?
    public var currentSpeedLimitKmh: Int?

    public init(
        predictedEdgeIds: [String],
        predictedHorizonMeters: Double,
        hasAmbiguousForkAhead: Bool,
        upcomingRoundaboutDistanceMeters: Double?,
        isPausedOnParkingOrOffRoad: Bool,
        paceNotes: [PaceNote],
        triggeredCustomCalls: [TriggeredCustomCall],
        horizonSamples: [RoadSample] = [],
        snappedCoordinate: GeoCoordinate? = nil,
        snappedHeadingDegrees: Double? = nil,
        lateralOffsetMeters: Double? = nil,
        currentRoadName: String? = nil,
        currentRoadRef: String? = nil,
        currentSpeedLimitKmh: Int? = nil
    ) {
        self.predictedEdgeIds = predictedEdgeIds
        self.predictedHorizonMeters = predictedHorizonMeters
        self.hasAmbiguousForkAhead = hasAmbiguousForkAhead
        self.upcomingRoundaboutDistanceMeters = upcomingRoundaboutDistanceMeters
        self.isPausedOnParkingOrOffRoad = isPausedOnParkingOrOffRoad
        self.paceNotes = paceNotes
        self.triggeredCustomCalls = triggeredCustomCalls
        self.horizonSamples = horizonSamples
        self.snappedCoordinate = snappedCoordinate
        self.snappedHeadingDegrees = snappedHeadingDegrees
        self.lateralOffsetMeters = lateralOffsetMeters
        self.currentRoadName = currentRoadName
        self.currentRoadRef = currentRoadRef
        self.currentSpeedLimitKmh = currentSpeedLimitKmh
    }
}

/// Mode 1 Free Ride real-time predictor:
/// - Predicts the Most Probable Path (MPP) over a 400–800 m lookahead horizon using a weighted
///   junction heuristic (route `ref`, name, road class, deflection angle, one-way, history).
/// - Suppresses spam on roundabouts and parking lots.
/// - Compiles live `.fast` Savitzky-Golay pace notes + evaluates global `CustomCallWaypoint`s.
public struct FreeRideEngine: Sendable {
    public var horizonMeters: Double
    public var vehicle: VehicleProfile
    public var grip: GripProfile
    public var paceConfig: PaceNoteEngineConfig
    private var waypointEngine: CustomCallTriggerEngine
    private let pipeline = PaceNotePipeline()

    public init(
        horizonMeters: Double = 650.0,
        vehicle: VehicleProfile = .sportRoadCar,
        grip: GripProfile = .dryAsphalt,
        paceConfig: PaceNoteEngineConfig = .freeRide,
        audioLatencySeconds: Double = 0.25
    ) {
        self.horizonMeters = max(250.0, horizonMeters)
        self.vehicle = vehicle
        self.grip = grip
        self.paceConfig = paceConfig
        self.waypointEngine = CustomCallTriggerEngine(audioOutputLatencySeconds: audioLatencySeconds)
    }

    /// Waze-style logical snap-to-road onto the local OSM road graph using exact orthogonal segment
    /// projection, heading alignment, continuity bonus, and road-class preference.
    public func snapToRoad(
        pose: FusedVehicleState,
        graph: LocalRoadGraph,
        preferredEdgeId: String? = nil,
        maxSnapMeters: Double? = nil
    ) -> RoadSnapResult? {
        let limit = maxSnapMeters ?? min(50.0, max(35.0, pose.positionStdDevMeters * 2.2 + 18.0))
        guard let matched = bestEdgeProjection(
            pose: pose,
            graph: graph,
            preferredEdgeId: preferredEdgeId,
            maxDistanceMeters: limit,
            preferMainRoadClass: true
        ) else {
            return nil
        }
        return RoadSnapResult(
            edgeId: matched.edge.id,
            snappedCoordinate: matched.snappedCoordinate,
            snappedHeadingDegrees: matched.snappedHeadingDegrees,
            lateralOffsetMeters: matched.lateralOffsetMeters,
            roadName: matched.edge.name,
            roadRef: matched.edge.refCode,
            roadClass: matched.edge.roadClass,
            maxSpeedKmh: matched.edge.maxSpeedKmh,
            isParkingOrService: matched.edge.roadClass == .serviceOrParking
        )
    }

    /// Evaluates the current fused vehicle pose against the sliding `LocalRoadGraph` and global custom waypoints.
    public mutating func update(
        pose: FusedVehicleState,
        graph: LocalRoadGraph,
        globalWaypoints: [CustomCallWaypoint] = []
    ) -> FreeRideHorizon {
        // 1. Evaluate global custom waypoints regardless of map-graph availability
        let poseSnap = VehiclePoseSnapshot(
            coordinate: pose.coordinate,
            headingDegrees: pose.headingDegrees,
            speedMPS: pose.speedMPS,
            matchedRouteDistanceS: nil,
            timestamp: pose.timestamp
        )
        let firedWaypoints = waypointEngine.evaluate(pose: poseSnap, waypoints: globalWaypoints)

        // 2. Match vehicle onto nearest edge in the sliding graph via exact orthogonal projection
        let snapLimit = min(50.0, max(38.0, pose.positionStdDevMeters * 2.2 + 18.0))
        guard let matched = bestEdgeProjection(
            pose: pose,
            graph: graph,
            preferredEdgeId: nil,
            maxDistanceMeters: snapLimit,
            preferMainRoadClass: true
        ) else {
            return FreeRideHorizon(
                predictedEdgeIds: [],
                predictedHorizonMeters: 0.0,
                hasAmbiguousForkAhead: false,
                upcomingRoundaboutDistanceMeters: nil,
                isPausedOnParkingOrOffRoad: true,
                paceNotes: [],
                triggeredCustomCalls: firedWaypoints
            )
        }

        if matched.edge.roadClass == .serviceOrParking {
            return FreeRideHorizon(
                predictedEdgeIds: [matched.edge.id],
                predictedHorizonMeters: 0.0,
                hasAmbiguousForkAhead: false,
                upcomingRoundaboutDistanceMeters: nil,
                isPausedOnParkingOrOffRoad: true,
                paceNotes: [],
                triggeredCustomCalls: firedWaypoints,
                snappedCoordinate: matched.snappedCoordinate,
                snappedHeadingDegrees: matched.snappedHeadingDegrees,
                lateralOffsetMeters: matched.lateralOffsetMeters,
                currentRoadName: matched.edge.name,
                currentRoadRef: matched.edge.refCode,
                currentSpeedLimitKmh: matched.edge.maxSpeedKmh
            )
        }

        // 3. Walk Most Probable Path (MPP) forward up to `horizonMeters`
        var pathPoints: [RawTrackPoint] = [
            RawTrackPoint(coordinate: matched.snappedCoordinate, surface: matched.edge.surface),
        ]
        var visitedEdgeIds: [String] = [matched.edge.id]
        var totalDist = 0.0
        var ambiguousFork = false
        var roundaboutDist: Double?

        let startCoords = matched.reversed ? Array(matched.edge.coordinates.reversed()) : matched.edge.coordinates
        let nextIdx = min(max(0, matched.nextVertexIndex), max(0, startCoords.count - 1))
        for i in nextIdx..<startCoords.count {
            let pt = startCoords[i]
            if let prev = pathPoints.last {
                let d = GeoMath.haversineDistance(from: prev.coordinate, to: pt)
                if d < 0.2 { continue }
                totalDist += d
            }
            pathPoints.append(RawTrackPoint(coordinate: pt, surface: matched.edge.surface))
        }

        var currentEdge = matched.edge
        var currentEndNode = matched.reversed ? matched.edge.startNodeId : matched.edge.endNodeId
        var currentHeading = headingAtEnd(of: startCoords)

        // Build O(1) adjacency lookup once per horizon traversal for large graphs
        var visitedEdgeSet: Set<String> = [matched.edge.id]
        let adjacency: [String: [(edge: RoadGraphEdge, reversed: Bool)]]? = {
            guard graph.edges.count > 8 else { return nil }
            var map: [String: [(edge: RoadGraphEdge, reversed: Bool)]] = [:]
            map.reserveCapacity(graph.edges.count * 2)
            for edge in graph.edges {
                map[edge.startNodeId, default: []].append((edge, false))
                if !edge.isOneWay {
                    map[edge.endNodeId, default: []].append((edge, true))
                }
            }
            return map
        }()

        while totalDist < horizonMeters {
            let rawCandidates: [(edge: RoadGraphEdge, reversed: Bool)]
            if let adj = adjacency {
                rawCandidates = adj[currentEndNode] ?? []
            } else {
                rawCandidates = graph.outgoingCandidates(fromNodeId: currentEndNode, excludingEdgeId: currentEdge.id)
            }
            let candidates = rawCandidates.filter { $0.edge.id != currentEdge.id && !visitedEdgeSet.contains($0.edge.id) }
            guard !candidates.isEmpty else { break }

            // Score each candidate branch
            var scored: [(edge: RoadGraphEdge, reversed: Bool, score: Double)] = []
            for cand in candidates {
                let coords = cand.reversed ? Array(cand.edge.coordinates.reversed()) : cand.edge.coordinates
                let branchHeading = headingAtStart(of: coords)
                let deflection = angularDiffDegrees(currentHeading, branchHeading)

                var score = 0.0
                if let refA = currentEdge.refCode, let refB = cand.edge.refCode, refA == refB {
                    score += 40.0
                }
                if let nameA = currentEdge.name, let nameB = cand.edge.name, nameA == nameB {
                    score += 22.0
                }
                score += Double(cand.edge.roadClass.rawValue) * 6.0
                score -= deflection * 0.45 // penalize sharp turn-offs relative to straight continuation
                if graph.userHistoryEdgeIds.contains(cand.edge.id) {
                    score += 12.0
                }
                if cand.edge.roadClass == .serviceOrParking {
                    score -= 35.0
                }
                scored.append((cand.edge, cand.reversed, score))
            }
            scored.sort { $0.score > $1.score }

            if scored.count >= 2 && (scored[0].score - scored[1].score) < 8.0 {
                ambiguousFork = true
            }

            let chosen = scored[0]
            if chosen.edge.isRoundabout {
                roundaboutDist = totalDist
                break // Stop corner prediction at roundabout entry so we don't spam false turns!
            }

            visitedEdgeIds.append(chosen.edge.id)
            visitedEdgeSet.insert(chosen.edge.id)
            let nextCoords = chosen.reversed ? Array(chosen.edge.coordinates.reversed()) : chosen.edge.coordinates
            for pt in nextCoords.dropFirst() {
                if let prev = pathPoints.last {
                    totalDist += GeoMath.haversineDistance(from: prev.coordinate, to: pt)
                }
                pathPoints.append(RawTrackPoint(coordinate: pt, surface: chosen.edge.surface))
                if totalDist >= horizonMeters { break }
            }

            currentEdge = chosen.edge
            currentEndNode = chosen.reversed ? chosen.edge.startNodeId : chosen.edge.endNodeId
            currentHeading = headingAtEnd(of: nextCoords)
        }

        guard pathPoints.count >= 4, totalDist >= 40.0 else {
            return FreeRideHorizon(
                predictedEdgeIds: visitedEdgeIds,
                predictedHorizonMeters: totalDist,
                hasAmbiguousForkAhead: ambiguousFork,
                upcomingRoundaboutDistanceMeters: roundaboutDist,
                isPausedOnParkingOrOffRoad: false,
                paceNotes: [],
                triggeredCustomCalls: firedWaypoints,
                snappedCoordinate: matched.snappedCoordinate,
                snappedHeadingDegrees: matched.snappedHeadingDegrees,
                lateralOffsetMeters: matched.lateralOffsetMeters,
                currentRoadName: matched.edge.name,
                currentRoadRef: matched.edge.refCode,
                currentSpeedLimitKmh: matched.edge.maxSpeedKmh
            )
        }

        // 4. Fast Mode 1 compilation (< 1 ms Savitzky-Golay)
        let pkg = pipeline.compile(
            name: "Free Ride MPP",
            points: pathPoints,
            vehicle: vehicle,
            grip: grip,
            config: paceConfig
        )

        return FreeRideHorizon(
            predictedEdgeIds: visitedEdgeIds,
            predictedHorizonMeters: totalDist,
            hasAmbiguousForkAhead: ambiguousFork,
            upcomingRoundaboutDistanceMeters: roundaboutDist,
            isPausedOnParkingOrOffRoad: false,
            paceNotes: pkg.paceNotes,
            triggeredCustomCalls: firedWaypoints,
            horizonSamples: pkg.samples,
            snappedCoordinate: matched.snappedCoordinate,
            snappedHeadingDegrees: matched.snappedHeadingDegrees,
            lateralOffsetMeters: matched.lateralOffsetMeters,
            currentRoadName: matched.edge.name,
            currentRoadRef: matched.edge.refCode,
            currentSpeedLimitKmh: matched.edge.maxSpeedKmh
        )
    }

    // MARK: - Private Graph Matching Helpers

    private struct EdgeProjectionMatch {
        let edge: RoadGraphEdge
        let reversed: Bool
        let nextVertexIndex: Int
        let snappedCoordinate: GeoCoordinate
        let snappedHeadingDegrees: Double
        let lateralOffsetMeters: Double
    }

    private func bestEdgeProjection(
        pose: FusedVehicleState,
        graph: LocalRoadGraph,
        preferredEdgeId: String?,
        maxDistanceMeters: Double,
        preferMainRoadClass: Bool
    ) -> EdgeProjectionMatch? {
        guard !graph.edges.isEmpty else { return nil }
        let originLat = pose.coordinate.latitude
        let originLon = pose.coordinate.longitude
        let metersPerDegLat = 111_132.92
        let metersPerDegLon = 111_412.84 * max(0.15, cos(originLat * .pi / 180.0))
        let latMargin = (maxDistanceMeters + 25.0) / metersPerDegLat
        let lonMargin = (maxDistanceMeters + 25.0) / metersPerDegLon
        let minLat = originLat - latMargin
        let maxLat = originLat + latMargin
        let minLon = originLon - lonMargin
        let maxLon = originLon + lonMargin
        let maxDistSq = maxDistanceMeters * maxDistanceMeters
        let isMoving = pose.speedMPS >= 2.2
        let headingWeight = isMoving ? 0.30 : 0.08

        var bestCandidate: (
            edge: RoadGraphEdge,
            reversed: Bool,
            nextVertexIndex: Int,
            pe: Double,
            pn: Double,
            heading: Double,
            dist: Double,
            fallbackAlt: Double?
        )?
        var bestCost = Double.greatestFiniteMagnitude

        for edge in graph.edges where edge.coordinates.count >= 2 {
            let coords = edge.coordinates
            let n = coords.count
            let continuityBonus = (edge.id == preferredEdgeId) ? 8.0 : 0.0
            let roadClassBonus = preferMainRoadClass ? Double(edge.roadClass.rawValue) * 1.2 : 0.0
            let isService = (edge.roadClass == .serviceOrParking)

            for i in 0..<(n - 1) {
                let a = coords[i]
                let b = coords[i + 1]

                // Fast scalar AABB reject before any projection math or heap allocations
                if (a.latitude < minLat && b.latitude < minLat)
                    || (a.latitude > maxLat && b.latitude > maxLat)
                    || (a.longitude < minLon && b.longitude < minLon)
                    || (a.longitude > maxLon && b.longitude > maxLon) {
                    continue
                }

                let ae = (a.longitude - originLon) * metersPerDegLon
                let an = (a.latitude - originLat) * metersPerDegLat
                let be = (b.longitude - originLon) * metersPerDegLon
                let bn = (b.latitude - originLat) * metersPerDegLat
                let vx = be - ae
                let vy = bn - an
                let lenSq = vx * vx + vy * vy
                guard lenSq > 1e-6 else { continue }

                let t = max(0.0, min(1.0, (-ae * vx - an * vy) / lenSq))
                let pe = ae + t * vx
                let pn = an + t * vy
                let dSq = pe * pe + pn * pn
                guard dSq <= maxDistSq else { continue }

                let d = dSq.squareRoot()
                let parkingPenalty = (isService && d >= 12.0) ? 12.0 : 0.0
                let segHdgFwd = GeoMath.compassHeadingDegrees(eastDelta: vx, northDelta: vy)
                let segHdgRev = (segHdgFwd + 180.0).truncatingRemainder(dividingBy: 360.0)
                let diffFwd = angularDiffDegrees(pose.headingDegrees, segHdgFwd)
                let diffRev = angularDiffDegrees(pose.headingDegrees, segHdgRev)

                if !(isMoving && diffFwd > 85.0 && d >= 10.0) {
                    let costFwd = d + diffFwd * headingWeight + parkingPenalty - continuityBonus - roadClassBonus
                    if costFwd < bestCost {
                        bestCost = costFwd
                        bestCandidate = (edge, false, i + 1, pe, pn, segHdgFwd, d, a.altitude)
                    }
                }

                if !edge.isOneWay && !(isMoving && diffRev > 85.0 && d >= 10.0) {
                    let costRev = d + diffRev * headingWeight + parkingPenalty - continuityBonus - roadClassBonus
                    if costRev < bestCost {
                        bestCost = costRev
                        bestCandidate = (edge, true, (n - 1) - i, pe, pn, segHdgRev, d, a.altitude)
                    }
                }
            }
        }

        guard let win = bestCandidate else { return nil }
        let proj = LocalENUProjection(origin: pose.coordinate)
        let snappedGeo = proj.toGeodetic(ENUCoordinate(east: win.pe, north: win.pn, up: 0.0))
        return EdgeProjectionMatch(
            edge: win.edge,
            reversed: win.reversed,
            nextVertexIndex: win.nextVertexIndex,
            snappedCoordinate: GeoCoordinate(
                latitude: snappedGeo.latitude,
                longitude: snappedGeo.longitude,
                altitude: pose.coordinate.altitude ?? win.fallbackAlt
            ),
            snappedHeadingDegrees: win.heading,
            lateralOffsetMeters: win.dist
        )
    }

    private func headingAtStart(of coords: [GeoCoordinate]) -> Double {
        guard coords.count >= 2 else { return 0.0 }
        let proj = LocalENUProjection(origin: coords[0])
        let p1 = proj.toENU(coords[1])
        return GeoMath.compassHeadingDegrees(eastDelta: p1.east, northDelta: p1.north)
    }

    private func headingAtEnd(of coords: [GeoCoordinate]) -> Double {
        guard coords.count >= 2 else { return 0.0 }
        let a = coords[coords.count - 2]
        let b = coords[coords.count - 1]
        let proj = LocalENUProjection(origin: a)
        let p1 = proj.toENU(b)
        return GeoMath.compassHeadingDegrees(eastDelta: p1.east, northDelta: p1.north)
    }

    private func angularDiffDegrees(_ a: Double, _ b: Double) -> Double {
        var d = (a - b).truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        return abs(d)
    }
}

// MARK: - Passive Trace Recorder (Free Ride -> Enriched Route)

public struct PassiveTraceRecorder: Sendable {
    public private(set) var isRecording: Bool = false
    public private(set) var recordedPoints: [RawTrackPoint] = []
    public var minSpacingMeters: Double = 4.0

    public init(minSpacingMeters: Double = 4.0) {
        self.minSpacingMeters = max(1.0, minSpacingMeters)
    }

    public mutating func start() {
        recordedPoints.removeAll()
        isRecording = true
    }

    public mutating func stop() -> [RawTrackPoint] {
        isRecording = false
        return recordedPoints
    }

    public mutating func record(state: FusedVehicleState) {
        guard isRecording else { return }
        if let last = recordedPoints.last {
            guard GeoMath.haversineDistance(from: last.coordinate, to: state.coordinate) >= minSpacingMeters else {
                return
            }
        }
        recordedPoints.append(RawTrackPoint(coordinate: state.coordinate))
    }
}
