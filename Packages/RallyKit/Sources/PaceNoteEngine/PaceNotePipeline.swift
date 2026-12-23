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

        // Build RoadSample array with exact back-projected WGS84 coordinates
        var roadSamples: [RoadSample] = []
        roadSamples.reserveCapacity(smoothed.count)
        for pt in smoothed {
            let geo = projection.toGeodetic(ENUCoordinate(east: pt.east, north: pt.north, up: pt.up - (projection.origin.altitude ?? 0.0)))
            roadSamples.append(RoadSample(
                s: pt.s,
                latitude: geo.latitude,
                longitude: geo.longitude,
                east: pt.east,
                north: pt.north,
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
}
