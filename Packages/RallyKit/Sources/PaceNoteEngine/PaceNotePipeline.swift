import CoreGeo
import Foundation

/// High-level stateless facade combining `CoreGeo` reprojection/smoothing with
/// `PaceNoteEngine` speed modeling, multi-scale elevation analysis, corner segmentation,
/// and signed `EnrichedRoutePackage` generation.
public struct PaceNotePipeline: Sendable {
    public init() {}

    /// Compiles a GPX file into a complete, signed `EnrichedRoutePackage`.
    public func compile(
        gpxData: Data,
        vehicle: VehicleProfile = .sportRoadCar,
        grip: GripProfile = .dryAsphalt,
        config: PaceNoteEngineConfig = .enrichedRoute,
        additionalHazards: [Hazard] = [],
        customWaypoints: [CustomCallWaypoint] = []
    ) throws -> EnrichedRoutePackage {
        let track = try GPXParser.parse(data: gpxData)
        return compile(
            name: track.name,
            points: track.points,
            vehicle: vehicle,
            grip: grip,
            config: config,
            additionalHazards: additionalHazards,
            customWaypoints: customWaypoints,
            sourceStatuses: [
                SourceStatus(
                    layer: "geometry",
                    primarySource: .gpxInput,
                    activeSource: .gpxInput,
                    state: .ok,
                    coverageRatio: 1.0,
                    detail: "\(track.points.count) points GPX"
                ),
            ]
        )
    }

    /// Compiles raw geodetic track points into an `EnrichedRoutePackage`.
    public func compile(
        name: String,
        points: [RawTrackPoint],
        vehicle: VehicleProfile = .sportRoadCar,
        grip: GripProfile = .dryAsphalt,
        config: PaceNoteEngineConfig = .enrichedRoute,
        additionalHazards: [Hazard] = [],
        customWaypoints: [CustomCallWaypoint] = [],
        sourceStatuses: [SourceStatus] = []
    ) -> EnrichedRoutePackage {
        let (projection, resampled) = PolylineResampler.projectAndResample(
            points,
            stepMeters: config.resampleStepMeters
        )
        return compileResampledENU(
            name: name,
            projection: projection,
            resampled: resampled,
            vehicle: vehicle,
            grip: grip,
            config: config,
            additionalHazards: additionalHazards,
            customWaypoints: customWaypoints,
            sourceStatuses: sourceStatuses
        )
    }

