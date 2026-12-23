import AudioCoDriver
import CoreGeo
import CoreLocation
import Enrichment
import Foundation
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

@MainActor
@Observable
public final class RallyAppState {
    // MARK: - Core Services
    public let audioOutput = IOSAudioOutput()
    public let sensorManager = IOSLocationAndMotionManager()
    public let store = LocalRouteStore()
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

    // MARK: - Named Projects (Each Project owns its pre-downloaded route + special custom calls + segments + recce)
    public var projects: [RallyProject] = []
    public var activeProjectId: UUID?
    public var globalWaypoints: [CustomCallWaypoint] = []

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
    public var currentHeadingDegrees: Double = 0.0
    public var currentGPSAccuracyMeters: Double?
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
    public var nearestUpcomingCustomWaypoint: (waypoint: CustomCallWaypoint, distanceMeters: Double)?
    public var activeSpokenBanner: SpokenAnnouncement?
    public var liveSegmentState: SegmentTimingState = .idle
    public var currentRoadIRIProxy: Double = 0.0
    public var detectedRecceCountThisDrive: Int = 0
    public var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState

    // MARK: - Convenience Project Accessors

    public var activeProject: RallyProject? {
        guard let id = activeProjectId else { return projects.first }
        return projects.first { $0.id == id }
    }

    public var activePackage: EnrichedRoutePackage? {
        activeProject?.enrichedRoute
    }

    /// Waypoints active right now = current loaded Project's special custom calls + any explicitly Global waypoints.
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
    }

    /// Creates a new named project (either empty for map custom calls, or with an initial GPX track).
    @discardableResult
    public func createProject(name: String, notes: String = "", gpxData: Data? = nil) async -> RallyProject {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let projectName = trimmed.isEmpty ? "Nouveau Projet" : trimmed

        var pkg: EnrichedRoutePackage?
        if let gpxData {
            pkg = compileGPXLocally(data: gpxData, overrideName: projectName)
        }

        let project = RallyProject(
            name: projectName,
            notes: notes,
            enrichedRoute: pkg,
            customWaypoints: []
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
        // Auto-create a default geodesic Segment covering the Col de Turini stage
        if let pkg = project.enrichedRoute, let seg = makeDefaultSegment(from: pkg) {
            project.segments = [seg]
            project.lastPreDownloadedAt = Date()
            await persistActiveProject(project)
        }
    }

    /// Switches the active Project: loads ONLY this project's pre-downloaded notes, custom calls, and segments!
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
            currentCoordinate = pkg.origin
            refreshUpcomingNote(atS: 0.0)
            // Default to Dry-Run if demo has route and user isn't driving, keep Live GPS if waypoint-only
        } else {
            upcomingPaceNote = nil
            distanceToUpcomingNote = nil
            nextPaceNotePreview = nil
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

    // MARK: - Attach GPX & Pre-Download Mode 2 Enrichment into Active Project

    public func attachGPXToActiveProject(_ data: Data) async {
        guard var project = activeProject else {
            await createProject(name: "Parcours GPX", gpxData: data)
            return
        }
        guard let pkg = compileGPXLocally(data: data, overrideName: project.name) else { return }
        project.enrichedRoute = pkg
        // Re-snap existing project custom waypoints onto the newly imported route
        project.customWaypoints = snapWaypoints(project.customWaypoints, onto: pkg)
        project.enrichedRoute?.customWaypoints = project.customWaypoints
        if project.segments.isEmpty, let seg = makeDefaultSegment(from: pkg) {
            project.segments = [seg]
        }
        project.updatedAt = Date()
        await persistActiveProject(project)
    }

    /// Pre-downloads and compiles full Mode 2 multi-source data (OSM + IGN 1m/Copernicus + Météo/Soleil + 3D LOS + Recce)
    /// into the active Project so it runs 100% offline in the car.
    public func preDownloadActiveProjectOnline() async {
        guard var project = activeProject, let currentPkg = project.enrichedRoute else {
            lastErrorMessage = "Importe d'abord un fichier .GPX dans ce projet pour pré-télécharger les notes Mode 2."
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

    /// Saves a custom voice waypoint directly into the ACTIVE Project (or globally across all projects if chosen).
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

        // Ensure an active project exists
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

    /// Quick 1-tap Recce tag (bump / gravel / water / don't cut) at current GPS pose.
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

    // MARK: - Driving & Dry-Run Control

    public func startDriving() {
        stopDriving()
        isDrivingActive = true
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

        // Persist any clustered Recce IMU observations detected during the drive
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
            lastErrorMessage = "Ce projet ne contient pas de tracé GPX : passe en mode « GPS Réel » pour déclencher tes waypoints sur la route !"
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
                frameIntervalSimSeconds: 0.25
            ) {
                if Task.isCancelled { break }
                self.currentCoordinate = frame.coordinate
                self.currentHeadingDegrees = frame.headingDegrees
                self.currentSpeedMPS = frame.speedMPS
                self.currentDistanceS = frame.s
                self.trackingHealth = .nominal
                self.refreshUpcomingNote(atS: frame.s)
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

    // MARK: - Live Sensor Callbacks (Zero-Crash CoreLocation + 50 Hz CoreMotionPump)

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
            // Keep latest coordinate updated even before driving (for "Center on Me" on Map!)
            self.currentCoordinate = fused.coordinate
            self.currentGPSAccuracyMeters = self.sensorManager.latestHorizontalAccuracyMeters
            self.calibrationStatus = calStatus
            guard self.isDrivingActive, self.driveSource == .liveGPS else { return }

            self.currentSpeedMPS = fused.speedMPS
            self.currentHeadingDegrees = fused.headingDegrees
            self.trackingHealth = fused.health

            var matchedS: Double?
            if let pkg = self.activePackage {
                if let m = self.routeMatcher.match(pose: fused, origin: pkg.origin, samples: pkg.samples), !m.isOffRoute {
                    matchedS = m.matchedS
                    self.currentDistanceS = m.matchedS
                    self.refreshUpcomingNote(atS: m.matchedS)
                }
            }
            self.refreshNearestCustomWaypoint(from: fused.coordinate, matchedS: matchedS)

            // Phase 5: Geodesic Segment Chrono update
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

            // Phase 4 + Custom Waypoint Voice Scheduler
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

    // MARK: - Internal Helpers

    private func persistActiveProject(_ project: RallyProject) async {
        await store.saveProject(project)
        projects = await store.loadProjects()
        activeProjectId = project.id
        await loadProjectIntoAudioScheduler(project)
        if let pkg = project.enrichedRoute {
            refreshUpcomingNote(atS: currentDistanceS)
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
            // Avoid double-evaluating project waypoints: scheduler takes route waypoints from pkg
            // and we pass only globalWaypoints separately (or keep routeCustomWaypoints empty and pass activeCustomWaypoints).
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

    private func refreshUpcomingNote(atS s: Double) {
        guard let notes = activePackage?.paceNotes else {
            upcomingPaceNote = nil
            distanceToUpcomingNote = nil
            nextPaceNotePreview = nil
            return
        }
        if let idx = notes.firstIndex(where: { $0.distanceEnd >= s }) {
            let current = notes[idx]
            upcomingPaceNote = current
            distanceToUpcomingNote = max(0.0, current.distanceStart - s)
            nextPaceNotePreview = (idx + 1 < notes.count) ? notes[idx + 1] : nil
        } else {
            upcomingPaceNote = nil
            distanceToUpcomingNote = nil
            nextPaceNotePreview = nil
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
