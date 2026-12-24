import AudioCoDriver
import CoreGeo
import CoreLocation
import Enrichment
import Foundation
import MapKit
import Observation
import PaceNoteEngine
import RecceIMU
import SensorFusion
import Telemetry
import UIKit

public enum ActiveDriveSource: String, CaseIterable, Sendable {
    case dryRun = "Simulation (Dry-Run)"
    case liveGPS = "GPS Réel"
}

public enum AppTab: Hashable, Sendable {
    case projects
    case routePlanner
    case mapWaypoints
    case drive
    case briefing
}

@MainActor
@Observable
public final class RallyAppState {
    // MARK: - Navigation Tab & Sheets
    public var selectedTab: AppTab = .projects
    public var showSettingsSheet: Bool = false

    // MARK: - Core Services
    public let audioOutput = IOSAudioOutput()
    public let sensorManager = IOSLocationAndMotionManager()
    public let store = LocalRouteStore()
    public let routePlanner = RoutePlannerService()
    private let scheduler: CoDriverScheduler
    private var routeMatcher = RouteMapMatcher()
    private var recceAnalyzer = RecceRoadAnalyzer()
    private var pendingRecceObservations: [RecceObservation] = []
    private var segmentTimer: SegmentTimerEngine?
    private var dryRunTask: Task<Void, Never>?

    // MARK: - Persisted Settings & Profiles
    public var selectedVehicle: VehicleProfile = .sportRoadCar
    public var selectedGrip: GripProfile = .dryAsphalt
    public var notationSystem: NotationSystem = .sixToOne
    public var audioConfig: CoDriverAudioConfig = .default
    public var driveSource: ActiveDriveSource = .liveGPS
    public var dryRunSpeedMultiplier: Double = 1.5
    public var hasAcceptedSafetyNotice: Bool = UserDefaults.standard.bool(forKey: "rally.safetyAccepted")

    // MARK: - Named Projects
    public var projects: [RallyProject] = []
    public var activeProjectId: UUID?
    public var globalWaypoints: [CustomCallWaypoint] = []

    // MARK: - A -> B (+ Detours + Petites Routes) Route Planner State
    public var plannedCandidates: [PlannedRouteCandidate] = []
    public var selectedCandidateId: UUID?
    public var isPlanningRoute: Bool = false
    public var activeNavDestination: RoutePlanStop?
    public var activeNavDetours: [RoutePlanStop] = []
    public var activeNavOptions: RoutePlanOptions = .petitesRoutes
    private var offRouteSecondsCounter: Double = 0.0
    private var isRerouting: Bool = false

    public var completenessReport: EnrichmentCompletenessReport?
    public var isEnriching: Bool = false
    public var enrichmentProgress: Double = 0.0
    public var enrichmentStatusMessage: String = ""
    public var lastErrorMessage: String?

    // MARK: - Live Driving / Dry-Run HUD Telemetry
    public var isDrivingActive: Bool = false
    public var currentSpeedMPS: Double = 0.0
    public var currentDistanceS: Double = 0.0
    public var currentCoordinate: GeoCoordinate?
    /// Road-snapped coordinate for smooth jitter-free map display when matched within 18 m of route.
    public var displayCoordinate: GeoCoordinate?
    public var currentHeadingDegrees: Double = 0.0
    public var currentGPSAccuracyMeters: Double?
    public var isReducedGPSAccuracy: Bool = false
    public var trackingHealth: TrackingHealth = .nominal
    public var calibrationStatus: CalibrationStatus = CalibrationStatus(
        state: .uncalibrated,
        qualityScore: 0.0,
        mountStabilityScore: 1.0,
        rotationMatrix: .identity
    )
    public var upcomingPaceNote: PaceNote?
    public var distanceToUpcomingNote: Double?
    public var nextPaceNotePreview: PaceNote?
    public var upcomingNavigationStep: NavigationStep?
    public var distanceToUpcomingNavStep: Double?
    public var nearestUpcomingCustomWaypoint: (waypoint: CustomCallWaypoint, distanceMeters: Double)?
    public var activeSpokenBanner: SpokenAnnouncement?
    public var liveSegmentState: SegmentTimingState = .idle
    public var currentRoadIRIProxy: Double = 0.0
    public var detectedRecceCountThisDrive: Int = 0
    public var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState

    // MARK: - Convenience Accessors

    public var activeProject: RallyProject? {
        guard let id = activeProjectId else { return projects.first }
        return projects.first { $0.id == id }
    }

    public var activePackage: EnrichedRoutePackage? {
        activeProject?.enrichedRoute
    }

    public var activeCustomWaypoints: [CustomCallWaypoint] {
        (activeProject?.customWaypoints ?? []) + globalWaypoints
    }

    public var locationPermissionDenied: Bool {
        sensorManager.authorizationStatus == .denied || sensorManager.authorizationStatus == .restricted
    }

