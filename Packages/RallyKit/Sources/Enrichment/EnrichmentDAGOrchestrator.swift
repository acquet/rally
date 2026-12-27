import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Compilation Report & Output

public struct EnrichmentCompletenessReport: Codable, Hashable, Sendable {
    public var statuses: [SourceStatus]
    public var totalHazardsBeforeFusion: Int
    public var totalHazardsAfterFusion: Int
    public var blindCornersCount: Int
    public var customWaypointsCount: Int
    public var preservedManualEditsCount: Int
    public var compilationDurationSeconds: Double

    public init(
        statuses: [SourceStatus],
        totalHazardsBeforeFusion: Int,
        totalHazardsAfterFusion: Int,
        blindCornersCount: Int,
        customWaypointsCount: Int,
        preservedManualEditsCount: Int,
        compilationDurationSeconds: Double
    ) {
        self.statuses = statuses
        self.totalHazardsBeforeFusion = totalHazardsBeforeFusion
        self.totalHazardsAfterFusion = totalHazardsAfterFusion
        self.blindCornersCount = blindCornersCount
        self.customWaypointsCount = customWaypointsCount
        self.preservedManualEditsCount = preservedManualEditsCount
        self.compilationDurationSeconds = compilationDurationSeconds
    }

    /// Concise French summary table suitable for the Briefing screen header.
    public var summaryLineFR: String {
        statuses.map { st in
            let badge: String = switch st.state {
            case .ok: "OK"
            case .partial: "Partiel (\(Int((st.coverageRatio * 100).rounded())) %)"
            case .fallback: "Fallback"
            case .unavailable: "Indispo"
            }
            return "\(st.layer.uppercased()) : \(badge)"
        }.joined(separator: " | ")
    }
}

public struct EnrichmentCompilationOutput: Hashable, Sendable {
    public var package: EnrichedRoutePackage
    public var report: EnrichmentCompletenessReport

    public init(package: EnrichedRoutePackage, report: EnrichmentCompletenessReport) {
        self.package = package
        self.report = report
    }
}

// MARK: - Mode 2 Async DAG Orchestrator

/// Orchestrates the Mode 2 multi-source enrichment DAG using Swift 6 structured concurrency:
///   Stage 1: Geometry projection & resampling
///   Stage 2 (Parallel): OSM Attributes + Elevation Cascade + Street-Level Vision + Recce History
///   Stage 3: Core PaceNoteEngine (.highPrecision Whittaker D3 + SpeedProfileSolver + ElevationAnalyzer)
///   Stage 4 (Parallel): 3D Line-of-Sight Raycasting + Weather/Solar Context
///   Stage 5: Spatial Hazard Fusion (Noisy-OR) + Custom Waypoint Snapping + Manual Edit Preservation + Checksum
public struct EnrichmentDAGOrchestrator: Sendable {
    public var osmProvider: any OSMDataProvider
    public var elevationProvider: any ElevationDataProvider
    public var contextProvider: any ContextDataProvider
    public var visionProvider: any VisionHazardProvider
    public var recceProvider: any RecceHazardProvider
    public var fusionConfig: HazardFusionConfig

    public init(
        osmProvider: any OSMDataProvider = OverpassOSMProvider(),
        elevationProvider: any ElevationDataProvider = CascadingElevationProvider(providers: [
            IGNGeoplateformeElevationProvider(),
            CopernicusOpenElevationProvider(),
            GPXFallbackElevationProvider(),
        ]),
        contextProvider: any ContextDataProvider = OpenMeteoContextProvider(),
        visionProvider: any VisionHazardProvider = NoOpVisionProvider(),
        recceProvider: any RecceHazardProvider = StaticRecceHazardProvider(),
        fusionConfig: HazardFusionConfig = .default
    ) {
        self.osmProvider = osmProvider
        self.elevationProvider = elevationProvider
        self.contextProvider = contextProvider
        self.visionProvider = visionProvider
        self.recceProvider = recceProvider
        self.fusionConfig = fusionConfig
    }