    /// Compiles pre-projected local ENU points (useful for synthetic curves & Free Ride local horizons).
    public func compileENU(
        name: String,
        origin: GeoCoordinate = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0),
        enuPoints: [ENUTrackSample],
        vehicle: VehicleProfile = .sportRoadCar,
        grip: GripProfile = .dryAsphalt,
        config: PaceNoteEngineConfig = .enrichedRoute,
        additionalHazards: [Hazard] = [],
        customWaypoints: [CustomCallWaypoint] = [],
        sourceStatuses: [SourceStatus] = []
    ) -> EnrichedRoutePackage {
        let projection = LocalENUProjection(origin: origin)
        let resampled = PolylineResampler.resampleENU(enuPoints, stepMeters: config.resampleStepMeters)
        return compileResampledENU(
            name: name,
            projection: projection,
            resampled: resampled,
            vehicle: vehicle,
            grip: grip,
            config: config,
            additionalHazards: additionalHazards,
            customWaypoints: customWaypoints,
            sourceStatuses: sourceStatuses
        )
    }

    // MARK: - Core Compilation Pipeline

    private func compileResampledENU(
        name: String,
        projection: LocalENUProjection,
        resampled: [ENUTrackSample],
        vehicle: VehicleProfile,
        grip: GripProfile,
        config: PaceNoteEngineConfig,
        additionalHazards: [Hazard],
        customWaypoints: [CustomCallWaypoint],
        sourceStatuses: [SourceStatus]
    ) -> EnrichedRoutePackage {
        let smoothed = CurveSmoother.analyze(
            resampled: resampled,
            mode: config.smoothingMode,
            verticalCutoffMeters: config.verticalCutoffMeters
        )

        // Build RoadSample array with exact back-projected WGS84 coordinates snapped monotonically
        // onto the unsmoothed input centerline so map polylines hug the real road even on tight hairpins
        // while keeping curvature, slope, and heading from the smoothed geometric profile.
        var roadSamples: [RoadSample] = []
        roadSamples.reserveCapacity(smoothed.count)
        var lastMatchedSeg = 0
        for pt in smoothed {
            let (projE, projN, matchedSeg) = Self.projectMonotonicOntoTrack(
                east: pt.east,
                north: pt.north,
                resampled: resampled,
                startSeg: lastMatchedSeg,
                window: 35
            )
            lastMatchedSeg = matchedSeg
            let geo = projection.toGeodetic(ENUCoordinate(east: projE, north: projN, up: pt.up - (projection.origin.altitude ?? 0.0)))
            roadSamples.append(RoadSample(
                s: pt.s,
                latitude: geo.latitude,
                longitude: geo.longitude,
                east: projE,
                north: projN,
                elevation: pt.up,
                rawElevation: pt.rawUp,
                slope: pt.slope,
                verticalCurvature: pt.verticalCurvature,
                crossSlope: pt.crossSlope,
                curvature: pt.curvature,
                curvatureRate: pt.curvatureRate,
                headingDegrees: pt.headingDegrees,
                surface: pt.surface,
                widthMeters: pt.widthMeters
            ))
        }

        // Solve physics-based Forward-Backward speed profile
        let speedProfile = SpeedProfileSolver.solve(
            samples: roadSamples,
            vehicle: vehicle,
            grip: grip
        )

        // Multi-scale elevation hazards (crests, jumps, dips, steep drops, speed bumps)
        let elevProvenance = [
            Provenance(
                source: config.elevationQuality == .highResLidar ? .ignLidarHD : .gpxInput,
                confidence: config.elevationQuality == .highResLidar ? 0.92 : 0.78
            ),
        ]
        var allHazards = ElevationAnalyzer.detectHazards(
            samples: roadSamples,
            speedProfile: speedProfile,
            thresholds: config.elevationThresholds,
            quality: config.elevationQuality,
            provenance: elevProvenance
        )
        allHazards.append(contentsOf: additionalHazards)
        allHazards.sort { $0.s < $1.s }

        // Segment corners, attach modifiers & hazards, format idiomatic pace notes
        let formatter = PaceNoteFormatterFactory.make(languageCode: config.languageCode)
        let geoProvenance = [Provenance(source: .gpxInput, confidence: 0.90)]
        let paceNotes = CornerSegmenter.segment(
            samples: roadSamples,
            speedProfile: speedProfile,
            hazards: allHazards,
            config: config,
            vehicle: vehicle,
            formatter: formatter,
            provenance: geoProvenance
        )

        // Snap any custom waypoints onto the route centerline when within 60 m
        let snappedWaypoints: [CustomCallWaypoint] = customWaypoints.map { wp in
            var copy = wp
            if copy.snappedRouteDistanceS == nil,
               let snapped = CustomCallTriggerEngine.snapToRoute(
                   coordinate: wp.coordinate,
                   origin: projection.origin,
                   samples: roadSamples
               ),
               snapped.lateralOffsetMeters <= 60.0 {
                copy.snappedRouteDistanceS = snapped.snappedDistanceS
            }
            return copy
        }

        let totalLength = roadSamples.last?.s ?? 0.0
        var package = EnrichedRoutePackage(
            name: name,
            origin: projection.origin,
            totalLengthMeters: totalLength,
            vehicleProfileId: vehicle.id,
            gripProfileId: grip.id,
            samples: roadSamples,
            paceNotes: paceNotes,
            hazards: allHazards,
            customWaypoints: snappedWaypoints,
            speedProfile: speedProfile,
            sourceStatuses: sourceStatuses
        )
        package.checksum = package.computeChecksum()
        return package
    }

    /// Monotonically projects a smoothed point orthogonally onto a local window of the unsmoothed
    /// resampled polyline so tight hairpins never jump backwards and rendered paths hug the real road.
    private static func projectMonotonicOntoTrack(
        east: Double,
        north: Double,
        resampled: [ENUTrackSample],
        startSeg: Int,
        window: Int
    ) -> (east: Double, north: Double, matchedSeg: Int) {
        let count = resampled.count
        guard count >= 2 else {
            return (east, north, 0)
        }
        let maxSeg = count - 2
        let lo = max(0, min(startSeg, maxSeg))
        let hi = min(maxSeg, lo + max(1, window))

        var bestDistSq = Double.greatestFiniteMagnitude
        var bestE = east
        var bestN = north
        var bestSeg = lo

        for seg in lo...hi {
            let a = resampled[seg]
            let b = resampled[seg + 1]
            let vx = b.east - a.east
            let vy = b.north - a.north
            let lenSq = vx * vx + vy * vy
            let t = lenSq > 1e-12
                ? max(0.0, min(1.0, ((east - a.east) * vx + (north - a.north) * vy) / lenSq))
                : 0.0
            let pe = a.east + t * vx
            let pn = a.north + t * vy
            let de = east - pe
            let dn = north - pn
            let dSq = de * de + dn * dn
            if dSq < bestDistSq {
                bestDistSq = dSq
                bestE = pe
                bestN = pn
                bestSeg = seg
            }
        }
        return (bestE, bestN, bestSeg)
    }
}