    public init() {
        self.scheduler = CoDriverScheduler(config: .default, output: audioOutput)
        setupSensorCallbacks()
        observeThermalState()
        Task {
            await bootstrapInitialData()
        }
    }

    // MARK: - Bootstrap & Project Lifecycle

    public func bootstrapInitialData() async {
        globalWaypoints = await store.loadGlobalWaypoints()
        projects = await store.loadProjects()

        if projects.isEmpty {
            await createDemoColDeTuriniProject()
        } else if let first = projects.first {
            await selectProject(id: first.id)
        }

        // Deterministic UI Test seeding (adds a sample Custom Call Waypoint on the demo stage
        // and defaults to Dry-Run simulation so automated Simulator tests can drive the car).
        if ProcessInfo.processInfo.arguments.contains("-UITestMode") {
            driveSource = .dryRun
            dryRunSpeedMultiplier = 2.0
            if let pkg = activePackage,
               let midSample = pkg.samples.dropFirst(pkg.samples.count / 6).first,
               (activeProject?.customWaypoints.isEmpty ?? true) {
                let sampleWp = CustomCallWaypoint(
                    title: "Pont glissant (Démo)",
                    coordinate: GeoCoordinate(latitude: midSample.latitude, longitude: midSample.longitude),
                    headingConstraint: .anyDirection,
                    scope: .route(routeId: activeProject?.id ?? UUID()),
                    snappedRouteDistanceS: midSample.s,
                    calls: [
                        CustomCallEntry(
                            spokenText: "Attention pont glissant sortie droite, ne pas couper",
                            category: .danger,
                            priority: .high
                        ),
                    ]
                )
                await saveCustomWaypoint(sampleWp, alwaysActiveGlobal: false)
            }
        }

        sensorManager.requestOneShotLocation()
    }

    @discardableResult
    public func createProject(
        name: String,
        notes: String = "",
        gpxData: Data? = nil,
        precompiledPackage: EnrichedRoutePackage? = nil
    ) async -> RallyProject {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let projectName = trimmed.isEmpty ? "Nouveau Projet" : trimmed

        var pkg = precompiledPackage
        if pkg == nil, let gpxData {
            pkg = compileGPXLocally(data: gpxData, overrideName: projectName)
        }

        var segments: [Segment] = []
        if let p = pkg, let seg = makeDefaultSegment(from: p) {
            segments = [seg]
        }

        let project = RallyProject(
            name: projectName,
            notes: notes,
            enrichedRoute: pkg,
            customWaypoints: [],
            segments: segments
        )
        await store.saveProject(project)
        projects = await store.loadProjects()
        await selectProject(id: project.id)
        return project
    }

    public func createDemoColDeTuriniProject() async {
        guard let url = Bundle.main.url(forResource: "col_du_turini_sample", withExtension: "gpx"),
              let data = try? Data(contentsOf: url) else {
            await createProject(name: "Mon Projet Rallye", notes: "Pose tes waypoints vocaux sur la carte.")
            return
        }
        var project = await createProject(
            name: "Col de Turini (Démo)",
            notes: "Spéciale de démonstration pré-chargée avec virages 6→1, épingle, chicane, crête et compression.",
            gpxData: data
        )
        project.lastPreDownloadedAt = Date()
        await persistActiveProject(project)
    }

    public func selectProject(id: UUID) async {
        if isDrivingActive { stopDriving() }
        activeProjectId = id
        completenessReport = nil
        activeSpokenBanner = nil
        liveSegmentState = .idle
        routeMatcher.reset()

        guard let project = activeProject else { return }
        await loadProjectIntoAudioScheduler(project)

        if let pkg = project.enrichedRoute {
            currentDistanceS = 0.0
            if driveSource == .dryRun {
                currentCoordinate = pkg.origin
                displayCoordinate = pkg.origin
            } else if displayCoordinate == nil {
                displayCoordinate = currentCoordinate ?? pkg.origin
            }
            refreshUpcomingFeatures(atS: 0.0)
        } else {
            upcomingPaceNote = nil
            distanceToUpcomingNote = nil
            nextPaceNotePreview = nil
            upcomingNavigationStep = nil
            distanceToUpcomingNavStep = nil
            driveSource = .liveGPS
        }

        if let firstSeg = project.segments.first {
            let pb = project.segmentRuns
                .filter { $0.segmentId == firstSeg.id }
                .min { $0.totalTimeSeconds < $1.totalTimeSeconds }
            segmentTimer = SegmentTimerEngine(
                segment: firstSeg,
                vehicleProfileId: selectedVehicle.id,
                gripProfileId: selectedGrip.id,
                referencePBRun: pb
            )
        } else {
            segmentTimer = nil
        }
    }

    public func renameProject(id: UUID, newName: String, newNotes: String) async {
        guard var proj = projects.first(where: { $0.id == id }) else { return }
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { proj.name = clean }
        proj.notes = newNotes
        proj.updatedAt = Date()
        await store.saveProject(proj)
        projects = await store.loadProjects()
    }

