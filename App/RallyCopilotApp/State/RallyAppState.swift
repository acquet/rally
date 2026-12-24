import AudioCoDriver
import CoreGeo
import CoreLocation
import Enrichment
import Foundation
import MapKit
import Observation
import PaceNoteEngine
import SensorFusion
import UIKit

public enum AppTab: Hashable, Sendable {
    case navigation
}

public enum NavigationPhase: Equatable, Sendable {
    case idle
    case pickingOnMap
    case previewingRoute
    case navigating
}

@MainActor
@Observable
public final class RallyAppState {
    // MARK: - Navigation Skeleton & UI Flags
    public var selectedTab: AppTab = .navigation
    public var navigationPhase: NavigationPhase = .idle
    public var showSettingsSheet: Bool = false
    public var showDestinationSearchSheet: Bool = false
    public var showQuickReportSheet: Bool = false
    public var showRoadbookSheet: Bool = false

    // MARK: - Core Services (Reusing RallyKit Algorithms)
    public let audioOutput = IOSAudioOutput()
    public let sensorManager = IOSLocationAndMotionManager()
    public let routePlanner = RoutePlannerService()
    public let placeSearch = PlaceSearchService()
    private let sessionStore = NavigationSessionStore()
    private let roadContextService = RoadContextService()
    private let userAlertsStore = UserAlertsStore()

    private let scheduler: CoDriverScheduler
    private var routeMatcher = RouteMapMatcher()
    private var dryRunTask: Task<Void, Never>?
    private var roadContextTask: Task<Void, Never>?
    private var trafficTask: Task<Void, Never>?
    private var nearbyContextTask: Task<Void, Never>?
    private var lastNearbyFetchDate: Date = .distantPast
    private var lastSessionPersistDate: Date = .distantPast
    private var alertedCameraIds: Set<String> = []
    private var alertedUserAlertIds: Set<UUID> = []
    private var offRouteStartedAt: Date?
    private var hasAnnouncedArrival: Bool = false
    private var isRerouting: Bool = false

    // MARK: - Route Planning & Preview State
    public var preferSmallRoads: Bool = true
    public var avoidTolls: Bool = true
    public var destinationStop: RoutePlanStop?
    public var detourStops: [RoutePlanStop] = []
    public var isPickingDetourStop: Bool = false
    public var plannedCandidates: [PlannedRouteCandidate] = []
    public var selectedCandidateId: UUID?
    public var isPlanningRoute: Bool = false
    public var activePackage: EnrichedRoutePackage?
    public var lastErrorMessage: String?

    // MARK: - User Reports & Alerts
    public var userAlerts: [UserMapAlert] = []
    public var calibrationStatus: CalibrationStatus = CalibrationStatus(
        state: .uncalibrated,
        qualityScore: 0.0,
        mountStabilityScore: 1.0,
        rotationMatrix: .identity
    )

    // MARK: - Map, Traffic, Speed Limit & Radar Context
    public var showTraffic: Bool = {
        if UserDefaults.standard.object(forKey: "rally.showTraffic") == nil { return true }
        return UserDefaults.standard.bool(forKey: "rally.showTraffic")
    }() {
        didSet {
            UserDefaults.standard.set(showTraffic, forKey: "rally.showTraffic")
        }
    }
    public var trafficStatus: TrafficStatus = .unknown
    public var sampleSpeedLimitsKmh: [Int?] = []
    public var idleRoadSpeedLimitKmh: Int?
    public var routeSpeedCameras: [SpeedCameraAlert] = []
    public var upcomingSpeedCamera: (camera: SpeedCameraAlert, distanceMeters: Double)?

    // MARK: - Simulation & Audio Controls
    public var isSimulatedDrive: Bool = false
    public var simulationSpeedMultiplier: Double = 1.0
    public var isMuted: Bool = false {
        didSet {
            audioOutput.isMuted = isMuted
        }
    }

    // MARK: - Settings & Profiles
    public var selectedVehicle: VehicleProfile = .sportRoadCar
    public var selectedGrip: GripProfile = .dryAsphalt
    public var notationSystem: NotationSystem = .sixToOne
    public var audioConfig: CoDriverAudioConfig = .default

    // MARK: - Live Telemetry & Co-Driver Calls
    public var currentCoordinate: GeoCoordinate?
    /// Road-snapped coordinate for smooth jitter-free map display when matched within 18 m of route.
    public var displayCoordinate: GeoCoordinate?
    public var currentSpeedMPS: Double = 0.0
    public var currentHeadingDegrees: Double = 0.0
    public var currentDistanceS: Double = 0.0
    public var currentAltitudeMeters: Int?
    public var hasElevationData: Bool {
        guard let samples = activePackage?.samples, samples.count >= 2 else { return false }
        var minEle = Double.greatestFiniteMagnitude
        var maxEle = -Double.greatestFiniteMagnitude
        for s in samples {
            minEle = min(minEle, s.elevation)
            maxEle = max(maxEle, s.elevation)
        }
        return (maxEle - minEle) >= 3.0
    }

    public var currentSlopePercent: Int?
    public var currentGPSAccuracyMeters: Double?
    public var isReducedGPSAccuracy: Bool = false
    public var trackingHealth: TrackingHealth = .nominal
    public var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState

