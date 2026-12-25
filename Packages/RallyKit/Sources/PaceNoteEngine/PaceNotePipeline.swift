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

        // Build RoadSample array preserving 100% of unsmoothed input centerline vertices
        // (zero skipped hairpin apex points, exact true road coordinates & curvilinear s) while
        // projecting monotonically onto the smoothed centerline to sample unbiased curvature,
        // slope, vertical curvature, and heading.
        let originAlt = projection.origin.altitude ?? 0.0
        var roadSamples: [RoadSample] = []
        roadSamples.reserveCapacity(resampled.count)
        var lastMatchedSeg = 0
        for i in 0..<resampled.count {
            let raw = resampled[i]
            let prev = resampled[max(0, i - 1)]
            let next = resampled[min(resampled.count - 1, i + 1)]
            let dE = next.east - prev.east
            let dN = next.north - prev.north
            let rawHeading: Double? = hypot(dE, dN) >= 0.05
                ? GeoMath.compassHeadingDegrees(eastDelta: dE, northDelta: dN)
                : nil

            let match = Self.projectSampleOntoSmoothed(
                east: raw.east,
                north: raw.north,
                headingDegrees: rawHeading,
                smoothed: smoothed,
                startSeg: lastMatchedSeg,
                window: 10
            )
            lastMatchedSeg = match.matchedSeg

            let geo = projection.toGeodetic(ENUCoordinate(east: raw.east, north: raw.north, up: match.up - originAlt))
            roadSamples.append(RoadSample(
                s: raw.s,
                latitude: geo.latitude,
                longitude: geo.longitude,
                east: raw.east,
                north: raw.north,
                elevation: match.up,
                rawElevation: raw.rawUp,
                slope: match.slope,
                verticalCurvature: match.verticalCurvature,
                crossSlope: raw.crossSlope,
                curvature: match.curvature,
                curvatureRate: match.curvatureRate,
                headingDegrees: rawHeading ?? match.headingDegrees,
                surface: raw.surface,
                widthMeters: raw.widthMeters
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

    /// Monotonically projects a raw centerline sample orthogonally onto a tight local window of
    /// the smoothed polyline using Euclidean distance + heading alignment + gentle forward bias so
    /// switchbacks/hairpins never jump across legs, then interpolates geometric attributes cleanly.
    private static func projectSampleOntoSmoothed(
        east: Double,
        north: Double,
        headingDegrees: Double?,
        smoothed: [SmoothedGeometryPoint],
        startSeg: Int,
        window: Int
    ) -> (
        up: Double,
        slope: Double,
        verticalCurvature: Double,
        curvature: Double,
        curvatureRate: Double,
        headingDegrees: Double,
        matchedSeg: Int
    ) {
        guard smoothed.count >= 2 else {
            let p = smoothed.first
            return (
                up: p?.up ?? 0.0,
                slope: p?.slope ?? 0.0,
                verticalCurvature: p?.verticalCurvature ?? 0.0,
                curvature: p?.curvature ?? 0.0,
                curvatureRate: p?.curvatureRate ?? 0.0,
                headingDegrees: p?.headingDegrees ?? (headingDegrees ?? 0.0),
                matchedSeg: 0
            )
        }
        let maxSeg = smoothed.count - 2
        let lo = max(0, min(startSeg, maxSeg))

        func search(upperBound: Int) -> (seg: Int, t: Double, dist: Double, score: Double) {
            var bestSeg = lo
            var bestT = 0.0
            var bestDist = Double.greatestFiniteMagnitude
            var bestScore = Double.greatestFiniteMagnitude

            for seg in lo...upperBound {
                let a = smoothed[seg]
                let b = smoothed[seg + 1]
                let vx = b.east - a.east
                let vy = b.north - a.north
                let lenSq = vx * vx + vy * vy
                let t = lenSq > 1e-12
                    ? max(0.0, min(1.0, ((east - a.east) * vx + (north - a.north) * vy) / lenSq))
                    : 0.0
                let pe = a.east + t * vx
                let pn = a.north + t * vy
                let d = hypot(east - pe, north - pn)

                let hPenalty: Double
                if let rawH = headingDegrees, lenSq > 1e-6 {
                    let segH = GeoMath.compassHeadingDegrees(eastDelta: vx, northDelta: vy)
                    hPenalty = angularDiffDegrees(rawH, segH) * 0.15
                } else {
                    hPenalty = 0.0
                }
                let score = d + hPenalty + Double(seg - lo) * 0.02
                if score < bestScore {
                    bestScore = score
                    bestDist = d
                    bestSeg = seg
                    bestT = t
                }
            }
            return (bestSeg, bestT, bestDist, bestScore)
        }

        let primaryHi = min(maxSeg, lo + max(1, window))
        var best = search(upperBound: primaryHi)
        let fallbackHi = min(maxSeg, lo + 24)
        if best.dist > 18.0 && fallbackHi > primaryHi {
            let expanded = search(upperBound: fallbackHi)
            if expanded.score < best.score {
                best = expanded
            }
        }

        let a = smoothed[best.seg]
        let b = smoothed[best.seg + 1]
        let t = best.t

        var dHdg = (b.headingDegrees - a.headingDegrees).truncatingRemainder(dividingBy: 360.0)
        if dHdg > 180.0 { dHdg -= 360.0 }
        if dHdg < -180.0 { dHdg += 360.0 }
        var interpHdg = (a.headingDegrees + t * dHdg).truncatingRemainder(dividingBy: 360.0)
        if interpHdg < 0.0 { interpHdg += 360.0 }

        return (
            up: a.up + t * (b.up - a.up),
            slope: a.slope + t * (b.slope - a.slope),
            verticalCurvature: a.verticalCurvature + t * (b.verticalCurvature - a.verticalCurvature),
            curvature: a.curvature + t * (b.curvature - a.curvature),
            curvatureRate: a.curvatureRate + t * (b.curvatureRate - a.curvatureRate),
            headingDegrees: interpHdg,
            matchedSeg: best.seg
        )
    }

    private static func angularDiffDegrees(_ a: Double, _ b: Double) -> Double {
        var d = (a - b).truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        return abs(d)
    }
}