    /// Executes the full Mode 2 enrichment DAG with graceful per-source fallbacks and live progress callbacks.
    public func compileRoute(
        name: String,
        rawPoints: [RawTrackPoint],
        vehicle: VehicleProfile = .sportRoadCar,
        grip: GripProfile = .dryAsphalt,
        baseConfig: PaceNoteEngineConfig = .enrichedRoute,
        plannedDriveDate: Date = Date(),
        customWaypoints: [CustomCallWaypoint] = [],
        previousPackage: EnrichedRoutePackage? = nil,
        onProgress: (@Sendable (EnrichmentProgressEvent) -> Void)? = nil
    ) async -> EnrichmentCompilationOutput {
        let startTime = Date()

        func emit(_ stage: EnrichmentStageName, _ state: EnrichmentStageState, _ pct: Double, _ msg: String) {
            onProgress?(EnrichmentProgressEvent(stage: stage, state: state, overallProgress: pct, message: msg))
        }

        // --- Stage 1: Project & resample base polyline ---
        emit(.geometryPrep, .running, 0.05, "Projection ENU et rééchantillonnage du tracé")
        let (projection, resampled) = PolylineResampler.projectAndResample(
            rawPoints,
            stepMeters: baseConfig.resampleStepMeters
        )
        let queryCoords: [GeoCoordinate] = resampled.map { pt in
            let g = projection.toGeodetic(ENUCoordinate(
                east: pt.east,
                north: pt.north,
                up: pt.up - (projection.origin.altitude ?? 0.0)
            ))
            return GeoCoordinate(latitude: g.latitude, longitude: g.longitude, altitude: pt.up)
        }
        let queryDistances = resampled.map(\.s)
        emit(.geometryPrep, .completed, 0.12, "\(resampled.count) échantillons générés")

        // --- Stage 2: Parallel ingestion of independent external/local sources ---
        emit(.osmAttributes, .running, 0.15, "Collecte attributs OSM, altimétrie, Recce et vision en parallèle")
        emit(.elevation, .running, 0.15, "Interrogation cascade altimétrique")
        emit(.streetVision, .running, 0.15, "Vérification imagerie street-level")
        emit(.recceHistory, .running, 0.15, "Lecture historique Recce IMU")

        async let osmTask = osmProvider.enrich(coordinates: queryCoords, distancesS: queryDistances)
        async let elevTask = elevationProvider.fetchElevations(for: queryCoords)
        async let visionTask = visionProvider.analyze(
            coordinates: queryCoords,
            distancesS: queryDistances,
            referenceDate: plannedDriveDate
        )
        async let recceTask = recceProvider.fetchHazards(near: queryCoords, distancesS: queryDistances)

        let osmResult = await osmTask
        let elevResult = await elevTask
        let visionResult = await visionTask
        let (recceHazards, recceStatus) = await recceTask

        emit(.osmAttributes, stageState(from: osmResult.status.state), 0.38, osmResult.status.detail ?? "OSM terminé")
        emit(.elevation, stageState(from: elevResult.status.state), 0.45, elevResult.status.detail ?? "Altimétrie terminée")
        emit(.streetVision, stageState(from: visionResult.status.state), 0.50, visionResult.status.detail ?? "Vision terminée")
        emit(.recceHistory, stageState(from: recceStatus.state), 0.55, recceStatus.detail ?? "Recce terminé")

        // Merge enriched OSM surface/width + high-res elevation/cross-slope onto ENU samples
        var enrichedENU = resampled
        var forestFlags = [Bool](repeating: false, count: resampled.count)

        for i in 0..<enrichedENU.count {
            if i < osmResult.sampleAttributes.count {
                let a = osmResult.sampleAttributes[i]
                if a.surface != .unknown {
                    enrichedENU[i].surface = a.surface
                }
                if let w = a.widthMeters {
                    enrichedENU[i].widthMeters = w
                }
                forestFlags[i] = a.isForestShaded
            }
            if i < elevResult.groundElevations.count, let z = elevResult.groundElevations[i] {
                enrichedENU[i].up = z
                enrichedENU[i].rawUp = z
            }
            if let cross = elevResult.crossSlopes, i < cross.count, let cs = cross[i] {
                enrichedENU[i].crossSlope = cs
            }
        }

        // --- Stage 3: Core PaceNoteEngine mathematical compilation ---
        emit(.paceNoteMath, .running, 0.60, "Calcul géométrie C², profil vitesse Kamm et notes 6→1")
        var effectiveConfig = baseConfig
        if elevResult.quality != .none {
            effectiveConfig.elevationQuality = elevResult.quality
        }

        let mathPipeline = PaceNotePipeline()
        var package = mathPipeline.compileENU(
            name: name,
            origin: projection.origin,
            enuPoints: enrichedENU,
            vehicle: vehicle,
            grip: grip,
            config: effectiveConfig,
            additionalHazards: [],
            customWaypoints: customWaypoints,
            sourceStatuses: []
        )
        emit(.paceNoteMath, .completed, 0.72, "\(package.paceNotes.count) virages segmentés")

        // --- Stage 4: Parallel 3D Line-of-Sight & Weather/Solar Context ---
        emit(.lineOfSight3D, .running, 0.75, "Raycasting visibilité 3D et contexte météo/solaire")
        emit(.weatherAndSolar, .running, 0.75, "Calcul azimut solaire, ombrage et météo hyperlocale")

        // Align forest flags & DSM array with smoothed sample count (usually identical length)
        let samplesSnapshot = package.samples
        let alignedForest = alignBoolArray(forestFlags, toCount: samplesSnapshot.count)
        let alignedDSM = elevResult.surfaceElevations.map { alignOptionalDoubleArray($0, toCount: samplesSnapshot.count) }

        async let contextTask = contextProvider.enrich(
            samples: samplesSnapshot,
            forestShadedFlags: alignedForest,
            plannedDriveDate: plannedDriveDate
        )
        let losResult = LineOfSightAnalyzer.analyze(
            samples: samplesSnapshot,
            paceNotes: package.paceNotes,
            speedProfile: package.speedProfile,
            dsmElevations: alignedDSM,
            forestShadedFlags: alignedForest
        )
        let contextResult = await contextTask

        // Merge sightDistance & shadeFactor into RoadSamples
        var finalSamples = losResult.samples
        for i in 0..<min(finalSamples.count, contextResult.shadeFactors.count) {
            finalSamples[i].shadeFactor = contextResult.shadeFactors[i]
        }
        package.samples = finalSamples
        package.paceNotes = losResult.paceNotes

        emit(.lineOfSight3D, .completed, 0.84, "Visibilité 3D calculée")
        emit(.weatherAndSolar, .completed, 0.88, "Contexte météo & solaire intégré")

        // --- Stage 5: Multi-Source Hazard Fusion & Packaging ---
        emit(.hazardFusion, .running, 0.90, "Fusion spatiale et scoring de confiance multi-sources")
        let allRawHazards = package.hazards
            + osmResult.hazards
            + losResult.blindHazards
            + contextResult.hazards
            + visionResult.hazards
            + recceHazards

        let fusedHazards = HazardFusionEngine.fuse(allRawHazards, config: fusionConfig)
        package.hazards = fusedHazards

        // Re-link fused hazards onto PaceNotes and refresh formatted spoken text
        let formatter = PaceNoteFormatterFactory.make(languageCode: effectiveConfig.languageCode)
        for idx in 0..<package.paceNotes.count {
            let sStart = package.paceNotes[idx].distanceStart
            let sEnd = package.paceNotes[idx].distanceEnd
            package.paceNotes[idx].hazards = fusedHazards.filter { $0.s >= sStart - 15.0 && $0.s <= sEnd + 15.0 }
            if !package.paceNotes[idx].isManuallyEdited {
                package.paceNotes[idx].spokenText = formatter.format(
                    note: package.paceNotes[idx],
                    system: effectiveConfig.notationSystem
                )
            }
        }

        // Preserve any locked manual edits, user hazards, and custom waypoints from a previous compilation
        var preservedEdits = 0
        if let prev = previousPackage {
            let reconciled = RoutePackageEditor.reconcileManualEdits(recompiled: package, previous: prev)
            package = reconciled.package
            preservedEdits = reconciled.preservedManualNotesCount
        }

        // Assemble full source completeness status table
        var statuses: [SourceStatus] = [
            osmResult.status,
            elevResult.status,
            visionResult.status,
            recceStatus,
        ]
        statuses.append(contentsOf: contextResult.statuses)
        package.sourceStatuses = statuses
        package.updatedAt = Date()
        package.checksum = package.computeChecksum()

        let blindCount = package.paceNotes.filter { !$0.blindFlags.isEmpty }.count
        let duration = max(0.0, Date().timeIntervalSince(startTime))
        let report = EnrichmentCompletenessReport(
            statuses: statuses,
            totalHazardsBeforeFusion: allRawHazards.count,
            totalHazardsAfterFusion: fusedHazards.count,
            blindCornersCount: blindCount,
            customWaypointsCount: package.customWaypoints.count,
            preservedManualEditsCount: preservedEdits,
            compilationDurationSeconds: duration
        )

        emit(.packaging, .completed, 1.0, "Paquet enrichi compilé (\(package.paceNotes.count) notes, \(fusedHazards.count) dangers)")
        return EnrichmentCompilationOutput(package: package, report: report)
    }

    // MARK: - Helpers

    private func stageState(from completeness: SourceCompletenessState) -> EnrichmentStageState {
        switch completeness {
        case .ok: return .completed
        case .partial, .fallback: return .fallback
        case .unavailable: return .skipped
        }
    }

    private func alignBoolArray(_ arr: [Bool], toCount target: Int) -> [Bool] {
        guard !arr.isEmpty, target > 0 else { return [Bool](repeating: false, count: max(0, target)) }
        if arr.count == target { return arr }
        return (0..<target).map { i in
            let mapped = Int((Double(i) / Double(max(1, target - 1)) * Double(arr.count - 1)).rounded())
            return arr[min(arr.count - 1, max(0, mapped))]
        }
    }

    private func alignOptionalDoubleArray(_ arr: [Double?], toCount target: Int) -> [Double?] {
        guard !arr.isEmpty, target > 0 else { return [Double?](repeating: nil, count: max(0, target)) }
        if arr.count == target { return arr }
        return (0..<target).map { i in
            let mapped = Int((Double(i) / Double(max(1, target - 1)) * Double(arr.count - 1)).rounded())
            return arr[min(arr.count - 1, max(0, mapped))]
        }
    }
}