    // Trip Speed Telemetry
    public var tripMaxSpeedMPS: Double = 0.0
    private var tripSpeedSumMPS: Double = 0.0
    private var tripSpeedSampleCount: Int = 0

    public var upcomingPaceNote: PaceNote?
    public var distanceToUpcomingNote: Double?
    public var nextPaceNotePreview: PaceNote?
    public var upcomingNavigationStep: NavigationStep?
    public var distanceToUpcomingNavStep: Double?
    public var activeSpokenBanner: SpokenAnnouncement?

    public let isUITestMode: Bool

    // MARK: - Computed Trip & HUD Metrics

    public var selectedCandidate: PlannedRouteCandidate? {
        if let id = selectedCandidateId,
           let match = plannedCandidates.first(where: { $0.id == id }) {
            return match
        }
        return plannedCandidates.first
    }

    public var isNavigating: Bool {
        navigationPhase == .navigating
    }

    public var currentSpeedKmh: Int {
        Int((currentSpeedMPS * 3.6).rounded())
    }

    public var currentSpeedLimitKmh: Int? {
        if (navigationPhase == .previewingRoute || navigationPhase == .navigating),
           let pkg = activePackage,
           !sampleSpeedLimitsKmh.isEmpty,
           sampleSpeedLimitsKmh.count == pkg.samples.count {
            if let idx = nearestSampleIndex(atS: currentDistanceS, in: pkg.samples),
               let limit = sampleSpeedLimitsKmh[idx] {
                return limit
            }
        }
        return idleRoadSpeedLimitKmh
    }

    public var isOverSpeedLimit: Bool {
        guard let limit = currentSpeedLimitKmh else { return false }
        return currentSpeedKmh > limit + 3
    }

    public var recommendedCornerSpeedKmh: Int? {
        upcomingPaceNote.map { Int(($0.targetSpeedMPS * 3.6).rounded()) }
    }

    public var tripMaxSpeedKmh: Int {
        Int((tripMaxSpeedMPS * 3.6).rounded())
    }

    public var tripAverageSpeedKmh: Int {
        guard tripSpeedSampleCount > 0 else { return 0 }
        return Int(((tripSpeedSumMPS / Double(tripSpeedSampleCount)) * 3.6).rounded())
    }

    public var locationPermissionDenied: Bool {
        sensorManager.authorizationStatus == .denied || sensorManager.authorizationStatus == .restricted
    }

    public var totalRouteDistanceMeters: Double {
        activePackage?.totalLengthMeters ?? selectedCandidate?.distanceMeters ?? 0.0
    }

    public var remainingDistanceMeters: Double {
        max(0.0, totalRouteDistanceMeters - currentDistanceS)
    }

    public var tripProgressRatio: Double {
        let total = totalRouteDistanceMeters
        guard total > 1.0 else { return 0.0 }
        return min(1.0, max(0.0, currentDistanceS / total))
    }

    public var remainingDurationSeconds: Double {
        let totalDist = totalRouteDistanceMeters
        guard totalDist > 1.0 else { return 0.0 }
        let ratio = min(1.0, max(0.0, remainingDistanceMeters / totalDist))
        if let cand = selectedCandidate, cand.durationSeconds > 1.0 {
            return cand.durationSeconds * ratio
        }
        return remainingDistanceMeters / 15.3
    }

    public var estimatedArrivalDate: Date? {
        guard navigationPhase == .navigating || navigationPhase == .previewingRoute,
              remainingDurationSeconds > 0 else { return nil }
        return Date().addingTimeInterval(remainingDurationSeconds)
    }

    // MARK: - Init

    public init() {
        self.isUITestMode = ProcessInfo.processInfo.arguments.contains("-UITestMode")
        self.scheduler = CoDriverScheduler(config: .default, output: audioOutput)
        self.isMuted = audioOutput.isMuted

        if isUITestMode {
            let turiniStart = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1590.0)
            self.currentCoordinate = turiniStart
            self.displayCoordinate = turiniStart
            self.currentAltitudeMeters = 1590
            self.currentGPSAccuracyMeters = 4.0
            self.simulationSpeedMultiplier = 2.0
            self.idleRoadSpeedLimitKmh = 70
            self.placeSearch.updateRegion(around: turiniStart)
        }

        if !isUITestMode {
            self.userAlerts = userAlertsStore.load()
        }

        setupSensorCallbacks()
        observeThermalState()
        sensorManager.startPassiveTracking()