    public func deleteProject(id: UUID) async {
        if activeProjectId == id && isDrivingActive { stopDriving() }
        await store.deleteProject(id: id)
        projects = await store.loadProjects()
        if activeProjectId == id {
            if let next = projects.first {
                await selectProject(id: next.id)
            } else {
                activeProjectId = nil
            }
        }
    }

    public func acceptSafetyNotice() {
        hasAcceptedSafetyNotice = true
        UserDefaults.standard.set(true, forKey: "rally.safetyAccepted")
    }

    // MARK: - A -> B (+ Detours + Petites Routes) Route Planning & GPS Navigation

    /// Computes candidate routes (Valhalla OSM -> OSRM -> Apple MKDirections fallback).
    public func planNavigationRoute(
        start: RoutePlanStop,
        detours: [RoutePlanStop],
        destination: RoutePlanStop,
        options: RoutePlanOptions
    ) async {
        isPlanningRoute = true
        lastErrorMessage = nil
        plannedCandidates = []
        selectedCandidateId = nil
        activeNavDestination = destination
        activeNavDetours = detours
        activeNavOptions = options

        defer { isPlanningRoute = false }

        do {
            let results = try await routePlanner.planRoute(
                start: start,
                detours: detours,
                destination: destination,
                options: options
            )
            plannedCandidates = results
            selectedCandidateId = results.first?.id
        } catch {
            // Ultimate fallback: Apple native MKDirections (works directly via iOS Maps servers!)
            if let appleCandidates = await planViaAppleMKDirectionsFallback(
                start: start,
                detours: detours,
                destination: destination,
                options: options
            ), !appleCandidates.isEmpty {
                plannedCandidates = routePlanner.rankCandidates(appleCandidates, options: options)
                selectedCandidateId = plannedCandidates.first?.id
            } else {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    /// Saves a planned candidate route as a named Project (and optionally runs full Mode 2 offline pre-download),
    /// then optionally launches Live 3D Navigation immediately!
    public func applyPlannedRoute(
        candidate: PlannedRouteCandidate,
        projectName: String,
        saveIntoExistingActiveProject: Bool,
        runMode2PreDownload: Bool,
        startNavigationImmediately: Bool
    ) async {
        let pipeline = PaceNotePipeline()
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        var pkg = pipeline.compile(
            name: projectName,
            points: candidate.points,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        pkg.navigationSteps = candidate.navigationSteps
        pkg.checksum = pkg.computeChecksum()

        if saveIntoExistingActiveProject, var existing = activeProject {
            existing.enrichedRoute = pkg
            existing.customWaypoints = snapWaypoints(existing.customWaypoints, onto: pkg)
            existing.enrichedRoute?.customWaypoints = existing.customWaypoints
            if existing.segments.isEmpty, let seg = makeDefaultSegment(from: pkg) {
                existing.segments = [seg]
            }
            existing.updatedAt = Date()
            await persistActiveProject(existing)
        } else {
            let modeNote = candidate.isSmallRoadsChoice
                ? "Itinéraire Petites Routes (\(String(format: "%.1f km", candidate.distanceMeters / 1000.0)), sinuosité \(Int(candidate.sinuosityDegPerKm))°/km)"
                : "Itinéraire GPS (\(String(format: "%.1f km", candidate.distanceMeters / 1000.0)))"
            await createProject(name: projectName, notes: modeNote, precompiledPackage: pkg)
        }

        if runMode2PreDownload {
            await preDownloadActiveProjectOnline()
        }

        if startNavigationImmediately {
            driveSource = .liveGPS
            startDrivingAndOpenMap()
        }
    }

    /// Fallback router using Apple MapKit `MKDirections` wrapped in a Swift 6-safe `nonisolated` continuation.
    private func planViaAppleMKDirectionsFallback(
        start: RoutePlanStop,
        detours: [RoutePlanStop],
        destination: RoutePlanStop,
        options: RoutePlanOptions
    ) async -> [PlannedRouteCandidate]? {
        let stops = [start] + detours + [destination]
        guard stops.count >= 2 else { return nil }

        var combinedCoords: [GeoCoordinate] = []
        var combinedSteps: [NavigationStep] = []
        var totalDist = 0.0
        var totalTime = 0.0

        for i in 0..<(stops.count - 1) {
            guard let leg = await Self.computeAppleLeg(
                from: stops[i].coordinate,
                to: stops[i + 1].coordinate,
                avoidHighways: options.preferSmallRoads || options.avoidMotorways,
                avoidTolls: options.preferSmallRoads || options.avoidTolls
            ) else { return nil }

            for var step in leg.steps {
                step.distanceS += totalDist
                combinedSteps.append(step)
            }
            if combinedCoords.isEmpty {
                combinedCoords.append(contentsOf: leg.coords)
            } else {
                combinedCoords.append(contentsOf: leg.coords.dropFirst())
            }
            totalDist += leg.distance
            totalTime += leg.duration
        }

        let sinuosity = RoutePlannerService.computeSinuosityDegPerKm(coords: combinedCoords)
        return [
            PlannedRouteCandidate(
                label: options.preferSmallRoads ? "Petites routes (Apple Plans)" : "Itinéraire (Apple Plans)",
                sourceRouter: "Apple MapKit",
                points: combinedCoords.map { RawTrackPoint(coordinate: $0) },
                navigationSteps: combinedSteps,
                distanceMeters: totalDist,
                durationSeconds: totalTime,
                sinuosityDegPerKm: sinuosity,
                isSmallRoadsChoice: options.preferSmallRoads
            ),
        ]
    }

    private struct AppleLegOutput: Sendable {
        let coords: [GeoCoordinate]
        let steps: [NavigationStep]
        let distance: Double
        let duration: Double
    }

    private nonisolated static func computeAppleLeg(
        from a: GeoCoordinate,
        to b: GeoCoordinate,
        avoidHighways: Bool,
        avoidTolls: Bool
    ) async -> AppleLegOutput? {
        await withCheckedContinuation { continuation in
            let req = MKDirections.Request()
            req.source = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: a.latitude, longitude: a.longitude)))
            req.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: b.latitude, longitude: b.longitude)))
            req.transportType = .automobile
            req.requestsAlternateRoutes = true
            if #available(iOS 18.0, *) {
                req.highwayPreference = avoidHighways ? .avoid : .any
                req.tollPreference = avoidTolls ? .avoid : .any
            }

            let directions = MKDirections(request: req)
            directions.calculate { response, _ in
                guard let routes = response?.routes, !routes.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                // Pick most winding route if avoiding highways, else fastest
                let chosen = avoidHighways
                    ? (routes.max { $0.polyline.pointCount < $1.polyline.pointCount } ?? routes[0])
                    : (routes.min { $0.expectedTravelTime < $1.expectedTravelTime } ?? routes[0])

                let count = chosen.polyline.pointCount
                var rawCoords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: count)
                chosen.polyline.getCoordinates(&rawCoords, range: NSRange(location: 0, length: count))
                let geoCoords = rawCoords.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) }

                var runningS = 0.0
                var steps: [NavigationStep] = []
                for step in chosen.steps where !step.instructions.isEmpty {
                    let ptCount = step.polyline.pointCount
                    var c = CLLocationCoordinate2D(latitude: a.latitude, longitude: a.longitude)
                    if ptCount > 0 {
                        step.polyline.getCoordinates(&c, range: NSRange(location: 0, length: 1))
                    }
                    steps.append(NavigationStep(
                        distanceS: runningS,
                        maneuver: .straight,
                        instructionText: step.instructions,
                        lengthMeters: step.distance,
                        coordinate: GeoCoordinate(latitude: c.latitude, longitude: c.longitude)
                    ))
                    runningS += step.distance
                }

                continuation.resume(returning: AppleLegOutput(
                    coords: geoCoords,
                    steps: steps,
                    distance: chosen.distance,
                    duration: chosen.expectedTravelTime
                ))
            }
        }
    }

    // MARK: - Attach GPX & Pre-Download Mode 2 Enrichment

    public func attachGPXToActiveProject(_ data: Data) async {
        guard var project = activeProject else {
            await createProject(name: "Parcours GPX", gpxData: data)
            return
        }
        guard let pkg = compileGPXLocally(data: data, overrideName: project.name) else { return }
        project.enrichedRoute = pkg
        project.customWaypoints = snapWaypoints(project.customWaypoints, onto: pkg)
        project.enrichedRoute?.customWaypoints = project.customWaypoints
        if project.segments.isEmpty, let seg = makeDefaultSegment(from: pkg) {
            project.segments = [seg]
        }
        project.updatedAt = Date()
        await persistActiveProject(project)
    }

    public func preDownloadActiveProjectOnline() async {
        guard var project = activeProject, let currentPkg = project.enrichedRoute else {
            lastErrorMessage = "Définis d'abord un itinéraire A→B ou importe un .GPX dans ce projet."
            return
        }

        isEnriching = true
        enrichmentProgress = 0.02
        enrichmentStatusMessage = "Pré-téléchargement Mode 2 (OSM, IGN 1 m, Météo, Visibilité 3D)..."
        lastErrorMessage = nil

        let rawPoints = currentPkg.samples.map {
            RawTrackPoint(
                coordinate: GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.rawElevation),
                surface: $0.surface,
                widthMeters: $0.widthMeters,
                crossSlope: $0.crossSlope
            )
        }

        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let diskCache = DiskEnrichmentCache(directoryURL: cacheDir.appendingPathComponent("RallyEnrichmentCache"))

        let orchestrator = EnrichmentDAGOrchestrator(
            osmProvider: OverpassOSMProvider(cache: diskCache),
            elevationProvider: CascadingElevationProvider(providers: [
                IGNGeoplateformeElevationProvider(cache: diskCache),
                CopernicusOpenElevationProvider(cache: diskCache),
                GPXFallbackElevationProvider(),
            ]),
            contextProvider: OpenMeteoContextProvider(cache: diskCache),
            visionProvider: NoOpVisionProvider(),
            recceProvider: StaticRecceHazardProvider(storedHazards: project.recceHazards)
        )

        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem

        let output = await orchestrator.compileRoute(
            name: project.name,
            rawPoints: rawPoints,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            baseConfig: cfg,
            plannedDriveDate: Date(),
            customWaypoints: project.customWaypoints,
            previousPackage: currentPkg,
            onProgress: { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.enrichmentProgress = event.overallProgress
                    self?.enrichmentStatusMessage = event.message
                }
            }
        )

        isEnriching = false
        completenessReport = output.report
        project.enrichedRoute = output.package
        project.customWaypoints = output.package.customWaypoints
        project.lastPreDownloadedAt = Date()
        project.updatedAt = Date()
        await persistActiveProject(project)
    }

    public func recompileActivePackageWithCurrentSettings() async {
        await scheduler.updateConfig(audioConfig)
        guard var project = activeProject, let pkg = project.enrichedRoute else { return }

        let rawPoints = pkg.samples.map {
            RawTrackPoint(
                coordinate: GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.rawElevation),
                surface: $0.surface,
                widthMeters: $0.widthMeters,
                crossSlope: $0.crossSlope
            )
        }
        let pipeline = PaceNotePipeline()
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        let recompiled = pipeline.compile(
            name: project.name,
            points: rawPoints,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg,
            additionalHazards: project.recceHazards,
            customWaypoints: project.customWaypoints,
            sourceStatuses: pkg.sourceStatuses
        )
        let reconciled = RoutePackageEditor.reconcileManualEdits(recompiled: recompiled, previous: pkg)
        project.enrichedRoute = reconciled.package
        project.updatedAt = Date()
        await persistActiveProject(project)
    }

    // MARK: - Project Custom Waypoints & Manual PaceNote Editing

    public func editPaceNote(id: UUID, patch: PaceNoteEditPatch) async {
        guard var project = activeProject, let pkg = project.enrichedRoute else { return }
        project.enrichedRoute = RoutePackageEditor.editPaceNote(
            id: id,
            in: pkg,
            patch: patch,
            notationSystem: notationSystem,
            vehicle: selectedVehicle
        )
        project.updatedAt = Date()
        await persistActiveProject(project)
    }

    public func saveCustomWaypoint(_ waypoint: CustomCallWaypoint, alwaysActiveGlobal: Bool) async {
        if alwaysActiveGlobal {
            var wp = waypoint
            wp.scope = .global
            if let idx = globalWaypoints.firstIndex(where: { $0.id == wp.id }) {
                globalWaypoints[idx] = wp
            } else {
                globalWaypoints.append(wp)
            }
            await store.saveGlobalWaypoints(globalWaypoints)
            return
        }

        if activeProject == nil {
            await createProject(name: "Mes Calls Perso")
        }
        guard var project = activeProject else { return }

        var wp = waypoint
        wp.scope = .route(routeId: project.id)
        if let pkg = project.enrichedRoute,
           let snapped = CustomCallTriggerEngine.snapToRoute(
               coordinate: wp.coordinate,
               origin: pkg.origin,
               samples: pkg.samples
           ),
           snapped.lateralOffsetMeters <= 80.0 {
            wp.snappedRouteDistanceS = snapped.snappedDistanceS
        }

        if let idx = project.customWaypoints.firstIndex(where: { $0.id == wp.id }) {
            project.customWaypoints[idx] = wp
        } else {
            project.customWaypoints.append(wp)
        }
        project.enrichedRoute?.customWaypoints = project.customWaypoints
        if let updatedPkg = project.enrichedRoute {
            var copy = updatedPkg
            copy.checksum = copy.computeChecksum()
            project.enrichedRoute = copy
        }
        project.updatedAt = Date()
        await persistActiveProject(project)
    }

    public func deleteCustomWaypoint(id: UUID) async {
        if var project = activeProject, project.customWaypoints.contains(where: { $0.id == id }) {
            project.customWaypoints.removeAll { $0.id == id }
            project.enrichedRoute?.customWaypoints = project.customWaypoints
            project.updatedAt = Date()
            await persistActiveProject(project)
        }
        if globalWaypoints.contains(where: { $0.id == id }) {
            globalWaypoints.removeAll { $0.id == id }
            await store.saveGlobalWaypoints(globalWaypoints)
        }
    }

    public func dropQuickRecceTag(type: HazardType, note: String) async {
        guard var project = activeProject,
              let coord = currentCoordinate ?? project.enrichedRoute?.origin else { return }
        let obs = RecceRoadAnalyzer.makeQuickTag(
            type: type,
            coordinate: coord,
            speedMPS: currentSpeedMPS,
            note: note
        )
        pendingRecceObservations.append(obs)
        detectedRecceCountThisDrive += 1
        let clustered = RecceMultiPassClusterer.cluster(observations: pendingRecceObservations)
        project.recceHazards.append(contentsOf: clustered.filter { hz in
            !project.recceHazards.contains(where: { $0.id == hz.id })
        })
        project.updatedAt = Date()
        await persistActiveProject(project)
    }

    // MARK: - Driving & Dry-Run Control (Auto-Opens Live Driving Map!)

    /// Starts the co-driver AND switches straight to the full-screen Live 3D Driving Map tab!
    public func startDrivingAndOpenMap() {
        selectedTab = .drive
        startDriving()
    }

    public func startDriving() {
        stopDriving()
        isDrivingActive = true
        offRouteSecondsCounter = 0.0
        detectedRecceCountThisDrive = 0
        pendingRecceObservations.removeAll()
        recceAnalyzer.reset()
        UIApplication.shared.isIdleTimerDisabled = true
        audioOutput.configureAudioSession()

        Task {
            if let proj = activeProject {
                await loadProjectIntoAudioScheduler(proj)
            }
        }

        switch driveSource {
        case .dryRun:
            startDryRunPlayback()
        case .liveGPS:
            routeMatcher.reset()
            segmentTimer?.reset()
            sensorManager.start()
        }
    }

    public func stopDriving() {
        let wasActive = isDrivingActive
        isDrivingActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        dryRunTask?.cancel()
        dryRunTask = nil
        sensorManager.stop()

        if wasActive && !pendingRecceObservations.isEmpty, var proj = activeProject {
            let newHazards = RecceMultiPassClusterer.cluster(observations: pendingRecceObservations)
            pendingRecceObservations.removeAll()
            proj.recceHazards.append(contentsOf: newHazards)
            proj.updatedAt = Date()
            Task { await persistActiveProject(proj) }
        }

        Task {
            await scheduler.reset()
        }
    }

    private func startDryRunPlayback() {
        guard let project = activeProject, let pkg = project.enrichedRoute else {
            lastErrorMessage = "Ce projet n'a pas de tracé : passe en « GPS Réel » ou trace un itinéraire A→B !"
            stopDriving()
            return
        }
        dryRunTask = Task { [weak self] in
            guard let self else { return }
            await self.loadProjectIntoAudioScheduler(project)

            var pkgForSim = pkg
            pkgForSim.customWaypoints = self.activeCustomWaypoints

            let simCfg = DryRunConfig(
                reactionTimeSeconds: self.audioConfig.reactionTimeSeconds,
                audioOutputLatencySeconds: self.audioConfig.bluetoothLatencySeconds,
                anticipationBrakeDecelMPS2: self.audioConfig.anticipationBrakeDecelMPS2,
                playbackSpeedMultiplier: self.dryRunSpeedMultiplier
            )
            let timeline = RouteDryRunSimulator.buildTimeline(for: pkgForSim, config: simCfg)
            let baseDate = Date()

            for await frame in RouteDryRunSimulator.playbackStream(
                package: pkgForSim,
                timeline: timeline,
                config: simCfg,
                frameIntervalSimSeconds: 0.20
            ) {
                if Task.isCancelled { break }
                self.currentCoordinate = frame.coordinate
                self.displayCoordinate = frame.coordinate
                self.currentHeadingDegrees = frame.headingDegrees
                self.currentSpeedMPS = frame.speedMPS
                self.currentDistanceS = frame.s
                self.trackingHealth = .nominal
                self.refreshUpcomingFeatures(atS: frame.s)
                self.refreshNearestCustomWaypoint(from: frame.coordinate, matchedS: frame.s)

                let pose = VehiclePoseSnapshot(
                    coordinate: frame.coordinate,
                    headingDegrees: frame.headingDegrees,
                    speedMPS: frame.speedMPS,
                    matchedRouteDistanceS: frame.s,
                    timestamp: baseDate.addingTimeInterval(frame.elapsedSimSeconds)
                )
                if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: self.activeCustomWaypoints) {
                    self.activeSpokenBanner = spoken
                }
            }
            self.isDrivingActive = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    // MARK: - Live Sensor Callbacks (20 Hz EKF + Road-Lock + Auto-Reroute)

    private func setupSensorCallbacks() {
        sensorManager.onHighRateCalibratedIMU = { [weak self] vAccel, ts in
            guard let self, self.isDrivingActive, self.driveSource == .liveGPS,
                  let coord = self.currentCoordinate else { return }
            let sample = RecceIMUSample(
                timestamp: ts,
                coordinate: coord,
                speedMPS: self.currentSpeedMPS,
                aLongMPS2: vAccel.x,
                aLatMPS2: vAccel.y,
                aVertMPS2: vAccel.z
            )
            if let obs = self.recceAnalyzer.ingest(sample) {
                self.pendingRecceObservations.append(obs)
                self.detectedRecceCountThisDrive += 1
            }
            self.currentRoadIRIProxy = self.recceAnalyzer.currentIRIProxy
        }

        sensorManager.onStateUpdate = { [weak self] fused, calStatus in
            guard let self else { return }
            self.currentCoordinate = fused.coordinate
            self.currentGPSAccuracyMeters = self.sensorManager.latestHorizontalAccuracyMeters
            self.isReducedGPSAccuracy = self.sensorManager.isReducedAccuracy
            self.calibrationStatus = calStatus

            guard self.isDrivingActive, self.driveSource == .liveGPS else {
                if self.displayCoordinate == nil {
                    self.displayCoordinate = fused.coordinate
                }
                return
            }

            self.currentSpeedMPS = fused.speedMPS
            self.currentHeadingDegrees = fused.headingDegrees
            self.trackingHealth = fused.health

            var matchedS: Double?
            if let pkg = self.activePackage {
                if let m = self.routeMatcher.match(pose: fused, origin: pkg.origin, samples: pkg.samples) {
                    if !m.isOffRoute {
                        self.offRouteSecondsCounter = 0.0
                        matchedS = m.matchedS
                        self.currentDistanceS = m.matchedS
                        // Road-lock display position when within 18 m of centerline for ultra-clean map tracking
                        if m.lateralOffsetMeters <= 18.0,
                           let snappedSample = pkg.samples.min(by: { abs($0.s - m.matchedS) < abs($1.s - m.matchedS) }) {
                            self.displayCoordinate = GeoCoordinate(
                                latitude: snappedSample.latitude,
                                longitude: snappedSample.longitude,
                                altitude: snappedSample.elevation
                            )
                        } else {
                            self.displayCoordinate = fused.coordinate
                        }
                        self.refreshUpcomingFeatures(atS: m.matchedS)
                    } else {
                        self.displayCoordinate = fused.coordinate
                        self.offRouteSecondsCounter += 0.06
                        // Auto-reroute if navigating to a destination and off-route > 6 s
                        if self.offRouteSecondsCounter >= 6.0,
                           !self.isRerouting,
                           let dest = self.activeNavDestination {
                            self.triggerAutomaticReroute(from: fused.coordinate, to: dest)
                        }
                    }
                }
            } else {
                self.displayCoordinate = fused.coordinate
            }
            self.refreshNearestCustomWaypoint(from: fused.coordinate, matchedS: matchedS)

            if var timer = self.segmentTimer {
                let timed = TimedTrackSample(
                    timestamp: fused.timestamp,
                    coordinate: fused.coordinate,
                    speedMPS: fused.speedMPS,
                    headingDegrees: fused.headingDegrees,
                    aLongMPS2: fused.aLongMPS2,
                    aLatMPS2: fused.aLatMPS2,
                    aVertMPS2: fused.aVertMPS2
                )
                let state = timer.ingest(timed)
                self.segmentTimer = timer
                self.liveSegmentState = state
                if case .finished(let completedRun) = state, var proj = self.activeProject {
                    proj.segmentRuns.insert(completedRun, at: 0)
                    proj.updatedAt = Date()
                    Task { await self.persistActiveProject(proj) }
                }
            }

            let pose = VehiclePoseSnapshot(
                coordinate: fused.coordinate,
                headingDegrees: fused.headingDegrees,
                speedMPS: fused.speedMPS,
                matchedRouteDistanceS: matchedS,
                timestamp: fused.timestamp
            )
            let wps = self.activeCustomWaypoints
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: wps) {
                    self.activeSpokenBanner = spoken
                }
            }
        }
    }

    private func triggerAutomaticReroute(from currentCoord: GeoCoordinate, to destination: RoutePlanStop) {
        isRerouting = true
        offRouteSecondsCounter = 0.0
        audioOutput.previewText("Recalcul de l'itinéraire.")

        let startStop = RoutePlanStop(label: "Position actuelle", coordinate: currentCoord)
        let opts = activeNavOptions
        Task { [weak self] in
            guard let self else { return }
            defer { self.isRerouting = false }
            await self.planNavigationRoute(start: startStop, detours: [], destination: destination, options: opts)
            if let best = self.plannedCandidates.first {
                await self.applyPlannedRoute(
                    candidate: best,
                    projectName: self.activeProject?.name ?? destination.label,
                    saveIntoExistingActiveProject: true,
                    runMode2PreDownload: false,
                    startNavigationImmediately: false
                )
                self.routeMatcher.reset()
            }
        }
    }

    // MARK: - Internal Helpers

    private func persistActiveProject(_ project: RallyProject) async {
        await store.saveProject(project)
        projects = await store.loadProjects()
        activeProjectId = project.id
        await loadProjectIntoAudioScheduler(project)
        if let pkg = project.enrichedRoute {
            refreshUpcomingFeatures(atS: currentDistanceS)
            if let firstSeg = project.segments.first {
                let pb = project.segmentRuns.filter { $0.segmentId == firstSeg.id }.min { $0.totalTimeSeconds < $1.totalTimeSeconds }
                segmentTimer = SegmentTimerEngine(
                    segment: firstSeg,
                    vehicleProfileId: selectedVehicle.id,
                    gripProfileId: selectedGrip.id,
                    referencePBRun: pb
                )
            }
            _ = pkg
        }
    }

    private func loadProjectIntoAudioScheduler(_ project: RallyProject) async {
        await scheduler.updateConfig(audioConfig)
        if var pkg = project.enrichedRoute {
            pkg.customWaypoints = []
            await scheduler.loadRoute(pkg, notationSystem: notationSystem)
        } else {
            await scheduler.reset()
        }
    }

    private func compileGPXLocally(data: Data, overrideName: String?) -> EnrichedRoutePackage? {
        do {
            let track = try GPXParser.parse(data: data)
            let pipeline = PaceNotePipeline()
            var config = PaceNoteEngineConfig.enrichedRoute
            config.notationSystem = notationSystem
            config.elevationQuality = .mediumDEM
            return pipeline.compile(
                name: overrideName ?? track.name,
                points: track.points,
                vehicle: selectedVehicle,
                grip: selectedGrip,
                config: config
            )
        } catch {
            lastErrorMessage = "Erreur import GPX : \(error.localizedDescription)"
            return nil
        }
    }

    private func snapWaypoints(_ wps: [CustomCallWaypoint], onto pkg: EnrichedRoutePackage) -> [CustomCallWaypoint] {
        wps.map { wp in
            var copy = wp
            if let s = CustomCallTriggerEngine.snapToRoute(coordinate: wp.coordinate, origin: pkg.origin, samples: pkg.samples),
               s.lateralOffsetMeters <= 80.0 {
                copy.snappedRouteDistanceS = s.snappedDistanceS
            }
            return copy
        }
    }

    private func makeDefaultSegment(from pkg: EnrichedRoutePackage) -> Segment? {
        guard pkg.samples.count >= 20 else { return nil }
        let startSample = pkg.samples[min(5, pkg.samples.count - 1)]
        let midSample = pkg.samples[pkg.samples.count / 2]
        let endSample = pkg.samples[max(0, pkg.samples.count - 6)]
        return Segment(
            name: "\(pkg.name) — Chrono",
            startGate: GeodesicGateDetector.makePerpendicularGate(
                label: "Départ",
                center: GeoCoordinate(latitude: startSample.latitude, longitude: startSample.longitude),
                headingDegrees: startSample.headingDegrees
            ),
            splitGates: [
                GeodesicGateDetector.makePerpendicularGate(
                    label: "Intermédiaire",
                    center: GeoCoordinate(latitude: midSample.latitude, longitude: midSample.longitude),
                    headingDegrees: midSample.headingDegrees
                ),
            ],
            finishGate: GeodesicGateDetector.makePerpendicularGate(
                label: "Arrivée",
                center: GeoCoordinate(latitude: endSample.latitude, longitude: endSample.longitude),
                headingDegrees: endSample.headingDegrees
            ),
            nominalLengthMeters: max(50.0, endSample.s - startSample.s)
        )
    }

    private func refreshUpcomingFeatures(atS s: Double) {
        if let notes = activePackage?.paceNotes,
           let idx = notes.firstIndex(where: { $0.distanceEnd >= s }) {
            let current = notes[idx]
            upcomingPaceNote = current
            distanceToUpcomingNote = max(0.0, current.distanceStart - s)
            nextPaceNotePreview = (idx + 1 < notes.count) ? notes[idx + 1] : nil
        } else {
            upcomingPaceNote = nil
            distanceToUpcomingNote = nil
            nextPaceNotePreview = nil
        }

        if let navSteps = activePackage?.navigationSteps,
           let nextStep = navSteps.first(where: { $0.maneuver != .depart && $0.distanceS >= s - 10.0 }) {
            upcomingNavigationStep = nextStep
            distanceToUpcomingNavStep = max(0.0, nextStep.distanceS - s)
        } else {
            upcomingNavigationStep = nil
            distanceToUpcomingNavStep = nil
        }
    }

    private func refreshNearestCustomWaypoint(from coord: GeoCoordinate, matchedS: Double?) {
        let wps = activeCustomWaypoints.filter(\.isEnabled)
        guard !wps.isEmpty else {
            nearestUpcomingCustomWaypoint = nil
            return
        }
        var best: (CustomCallWaypoint, Double)?
        for wp in wps {
            let d: Double
            if let ms = matchedS, let wpS = wp.snappedRouteDistanceS {
                let ds = wpS - ms
                guard ds >= -5.0 else { continue }
                d = max(0.0, ds)
            } else {
                d = GeoMath.haversineDistance(from: coord, to: wp.coordinate)
            }
            if best == nil || d < best!.1 {
                best = (wp, d)
            }
        }
        nearestUpcomingCustomWaypoint = best
    }

    private func observeThermalState() {
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            let state = ProcessInfo.processInfo.thermalState
            Task { @MainActor [weak self] in
                self?.thermalState = state
            }
        }
    }
}
