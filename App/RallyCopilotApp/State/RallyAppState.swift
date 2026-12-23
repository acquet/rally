import AudioCoDriver
import CoreGeo
import Enrichment
import Foundation
import Observation
import PaceNoteEngine
import SensorFusion
import UIKit

public enum ActiveDriveSource: String, CaseIterable, Sendable {
    case dryRun = "Simulation (Dry-Run)"
    case liveGPS = "GPS Réel"
}

public enum CopilotOperationMode: String, CaseIterable, Sendable {
    case enrichedRoute = "Mode 2 — Trajet"
    case freeRide = "Mode 1 — Free Ride"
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
    private var dryRunTask: Task<Void, Never>?

    // MARK: - Persisted Settings & Profiles
    public var selectedVehicle: VehicleProfile = .sportRoadCar
    public var selectedGrip: GripProfile = .dryAsphalt
    public var notationSystem: NotationSystem = .sixToOne
    public var audioConfig: CoDriverAudioConfig = .default
    public var operationMode: CopilotOperationMode = .enrichedRoute
    public var driveSource: ActiveDriveSource = .dryRun
    public var dryRunSpeedMultiplier: Double = 1.5
    public var hasAcceptedSafetyNotice: Bool = UserDefaults.standard.bool(forKey: "rally.safetyAccepted")

    // MARK: - Active Route, Global Waypoints & Compilation State
    public var activePackage: EnrichedRoutePackage?
    public var savedRoutes: [EnrichedRoutePackage] = []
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
    public var activeSpokenBanner: SpokenAnnouncement?
    public var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState

    public init() {
        self.scheduler = CoDriverScheduler(config: .default, output: audioOutput)
        setupSensorCallbacks()
        observeThermalState()
        Task {
            await bootstrapInitialData()
        }
    }

    // MARK: - Bootstrap & Sample Stage

    public func bootstrapInitialData() async {
        globalWaypoints = await store.loadGlobalWaypoints()
        savedRoutes = await store.loadSavedRoutes()

        if let firstSaved = savedRoutes.first {
            activePackage = firstSaved
            await scheduler.loadRoute(firstSaved, notationSystem: notationSystem)
            refreshUpcomingNote(atS: 0.0)
        } else {
            await loadBundledColDeTurini()
        }
    }

    public func loadBundledColDeTurini() async {
        guard let url = Bundle.main.url(forResource: "col_du_turini_sample", withExtension: "gpx"),
              let data = try? Data(contentsOf: url) else {
            lastErrorMessage = "Fichier exemple Col de Turini introuvable."
            return
        }
        await importGPXData(data, runOnlineEnrichment: false)
    }

    public func acceptSafetyNotice() {
        hasAcceptedSafetyNotice = true
        UserDefaults.standard.set(true, forKey: "rally.safetyAccepted")
    }

    // MARK: - Import GPX & Run Mode 2 Multi-Source Enrichment DAG

    public func importGPXData(_ data: Data, runOnlineEnrichment: Bool) async {
        do {
            let track = try GPXParser.parse(data: data)
            if runOnlineEnrichment {
                await enrichTrack(name: track.name, rawPoints: track.points)
            } else {
                let pipeline = PaceNotePipeline()
                var config = PaceNoteEngineConfig.enrichedRoute
                config.notationSystem = notationSystem
                config.elevationQuality = .mediumDEM
                let pkg = pipeline.compile(
                    name: track.name,
                    points: track.points,
                    vehicle: selectedVehicle,
                    grip: selectedGrip,
                    config: config
                )
                await applyNewPackage(pkg, report: nil)
            }
        } catch {
            lastErrorMessage = "Erreur import GPX : \(error.localizedDescription)"
        }
    }