        // Restore any active navigation session evicted from RAM by iOS in background
        if !isUITestMode, let snapshot = sessionStore.loadValid() {
            resumeRestoredNavigation(snapshot: snapshot)
        }
    }

    // MARK: - App ScenePhase Lifecycle (Background / Lock-Screen Continuity)

    public func handleAppMovedToBackground() {
        if isNavigating {
            persistActiveSession(force: true)
            sensorManager.ensureBackgroundNavigationActive()
        }
    }

    public func handleAppReturnedToForeground() {
        UIApplication.shared.isIdleTimerDisabled = isNavigating
        if isNavigating {
            if isSimulatedDrive {
                sensorManager.startSimulationKeepAlive()
            } else {
                sensorManager.ensureBackgroundNavigationActive()
            }
        } else {
            sensorManager.startPassiveTracking()
        }
    }

    // MARK: - Route Planning (Valhalla OSM -> OSRM -> Apple MKDirections -> Demo Fallback in UITest)

    public func planRoute(to destination: RoutePlanStop) async {
        destinationStop = destination
        placeSearch.addRecent(destination)
        lastErrorMessage = nil
        isPlanningRoute = true
        navigationPhase = .previewingRoute
        plannedCandidates = []
        selectedCandidateId = nil
        activePackage = nil
        sampleSpeedLimitsKmh = []
        routeSpeedCameras = []
        upcomingSpeedCamera = nil
        trafficStatus = .unknown
        currentDistanceS = 0.0

        defer { isPlanningRoute = false }

        guard let startCoord = currentCoordinate ?? displayCoordinate else {
            sensorManager.requestOneShotLocation()
            lastErrorMessage = "Position GPS en cours d'acquisition — réessaie dans un instant."
            navigationPhase = .idle
            return
        }

        let start = RoutePlanStop(label: "Ma position", coordinate: startCoord)
        let options = RoutePlanOptions(
            preferSmallRoads: preferSmallRoads,
            maxReasonableDetourRatio: 1.30,
            avoidMotorways: preferSmallRoads,
            avoidTolls: avoidTolls
        )

        do {
            let results = try await routePlanner.planRoute(
                start: start,
                detours: detourStops,
                destination: destination,
                options: options
            )
            applyCandidates(results, destinationName: destination.label)
        } catch {
            if let appleCandidates = await planViaAppleMKDirectionsFallback(
                start: start,
                detours: detourStops,
                destination: destination,
                options: options
            ), !appleCandidates.isEmpty {
                let ranked = routePlanner.rankCandidates(appleCandidates, options: options)
                applyCandidates(ranked, destinationName: destination.label)
            } else if isUITestMode, let demoCand = makeDemoColDeTuriniCandidate(labelOverride: destination.label) {
                applyCandidates([demoCand], destinationName: destination.label)
            } else {
                lastErrorMessage = error.localizedDescription
                navigationPhase = .idle
            }
        }
    }

    public func recalculateCurrentRouteIfPreviewing() async {
        guard navigationPhase == .previewingRoute, let dest = destinationStop else { return }
        await planRoute(to: dest)
    }

    public func addDetour(_ stop: RoutePlanStop) async {
        isPickingDetourStop = false
        detourStops.append(stop)
        if navigationPhase == .previewingRoute, let dest = destinationStop {
            await planRoute(to: dest)
        }
    }

    public func removeDetour(id: UUID) async {
        detourStops.removeAll { $0.id == id }
        if navigationPhase == .previewingRoute, let dest = destinationStop {
            await planRoute(to: dest)
        }
    }

    public func addQuickUserAlert(kind: UserAlertKind, speedLimitKmh: Int? = nil, customText: String? = nil) {
        guard let coord = displayCoordinate ?? currentCoordinate else { return }
        let trimmed = customText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = (trimmed?.isEmpty == false) ? trimmed! : kind.defaultSpokenText

        var snappedS: Double?
        if let pkg = activePackage, !pkg.samples.isEmpty {
            let proj = LocalENUProjection(origin: pkg.origin)
            let enu = proj.toENU(coord)
            var bestDist = 60.0
            for sPt in pkg.samples {
                let d = hypot(enu.east - sPt.east, enu.north - sPt.north)
                if d < bestDist {
                    bestDist = d
                    snappedS = sPt.s
                }
            }
        }

        let alert = UserMapAlert(
            kind: kind,
            coordinate: coord,
            speedLimitKmh: speedLimitKmh,
            spokenText: spoken,
            snappedRouteS: snappedS
        )
        userAlerts.append(alert)
        if !isUITestMode {
            userAlertsStore.save(userAlerts)
        }

        if kind == .radar {
            routeSpeedCameras.append(SpeedCameraAlert(
                id: "user-\(alert.id.uuidString)",
                coordinate: coord,
                maxSpeedKmh: speedLimitKmh,
                snappedRouteS: snappedS,
                label: speedLimitKmh.map { "Radar signalé • \($0) km/h" } ?? "Radar signalé"
            ))
        }
        audioOutput.previewText("Signalement enregistré.")
    }

    public func clearUserAlerts() {
        userAlerts.removeAll()
        routeSpeedCameras.removeAll { $0.id.hasPrefix("user-") }
        alertedUserAlertIds.removeAll()
        userAlertsStore.clear()
    }

    public func selectCandidate(id: UUID) {
        guard let cand = plannedCandidates.first(where: { $0.id == id }) else { return }
        selectedCandidateId = id
        compileActivePackage(from: cand, name: destinationStop?.label ?? cand.label)
    }

    public func loadDemoColDeTuriniRouteForPreview() {
        lastErrorMessage = nil
        guard let cand = makeDemoColDeTuriniCandidate(labelOverride: nil),
              let lastPt = cand.points.last else {
            lastErrorMessage = "Tracé de démonstration Col de Turini introuvable dans le bundle."
            return
        }
        let dest = RoutePlanStop(label: "Col de Turini (Démo)", coordinate: lastPt.coordinate)
        destinationStop = dest
        currentCoordinate = cand.points.first?.coordinate
        displayCoordinate = cand.points.first?.coordinate
        currentHeadingDegrees = 0.0
        currentSpeedMPS = 0.0
        currentDistanceS = 0.0
        applyCandidates([cand], destinationName: dest.label)
        navigationPhase = .previewingRoute
    }

    public func cancelRoutePreview() {
        if isNavigating {
            stopNavigation()
            return
        }
        roadContextTask?.cancel()
        trafficTask?.cancel()
        plannedCandidates = []
        selectedCandidateId = nil
        activePackage = nil
        destinationStop = nil
        detourStops = []
        isPickingDetourStop = false
        sampleSpeedLimitsKmh = []
        routeSpeedCameras = []
        upcomingSpeedCamera = nil
        trafficStatus = .unknown
        upcomingPaceNote = nil
        distanceToUpcomingNote = nil
        nextPaceNotePreview = nil
        upcomingNavigationStep = nil
        distanceToUpcomingNavStep = nil
        activeSpokenBanner = nil
        lastErrorMessage = nil
        navigationPhase = .idle
    }

    // MARK: - Live GPS & Simulated Driving Navigation

    public func startNavigation(simulated: Bool) {
        guard let pkg = activePackage else {
            lastErrorMessage = "Choisis d'abord une destination pour démarrer la navigation."
            return
        }
        dryRunTask?.cancel()
        dryRunTask = nil
        lastErrorMessage = nil
        activeSpokenBanner = nil
        alertedCameraIds.removeAll()
        alertedUserAlertIds.removeAll()
        offRouteStartedAt = nil
        hasAnnouncedArrival = false
        currentDistanceS = 0.0
        tripMaxSpeedMPS = 0.0
        tripSpeedSumMPS = 0.0
        tripSpeedSampleCount = 0
        isSimulatedDrive = simulated
        navigationPhase = .navigating
        UIApplication.shared.isIdleTimerDisabled = true
        audioOutput.configureAudioSession()
        refreshUpcomingFeatures(atS: 0.0)
        persistActiveSession(force: true)

        Task {
            await scheduler.updateConfig(audioConfig)
            await scheduler.loadRoute(pkg, notationSystem: notationSystem)
        }

        if simulated {
            sensorManager.startSimulationKeepAlive()
            startDryRunPlayback(package: pkg, startingAtS: 0.0)
        } else {
            routeMatcher.reset()
            sensorManager.start()
        }
    }

    public func stopNavigation() {
        dryRunTask?.cancel()
        dryRunTask = nil
        roadContextTask?.cancel()
        trafficTask?.cancel()
        sessionStore.clear()
        sensorManager.stop() // Returns to passive foreground GPS tracking
        UIApplication.shared.isIdleTimerDisabled = false
        isSimulatedDrive = false
        activeSpokenBanner = nil
        alertedCameraIds.removeAll()
        alertedUserAlertIds.removeAll()
        offRouteStartedAt = nil
        hasAnnouncedArrival = false
        currentDistanceS = 0.0
        currentSpeedMPS = 0.0
        tripMaxSpeedMPS = 0.0
        tripSpeedSumMPS = 0.0
        tripSpeedSampleCount = 0
        currentSlopePercent = nil
        sampleSpeedLimitsKmh = []
        routeSpeedCameras = []
        upcomingSpeedCamera = nil
        trafficStatus = .unknown
        upcomingPaceNote = nil
        distanceToUpcomingNote = nil
        nextPaceNotePreview = nil
        upcomingNavigationStep = nil
        distanceToUpcomingNavStep = nil
        plannedCandidates = []
        selectedCandidateId = nil
        activePackage = nil
        destinationStop = nil
        detourStops = []
        isPickingDetourStop = false
        navigationPhase = .idle

        Task {
            await scheduler.reset()
        }
    }

    public func toggleMute() {
        isMuted.toggle()
    }

    public func toggleTraffic() {
        showTraffic.toggle()
    }

    public func toggleSimulationSpeed() {
        simulationSpeedMultiplier = simulationSpeedMultiplier >= 1.9 ? 1.0 : 2.0
    }

    public func recompileActivePackageWithCurrentSettings() async {
        await scheduler.updateConfig(audioConfig)
        guard let cand = selectedCandidate else { return }
        compileActivePackage(from: cand, name: destinationStop?.label ?? cand.label)
        if isNavigating, let pkg = activePackage {
            await scheduler.loadRoute(pkg, notationSystem: notationSystem)
            persistActiveSession(force: true)
        }
    }

    // MARK: - Session Restore

    private func resumeRestoredNavigation(snapshot: ActiveNavigationSnapshot) {
        let reconstructedCandidate = PlannedRouteCandidate(
            label: snapshot.routeLabel,
            sourceRouter: "Session restaurée",
            points: snapshot.activePackage.samples.map {
                RawTrackPoint(coordinate: GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.elevation))
            },
            navigationSteps: snapshot.activePackage.navigationSteps,
            distanceMeters: snapshot.activePackage.totalLengthMeters,
            durationSeconds: snapshot.estimatedTotalDurationSeconds,
            sinuosityDegPerKm: snapshot.sinuosityDegPerKm,
            isSmallRoadsChoice: snapshot.isSmallRoadsChoice
        )

        destinationStop = snapshot.destinationStop
        preferSmallRoads = snapshot.preferSmallRoads
        activePackage = snapshot.activePackage
        plannedCandidates = [reconstructedCandidate]
        selectedCandidateId = reconstructedCandidate.id
        currentDistanceS = snapshot.currentDistanceS
        isSimulatedDrive = snapshot.isSimulatedDrive
        tripMaxSpeedMPS = snapshot.tripMaxSpeedMPS
        tripSpeedSumMPS = snapshot.tripSpeedSumMPS
        tripSpeedSampleCount = snapshot.tripSpeedSampleCount

        if let idx = nearestSampleIndex(atS: snapshot.currentDistanceS, in: snapshot.activePackage.samples) {
            let sPt = snapshot.activePackage.samples[idx]
            let coord = GeoCoordinate(latitude: sPt.latitude, longitude: sPt.longitude, altitude: sPt.elevation)
            currentCoordinate = coord
            displayCoordinate = coord
            currentHeadingDegrees = sPt.headingDegrees
            currentAltitudeMeters = Int(sPt.elevation.rounded())
        }

        navigationPhase = .navigating
        UIApplication.shared.isIdleTimerDisabled = true
        audioOutput.configureAudioSession()
        refreshUpcomingFeatures(atS: snapshot.currentDistanceS)
        refreshRouteContextAndTraffic(for: snapshot.activePackage, candidate: reconstructedCandidate)

        Task {
            await scheduler.updateConfig(audioConfig)
            await scheduler.loadRoute(snapshot.activePackage, notationSystem: notationSystem)
        }

        if snapshot.isSimulatedDrive {
            sensorManager.startSimulationKeepAlive()
            startDryRunPlayback(package: snapshot.activePackage, startingAtS: snapshot.currentDistanceS)
        } else {
            routeMatcher.reset()
            sensorManager.start()
        }
    }

    private func persistActiveSession(force: Bool) {
        guard isNavigating,
              let dest = destinationStop,
              let pkg = activePackage else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastSessionPersistDate) >= 5.0 else { return }
        lastSessionPersistDate = now

        let snapshot = ActiveNavigationSnapshot(
            destinationStop: dest,
            activePackage: pkg,
            routeLabel: selectedCandidate?.label ?? dest.label,
            estimatedTotalDurationSeconds: selectedCandidate?.durationSeconds ?? (pkg.totalLengthMeters / 15.3),
            sinuosityDegPerKm: selectedCandidate?.sinuosityDegPerKm ?? 0.0,
            isSmallRoadsChoice: selectedCandidate?.isSmallRoadsChoice ?? preferSmallRoads,
            currentDistanceS: currentDistanceS,
            isSimulatedDrive: isSimulatedDrive,
            preferSmallRoads: preferSmallRoads,
            tripMaxSpeedMPS: tripMaxSpeedMPS,
            tripSpeedSumMPS: tripSpeedSumMPS,
            tripSpeedSampleCount: tripSpeedSampleCount,
            savedAt: now
        )
        sessionStore.save(snapshot)
    }

    // MARK: - Dry-Run Simulation Loop

    private func startDryRunPlayback(package pkg: EnrichedRoutePackage, startingAtS: Double) {
        dryRunTask = Task { [weak self] in
            guard let self else { return }
            await self.scheduler.updateConfig(self.audioConfig)
            await self.scheduler.loadRoute(pkg, notationSystem: self.notationSystem)

            let simCfg = DryRunConfig(
                reactionTimeSeconds: self.audioConfig.reactionTimeSeconds,
                audioOutputLatencySeconds: self.audioConfig.bluetoothLatencySeconds,
                anticipationBrakeDecelMPS2: self.audioConfig.anticipationBrakeDecelMPS2,
                playbackSpeedMultiplier: self.simulationSpeedMultiplier
            )
            let timeline = RouteDryRunSimulator.buildTimeline(for: pkg, config: simCfg)
            let baseDate = Date()

            for await frame in RouteDryRunSimulator.playbackStream(
                package: pkg,
                timeline: timeline,
                config: simCfg,
                frameIntervalSimSeconds: 0.20
            ) {
                if Task.isCancelled { break }
                if frame.s < startingAtS { continue }

                self.currentCoordinate = frame.coordinate
                self.displayCoordinate = frame.coordinate
                self.currentHeadingDegrees = frame.headingDegrees
                self.currentSpeedMPS = frame.speedMPS
                self.currentDistanceS = frame.s
                self.trackingHealth = .nominal
                self.recordTripSpeedSample(frame.speedMPS)

                self.refreshUpcomingFeatures(atS: frame.s)
                self.persistActiveSession(force: false)

                let pose = VehiclePoseSnapshot(
                    coordinate: frame.coordinate,
                    headingDegrees: frame.headingDegrees,
                    speedMPS: frame.speedMPS,
                    matchedRouteDistanceS: frame.s,
                    timestamp: baseDate.addingTimeInterval(frame.elapsedSimSeconds)
                )
                if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: []) {
                    self.activeSpokenBanner = spoken
                }
            }

            if !Task.isCancelled {
                self.stopNavigation()
            }
        }
    }

    // MARK: - Live Sensor Callbacks (Passive Foreground Tracking + Active 20 Hz EKF)

    private func setupSensorCallbacks() {
        sensorManager.onStateUpdate = { [weak self] fused, calStatus in
            guard let self else { return }
            self.calibrationStatus = calStatus
            // During active simulation, ignore real GPS fixes so they don't hijack the simulated car
            // (CoreLocation stays active solely as the OS background keep-alive anchor!)
            if self.navigationPhase == .navigating && self.isSimulatedDrive {
                return
            }

            self.currentCoordinate = fused.coordinate
            self.currentGPSAccuracyMeters = self.sensorManager.latestHorizontalAccuracyMeters
            self.isReducedGPSAccuracy = self.sensorManager.isReducedAccuracy
            self.trackingHealth = fused.health
            self.placeSearch.updateRegion(around: fused.coordinate)
            if let alt = fused.coordinate.altitude {
                self.currentAltitudeMeters = Int(alt.rounded())
            }

            guard self.navigationPhase == .navigating, !self.isSimulatedDrive else {
                // Passive tracking keeps the Waze map, chevron, heading, speedometer, and nearby speed sign alive!
                self.displayCoordinate = fused.coordinate
                self.currentSpeedMPS = fused.speedMPS
                self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, fused.headingDegrees, weightSecond: 0.45)
                self.maybeRefreshNearbyIdleContext(around: fused.coordinate)
                return
            }

            self.currentSpeedMPS = fused.speedMPS
            self.recordTripSpeedSample(fused.speedMPS)

            var matchedS: Double?
            if let pkg = self.activePackage,
               let m = self.routeMatcher.match(pose: fused, origin: pkg.origin, samples: pkg.samples) {
                if !m.isOffRoute {
                    self.offRouteStartedAt = nil
                    matchedS = m.matchedS
                    self.currentDistanceS = m.matchedS

                    // Continuous sub-meter road-lock with smooth blend zone (22 m -> 38 m)
                    if let snapped = m.snappedCoordinate {
                        if m.lateralOffsetMeters <= 22.0 {
                            self.displayCoordinate = snapped
                        } else if m.lateralOffsetMeters <= 38.0 {
                            let blend = (m.lateralOffsetMeters - 22.0) / 16.0
                            self.displayCoordinate = GeoCoordinate(
                                latitude: snapped.latitude + (fused.coordinate.latitude - snapped.latitude) * blend,
                                longitude: snapped.longitude + (fused.coordinate.longitude - snapped.longitude) * blend,
                                altitude: fused.coordinate.altitude ?? snapped.altitude
                            )
                        } else {
                            self.displayCoordinate = fused.coordinate
                        }
                    } else {
                        self.displayCoordinate = fused.coordinate
                    }

                    // Smooth shortest-angle heading blending road tangent (70%) + EKF/GPS heading (30%)
                    let targetHdg: Double = fused.speedMPS >= 2.5
                        ? Self.blendAngles(m.routeHeadingDegrees, fused.headingDegrees, weightSecond: 0.30)
                        : fused.headingDegrees
                    self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, targetHdg, weightSecond: 0.35)

                    self.refreshUpcomingFeatures(atS: m.matchedS)

                    // Arrival vocal announcement once per trip
                    if !self.hasAnnouncedArrival,
                       self.currentDistanceS >= 150.0,
                       self.remainingDistanceMeters <= 35.0 {
                        self.hasAnnouncedArrival = true
                        self.audioOutput.previewText("Vous êtes arrivé à destination.")
                    }
                } else {
                    self.displayCoordinate = fused.coordinate
                    self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, fused.headingDegrees, weightSecond: 0.35)
                    let now = Date()
                    if let started = self.offRouteStartedAt {
                        // Real wall-clock off-route timer (works identically at 20 Hz fg & 1 Hz bg!)
                        if now.timeIntervalSince(started) >= 5.0,
                           !self.isRerouting,
                           let dest = self.destinationStop {
                            self.triggerAutomaticReroute(from: fused.coordinate, to: dest)
                        }
                    } else {
                        self.offRouteStartedAt = now
                    }
                }
            } else {
                self.displayCoordinate = fused.coordinate
                self.currentHeadingDegrees = fused.headingDegrees
            }

            self.persistActiveSession(force: false)

            let pose = VehiclePoseSnapshot(
                coordinate: fused.coordinate,
                headingDegrees: fused.headingDegrees,
                speedMPS: fused.speedMPS,
                matchedRouteDistanceS: matchedS,
                timestamp: fused.timestamp
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: []) {
                    self.activeSpokenBanner = spoken
                }
            }
        }
    }

    private func triggerAutomaticReroute(from currentCoord: GeoCoordinate, to destination: RoutePlanStop) {
        isRerouting = true
        offRouteStartedAt = nil
        audioOutput.previewText("Recalcul de l'itinéraire.")

        let startStop = RoutePlanStop(label: "Ma position", coordinate: currentCoord)
        let options = RoutePlanOptions(
            preferSmallRoads: preferSmallRoads,
            maxReasonableDetourRatio: 1.30,
            avoidMotorways: preferSmallRoads,
            avoidTolls: avoidTolls
        )
        Task { [weak self] in
            guard let self else { return }
            defer { self.isRerouting = false }
            let results: [PlannedRouteCandidate]?
            if let r = try? await self.routePlanner.planRoute(start: startStop, detours: [], destination: destination, options: options),
               !r.isEmpty {
                results = r
            } else {
                results = await self.planViaAppleMKDirectionsFallback(start: startStop, detours: [], destination: destination, options: options)
            }
            if let best = results?.first, self.navigationPhase == .navigating {
                self.plannedCandidates = results ?? [best]
                self.selectedCandidateId = best.id
                self.compileActivePackage(from: best, name: destination.label)
                self.routeMatcher.reset()
                if let pkg = self.activePackage {
                    await self.scheduler.loadRoute(pkg, notationSystem: self.notationSystem)
                    self.persistActiveSession(force: true)
                }
            }
        }
    }

    // MARK: - Speed Limits, Fixed Radars & Live Traffic Fetching

    private func refreshRouteContextAndTraffic(for pkg: EnrichedRoutePackage, candidate: PlannedRouteCandidate) {
        roadContextTask?.cancel()
        trafficTask?.cancel()

        let samples = pkg.samples
        let origin = pkg.origin
        let isUITest = isUITestMode

        roadContextTask = Task { [weak self] in
            guard let self else { return }
            let ctx = await self.roadContextService.fetchRouteContext(samples: samples, origin: origin)
            if Task.isCancelled { return }

            var limits = ctx.sampleSpeedLimitsKmh
            var cameras = ctx.speedCameras

            // In UITestMode, guarantee deterministic road-sign & radar visibility if public APIs return empty on CI
            if isUITest {
                if !limits.contains(where: { $0 != nil }) {
                    limits = Array(repeating: 70, count: samples.count)
                }
                if cameras.isEmpty,
                   let demoPt = samples.first(where: { $0.s >= 220.0 }) ?? samples.dropFirst(samples.count / 5).first {
                    cameras = [
                        SpeedCameraAlert(
                            id: "demo-turini-radar",
                            coordinate: GeoCoordinate(latitude: demoPt.latitude, longitude: demoPt.longitude),
                            maxSpeedKmh: 70,
                            snappedRouteS: demoPt.s,
                            label: "Zone radar • 70 km/h"
                        ),
                    ]
                }
            }

            self.sampleSpeedLimitsKmh = limits
            self.routeSpeedCameras = cameras
            self.refreshUpcomingFeatures(atS: self.currentDistanceS)
        }

        if let first = samples.first, let last = samples.last {
            let start = GeoCoordinate(latitude: first.latitude, longitude: first.longitude)
            let dest = GeoCoordinate(latitude: last.latitude, longitude: last.longitude)
            let baseline = candidate.durationSeconds
            let avoidHw = preferSmallRoads
            let avoidT = avoidTolls

            trafficTask = Task { [weak self] in
                guard let self else { return }
                let status = await self.roadContextService.fetchLiveTrafficStatus(
                    from: start,
                    to: dest,
                    baselineDurationSeconds: baseline,
                    avoidHighways: avoidHw,
                    avoidTolls: avoidT
                )
                if Task.isCancelled { return }
                if status == .unknown && isUITest {
                    self.trafficStatus = .fluid
                } else {
                    self.trafficStatus = status
                }
            }
        }
    }

    private func maybeRefreshNearbyIdleContext(around coord: GeoCoordinate) {
        guard !isUITestMode, navigationPhase == .idle else { return }
        let now = Date()
        guard now.timeIntervalSince(lastNearbyFetchDate) >= 25.0 else { return }
        lastNearbyFetchDate = now
        nearbyContextTask?.cancel()
        nearbyContextTask = Task { [weak self] in
            guard let self else { return }
            guard let ctx = await self.roadContextService.fetchNearbyContext(around: coord) else { return }
            if Task.isCancelled || self.navigationPhase != .idle { return }
            self.idleRoadSpeedLimitKmh = ctx.speedLimitKmh
            self.routeSpeedCameras = ctx.nearbyCameras
        }
    }

    // MARK: - Compilation & Helpers

    private func applyCandidates(_ candidates: [PlannedRouteCandidate], destinationName: String) {
        plannedCandidates = candidates
        selectedCandidateId = candidates.first?.id
        if let first = candidates.first {
            compileActivePackage(from: first, name: destinationName)
        }
    }

    private func compileActivePackage(from candidate: PlannedRouteCandidate, name: String) {
        let pipeline = PaceNotePipeline()
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        var pkg = pipeline.compile(
            name: name,
            points: candidate.points,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        pkg.navigationSteps = candidate.navigationSteps
        pkg.checksum = pkg.computeChecksum()
        activePackage = pkg
        currentDistanceS = 0.0
        refreshUpcomingFeatures(atS: 0.0)
        refreshRouteContextAndTraffic(for: pkg, candidate: candidate)
    }

    private func makeDemoColDeTuriniCandidate(labelOverride: String?) -> PlannedRouteCandidate? {
        guard let url = Bundle.main.url(forResource: "col_du_turini_sample", withExtension: "gpx"),
              let data = try? Data(contentsOf: url),
              let track = try? GPXParser.parse(data: data),
              track.points.count >= 4 else {
            return nil
        }

        let coords = track.points.map(\.coordinate)
        var totalDist = 0.0
        for i in 1..<coords.count {
            totalDist += GeoMath.haversineDistance(from: coords[i - 1], to: coords[i])
        }
        let sinuosity = RoutePlannerService.computeSinuosityDegPerKm(coords: coords)
        let midIdx = coords.count / 2
        let steps = [
            NavigationStep(
                distanceS: 0.0,
                maneuver: .depart,
                instructionText: "Départ sur la D2566 — Col de Turini",
                streetName: "D2566",
                lengthMeters: totalDist * 0.5,
                coordinate: coords[0]
            ),
            NavigationStep(
                distanceS: totalDist * 0.5,
                maneuver: .keepRight,
                instructionText: "Restez sur la D2566 vers Sospel",
                streetName: "D2566",
                lengthMeters: totalDist * 0.5,
                coordinate: coords[midIdx]
            ),
            NavigationStep(
                distanceS: totalDist,
                maneuver: .arrive,
                instructionText: "Vous êtes arrivé au Col de Turini",
                lengthMeters: 0.0,
                coordinate: coords[coords.count - 1]
            ),
        ]

        let estDuration = max(60.0, totalDist / 13.3)
        return PlannedRouteCandidate(
            label: labelOverride ?? "Col de Turini (Démo)",
            sourceRouter: "GPX Démo",
            points: track.points,
            navigationSteps: steps,
            distanceMeters: totalDist,
            durationSeconds: estDuration,
            sinuosityDegPerKm: sinuosity,
            isSmallRoadsChoice: true
        )
    }

    private func recordTripSpeedSample(_ speedMPS: Double) {
        if speedMPS > tripMaxSpeedMPS {
            tripMaxSpeedMPS = speedMPS
        }
        if speedMPS >= 1.5 {
            tripSpeedSumMPS += speedMPS
            tripSpeedSampleCount += 1
        }
    }

    private func refreshUpcomingFeatures(atS s: Double) {
        if let samples = activePackage?.samples,
           let idx = nearestSampleIndex(atS: s, in: samples) {
            let sPt = samples[idx]
            if hasElevationData {
                currentAltitudeMeters = Int(sPt.elevation.rounded())
                currentSlopePercent = Int((sPt.slope * 100.0).rounded())
            } else {
                currentAltitudeMeters = currentCoordinate?.altitude.flatMap { abs($0) > 1.0 ? Int($0.rounded()) : nil }
                currentSlopePercent = nil
            }
        }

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

        // Fixed radar / speed-camera countdown within 650 m ahead
        let upcomingCam = routeSpeedCameras
            .compactMap { cam -> (SpeedCameraAlert, Double)? in
                guard let camS = cam.snappedRouteS else { return nil }
                let dist = camS - s
                guard dist >= 0.0 && dist <= 650.0 else { return nil }
                return (cam, dist)
            }
            .min { $0.1 < $1.1 }
        upcomingSpeedCamera = upcomingCam

        if isNavigating, let (cam, dist) = upcomingCam, dist <= 480.0, !alertedCameraIds.contains(cam.id) {
            alertedCameraIds.insert(cam.id)
            let rounded = max(50, Int((dist / 50.0).rounded()) * 50)
            let msg: String
            if let limit = cam.maxSpeedKmh {
                msg = "Attention, zone de contrôle à \(limit) kilomètres heure dans \(rounded) mètres"
            } else {
                msg = "Attention, zone radar dans \(rounded) mètres"
            }
            let announcement = SpokenAnnouncement(
                priority: .p1TightCorner,
                text: msg,
                urgentShortText: "Zone radar",
                estimatedDurationSeconds: 2.5,
                featureDistanceS: cam.snappedRouteS ?? s + dist
            )
            Task { [weak self] in
                await self?.audioOutput.speak(announcement, interruptCurrent: false)
            }
        }

        // User-reported alerts (dangers, bumps, custom voice notes) within 450 m ahead
        if isNavigating {
            for alert in userAlerts where alert.kind != .radar && !alertedUserAlertIds.contains(alert.id) {
                guard let alertS = alert.snappedRouteS else { continue }
                let dist = alertS - s
                if dist >= 0.0 && dist <= 450.0 {
                    alertedUserAlertIds.insert(alert.id)
                    let announcement = SpokenAnnouncement(
                        priority: .p1TightCorner,
                        text: alert.spokenText,
                        urgentShortText: alert.spokenText,
                        estimatedDurationSeconds: 2.5,
                        isCustomWaypointCall: true,
                        featureDistanceS: alertS
                    )
                    Task { [weak self] in
                        await self?.audioOutput.speak(announcement, interruptCurrent: false)
                    }
                }
            }
        }
    }

    private static func blendAngles(_ a: Double, _ b: Double, weightSecond w: Double) -> Double {
        var delta = (b - a).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 { delta -= 360.0 }
        if delta < -180.0 { delta += 360.0 }
        var out = (a + delta * w).truncatingRemainder(dividingBy: 360.0)
        if out < 0.0 { out += 360.0 }
        return out
    }

    private func nearestSampleIndex(atS s: Double, in samples: [RoadSample]) -> Int? {
        guard !samples.isEmpty else { return nil }
        var lo = 0
        var hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].s < s {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo > 0 && abs(samples[lo - 1].s - s) < abs(samples[lo].s - s) {
            return lo - 1
        }
        return lo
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

    // MARK: - Apple MapKit MKDirections Fallback (Swift 6 Sendable-safe)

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
                label: options.preferSmallRoads ? "Petites routes (Apple)" : "Itinéraire (Apple)",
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
}