    /// Triggers full Mode 2 async multi-source DAG (OSM + IGN/Copernicus + Météo/Soleil + 3D LOS + Fusion).
    public func enrichActiveRouteOnline() async {
        guard let current = activePackage else { return }
        let rawPoints = current.samples.map {
            RawTrackPoint(
                coordinate: GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.rawElevation),
                surface: $0.surface,
                widthMeters: $0.widthMeters,
                crossSlope: $0.crossSlope
            )
        }
        await enrichTrack(name: current.name, rawPoints: rawPoints, previousPackage: current)
    }

    private func enrichTrack(
        name: String,
        rawPoints: [RawTrackPoint],
        previousPackage: EnrichedRoutePackage? = nil
    ) async {
        isEnriching = true
        enrichmentProgress = 0.02
        enrichmentStatusMessage = "Démarrage pipeline Mode 2..."
        lastErrorMessage = nil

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
            recceProvider: StaticRecceHazardProvider()
        )

        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem

        let output = await orchestrator.compileRoute(
            name: name,
            rawPoints: rawPoints,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            baseConfig: cfg,
            plannedDriveDate: Date(),
            customWaypoints: previousPackage?.customWaypoints ?? [],
            previousPackage: previousPackage,
            onProgress: { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.enrichmentProgress = event.overallProgress
                    self?.enrichmentStatusMessage = event.message
                }
            }
        )

        isEnriching = false
        await applyNewPackage(output.package, report: output.report)
    }

    public func recompileActivePackageWithCurrentSettings() async {
        guard let pkg = activePackage else { return }
        await scheduler.updateConfig(audioConfig)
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
            name: pkg.name,
            points: rawPoints,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg,
            customWaypoints: pkg.customWaypoints,
            sourceStatuses: pkg.sourceStatuses
        )
        let reconciled = RoutePackageEditor.reconcileManualEdits(recompiled: recompiled, previous: pkg)
        await applyNewPackage(reconciled.package, report: completenessReport)
    }

    private func applyNewPackage(_ package: EnrichedRoutePackage, report: EnrichmentCompletenessReport?) async {
        activePackage = package
        completenessReport = report
        await store.saveRoute(package)
        savedRoutes = await store.loadSavedRoutes()
        await scheduler.updateConfig(audioConfig)
        await scheduler.loadRoute(package, notationSystem: notationSystem)
        currentDistanceS = 0.0
        currentCoordinate = package.origin
        refreshUpcomingNote(atS: 0.0)
    }

    // MARK: - Manual Note Editing & Custom Geo-Triggered Waypoint Calls

    public func editPaceNote(id: UUID, patch: PaceNoteEditPatch) async {
        guard let pkg = activePackage else { return }
        let updated = RoutePackageEditor.editPaceNote(
            id: id,
            in: pkg,
            patch: patch,
            notationSystem: notationSystem,
            vehicle: selectedVehicle
        )
        await applyNewPackage(updated, report: completenessReport)
    }

    public func saveCustomWaypoint(_ waypoint: CustomCallWaypoint, attachToActiveRoute: Bool) async {
        if attachToActiveRoute, let pkg = activePackage {
            let updated: EnrichedRoutePackage
            if pkg.customWaypoints.contains(where: { $0.id == waypoint.id }) {
                updated = RoutePackageEditor.updateCustomWaypoint(waypoint, in: pkg)
            } else {
                updated = RoutePackageEditor.addCustomWaypoint(
                    waypoint,
                    to: pkg,
                    autoSnapToRoute: true,
                    inferRouteHeadingIfAnyDirection: false
                )
            }
            await applyNewPackage(updated, report: completenessReport)
        } else {
            var wp = waypoint
            wp.scope = .global
            if let idx = globalWaypoints.firstIndex(where: { $0.id == wp.id }) {
                globalWaypoints[idx] = wp
            } else {
                globalWaypoints.append(wp)
            }
            await store.saveGlobalWaypoints(globalWaypoints)
        }
    }

    public func deleteCustomWaypoint(id: UUID) async {
        if let pkg = activePackage, pkg.customWaypoints.contains(where: { $0.id == id }) {
            let updated = RoutePackageEditor.removeCustomWaypoint(id: id, from: pkg)
            await applyNewPackage(updated, report: completenessReport)
        }
        if globalWaypoints.contains(where: { $0.id == id }) {
            globalWaypoints.removeAll { $0.id == id }
            await store.saveGlobalWaypoints(globalWaypoints)
        }
    }

    /// All waypoints visible on the map right now (active route pins + global library pins).
    public var allVisibleWaypoints: [CustomCallWaypoint] {
        (activePackage?.customWaypoints ?? []) + globalWaypoints
    }

    // MARK: - Driving & Dry-Run Playback Control

    public func startDriving() {
        stopDriving()
        isDrivingActive = true
        UIApplication.shared.isIdleTimerDisabled = true
        audioOutput.configureAudioSession()

        switch driveSource {
        case .dryRun:
            startDryRunPlayback()
        case .liveGPS:
            routeMatcher.reset()
            sensorManager.start()
        }
    }

    public func stopDriving() {
        isDrivingActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        dryRunTask?.cancel()
        dryRunTask = nil
        sensorManager.stop()
        Task {
            await scheduler.reset()
        }
    }

    private func startDryRunPlayback() {
        guard let pkg = activePackage else {
            stopDriving()
            return
        }
        dryRunTask = Task { [weak self] in
            guard let self else { return }
            await self.scheduler.updateConfig(self.audioConfig)
            await self.scheduler.loadRoute(pkg, notationSystem: self.notationSystem)

            let simCfg = DryRunConfig(
                reactionTimeSeconds: self.audioConfig.reactionTimeSeconds,
                audioOutputLatencySeconds: self.audioConfig.bluetoothLatencySeconds,
                anticipationBrakeDecelMPS2: self.audioConfig.anticipationBrakeDecelMPS2,
                playbackSpeedMultiplier: self.dryRunSpeedMultiplier
            )
            let timeline = RouteDryRunSimulator.buildTimeline(for: pkg, config: simCfg)
            let baseDate = Date()

            for await frame in RouteDryRunSimulator.playbackStream(
                package: pkg,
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

                let pose = VehiclePoseSnapshot(
                    coordinate: frame.coordinate,
                    headingDegrees: frame.headingDegrees,
                    speedMPS: frame.speedMPS,
                    matchedRouteDistanceS: frame.s,
                    timestamp: baseDate.addingTimeInterval(frame.elapsedSimSeconds)
                )
                if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: self.globalWaypoints) {
                    self.activeSpokenBanner = spoken
                }
            }
            self.isDrivingActive = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    // MARK: - Live Sensor Callbacks & Thermal Guard

    private func setupSensorCallbacks() {
        sensorManager.onStateUpdate = { [weak self] fused, calStatus in
            guard let self, self.isDrivingActive, self.driveSource == .liveGPS else { return }
            self.currentCoordinate = fused.coordinate
            self.currentSpeedMPS = fused.speedMPS
            self.currentHeadingDegrees = fused.headingDegrees
            self.trackingHealth = fused.health
            self.calibrationStatus = calStatus

            var matchedS: Double?
            if self.operationMode == .enrichedRoute, let pkg = self.activePackage {
                if let m = self.routeMatcher.match(pose: fused, origin: pkg.origin, samples: pkg.samples), !m.isOffRoute {
                    matchedS = m.matchedS
                    self.currentDistanceS = m.matchedS
                    self.refreshUpcomingNote(atS: m.matchedS)
                }
            }

            let pose = VehiclePoseSnapshot(
                coordinate: fused.coordinate,
                headingDegrees: fused.headingDegrees,
                speedMPS: fused.speedMPS,
                matchedRouteDistanceS: matchedS,
                timestamp: fused.timestamp
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: self.globalWaypoints) {
                    self.activeSpokenBanner = spoken
                }
            }
        }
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
