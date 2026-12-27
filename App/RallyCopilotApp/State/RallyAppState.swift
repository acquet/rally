import AudioCoDriver
import CoreGeo
import CoreLocation
import Enrichment
import Foundation
import MapKit
import Observation
import PaceNoteEngine
import SensorFusion
import Telemetry
import UIKit

public struct PrecomputedCornerOverlay: Identifiable, @unchecked Sendable {
    public let id: UUID
    public let severity: CornerSeverity
    public let distanceStart: Double
    public let distanceEnd: Double
    public let coordinates: [CLLocationCoordinate2D]
}

public enum AppTab: Hashable, Sendable {
    case navigation
    case explore
    case routes
    case chrono
    case sessions
}

public enum DrivingPacePreset: String, CaseIterable, Identifiable, Sendable {
    case touring
    case sport
    case attack

    public var id: String { rawValue }

    public var labelFR: String {
        switch self {
        case .touring: return "Balade"
        case .sport: return "Sport"
        case .attack: return "Attaque"
        }
    }

    public var reactionTimeSeconds: Double {
        switch self {
        case .touring: return 2.2
        case .sport: return 1.6
        case .attack: return 1.1
        }
    }
}

public enum NavigationPhase: Equatable, Sendable {
    case idle
    case pickingOnMap
    case previewingRoute
    case navigating
    case freeRide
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
    public var showHUDCustomizerSheet: Bool = false
    public var showMapTemplateSheet: Bool = false
    public var showSensorsSheet: Bool = false
    public var showWindshieldHUD: Bool = false
    public var showCoDriverQuickTuneSheet: Bool = false
    public var drivingPacePreset: DrivingPacePreset = .sport
    public var isAutoBumpDetectionEnabled: Bool = true
    public var activeSessionBumpsDetected: Int = 0
    public var latestDetectedBumpBanner: String?
    private var lastIMUBumpTimestamp: Date = .distantPast

    // MARK: - Core Services (Reusing RallyKit Algorithms)
    public let audioOutput = IOSAudioOutput()
    public let sensorManager = IOSLocationAndMotionManager()
    public let wearableManager = WearableAndExternalSensorManager()
    public let routePlanner = RoutePlannerService()
    public let placeSearch = PlaceSearchService()
    public let rallyDiscovery = RallyDiscoveryService()
    private let sharedEnrichmentCache: DiskEnrichmentCache = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let cacheURL = base
            .appendingPathComponent("RallyCopilot", isDirectory: true)
            .appendingPathComponent("EnrichmentCache", isDirectory: true)
        return DiskEnrichmentCache(directoryURL: cacheURL)
    }()
    private let sessionStore = NavigationSessionStore()
    private let sessionsStore = SessionsStore()
    private let roadContextService = RoadContextService()
    private let localRoadGraphService = LocalRoadGraphService()
    private let userAlertsStore = UserAlertsStore()
    private let savedRoutesStore = SavedRoutesStore()
    private let segmentsStore = SegmentsStore()

    private let scheduler: CoDriverScheduler
    private var routeMatcher = RouteMapMatcher()
    private var freeRideEngine = FreeRideEngine(horizonMeters: 750.0)
    private var localRoadGraph = LocalRoadGraph()
    private var lastSnappedEdgeId: String?
    private var lastGraphFetchCoord: GeoCoordinate?
    private var lastGraphFetchDate: Date = .distantPast
    private var lastFreeRideEvalDate: Date = .distantPast
    private var lastRerouteDate: Date = .distantPast
    private var spokenFreeRideCorners: [(coord: GeoCoordinate, direction: TurnDirection, spokenAt: Date)] = []
    private var dryRunTask: Task<Void, Never>?
    private var freeRideSimTask: Task<Void, Never>?
    private var roadGraphFetchTask: Task<Void, Never>?
    private var roadContextTask: Task<Void, Never>?
    private var trafficTask: Task<Void, Never>?
    private var weatherTask: Task<Void, Never>?
    private var nearbyContextTask: Task<Void, Never>?
    private var lastNearbyFetchDate: Date = .distantPast
    private var lastWeatherFetchDate: Date = .distantPast
    private var lastSessionPersistDate: Date = .distantPast
    private var activeSegmentEngines: [UUID: SegmentTimerEngine] = [:]
    private var wasSegmentRunningIds: Set<UUID> = []
    private var alertedCameraIds: Set<String> = []
    private var alertedUserAlertIds: Set<UUID> = []
    private var isSchedulerTickInFlight: Bool = false
    private var lastSchedulerTickDate: Date = .distantPast
    private var lastOverlayWindowS: Double = -9999.0
    private var cachedHasElevationData: Bool = false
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
    public var userAlerts: [UserMapAlert] = [] {
        didSet {
            nonRadarUserAlerts = userAlerts.filter { $0.kind != .radar }
        }
    }
    public private(set) var nonRadarUserAlerts: [UserMapAlert] = []
    public var calibrationStatus: CalibrationStatus = CalibrationStatus(
        state: .uncalibrated,
        qualityScore: 0.0,
        mountStabilityScore: 1.0,
        rotationMatrix: .identity
    )

    // MARK: - HUD Customization, Weather & G-Force
    public var hudConfig: HUDCustomizationConfig = HUDCustomizationConfig.load() {
        didSet {
            hudConfig.save()
            if oldValue.callDensity != hudConfig.callDensity {
                Task { @MainActor [weak self] in
                    await self?.recompileActivePackageWithCurrentSettings()
                }
            }
        }
    }
    public var liveWeather: LiveWeatherBadgeData?
    public var currentLateralG: Double = 0.0
    public var currentLongitudinalG: Double = 0.0
    public var currentBPM: Int?
    public var currentHRVms: Double?
    public var currentHeartRateZone: HeartRateZone? {
        currentBPM.map { HeartRateZone.zone(for: $0, maxBPM: wearableManager.maxHeartRateBPM) }
    }
    public var currentOBDRPM: Int?
    public var currentOBDThrottlePercent: Double?
    public var currentOBDCoolantTempC: Int?

    // MARK: - Rally Events & Public Special Stages Discovery ("Spéciales" Tab)
    public var rallyStagesCatalog: [RallyStageEntry] = RallyDiscoveryService.curatedStages
    public var rallyEventsCatalog: [RallyEventItem] = RallyDiscoveryService.curatedEvents
    public var isSearchingOSMTracks: Bool = false
    public var selectedMapRallyStage: RallyStageEntry?
    public var nearbyRallyStagesForMap: [RallyStageEntry] = []
    public private(set) var nearbyStagePreviewCoords: [String: [CLLocationCoordinate2D]] = [:]
    private var lastNearbyStagesRefreshCoord: GeoCoordinate?
    private var lastIdleSnapCoord: GeoCoordinate?
    private var smoothedDemoRPM: Double = 1400.0

    // MARK: - Strava-Style Drive Sessions History ("Sessions" Tab)
    public var sessions: [DriveSessionRecord] = [] {
        didSet {
            recomputeLifetimeSummary()
        }
    }
    private var cachedLifetimeSummary = SessionsLifetimeSummary(
        totalSessions: 0,
        totalDistanceKm: 0.0,
        totalDurationSeconds: 0.0,
        totalElevationGainM: 0,
        bestMaxSpeedKmh: 0.0,
        bestCombinedG: 0.0,
        averageDrivingScore: 0,
        favoriteCount: 0,
        peakBPM: nil
    )
    public var isRecordingFreeSession: Bool = false
    public var activeSessionElapsedSeconds: Double = 0.0
    private var activeSessionSamples: [DriveSessionSample] = []
    private var activeSessionStartedAt: Date?
    private var activeSessionTitle: String = "Sortie libre"
    private var activeSessionDistanceMeters: Double = 0.0
    private var lastSessionSampleDate: Date = .distantPast
    private var lastSessionSampleCoord: GeoCoordinate?
    private var smoothedDemoBPM: Double = 82.0

    public var lifetimeSessionsSummary: SessionsLifetimeSummary {
        cachedLifetimeSummary
    }

    private func recomputeLifetimeSummary() {
        let totalDist = sessions.reduce(0.0) { $0 + $1.distanceMeters } / 1000.0
        let totalDur = sessions.reduce(0.0) { $0 + $1.durationSeconds }
        let totalElev = sessions.reduce(0) { $0 + $1.elevationGainMeters }
        let bestSpeed = sessions.map(\.maxSpeedKmh).max() ?? 0.0
        let bestG = sessions.map(\.maxCombinedG).max() ?? 0.0
        let avgScore = sessions.isEmpty ? 0 : Int((Double(sessions.reduce(0) { $0 + $1.effectiveDrivingScore }) / Double(sessions.count)).rounded())
        let favCount = sessions.filter { $0.isFavorite == true }.count
        let peakBPM = sessions.compactMap(\.maxBPM).max()
        cachedLifetimeSummary = SessionsLifetimeSummary(
            totalSessions: sessions.count,
            totalDistanceKm: totalDist,
            totalDurationSeconds: totalDur,
            totalElevationGainM: totalElev,
            bestMaxSpeedKmh: bestSpeed,
            bestCombinedG: bestG,
            averageDrivingScore: avgScore,
            favoriteCount: favCount,
            peakBPM: peakBPM
        )
    }

    public func toggleFavoriteSession(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].isFavorite = !(sessions[idx].isFavorite ?? false)
        if !isUITestMode {
            sessionsStore.save(sessions[idx])
        }
    }

    public func updateSessionMetadata(id: UUID, title: String, notes: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            sessions[idx].title = trimmed
        }
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        sessions[idx].notes = trimmedNotes.isEmpty ? nil : trimmedNotes
        if !isUITestMode {
            sessionsStore.save(sessions[idx])
        }
    }

    public func applyDrivingPace(_ preset: DrivingPacePreset) {
        drivingPacePreset = preset
        audioConfig.reactionTimeSeconds = preset.reactionTimeSeconds
        syncAudioConfigToScheduler()
        switch preset {
        case .touring:
            selectedVehicle = .touring
        case .sport:
            selectedVehicle = .sportRoadCar
        case .attack:
            selectedVehicle = .rallyTarmac
        }
        Task { @MainActor [weak self] in
            await self?.recompileActivePackageWithCurrentSettings()
        }
    }

    public func adjustReactionTime(delta: Double) {
        let clamped = min(3.5, max(0.8, ((audioConfig.reactionTimeSeconds + delta) * 10.0).rounded() / 10.0))
        audioConfig.reactionTimeSeconds = clamped
        syncAudioConfigToScheduler()
    }

    // MARK: - Saved & Offline-Enriched Routes ("Itinéraires" Tab)
    public var savedRoutes: [SavedRallyRoute] = []
    public var enrichingRouteId: UUID?
    public var enrichmentProgress: Double = 0.0
    public var enrichmentStageMessage: String = ""

    // MARK: - Timed Course Segments ("Chrono" Tab)
    public var savedSegments: [TimedSegmentBundle] = []
    public var armedSegmentId: UUID? {
        didSet { rebuildSegmentEngines() }
    }
    public var autoDetectAllSegments: Bool = true {
        didSet { rebuildSegmentEngines() }
    }
    public var liveSegmentState: SegmentTimingState = .idle
    public var activeChronoSegmentName: String?
    public var liveGhostCoordinate: GeoCoordinate?
    public var liveGhostHeadingDegrees: Double = 0.0
    public var liveGhostGapMeters: Double?
    public var liveSectorSummaries: [SectorSplitSummary] = []
    public var isRecordingNewSegment: Bool = false
    public var recordingSegmentPoints: [RawTrackPoint] = []
    public var lastCompletedSegmentRun: (segmentName: String, run: SegmentRun, isNewPB: Bool)?

    // MARK: - Map, Traffic, Speed Limit & Radar Context
    public var showTraffic: Bool {
        get { hudConfig.showTraffic }
        set { hudConfig.showTraffic = newValue }
    }
    public var trafficStatus: TrafficStatus = .unknown
    public var sampleSpeedLimitsKmh: [Int?] = []
    public var idleRoadSpeedLimitKmh: Int?
    public var routeSpeedCameras: [SpeedCameraAlert] = []
    public var upcomingSpeedCamera: (camera: SpeedCameraAlert, distanceMeters: Double)?
    public var upcomingCommunityAlert: (alert: UserMapAlert, distanceMeters: Double)?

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
    public var audioConfig: CoDriverAudioConfig = {
        var cfg = CoDriverAudioConfig.default
        if UserDefaults.standard.object(forKey: "rally.speakTurnByTurnInstructions") != nil {
            cfg.speakTurnByTurnInstructions = UserDefaults.standard.bool(forKey: "rally.speakTurnByTurnInstructions")
        } else {
            cfg.speakTurnByTurnInstructions = false
        }
        let savedReact = UserDefaults.standard.double(forKey: "rally.reactionTimeSeconds")
        if savedReact >= 0.8 && savedReact <= 3.5 {
            cfg.reactionTimeSeconds = savedReact
        }
        return cfg
    }() {
        didSet {
            UserDefaults.standard.set(audioConfig.speakTurnByTurnInstructions, forKey: "rally.speakTurnByTurnInstructions")
            UserDefaults.standard.set(audioConfig.reactionTimeSeconds, forKey: "rally.reactionTimeSeconds")
        }
    }

    // MARK: - Precomputed Map Overlays (Zero Per-Frame Slicing inside Map Body)
    public var previewRouteChunks: [[CLLocationCoordinate2D]] = []
    public var allRouteCornerOverlays: [PrecomputedCornerOverlay] = []
    public var visibleNavRouteChunks: [[CLLocationCoordinate2D]] = []
    public var visibleNavCornerOverlays: [PrecomputedCornerOverlay] = []
    public var freeRideRouteChunks: [[CLLocationCoordinate2D]] = []
    public var freeRideCornerOverlays: [PrecomputedCornerOverlay] = []

    // MARK: - Live Telemetry & Co-Driver Calls
    public var currentCoordinate: GeoCoordinate? {
        didSet {
            guard let c = currentCoordinate else { return }
            if let last = coarseUserCoordinate {
                if GeoMath.haversineDistance(from: last, to: c) >= 500.0 {
                    coarseUserCoordinate = c
                }
            } else {
                coarseUserCoordinate = c
            }
        }
    }
    /// Low-frequency user coordinate (updates only every >= 500 m) for Discovery/sorting views so driving never churns them.
    public private(set) var coarseUserCoordinate: GeoCoordinate?
    /// Road-snapped coordinate for smooth jitter-free map display when matched within 18 m of route.
    public var displayCoordinate: GeoCoordinate?
    public var currentSpeedMPS: Double = 0.0
    public var currentHeadingDegrees: Double = 0.0
    public var currentDistanceS: Double = 0.0
    public var currentAltitudeMeters: Int?
    public var hasElevationData: Bool { cachedHasElevationData }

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
    public var upcomingPaceNotesSequence: [PaceNote] = []
    public var upcomingNavigationStep: NavigationStep?
    public var distanceToUpcomingNavStep: Double?
    public var activeSpokenBanner: SpokenAnnouncement?

    // MARK: - Mode 1 Free Ride State (No Destination Main-Road Rally Calls)
    public var freeRideHorizonSamples: [RoadSample] = []
    public var freeRidePaceNotes: [PaceNote] = []
    public var freeRideRoadLabel: String = "Recherche de la route..."
    public var freeRideHorizonMeters: Double = 0.0
    public var isFreeRideAmbiguousFork: Bool = false
    public var isFreeRideOffRoadPaused: Bool = false
    public var upcomingFreeRideRoundaboutMeters: Double?
    public var currentRoadDisplayName: String?

    // MARK: - Auto Wet/Cold Grip Advisor
    public var dismissedWeatherGripBanner: Bool = false

    public var recommendedWeatherGrip: GripProfile? {
        guard !dismissedWeatherGripBanner,
              selectedGrip == .dryAsphalt,
              let w = liveWeather else { return nil }
        if w.isRainingNow || w.temperatureC <= 3.0 {
            return .wetColdAsphalt
        }
        if w.recentRain6hMM >= 0.2 || (w.humidityPercent >= 88 && w.temperatureC <= 7.0) {
            return .dampAsphalt
        }
        return nil
    }

    public func applyRecommendedWeatherGrip() {
        guard let rec = recommendedWeatherGrip else { return }
        selectedGrip = rec
        freeRideEngine.grip = rec
        dismissedWeatherGripBanner = true
        Task { [weak self] in
            await self?.recompileActivePackageWithCurrentSettings()
        }
    }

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

    public var isDrivingSessionActive: Bool {
        navigationPhase == .navigating || navigationPhase == .freeRide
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
            self.liveWeather = LiveWeatherBadgeData(
                temperatureC: 11.0,
                humidityPercent: 76,
                currentRainMM: 0.0,
                recentRain6hMM: 1.4,
                weatherCode: 3
            )
            self.placeSearch.updateRegion(around: turiniStart)
        }

        if !isUITestMode {
            self.userAlerts = userAlertsStore.load()
            self.savedRoutes = savedRoutesStore.loadAll()
            self.savedSegments = segmentsStore.loadAll()
            self.sessions = sessionsStore.loadAll()
        }
        seedDemoSavedRouteIfNeeded()
        seedDemoSegmentIfNeeded()
        seedDemoSessionIfNeeded()
        rebuildSegmentEngines()
        setupWearableCallbacks()
        if let startCoord = currentCoordinate {
            refreshNearbyRallyStages(around: startCoord, force: true)
        } else {
            let initialStages = Array(rallyStagesCatalog.prefix(8))
            nearbyRallyStagesForMap = initialStages
            nearbyStagePreviewCoords = Dictionary(uniqueKeysWithValues: initialStages.map {
                ($0.id, $0.previewCoordinates.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) })
            })
        }
        if !isUITestMode {
            wearableManager.prepareIfPreviouslyPaired()
        }

        setupSensorCallbacks()
        observeThermalState()
        sensorManager.startPassiveTracking()

        if !isUITestMode, let coord = currentCoordinate {
            maybeRefreshWeather(around: coord)
        }

        // Restore any active navigation session evicted from RAM by iOS in background
        if !isUITestMode, let snapshot = sessionStore.loadValid() {
            resumeRestoredNavigation(snapshot: snapshot)
        }
    }

    // MARK: - App ScenePhase Lifecycle (Background / Lock-Screen Continuity)

    public func handleAppMovedToBackground() {
        if isNavigating {
            persistActiveSession(force: true)
        }
        if isDrivingSessionActive {
            sensorManager.ensureBackgroundNavigationActive()
        }
    }

    public func handleAppReturnedToForeground() {
        UIApplication.shared.isIdleTimerDisabled = isDrivingSessionActive
        if isDrivingSessionActive {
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
                label: speedLimitKmh.map { "Radar signalé • \($0) km/h" } ?? "Radar signalé",
                radarTypeLabel: "Radar signalé",
                sourceName: "Signalé"
            ))
        }
        audioOutput.previewText("Signalement enregistré.")
    }

    public func confirmUserAlert(id: UUID) {
        guard let idx = userAlerts.firstIndex(where: { $0.id == id }) else { return }
        userAlerts[idx].confirmationsCount += 1
        if let exp = userAlerts[idx].expiresAt {
            userAlerts[idx].expiresAt = max(exp, Date()).addingTimeInterval(45.0 * 60.0)
        }
        if !isUITestMode {
            userAlertsStore.save(userAlerts)
        }
        refreshUpcomingFeatures(atS: currentDistanceS)
    }

    public func dismissUserAlert(id: UUID) {
        userAlerts.removeAll { $0.id == id }
        alertedUserAlertIds.remove(id)
        if upcomingCommunityAlert?.alert.id == id {
            upcomingCommunityAlert = nil
        }
        if !isUITestMode {
            userAlertsStore.save(userAlerts)
        }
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
        beginSessionRecording(title: destinationStop?.label ?? pkg.name, startCoord: currentCoordinate ?? displayCoordinate)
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
        finalizeActiveSessionIfReady(cornersCount: activePackage?.paceNotes.count ?? 0)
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
        upcomingCommunityAlert = nil
        trafficStatus = .unknown
        upcomingPaceNote = nil
        distanceToUpcomingNote = nil
        nextPaceNotePreview = nil
        upcomingPaceNotesSequence = []
        upcomingNavigationStep = nil
        distanceToUpcomingNavStep = nil
        plannedCandidates = []
        selectedCandidateId = nil
        activePackage = nil
        clearPrecomputedRouteOverlays()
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
        precomputeRouteOverlays(for: snapshot.activePackage)
        updateVisibleNavOverlays(aroundS: snapshot.currentDistanceS, force: true)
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
        guard force || now.timeIntervalSince(lastSessionPersistDate) >= 15.0 else { return }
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
        if force {
            sessionStore.save(snapshot)
        } else {
            sessionStore.saveAsync(snapshot)
        }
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

                // Synthesize realistic G-forces from curvature & speed profile during simulation
                var simLatG = 0.0
                var simLongG = 0.0
                if let idx = self.nearestSampleIndex(atS: frame.s, in: pkg.samples) {
                    let sPt = pkg.samples[idx]
                    simLatG = (frame.speedMPS * frame.speedMPS * sPt.curvature) / 9.80665
                    if idx < pkg.speedProfile.count {
                        simLongG = pkg.speedProfile[idx].axRecommendedMPS2 / 9.80665
                    }
                }
                self.currentLateralG = self.currentLateralG * 0.68 + max(-1.6, min(1.6, simLatG)) * 0.32
                self.currentLongitudinalG = self.currentLongitudinalG * 0.68 + max(-1.4, min(1.2, simLongG)) * 0.32

                // Synthesize realistic BPM correlated with speed & G-force when no BLE sensor is connected
                let combG = hypot(self.currentLateralG, self.currentLongitudinalG)
                if let realBPM = self.wearableManager.latestBPM {
                    self.currentBPM = realBPM
                } else {
                    let targetBPM = max(68.0, min(178.0, 76.0 + (frame.speedMPS * 3.6) * 0.30 + combG * 34.0))
                    self.smoothedDemoBPM = self.smoothedDemoBPM * 0.86 + targetBPM * 0.14
                    self.currentBPM = Int(self.smoothedDemoBPM.rounded())
                }
                self.updateDemoOBDMetrics(speedMPS: frame.speedMPS, longG: self.currentLongitudinalG)

                self.appendSessionSampleIfNeeded(
                    coord: frame.coordinate,
                    speedMPS: frame.speedMPS,
                    lateralG: self.currentLateralG,
                    longitudinalG: self.currentLongitudinalG,
                    timestamp: Date()
                )

                let frameTimestamp = baseDate.addingTimeInterval(frame.elapsedSimSeconds)
                self.feedSegmentTimers(
                    coord: frame.coordinate,
                    speedMPS: frame.speedMPS,
                    headingDegrees: frame.headingDegrees,
                    timestamp: frameTimestamp,
                    aLongMPS2: self.currentLongitudinalG * 9.80665,
                    aLatMPS2: self.currentLateralG * 9.80665
                )

                self.refreshUpcomingFeatures(atS: frame.s)
                self.persistActiveSession(force: false)

                let pose = VehiclePoseSnapshot(
                    coordinate: frame.coordinate,
                    headingDegrees: frame.headingDegrees,
                    speedMPS: frame.speedMPS,
                    matchedRouteDistanceS: frame.s,
                    timestamp: frameTimestamp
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
        sensorManager.onHighRateCalibratedIMU = { [weak self] accel, timestamp in
            guard let self, self.isAutoBumpDetectionEnabled, self.isDrivingSessionActive else { return }
            let vertG = abs(accel.z) / 9.80665
            if vertG >= 2.2, timestamp.timeIntervalSince(self.lastIMUBumpTimestamp) >= 4.0 {
                self.lastIMUBumpTimestamp = timestamp
                self.activeSessionBumpsDetected += 1
                self.latestDetectedBumpBanner = "Bosse détectée (IMU \(String(format: "%.1f", vertG)) G)"
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_800_000_000)
                    if let current = self?.latestDetectedBumpBanner, current.hasPrefix("Bosse détectée") {
                        self?.latestDetectedBumpBanner = nil
                    }
                }
            }
        }

        sensorManager.onStateUpdate = { [weak self] fused, calStatus in
            guard let self else { return }
            if self.calibrationStatus != calStatus {
                self.calibrationStatus = calStatus
            }
            // During active simulation, ignore real GPS fixes so they don't hijack the simulated car
            // (CoreLocation stays active solely as the OS background keep-alive anchor!)
            if self.isDrivingSessionActive && self.isSimulatedDrive {
                return
            }

            self.currentCoordinate = fused.coordinate
            let quantizedAcc = self.sensorManager.latestHorizontalAccuracyMeters.map { $0.rounded() }
            if self.currentGPSAccuracyMeters != quantizedAcc {
                self.currentGPSAccuracyMeters = quantizedAcc
            }
            let reducedAcc = self.sensorManager.isReducedAccuracy
            if self.isReducedGPSAccuracy != reducedAcc {
                self.isReducedGPSAccuracy = reducedAcc
            }
            if self.trackingHealth != fused.health {
                self.trackingHealth = fused.health
            }
            let latG = self.sensorManager.latestLateralG
            if abs(self.currentLateralG - latG) >= 0.02 {
                self.currentLateralG = latG
            }
            let longG = self.sensorManager.latestLongitudinalG
            if abs(self.currentLongitudinalG - longG) >= 0.02 {
                self.currentLongitudinalG = longG
            }
            self.placeSearch.updateRegion(around: fused.coordinate)
            self.maybeRefreshWeather(around: fused.coordinate)
            self.refreshNearbyRallyStages(around: fused.coordinate)
            if let alt = fused.coordinate.altitude {
                let roundedAlt = Int(alt.rounded())
                if self.currentAltitudeMeters != roundedAlt {
                    self.currentAltitudeMeters = roundedAlt
                }
            }

            if self.isRecordingNewSegment {
                self.appendRecordingPoint(coord: fused.coordinate, timestamp: fused.timestamp)
            }
            self.feedSegmentTimers(
                coord: fused.coordinate,
                speedMPS: fused.speedMPS,
                headingDegrees: fused.headingDegrees,
                timestamp: fused.timestamp,
                aLongMPS2: self.currentLongitudinalG * 9.80665,
                aLatMPS2: self.currentLateralG * 9.80665
            )

            // Mode 1 Free Ride live GPS branch (20 Hz snap-to-road + ~1 Hz horizon evaluation)
            if self.navigationPhase == .freeRide && !self.isSimulatedDrive {
                self.currentSpeedMPS = fused.speedMPS
                self.recordTripSpeedSample(fused.speedMPS)
                if self.wearableManager.isDemoBiometricsEnabled && self.wearableManager.latestBPM == nil {
                    let combG = hypot(self.currentLateralG, self.currentLongitudinalG)
                    let targetBPM = max(68.0, min(178.0, 76.0 + (fused.speedMPS * 3.6) * 0.30 + combG * 34.0))
                    self.smoothedDemoBPM = self.smoothedDemoBPM * 0.86 + targetBPM * 0.14
                    self.currentBPM = Int(self.smoothedDemoBPM.rounded())
                }
                self.updateDemoOBDMetrics(speedMPS: fused.speedMPS, longG: self.currentLongitudinalG)
                self.appendSessionSampleIfNeeded(
                    coord: fused.coordinate,
                    speedMPS: fused.speedMPS,
                    lateralG: self.currentLateralG,
                    longitudinalG: self.currentLongitudinalG,
                    timestamp: fused.timestamp
                )
                self.maybeRefreshLocalRoadGraph(around: fused.coordinate)
                if !self.localRoadGraph.edges.isEmpty,
                   let snap = self.freeRideEngine.snapToRoad(pose: fused, graph: self.localRoadGraph, preferredEdgeId: self.lastSnappedEdgeId) {
                    self.lastSnappedEdgeId = snap.edgeId
                    self.displayCoordinate = snap.snappedCoordinate
                    let targetHdg = fused.speedMPS >= 2.5
                        ? Self.blendAngles(snap.snappedHeadingDegrees, fused.headingDegrees, weightSecond: 0.30)
                        : fused.headingDegrees
                    self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, targetHdg, weightSecond: 0.35)
                    if let lim = snap.maxSpeedKmh {
                        self.idleRoadSpeedLimitKmh = lim
                    }
                    self.currentRoadDisplayName = snap.roadRef ?? snap.roadName
                } else {
                    self.displayCoordinate = fused.coordinate
                    self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, fused.headingDegrees, weightSecond: 0.35)
                }

                let now = Date()
                if now.timeIntervalSince(self.lastFreeRideEvalDate) >= 0.9 {
                    self.lastFreeRideEvalDate = now
                    self.evaluateFreeRide(pose: fused)
                }
                return
            }

            guard self.navigationPhase == .navigating, !self.isSimulatedDrive else {
                // Passive tracking keeps the Waze map, chevron, heading, speedometer, and nearby speed sign alive
                // with Waze-style snap-to-road whenever a local OSM road graph tile is loaded!
                self.currentSpeedMPS = fused.speedMPS
                self.maybeRefreshLocalRoadGraph(around: fused.coordinate)
                let movedSinceIdleSnap = self.lastIdleSnapCoord.map {
                    GeoMath.haversineDistance(from: $0, to: fused.coordinate)
                } ?? Double.greatestFiniteMagnitude
                let shouldResnapIdle = fused.speedMPS >= 0.8 || movedSinceIdleSnap >= 3.0 || self.displayCoordinate == nil
                if shouldResnapIdle {
                    self.lastIdleSnapCoord = fused.coordinate
                    if !self.localRoadGraph.edges.isEmpty,
                       let snap = self.freeRideEngine.snapToRoad(pose: fused, graph: self.localRoadGraph, preferredEdgeId: self.lastSnappedEdgeId) {
                        self.lastSnappedEdgeId = snap.edgeId
                        self.displayCoordinate = snap.snappedCoordinate
                        let targetHdg = fused.speedMPS >= 2.5
                            ? Self.blendAngles(snap.snappedHeadingDegrees, fused.headingDegrees, weightSecond: 0.35)
                            : fused.headingDegrees
                        self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, targetHdg, weightSecond: 0.45)
                        let nextRoad = snap.roadRef ?? snap.roadName
                        if self.currentRoadDisplayName != nextRoad {
                            self.currentRoadDisplayName = nextRoad
                        }
                        if let lim = snap.maxSpeedKmh, self.idleRoadSpeedLimitKmh != lim {
                            self.idleRoadSpeedLimitKmh = lim
                        }
                    } else {
                        self.displayCoordinate = fused.coordinate
                        self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, fused.headingDegrees, weightSecond: 0.45)
                    }
                } else {
                    self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, fused.headingDegrees, weightSecond: 0.45)
                }
                self.maybeRefreshNearbyIdleContext(around: fused.coordinate)
                return
            }

            self.currentSpeedMPS = fused.speedMPS
            self.recordTripSpeedSample(fused.speedMPS)
            if self.wearableManager.isDemoBiometricsEnabled && self.wearableManager.latestBPM == nil {
                let combG = hypot(self.currentLateralG, self.currentLongitudinalG)
                let targetBPM = max(68.0, min(178.0, 76.0 + (fused.speedMPS * 3.6) * 0.30 + combG * 34.0))
                self.smoothedDemoBPM = self.smoothedDemoBPM * 0.86 + targetBPM * 0.14
                self.currentBPM = Int(self.smoothedDemoBPM.rounded())
            }
            self.updateDemoOBDMetrics(speedMPS: fused.speedMPS, longG: self.currentLongitudinalG)
            self.appendSessionSampleIfNeeded(
                coord: fused.coordinate,
                speedMPS: fused.speedMPS,
                lateralG: self.currentLateralG,
                longitudinalG: self.currentLongitudinalG,
                timestamp: fused.timestamp
            )

            var matchedS: Double?
            if let pkg = self.activePackage,
               let m = self.routeMatcher.match(pose: fused, origin: pkg.origin, samples: pkg.samples) {
                if !m.isOffRoute {
                    self.offRouteStartedAt = nil
                    matchedS = m.matchedS
                    self.currentDistanceS = m.matchedS

                    // Tighter curvature-aware Waze-class road-lock:
                    // snap hard within 28 m when heading agrees (<= 45 deg), smoothly blend 28 -> 45 m.
                    if let snapped = m.snappedCoordinate {
                        let hdgDiff = abs(Self.shortestSignedAngleDelta(from: m.routeHeadingDegrees, to: fused.headingDegrees))
                        let snapCap = hdgDiff <= 45.0 ? 28.0 : 18.0
                        if m.lateralOffsetMeters <= snapCap {
                            self.displayCoordinate = snapped
                        } else if m.lateralOffsetMeters <= snapCap + 17.0 {
                            let blend = (m.lateralOffsetMeters - snapCap) / 17.0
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
                        self.audioOutput.speakStudioTokens(
                            ["arrivee"],
                            fallbackText: "Vous êtes arrivé à destination.",
                            priority: .p1TightCorner
                        )
                    }
                } else {
                    self.displayCoordinate = fused.coordinate
                    self.currentHeadingDegrees = Self.blendAngles(self.currentHeadingDegrees, fused.headingDegrees, weightSecond: 0.35)
                    let now = Date()
                    // Anti-reroute-spam hysteresis: require continuous off-route >= 7 s, moving >= 3.0 m/s,
                    // and a 15 s cooldown between automatic reroutes.
                    if fused.speedMPS >= 3.0 {
                        if let started = self.offRouteStartedAt {
                            if now.timeIntervalSince(started) >= 7.0,
                               now.timeIntervalSince(self.lastRerouteDate) >= 15.0,
                               !self.isRerouting,
                               let dest = self.destinationStop {
                                self.triggerAutomaticReroute(from: fused.coordinate, to: dest)
                            }
                        } else {
                            self.offRouteStartedAt = now
                        }
                    } else {
                        self.offRouteStartedAt = nil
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
            self.enqueueSchedulerTickIfReady(pose: pose)
        }
    }

    private func triggerAutomaticReroute(from currentCoord: GeoCoordinate, to destination: RoutePlanStop) {
        isRerouting = true
        lastRerouteDate = Date()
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
                            label: "Radar discriminant • 70 km/h",
                            radarTypeLabel: "Radar discriminant",
                            sourceName: "Officiel FR"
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
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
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
        precomputeRouteOverlays(for: pkg)
        updateVisibleNavOverlays(aroundS: 0.0, force: true)
        currentDistanceS = 0.0
        refreshUpcomingFeatures(atS: 0.0)
        refreshRouteContextAndTraffic(for: pkg, candidate: candidate)
    }

    public func syncAudioConfigToScheduler() {
        let cfg = audioConfig
        let pkg = activePackage
        let notation = notationSystem
        let navActive = isNavigating
        Task { [weak self] in
            guard let self else { return }
            await self.scheduler.updateConfig(cfg)
            if navActive, let pkg {
                await self.scheduler.loadRoute(pkg, notationSystem: notation)
            }
        }
    }

    private func enqueueSchedulerTickIfReady(pose: VehiclePoseSnapshot) {
        let now = Date()
        guard !isSchedulerTickInFlight, now.timeIntervalSince(lastSchedulerTickDate) >= 0.18 else { return }
        isSchedulerTickInFlight = true
        lastSchedulerTickDate = now
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSchedulerTickInFlight = false }
            if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: []) {
                self.activeSpokenBanner = spoken
            }
        }
    }

    // MARK: - Precomputed Map Polylines & Trimmed Corner Overlays

    private func clearPrecomputedRouteOverlays() {
        previewRouteChunks = []
        allRouteCornerOverlays = []
        visibleNavRouteChunks = []
        visibleNavCornerOverlays = []
        lastOverlayWindowS = -9999.0
        cachedHasElevationData = false
    }

    private func precomputeRouteOverlays(for pkg: EnrichedRoutePackage) {
        let samples = pkg.samples
        if samples.count >= 2 {
            var minEle = Double.greatestFiniteMagnitude
            var maxEle = -Double.greatestFiniteMagnitude
            for s in samples {
                minEle = min(minEle, s.elevation)
                maxEle = max(maxEle, s.elevation)
            }
            cachedHasElevationData = (maxEle - minEle) >= 3.0

            let step = max(1, samples.count / 2200)
            var sampled: [CLLocationCoordinate2D] = []
            sampled.reserveCapacity(min(samples.count, 2210))
            var idx = 0
            while idx < samples.count {
                sampled.append(CLLocationCoordinate2D(latitude: samples[idx].latitude, longitude: samples[idx].longitude))
                idx += step
            }
            if let last = samples.last, (samples.count - 1) % step != 0 {
                sampled.append(CLLocationCoordinate2D(latitude: last.latitude, longitude: last.longitude))
            }
            previewRouteChunks = Self.chunkCoordinates(sampled, chunkSize: 180)
            allRouteCornerOverlays = Self.computeTrimmedCornerOverlays(notes: pkg.paceNotes, in: samples)
        } else {
            cachedHasElevationData = false
            previewRouteChunks = []
            allRouteCornerOverlays = []
        }
        lastOverlayWindowS = -9999.0
    }

    private func updateVisibleNavOverlays(aroundS s: Double, force: Bool = false) {
        guard let samples = activePackage?.samples, samples.count >= 2 else {
            visibleNavRouteChunks = []
            visibleNavCornerOverlays = []
            return
        }
        guard force || abs(s - lastOverlayWindowS) >= 140.0 else { return }
        lastOverlayWindowS = s

        let startIdx = firstSampleIndex(atLeastS: max(0.0, s - 260.0), in: samples)
        let endIdx = min(samples.count - 1, firstSampleIndex(atLeastS: s + 2500.0, in: samples))
        let lo = min(startIdx, endIdx)
        let sliceCoords = samples[lo...endIdx].map {
            CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
        }
        visibleNavRouteChunks = Self.chunkCoordinates(sliceCoords, chunkSize: 180)

        let minS = s - 220.0
        let maxS = s + 2500.0
        visibleNavCornerOverlays = allRouteCornerOverlays.filter {
            $0.distanceEnd >= minS && $0.distanceStart <= maxS
        }
    }

    private func firstSampleIndex(atLeastS targetS: Double, in samples: [RoadSample]) -> Int {
        var lo = 0
        var hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].s < targetS {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func chunkCoordinates(_ coords: [CLLocationCoordinate2D], chunkSize: Int) -> [[CLLocationCoordinate2D]] {
        guard coords.count > chunkSize, chunkSize >= 2 else { return coords.isEmpty ? [] : [coords] }
        var chunks: [[CLLocationCoordinate2D]] = []
        var start = 0
        while start < coords.count - 1 {
            let end = min(coords.count, start + chunkSize)
            chunks.append(Array(coords[start..<end]))
            if end == coords.count { break }
            start = end - 1
        }
        return chunks
    }

    private static func computeTrimmedCornerOverlays(
        notes: [PaceNote],
        in samples: [RoadSample]
    ) -> [PrecomputedCornerOverlay] {
        guard samples.count >= 2 else { return [] }
        func indexAtLeast(_ targetS: Double) -> Int {
            var lo = 0
            var hi = samples.count - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if samples[mid].s < targetS { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        var result: [PrecomputedCornerOverlay] = []
        result.reserveCapacity(notes.count)
        for note in notes {
            let startIdx = min(samples.count - 1, indexAtLeast(note.distanceStart))
            let endIdx = min(samples.count - 1, max(startIdx, indexAtLeast(note.distanceEnd)))
            guard endIdx > startIdx else { continue }

            let apexIdx = min(endIdx, max(startIdx, indexAtLeast(note.distanceApex)))
            let spanCount = endIdx - startIdx + 1
            var metric = [Double](repeating: 0.0, count: spanCount)
            var peakMetric = 0.0

            for offset in 0..<spanCount {
                let i = startIdx + offset
                let loK = max(0, i - 3)
                let hiK = min(samples.count - 1, i + 3)

                let e1 = samples[i].east - samples[loK].east
                let n1 = samples[i].north - samples[loK].north
                let e2 = samples[hiK].east - samples[i].east
                let n2 = samples[hiK].north - samples[i].north
                let chordLen = hypot(e1, n1) + hypot(e2, n2)

                let localKappa: Double
                if chordLen >= 2.0 && hypot(e1, n1) >= 0.5 && hypot(e2, n2) >= 0.5 {
                    let a1 = atan2(n1, e1)
                    let a2 = atan2(n2, e2)
                    var dAngle = (a2 - a1).truncatingRemainder(dividingBy: 2.0 * .pi)
                    if dAngle > .pi { dAngle -= 2.0 * .pi }
                    if dAngle < -.pi { dAngle += 2.0 * .pi }
                    localKappa = abs(dAngle) / max(4.0, chordLen)
                } else {
                    localKappa = abs(samples[i].curvature)
                }

                let val = max(localKappa, abs(samples[i].curvature) * 0.85)
                metric[offset] = val
                if val > peakMetric { peakMetric = val }
            }

            let thresh = max(0.0052, peakMetric * 0.34)
            var trimLo = startIdx
            var trimHi = endIdx
            while trimLo < apexIdx && metric[trimLo - startIdx] < thresh { trimLo += 1 }
            while trimHi > apexIdx && metric[trimHi - startIdx] < thresh { trimHi -= 1 }

            let apexS = samples[apexIdx].s
            while trimLo > startIdx && (apexS - samples[trimLo].s) < 6.0 { trimLo -= 1 }
            while trimHi < endIdx && (samples[trimHi].s - apexS) < 6.0 { trimHi += 1 }

            let coords: [CLLocationCoordinate2D]
            if trimLo < trimHi {
                coords = samples[trimLo...trimHi].map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            } else {
                let lo = max(startIdx, apexIdx - 1)
                let hi = min(endIdx, apexIdx + 1)
                guard lo < hi else { continue }
                coords = samples[lo...hi].map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            }
            if coords.count >= 2 {
                result.append(PrecomputedCornerOverlay(
                    id: note.id,
                    severity: note.severity,
                    distanceStart: note.distanceStart,
                    distanceEnd: note.distanceEnd,
                    coordinates: coords
                ))
            }
        }
        return result
    }

    // MARK: - Live Weather (Open-Meteo, 10 min throttled)

    public func maybeRefreshWeather(around coord: GeoCoordinate, force: Bool = false) {
        if isUITestMode { return }
        let now = Date()
        guard force || liveWeather == nil || now.timeIntervalSince(lastWeatherFetchDate) >= 600.0 else { return }
        lastWeatherFetchDate = now
        weatherTask?.cancel()
        weatherTask = Task { [weak self] in
            guard let self else { return }
            if let badge = await self.roadContextService.fetchLiveWeather(at: coord), !Task.isCancelled {
                self.liveWeather = badge
            }
        }
    }

    // MARK: - Saved Routes ("Itinéraires" Tab) & Full Mode 2 Enrichment

    public func saveCurrentPreviewRoute(customName: String? = nil) -> SavedRallyRoute? {
        guard let pkg = activePackage else { return nil }
        let name = (customName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? customName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : (destinationStop?.label ?? pkg.name)
        let saved = SavedRallyRoute(
            name: name,
            package: pkg,
            speedLimitsKmh: sampleSpeedLimitsKmh,
            speedCameras: routeSpeedCameras,
            estimatedDurationSeconds: selectedCandidate?.durationSeconds ?? max(60.0, pkg.totalLengthMeters / 15.3),
            sinuosityDegPerKm: selectedCandidate?.sinuosityDegPerKm ?? RoutePlannerService.computeSinuosityDegPerKm(
                coords: pkg.samples.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
            ),
            isEnrichedOffline: false
        )
        savedRoutes.insert(saved, at: 0)
        if !isUITestMode {
            savedRoutesStore.save(saved)
        }
        return saved
    }

    public func createSavedRouteFromPlan(
        name: String,
        start: RoutePlanStop,
        destination: RoutePlanStop,
        preferSmall: Bool
    ) async -> SavedRallyRoute? {
        let options = RoutePlanOptions(
            preferSmallRoads: preferSmall,
            maxReasonableDetourRatio: 1.30,
            avoidMotorways: preferSmall,
            avoidTolls: avoidTolls
        )
        let candidates: [PlannedRouteCandidate]?
        if let r = try? await routePlanner.planRoute(start: start, detours: [], destination: destination, options: options), !r.isEmpty {
            candidates = r
        } else {
            candidates = await planViaAppleMKDirectionsFallback(start: start, detours: [], destination: destination, options: options)
        }
        guard let best = candidates?.first else {
            lastErrorMessage = "Impossible de calculer cet itinéraire."
            return nil
        }

        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        var pkg = PaceNotePipeline().compile(
            name: name,
            points: best.points,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        pkg.navigationSteps = best.navigationSteps
        pkg.checksum = pkg.computeChecksum()

        let saved = SavedRallyRoute(
            name: name,
            package: pkg,
            estimatedDurationSeconds: best.durationSeconds,
            sinuosityDegPerKm: best.sinuosityDegPerKm,
            isEnrichedOffline: false
        )
        savedRoutes.insert(saved, at: 0)
        if !isUITestMode {
            savedRoutesStore.save(saved)
        }
        return saved
    }

    public func importGPXAsSavedRoute(url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let track = try? GPXParser.parse(data: data),
              track.points.count >= 4 else {
            lastErrorMessage = "Fichier GPX invalide ou trop court."
            return
        }
        let name = url.deletingPathExtension().lastPathComponent
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        let pkg = PaceNotePipeline().compile(
            name: name,
            points: track.points,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        let coords = pkg.samples.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
        let saved = SavedRallyRoute(
            name: name,
            package: pkg,
            estimatedDurationSeconds: max(60.0, pkg.totalLengthMeters / 13.5),
            sinuosityDegPerKm: RoutePlannerService.computeSinuosityDegPerKm(coords: coords),
            isEnrichedOffline: false
        )
        savedRoutes.insert(saved, at: 0)
        if !isUITestMode {
            savedRoutesStore.save(saved)
        }
    }

    public func enrichSavedRoute(id: UUID) async {
        guard let idx = savedRoutes.firstIndex(where: { $0.id == id }) else { return }
        let route = savedRoutes[idx]
        let previousPkg = route.package
        let rawPoints = previousPkg.samples.map {
            RawTrackPoint(coordinate: GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.elevation))
        }
        guard rawPoints.count >= 4 else { return }

        enrichingRouteId = id
        enrichmentProgress = 0.05
        enrichmentStageMessage = "Préparation de l'enrichissement..."
        defer {
            enrichingRouteId = nil
            enrichmentProgress = 0.0
            enrichmentStageMessage = ""
        }

        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        // Adaptive resample step keeps remote API queries fast while preserving bumps & crests
        cfg.resampleStepMeters = min(8.0, max(2.5, previousPkg.totalLengthMeters / 600.0))

        let orchestrator = EnrichmentDAGOrchestrator(
            osmProvider: OverpassOSMProvider(cache: sharedEnrichmentCache),
            elevationProvider: CascadingElevationProvider(providers: [
                IGNGeoplateformeElevationProvider(chunkSize: 120, cache: sharedEnrichmentCache),
                CopernicusOpenElevationProvider(chunkSize: 100, cache: sharedEnrichmentCache),
                GPXFallbackElevationProvider(),
            ]),
            contextProvider: OpenMeteoContextProvider(cache: sharedEnrichmentCache),
            visionProvider: NoOpVisionProvider(),
            recceProvider: StaticRecceHazardProvider()
        )

        let output = await orchestrator.compileRoute(
            name: route.name,
            rawPoints: rawPoints,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            baseConfig: cfg,
            plannedDriveDate: Date(),
            previousPackage: previousPkg,
            onProgress: { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.enrichmentProgress = event.overallProgress
                    self?.enrichmentStageMessage = event.message
                }
            }
        )

        var enrichedPkg = output.package
        enrichedPkg.navigationSteps = previousPkg.navigationSteps
        enrichedPkg.checksum = enrichedPkg.computeChecksum()

        let roadCtx = await roadContextService.fetchRouteContext(samples: enrichedPkg.samples, origin: enrichedPkg.origin)

        if let currentIdx = savedRoutes.firstIndex(where: { $0.id == id }) {
            var updated = savedRoutes[currentIdx]
            updated.package = enrichedPkg
            updated.report = output.report
            updated.speedLimitsKmh = roadCtx.sampleSpeedLimitsKmh
            updated.speedCameras = roadCtx.speedCameras
            updated.isEnrichedOffline = true
            updated.lastEnrichedAt = Date()
            updated.updatedAt = Date()
            savedRoutes[currentIdx] = updated
            if !isUITestMode {
                savedRoutesStore.save(updated)
            }
        }
    }

    public func openSavedRouteForNavigation(id: UUID, simulate: Bool) {
        guard let route = savedRoutes.first(where: { $0.id == id }) else { return }
        let pkg = route.package
        let endCoord = pkg.samples.last.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.elevation) }
            ?? pkg.origin
        let cand = PlannedRouteCandidate(
            label: route.name,
            sourceRouter: route.isEnrichedOffline ? "Hors-ligne enrichi" : "Enregistré",
            points: pkg.samples.map { RawTrackPoint(coordinate: GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.elevation)) },
            navigationSteps: pkg.navigationSteps,
            distanceMeters: pkg.totalLengthMeters,
            durationSeconds: route.estimatedDurationSeconds,
            sinuosityDegPerKm: route.sinuosityDegPerKm,
            isSmallRoadsChoice: true
        )
        destinationStop = RoutePlanStop(label: route.name, coordinate: endCoord)
        plannedCandidates = [cand]
        selectedCandidateId = cand.id
        activePackage = pkg
        precomputeRouteOverlays(for: pkg)
        updateVisibleNavOverlays(aroundS: 0.0, force: true)
        sampleSpeedLimitsKmh = route.speedLimitsKmh
        routeSpeedCameras = route.speedCameras
        if let first = pkg.samples.first {
            currentCoordinate = GeoCoordinate(latitude: first.latitude, longitude: first.longitude, altitude: first.elevation)
            displayCoordinate = currentCoordinate
            currentHeadingDegrees = first.headingDegrees
        }
        selectedTab = .navigation
        if simulate {
            startNavigation(simulated: true)
        } else {
            navigationPhase = .previewingRoute
            refreshUpcomingFeatures(atS: 0.0)
            if route.speedLimitsKmh.isEmpty {
                refreshRouteContextAndTraffic(for: pkg, candidate: cand)
            }
        }
    }

    public func deleteSavedRoute(id: UUID) {
        savedRoutes.removeAll { $0.id == id }
        if !isUITestMode {
            savedRoutesStore.delete(id: id)
        }
    }

    // MARK: - Timed Course Segments ("Chrono" Tab)

    public func startRecordingSegment() {
        isRecordingNewSegment = true
        recordingSegmentPoints = []
        if let coord = displayCoordinate ?? currentCoordinate {
            recordingSegmentPoints.append(RawTrackPoint(coordinate: coord))
        }
        selectedTab = .navigation
        audioOutput.previewText("Enregistrement du segment démarré.")
    }

    public func cancelRecordingSegment() {
        isRecordingNewSegment = false
        recordingSegmentPoints = []
    }

    private func appendRecordingPoint(coord: GeoCoordinate, timestamp: Date) {
        if let last = recordingSegmentPoints.last {
            let d = GeoMath.haversineDistance(from: last.coordinate, to: coord)
            guard d >= 4.0 else { return }
        }
        recordingSegmentPoints.append(RawTrackPoint(coordinate: coord))
    }

    public func finishRecordingSegment(name: String) -> TimedSegmentBundle? {
        defer {
            isRecordingNewSegment = false
            recordingSegmentPoints = []
        }
        guard recordingSegmentPoints.count >= 2 else {
            lastErrorMessage = "Tracé trop court pour créer un segment chronométré."
            return nil
        }
        let coords = recordingSegmentPoints.map(\.coordinate)
        guard let bundle = buildSegmentBundle(name: name, coords: coords) else {
            lastErrorMessage = "Longueur minimale non atteinte (40 m)."
            return nil
        }
        savedSegments.insert(bundle, at: 0)
        if !isUITestMode {
            segmentsStore.save(bundle)
        }
        audioOutput.previewText("Segment enregistré.")
        return bundle
    }

    public func previewPlannedRoute(
        start: RoutePlanStop,
        detours: [RoutePlanStop] = [],
        destination: RoutePlanStop,
        preferSmall: Bool
    ) async -> PlannedRouteCandidate? {
        let options = RoutePlanOptions(
            preferSmallRoads: preferSmall,
            maxReasonableDetourRatio: 1.30,
            avoidMotorways: preferSmall,
            avoidTolls: avoidTolls
        )
        if let r = try? await routePlanner.planRoute(start: start, detours: detours, destination: destination, options: options),
           let best = r.first {
            return best
        }
        if let apple = await planViaAppleMKDirectionsFallback(start: start, detours: detours, destination: destination, options: options),
           let best = apple.first {
            return best
        }
        return nil
    }

    public func saveBuiltRoute(name: String, candidate: PlannedRouteCandidate) -> SavedRallyRoute {
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        var pkg = PaceNotePipeline().compile(
            name: name,
            points: candidate.points,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        pkg.navigationSteps = candidate.navigationSteps
        pkg.checksum = pkg.computeChecksum()

        let saved = SavedRallyRoute(
            name: name,
            package: pkg,
            estimatedDurationSeconds: candidate.durationSeconds,
            sinuosityDegPerKm: candidate.sinuosityDegPerKm,
            isEnrichedOffline: false
        )
        savedRoutes.insert(saved, at: 0)
        if !isUITestMode {
            savedRoutesStore.save(saved)
        }
        return saved
    }

    public func updateSavedRoutePackage(routeId: UUID, newPackage: EnrichedRoutePackage) {
        guard let idx = savedRoutes.firstIndex(where: { $0.id == routeId }) else { return }
        var updated = savedRoutes[idx]
        var pkg = newPackage
        pkg.updatedAt = Date()
        pkg.checksum = pkg.computeChecksum()
        updated.package = pkg
        updated.updatedAt = Date()
        savedRoutes[idx] = updated
        if !isUITestMode {
            savedRoutesStore.save(updated)
        }
        if activePackage?.id == pkg.id {
            activePackage = pkg
            if isNavigating {
                Task { [weak self] in
                    guard let self else { return }
                    await self.scheduler.loadRoute(pkg, notationSystem: self.notationSystem)
                }
            }
        }
    }

    public func createCustomSegment(
        name: String,
        coords: [GeoCoordinate],
        startMode: SegmentStartMode = .flyingStart
    ) -> TimedSegmentBundle? {
        guard var bundle = buildSegmentBundle(name: name, coords: coords) else { return nil }
        bundle.startMode = startMode
        savedSegments.insert(bundle, at: 0)
        if !isUITestMode {
            segmentsStore.save(bundle)
        }
        rebuildSegmentEngines()
        return bundle
    }

    public func createSegmentFromSavedRoute(id: UUID) -> TimedSegmentBundle? {
        guard let route = savedRoutes.first(where: { $0.id == id }) else { return nil }
        let coords = route.package.samples.map {
            GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude, altitude: $0.elevation)
        }
        guard let bundle = buildSegmentBundle(name: "\(route.name) — Chrono", coords: coords) else { return nil }
        savedSegments.insert(bundle, at: 0)
        if !isUITestMode {
            segmentsStore.save(bundle)
        }
        return bundle
    }

    public func armSegment(id: UUID, openMap: Bool, simulate: Bool) {
        guard let bundle = savedSegments.first(where: { $0.id == id }) else { return }
        armedSegmentId = id
        activeChronoSegmentName = bundle.segment.name
        liveSegmentState = .idle
        lastCompletedSegmentRun = nil
        rebuildSegmentEngines()

        if openMap {
            selectedTab = .navigation
        }
        if simulate, bundle.polylineCoordinates.count >= 4 {
            let pts = extendSegmentLeadInOut(bundle.polylineCoordinates)
            let rawPts = pts.map { RawTrackPoint(coordinate: $0) }
            var cfg = PaceNoteEngineConfig.enrichedRoute
            cfg.notationSystem = notationSystem
            cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
            let pkg = PaceNotePipeline().compile(
                name: bundle.segment.name,
                points: rawPts,
                vehicle: selectedVehicle,
                grip: selectedGrip,
                config: cfg
            )
            destinationStop = RoutePlanStop(label: bundle.segment.name, coordinate: pts.last!)
            activePackage = pkg
            plannedCandidates = [
                PlannedRouteCandidate(
                    label: bundle.segment.name,
                    sourceRouter: "Chrono",
                    points: rawPts,
                    navigationSteps: [],
                    distanceMeters: pkg.totalLengthMeters,
                    durationSeconds: max(30.0, pkg.totalLengthMeters / 16.0),
                    sinuosityDegPerKm: RoutePlannerService.computeSinuosityDegPerKm(coords: pts),
                    isSmallRoadsChoice: true
                ),
            ]
            selectedCandidateId = plannedCandidates.first?.id
            startNavigation(simulated: true)
        }
    }

    public func disarmSegment() {
        armedSegmentId = nil
        activeChronoSegmentName = nil
        liveSegmentState = .idle
        liveGhostCoordinate = nil
        liveGhostGapMeters = nil
        liveSectorSummaries = []
        rebuildSegmentEngines()
    }

    public func manualStartArmedSegment() {
        let targetId = armedSegmentId ?? savedSegments.first?.id
        guard let id = targetId,
              let bundle = savedSegments.first(where: { $0.id == id }) else { return }
        if armedSegmentId != id {
            armedSegmentId = id
            activeChronoSegmentName = bundle.segment.name
            rebuildSegmentEngines()
        }
        guard var engine = activeSegmentEngines[id] else { return }
        let coord = displayCoordinate ?? currentCoordinate ?? bundle.polylineCoordinates.first
            ?? GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
        let sample = TimedTrackSample(
            timestamp: Date(),
            coordinate: coord,
            speedMPS: currentSpeedMPS,
            headingDegrees: currentHeadingDegrees,
            aLongMPS2: currentLongitudinalG * 9.80665,
            aLatMPS2: currentLateralG * 9.80665
        )
        let state = engine.manualStart(at: sample)
        activeSegmentEngines[id] = engine
        wasSegmentRunningIds.insert(id)
        activeChronoSegmentName = bundle.segment.name
        liveSegmentState = state
        liveSectorSummaries = engine.sectorSummaries(bestSectorDurations: bundle.stats.bestSectorDurationsSeconds)
        audioOutput.speakStudioTokens(
            ["top_chrono"],
            fallbackText: "Top chrono !",
            priority: .p1TightCorner
        )
    }

    public func manualStopActiveSegment() {
        let targetId = armedSegmentId ?? wasSegmentRunningIds.first
        guard let id = targetId,
              var engine = activeSegmentEngines[id],
              let bIdx = savedSegments.firstIndex(where: { $0.id == id }) else { return }
        let coord = displayCoordinate ?? currentCoordinate ?? savedSegments[bIdx].polylineCoordinates.last
            ?? GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
        let sample = TimedTrackSample(
            timestamp: Date(),
            coordinate: coord,
            speedMPS: currentSpeedMPS,
            headingDegrees: currentHeadingDegrees,
            aLongMPS2: currentLongitudinalG * 9.80665,
            aLatMPS2: currentLateralG * 9.80665
        )
        guard let finished = engine.manualFinish(at: sample), case .finished(let run) = finished else { return }
        wasSegmentRunningIds.remove(id)
        let prevPB = savedSegments[bIdx].stats.personalBestTimeSeconds
        savedSegments[bIdx].runs.append(run)
        let isNewPB = (prevPB == nil) || (run.totalTimeSeconds < prevPB!)
        if !isUITestMode {
            segmentsStore.save(savedSegments[bIdx])
        }
        let segName = savedSegments[bIdx].segment.name
        lastCompletedSegmentRun = (segName, run, isNewPB)
        liveSegmentState = finished
        liveGhostCoordinate = nil
        liveGhostGapMeters = nil
        liveSectorSummaries = engine.sectorSummaries(bestSectorDurations: savedSegments[bIdx].stats.bestSectorDurationsSeconds)
        audioOutput.speakStudioTokens(
            isNewPB ? ["arrivee", "record"] : ["arrivee"],
            fallbackText: isNewPB ? "Arrivée ! Nouveau record personnel !" : "Arrivée ! Chrono enregistré.",
            priority: .p1TightCorner
        )
        activeSegmentEngines[id] = SegmentTimerEngine(
            segment: savedSegments[bIdx].segment,
            vehicleProfileId: selectedVehicle.id,
            gripProfileId: selectedGrip.id,
            startMode: savedSegments[bIdx].startMode,
            referencePBRun: savedSegments[bIdx].personalBestRun
        )
    }

    public func deleteSegment(id: UUID) {
        savedSegments.removeAll { $0.id == id }
        if armedSegmentId == id {
            disarmSegment()
        } else {
            rebuildSegmentEngines()
        }
        if !isUITestMode {
            segmentsStore.delete(id: id)
        }
    }

    public func makeShareableDocument(for bundle: TimedSegmentBundle) -> ShareableSegmentDocument? {
        segmentsStore.encodeShareDocument(for: bundle, includePBRun: true)
    }

    public func importSharedSegment(from url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let bundle = try segmentsStore.decodeImportedPayload(from: data)
            savedSegments.insert(bundle, at: 0)
            if !isUITestMode {
                segmentsStore.save(bundle)
            }
            rebuildSegmentEngines()
        } catch {
            lastErrorMessage = "Import du segment impossible : \(error.localizedDescription)"
        }
    }

    private func rebuildSegmentEngines() {
        var engines: [UUID: SegmentTimerEngine] = [:]
        var targetBundles: [TimedSegmentBundle] = []
        if let armedId = armedSegmentId, let b = savedSegments.first(where: { $0.id == armedId }) {
            targetBundles = [b]
        } else if autoDetectAllSegments {
            targetBundles = savedSegments
        }
        for b in targetBundles {
            engines[b.id] = SegmentTimerEngine(
                segment: b.segment,
                vehicleProfileId: selectedVehicle.id,
                gripProfileId: selectedGrip.id,
                startMode: b.startMode,
                referencePBRun: b.personalBestRun
            )
        }
        activeSegmentEngines = engines
        wasSegmentRunningIds.removeAll()
    }

    private func feedSegmentTimers(
        coord: GeoCoordinate,
        speedMPS: Double,
        headingDegrees: Double,
        timestamp: Date,
        aLongMPS2: Double,
        aLatMPS2: Double
    ) {
        guard !activeSegmentEngines.isEmpty else { return }
        let sample = TimedTrackSample(
            timestamp: timestamp,
            coordinate: coord,
            speedMPS: speedMPS,
            headingDegrees: headingDegrees,
            aLongMPS2: aLongMPS2,
            aLatMPS2: aLatMPS2
        )

        var anyRunning = false
        for id in Array(activeSegmentEngines.keys) {
            guard var engine = activeSegmentEngines[id] else { continue }
            let state = engine.ingest(sample)
            activeSegmentEngines[id] = engine

            switch state {
            case .running(let elapsed, let currentDist, _):
                anyRunning = true
                if !wasSegmentRunningIds.contains(id) {
                    wasSegmentRunningIds.insert(id)
                    if let b = savedSegments.first(where: { $0.id == id }) {
                        activeChronoSegmentName = b.segment.name
                    }
                    audioOutput.speakStudioTokens(
                        ["top_chrono"],
                        fallbackText: "Top chrono !",
                        priority: .p1TightCorner
                    )
                }
                if armedSegmentId == id || armedSegmentId == nil {
                    liveSegmentState = state
                    if let bundle = savedSegments.first(where: { $0.id == id }) {
                        liveSectorSummaries = engine.sectorSummaries(bestSectorDurations: bundle.stats.bestSectorDurationsSeconds)
                        if let pbRun = engine.referencePBRun,
                           let ghost = SegmentTimerEngine.interpolateGhostPose(atElapsedSeconds: elapsed, in: pbRun.samples) {
                            liveGhostCoordinate = ghost.coordinate
                            liveGhostHeadingDegrees = ghost.headingDegrees
                            liveGhostGapMeters = currentDist - ghost.distanceMeters
                        } else {
                            liveGhostCoordinate = nil
                            liveGhostGapMeters = nil
                        }
                    }
                }
            case .finished(let run):
                wasSegmentRunningIds.remove(id)
                if let bIdx = savedSegments.firstIndex(where: { $0.id == id }) {
                    let prevPB = savedSegments[bIdx].stats.personalBestTimeSeconds
                    savedSegments[bIdx].runs.append(run)
                    let isNewPB = (prevPB == nil) || (run.totalTimeSeconds < prevPB!)
                    if !isUITestMode {
                        segmentsStore.save(savedSegments[bIdx])
                    }
                    let segName = savedSegments[bIdx].segment.name
                    lastCompletedSegmentRun = (segName, run, isNewPB)
                    audioOutput.speakStudioTokens(
                        isNewPB ? ["arrivee", "record"] : ["arrivee"],
                        fallbackText: isNewPB ? "Arrivée ! Nouveau record personnel !" : "Arrivée ! Chrono enregistré.",
                        priority: .p1TightCorner
                    )
                    // Reload engine with fresh PB reference
                    activeSegmentEngines[id] = SegmentTimerEngine(
                        segment: savedSegments[bIdx].segment,
                        vehicleProfileId: selectedVehicle.id,
                        gripProfileId: selectedGrip.id,
                        startMode: savedSegments[bIdx].startMode,
                        referencePBRun: savedSegments[bIdx].personalBestRun
                    )
                }
                if armedSegmentId == id || !anyRunning {
                    liveSegmentState = state
                    liveGhostCoordinate = nil
                    liveGhostGapMeters = nil
                }
            case .armedStandingStart:
                if armedSegmentId == id { liveSegmentState = state }
            case .idle:
                break
            }
        }
    }

    private func buildSegmentBundle(name: String, coords: [GeoCoordinate]) -> TimedSegmentBundle? {
        guard coords.count >= 2 else { return nil }
        var totalDist = 0.0
        for i in 1..<coords.count {
            totalDist += GeoMath.haversineDistance(from: coords[i - 1], to: coords[i])
        }
        guard totalDist >= 40.0 else { return nil }

        let startHdg = headingBetween(coords[0], coords[1])
        let finishHdg = headingBetween(coords[coords.count - 2], coords[coords.count - 1])
        let startGate = GeodesicGateDetector.makePerpendicularGate(
            label: "Départ",
            center: coords[0],
            headingDegrees: startHdg,
            widthMeters: 22.0,
            headingToleranceDegrees: 65.0
        )
        let finishGate = GeodesicGateDetector.makePerpendicularGate(
            label: "Arrivée",
            center: coords[coords.count - 1],
            headingDegrees: finishHdg,
            widthMeters: 22.0,
            headingToleranceDegrees: 65.0
        )
        var splitGates: [SegmentGate] = []
        if totalDist >= 300.0 && coords.count >= 9 {
            // Automatic S1 / S2 / S3 sectors at 33.3% and 66.7% of segment distance
            var cum = 0.0
            let targets = [totalDist / 3.0, (2.0 * totalDist) / 3.0]
            var targetIdx = 0
            for i in 1..<coords.count where targetIdx < targets.count {
                cum += GeoMath.haversineDistance(from: coords[i - 1], to: coords[i])
                if cum >= targets[targetIdx] {
                    let hdg = headingBetween(coords[i - 1], coords[i])
                    splitGates.append(GeodesicGateDetector.makePerpendicularGate(
                        label: "S\(targetIdx + 1)",
                        center: coords[i],
                        headingDegrees: hdg,
                        widthMeters: 24.0,
                        headingToleranceDegrees: 70.0
                    ))
                    targetIdx += 1
                }
            }
        } else if coords.count >= 6 {
            let midIdx = coords.count / 2
            let midHdg = headingBetween(coords[midIdx - 1], coords[midIdx])
            splitGates.append(GeodesicGateDetector.makePerpendicularGate(
                label: "S1",
                center: coords[midIdx],
                headingDegrees: midHdg,
                widthMeters: 22.0,
                headingToleranceDegrees: 65.0
            ))
        }
        let seg = Segment(
            name: name,
            startGate: startGate,
            splitGates: splitGates,
            finishGate: finishGate,
            nominalLengthMeters: totalDist
        )
        return TimedSegmentBundle(segment: seg, runs: [], polylineCoordinates: coords, startMode: .flyingStart)
    }

    private func extendSegmentLeadInOut(_ coords: [GeoCoordinate]) -> [GeoCoordinate] {
        guard coords.count >= 2 else { return coords }
        let startHdgRad = headingBetween(coords[0], coords[1]) * .pi / 180.0
        let projStart = LocalENUProjection(origin: coords[0])
        let leadIn = projStart.toGeodetic(ENUCoordinate(east: -sin(startHdgRad) * 65.0, north: -cos(startHdgRad) * 65.0, up: 0.0))

        let endHdgRad = headingBetween(coords[coords.count - 2], coords[coords.count - 1]) * .pi / 180.0
        let projEnd = LocalENUProjection(origin: coords[coords.count - 1])
        let leadOut = projEnd.toGeodetic(ENUCoordinate(east: sin(endHdgRad) * 65.0, north: cos(endHdgRad) * 65.0, up: 0.0))
        return [leadIn] + coords + [leadOut]
    }

    private func headingBetween(_ a: GeoCoordinate, _ b: GeoCoordinate) -> Double {
        let proj = LocalENUProjection(origin: a)
        let enu = proj.toENU(b)
        return GeoMath.compassHeadingDegrees(eastDelta: enu.east, northDelta: enu.north)
    }

    private func seedDemoSavedRouteIfNeeded() {
        guard savedRoutes.isEmpty, let cand = makeDemoColDeTuriniCandidate(labelOverride: "Col de Turini — Spéciale") else { return }
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        var pkg = PaceNotePipeline().compile(
            name: cand.label,
            points: cand.points,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        pkg.navigationSteps = cand.navigationSteps
        pkg.checksum = pkg.computeChecksum()
        let demoReport: EnrichmentCompletenessReport? = isUITestMode ? EnrichmentCompletenessReport(
            statuses: [
                SourceStatus(layer: "osm", primarySource: .osm, activeSource: .osm, state: .ok, coverageRatio: 0.98),
                SourceStatus(layer: "elevation", primarySource: .ignLidarHD, activeSource: .ignLidarHD, state: .ok, coverageRatio: 1.0),
                SourceStatus(layer: "weather", primarySource: .openMeteo, activeSource: .openMeteo, state: .ok, coverageRatio: 1.0),
                SourceStatus(layer: "los", primarySource: .ignLidarHD, activeSource: .ignLidarHD, state: .ok, coverageRatio: 1.0),
            ],
            totalHazardsBeforeFusion: 6,
            totalHazardsAfterFusion: 4,
            blindCornersCount: 3,
            customWaypointsCount: 0,
            preservedManualEditsCount: 0,
            compilationDurationSeconds: 2.1
        ) : nil
        let demoRoute = SavedRallyRoute(
            name: cand.label,
            notes: "Tracé montagne de démonstration préchargé",
            package: pkg,
            report: demoReport,
            estimatedDurationSeconds: cand.durationSeconds,
            sinuosityDegPerKm: cand.sinuosityDegPerKm,
            isEnrichedOffline: isUITestMode,
            lastEnrichedAt: isUITestMode ? Date() : nil
        )
        savedRoutes = [demoRoute]
        if !isUITestMode {
            savedRoutesStore.save(demoRoute)
        }
    }

    private func seedDemoSegmentIfNeeded() {
        guard savedSegments.isEmpty,
              let url = Bundle.main.url(forResource: "col_du_turini_sample", withExtension: "gpx"),
              let data = try? Data(contentsOf: url),
              let track = try? GPXParser.parse(data: data),
              track.points.count >= 12 else { return }

        // Take a crisp ~1.1 km section inside the GPX (skipping the first ~100 m so lead-in works cleanly)
        var slice: [GeoCoordinate] = []
        var accDist = 0.0
        for i in 1..<track.points.count {
            let prev = track.points[i - 1].coordinate
            let curr = track.points[i].coordinate
            accDist += GeoMath.haversineDistance(from: prev, to: curr)
            if accDist >= 100.0 && accDist <= 1200.0 {
                slice.append(curr)
            }
        }
        guard slice.count >= 6,
              var bundle = buildSegmentBundle(name: "Col de Turini — Chrono Démo", coords: slice) else { return }

        // Seed 1 baseline Personal Best run so live delta Δt works out of the box
        var runSamples: [RunTelemetrySample] = []
        var s = 0.0
        var t = 0.0
        let refSpeed = 14.5 // ~52 km/h mountain pace
        for i in 0..<slice.count {
            if i > 0 {
                let d = GeoMath.haversineDistance(from: slice[i - 1], to: slice[i])
                s += d
                t += d / refSpeed
            }
            runSamples.append(RunTelemetrySample(
                timestampOffsetSeconds: t,
                s: s,
                latitude: slice[i].latitude,
                longitude: slice[i].longitude,
                altitude: slice[i].altitude,
                speedMPS: refSpeed
            ))
        }
        let demoSplitCount = bundle.segment.splitGates.count
        let demoSplits: [Double] = demoSplitCount == 0
            ? []
            : (1...demoSplitCount).map { t * (Double($0) / Double(demoSplitCount + 1)) }
        let pbRun = SegmentRun(
            segmentId: bundle.segment.id,
            vehicleProfileId: selectedVehicle.id,
            gripProfileId: selectedGrip.id,
            totalTimeSeconds: max(1.0, t),
            splitTimesSeconds: demoSplits,
            distanceMeters: s,
            averageSpeedMPS: refSpeed,
            maxSpeedMPS: refSpeed * 1.25,
            peakLateralG: 0.72,
            peakBrakingG: 0.65,
            peakAccelG: 0.42,
            samples: runSamples
        )
        bundle.runs = [pbRun]
        savedSegments = [bundle]
        if !isUITestMode {
            segmentsStore.save(bundle)
        }
    }

    // MARK: - Wearable / Fitbit BLE & Sessions Recording

    private func setupWearableCallbacks() {
        wearableManager.onBiometricsUpdate = { [weak self] bpm, hrv in
            guard let self else { return }
            self.currentBPM = bpm
            self.currentHRVms = hrv
        }
        wearableManager.onExternalGPSFix = { [weak self] fix, gForce in
            guard let self else { return }
            self.sensorManager.ingestExternalGPSFix(fix)
            if let g = gForce {
                self.currentLongitudinalG = self.currentLongitudinalG * 0.70 + g.x * 0.30
                self.currentLateralG = self.currentLateralG * 0.70 + g.y * 0.30
            }
        }
        wearableManager.onOBDSpeedUpdate = { [weak self] speedMPS, ts in
            guard let self else { return }
            self.sensorManager.ingestOBDSpeed(speedMPS: speedMPS, timestamp: ts)
            self.currentOBDRPM = self.wearableManager.latestOBDRPM
            self.currentOBDThrottlePercent = self.wearableManager.latestOBDThrottlePercent
            self.currentOBDCoolantTempC = self.wearableManager.latestOBDCoolantTempC
        }
    }

    private func updateDemoOBDMetrics(speedMPS: Double, longG: Double) {
        if let realRPM = wearableManager.latestOBDRPM {
            currentOBDRPM = realRPM
            currentOBDThrottlePercent = wearableManager.latestOBDThrottlePercent
            currentOBDCoolantTempC = wearableManager.latestOBDCoolantTempC
            return
        }
        guard isSimulatedDrive || wearableManager.isDemoOBDEnabled else { return }
        let kmh = max(0.0, speedMPS * 3.6)
        // Realistic 6-speed gearbox RPM curve
        let gearRatios: [Double] = [0.0, 22.0, 38.0, 58.0, 82.0, 112.0, 145.0]
        var targetRPM = 950.0
        for g in 1...6 {
            let maxKmh = gearRatios[g]
            if kmh <= maxKmh || g == 6 {
                let low = g == 1 ? 0.0 : gearRatios[g - 1] * 0.62
                let frac = min(1.0, max(0.0, (kmh - low) / max(10.0, maxKmh - low)))
                targetRPM = 2100.0 + frac * 4400.0
                break
            }
        }
        smoothedDemoRPM = smoothedDemoRPM * 0.65 + targetRPM * 0.35
        let newRPM = Int(smoothedDemoRPM.rounded())
        if currentOBDRPM != newRPM {
            currentOBDRPM = newRPM
        }
        let newThrottle = (min(100.0, max(0.0, 18.0 + longG * 95.0))).rounded()
        if currentOBDThrottlePercent != newThrottle {
            currentOBDThrottlePercent = newThrottle
        }
        if currentOBDCoolantTempC != 89 {
            currentOBDCoolantTempC = 89
        }
    }

    // MARK: - Rally Discovery Actions ("Spéciales" Tab)

    public func refreshNearbyRallyStages(around coord: GeoCoordinate, force: Bool = false) {
        if !force, let last = lastNearbyStagesRefreshCoord, GeoMath.haversineDistance(from: last, to: coord) < 500.0 {
            return
        }
        lastNearbyStagesRefreshCoord = coord
        let sorted = rallyStagesCatalog.sorted {
            GeoMath.haversineDistance(from: coord, to: $0.startCoordinate) <
            GeoMath.haversineDistance(from: coord, to: $1.startCoordinate)
        }
        let within50km = sorted.filter { GeoMath.haversineDistance(from: coord, to: $0.startCoordinate) <= 50_000.0 }
        let selected = Array((within50km.isEmpty ? sorted.prefix(6) : within50km.prefix(12)))
        nearbyRallyStagesForMap = selected
        nearbyStagePreviewCoords = Dictionary(uniqueKeysWithValues: selected.map {
            ($0.id, $0.previewCoordinates.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) })
        })
    }

    public func searchLiveTracksAround(_ coord: GeoCoordinate) async {
        isSearchingOSMTracks = true
        defer { isSearchingOSMTracks = false }
        let found = await rallyDiscovery.searchNearbyOSMTracks(around: coord, radiusMeters: 40_000)
        guard !found.isEmpty else { return }
        var existingIds = Set(rallyStagesCatalog.map(\.id))
        for item in found where !existingIds.contains(item.id) {
            rallyStagesCatalog.append(item)
            existingIds.insert(item.id)
        }
        refreshNearbyRallyStages(around: coord, force: true)
    }

    public func ensureSegmentExists(for stage: RallyStageEntry, roadCoords: [GeoCoordinate]) -> TimedSegmentBundle? {
        if let existing = savedSegments.first(where: { $0.segment.name.lowercased() == stage.name.lowercased() }) {
            return existing
        }
        let coords = roadCoords.count >= 4 ? roadCoords : stage.previewCoordinates
        guard let bundle = buildSegmentBundle(name: stage.name, coords: coords) else { return nil }
        savedSegments.insert(bundle, at: 0)
        if !isUITestMode {
            segmentsStore.save(bundle)
        }
        rebuildSegmentEngines()
        return bundle
    }

    /// Routes from current location to the rally stage Start, creates/arms the stage Chrono segment automatically.
    public func navigateToRallyStageAndArmChrono(_ stage: RallyStageEntry) async {
        let origin = displayCoordinate ?? currentCoordinate ?? stage.startCoordinate
        let stageCoords = await resolveRoadPolyline(for: stage)
        if let seg = ensureSegmentExists(for: stage, roadCoords: stageCoords) {
            armedSegmentId = seg.id
            activeChronoSegmentName = seg.segment.name
            liveSegmentState = .idle
            liveGhostCoordinate = nil
            liveGhostGapMeters = nil
            liveSectorSummaries = []
            rebuildSegmentEngines()
        }
        destinationStop = RoutePlanStop(label: "Départ — \(stage.name)", coordinate: stage.startCoordinate)
        detourStops = []
        await planRoute(to: destinationStop!)
        selectedTab = .navigation
        if !plannedCandidates.isEmpty {
            startNavigation(simulated: false)
        }
    }

    /// Loads the rally stage itself with pace notes + armed Auto/Manual Chrono (with optional simulation).
    public func launchRallyStageWithChrono(_ stage: RallyStageEntry, simulate: Bool) async {
        let roadCoords = await resolveRoadPolyline(for: stage)
        let rawPts = roadCoords.map { RawTrackPoint(coordinate: $0) }
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        let pkg = PaceNotePipeline().compile(
            name: stage.name,
            points: rawPts,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        let cand = PlannedRouteCandidate(
            label: stage.name,
            sourceRouter: stage.isLiveOSM ? "OpenStreetMap" : stage.rallyName,
            points: rawPts,
            navigationSteps: [],
            distanceMeters: pkg.totalLengthMeters,
            durationSeconds: max(60.0, pkg.totalLengthMeters / 16.0),
            sinuosityDegPerKm: RoutePlannerService.computeSinuosityDegPerKm(coords: roadCoords),
            isSmallRoadsChoice: true
        )
        if let seg = ensureSegmentExists(for: stage, roadCoords: roadCoords) {
            armedSegmentId = seg.id
            activeChronoSegmentName = seg.segment.name
            liveSegmentState = .idle
            liveGhostCoordinate = nil
            liveGhostGapMeters = nil
            liveSectorSummaries = []
            rebuildSegmentEngines()
        }
        destinationStop = RoutePlanStop(label: stage.name, coordinate: roadCoords.last ?? stage.finishCoordinate)
        plannedCandidates = [cand]
        selectedCandidateId = cand.id
        activePackage = pkg
        precomputeRouteOverlays(for: pkg)
        updateVisibleNavOverlays(aroundS: 0.0, force: true)
        if let first = pkg.samples.first {
            currentCoordinate = GeoCoordinate(latitude: first.latitude, longitude: first.longitude, altitude: first.elevation)
            displayCoordinate = currentCoordinate
            currentHeadingDegrees = first.headingDegrees
        }
        selectedTab = .navigation
        startNavigation(simulated: simulate)
    }

    public func downloadAndEnrichRallyStage(_ stage: RallyStageEntry) async {
        let roadCoords = await resolveRoadPolyline(for: stage)
        let rawPts = roadCoords.map { RawTrackPoint(coordinate: $0) }
        var cfg = PaceNoteEngineConfig.enrichedRoute
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        let pkg = PaceNotePipeline().compile(
            name: stage.name,
            points: rawPts,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: cfg
        )
        let saved = SavedRallyRoute(
            name: stage.name,
            notes: "\(stage.rallyName) • \(stage.surface.labelFR)",
            package: pkg,
            estimatedDurationSeconds: max(60.0, pkg.totalLengthMeters / 16.0),
            sinuosityDegPerKm: RoutePlannerService.computeSinuosityDegPerKm(coords: roadCoords),
            isEnrichedOffline: false
        )
        savedRoutes.insert(saved, at: 0)
        if !isUITestMode {
            savedRoutesStore.save(saved)
        }
        _ = ensureSegmentExists(for: stage, roadCoords: roadCoords)
        if !isUITestMode {
            await enrichSavedRoute(id: saved.id)
        }
        selectedTab = .routes
    }

    private func resolveRoadPolyline(for stage: RallyStageEntry) async -> [GeoCoordinate] {
        if stage.id == "es_turini",
           let url = Bundle.main.url(forResource: "col_du_turini_sample", withExtension: "gpx"),
           let data = try? Data(contentsOf: url),
           let track = try? GPXParser.parse(data: data),
           track.points.count >= 10 {
            return track.points.map(\.coordinate)
        }
        if !isUITestMode {
            let startStop = RoutePlanStop(label: stage.startName, coordinate: stage.startCoordinate)
            let detourStopsList = stage.waypoints.enumerated().map { idx, coord in
                RoutePlanStop(label: "Étape \(idx + 1)", coordinate: coord)
            }
            let finishStop = RoutePlanStop(label: stage.finishName, coordinate: stage.finishCoordinate)
            let opts = RoutePlanOptions(preferSmallRoads: true, avoidTolls: true)
            if let candidates = try? await routePlanner.planRoute(
                start: startStop,
                detours: detourStopsList,
                destination: finishStop,
                options: opts
            ),
               let best = candidates.first,
               best.points.count >= 4 {
                return best.points.map(\.coordinate)
            }
        }
        return stage.previewCoordinates
    }

    public func startFreeSession() {
        guard !isRecordingFreeSession else { return }
        isRecordingFreeSession = true
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        beginSessionRecording(
            title: "Session libre \(formatter.string(from: Date()))",
            startCoord: displayCoordinate ?? currentCoordinate
        )
        sensorManager.start()
        selectedTab = .navigation
    }

    public func stopFreeSession() {
        guard isRecordingFreeSession else { return }
        isRecordingFreeSession = false
        finalizeActiveSessionIfReady(cornersCount: 0)
        if !isNavigating {
            sensorManager.stop()
        }
    }

    public func deleteSession(id: UUID) {
        sessions.removeAll { $0.id == id }
        if !isUITestMode {
            sessionsStore.delete(id: id)
        }
    }

    public func importSessionFile(url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            lastErrorMessage = "Impossible de lire ce fichier de trajet."
            return
        }
        let title = url.deletingPathExtension().lastPathComponent
        if let rec = SessionsStore.parseImportedTrackOrFitbitTCX(data: data, defaultTitle: title) {
            sessions.insert(rec, at: 0)
            if !isUITestMode {
                sessionsStore.save(rec)
            }
        } else {
            lastErrorMessage = "Format GPX/TCX non reconnu."
        }
    }

    public func mergeFitbitHeartRate(from url: URL, into sessionId: UUID) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let idx = sessions.firstIndex(where: { $0.id == sessionId }),
              let merged = SessionsStore.mergeFitbitBPM(from: data, into: sessions[idx]) else {
            lastErrorMessage = "Aucune donnée BPM Fitbit trouvée dans ce fichier."
            return
        }
        sessions[idx] = merged
        if !isUITestMode {
            sessionsStore.save(merged)
        }
    }

    public func makeShareableSessionGPX(for session: DriveSessionRecord) -> ShareableSessionDocument {
        sessionsStore.exportGPXDocument(for: session)
    }

    private func beginSessionRecording(title: String, startCoord: GeoCoordinate?) {
        activeSessionTitle = title
        activeSessionStartedAt = Date()
        activeSessionElapsedSeconds = 0.0
        activeSessionDistanceMeters = 0.0
        activeSessionSamples.removeAll()
        lastSessionSampleDate = .distantPast
        lastSessionSampleCoord = startCoord
        if let c = startCoord {
            activeSessionSamples.append(DriveSessionSample(
                id: 0,
                timestampOffsetSeconds: 0.0,
                distanceMeters: 0.0,
                latitude: c.latitude,
                longitude: c.longitude,
                altitudeMeters: c.altitude,
                speedKmh: currentSpeedMPS * 3.6,
                lateralG: currentLateralG,
                longitudinalG: currentLongitudinalG,
                combinedG: hypot(currentLateralG, currentLongitudinalG),
                heartRateBPM: currentBPM
            ))
        }
    }

    private func appendSessionSampleIfNeeded(
        coord: GeoCoordinate,
        speedMPS: Double,
        lateralG: Double,
        longitudinalG: Double,
        timestamp: Date
    ) {
        guard let start = activeSessionStartedAt else { return }
        guard isNavigating || navigationPhase == .freeRide || isRecordingFreeSession else { return }

        activeSessionElapsedSeconds = max(0.0, timestamp.timeIntervalSince(start))
        let elapsedSinceLast = timestamp.timeIntervalSince(lastSessionSampleDate)
        let movedMeters = lastSessionSampleCoord.map { GeoMath.haversineDistance(from: $0, to: coord) } ?? 999.0
        guard elapsedSinceLast >= 0.5 || movedMeters >= 10.0 else { return }

        if let prev = lastSessionSampleCoord {
            activeSessionDistanceMeters += GeoMath.haversineDistance(from: prev, to: coord)
        }
        lastSessionSampleDate = timestamp
        lastSessionSampleCoord = coord

        activeSessionSamples.append(DriveSessionSample(
            id: activeSessionSamples.count,
            timestampOffsetSeconds: activeSessionElapsedSeconds,
            distanceMeters: activeSessionDistanceMeters,
            latitude: coord.latitude,
            longitude: coord.longitude,
            altitudeMeters: coord.altitude,
            speedKmh: max(0.0, speedMPS * 3.6),
            lateralG: lateralG,
            longitudinalG: longitudinalG,
            combinedG: hypot(lateralG, longitudinalG),
            heartRateBPM: currentBPM,
            rpm: currentOBDRPM,
            throttlePercent: currentOBDThrottlePercent,
            coolantTempC: currentOBDCoolantTempC
        ))
    }

    private func finalizeActiveSessionIfReady(cornersCount: Int) {
        defer {
            activeSessionStartedAt = nil
            activeSessionSamples.removeAll()
            activeSessionElapsedSeconds = 0.0
            activeSessionDistanceMeters = 0.0
            lastSessionSampleCoord = nil
        }
        guard let startedAt = activeSessionStartedAt,
              activeSessionSamples.count >= 5,
              (activeSessionSamples.last?.distanceMeters ?? 0.0) >= 50.0 else { return }

        let sourceLabel: String = {
            if isSimulatedDrive {
                return "Simulation + BPM"
            }
            if case .connected(_, let kind) = wearableManager.connectionState {
                return kind == .externalGPS ? "GPS Externe 25 Hz" : "Fitbit / Cardio BLE"
            }
            return currentBPM != nil ? "iPhone + Cardio" : "iPhone GPS + IMU"
        }()

        let weatherSummary: String? = liveWeather.map {
            "\(Int($0.temperatureC.rounded()))°C • \($0.humidityPercent)%\($0.isRainingNow ? " • Pluie" : "")"
        }
        let bumps = activeSessionBumpsDetected > 0 ? activeSessionBumpsDetected : nil
        activeSessionBumpsDetected = 0

        if let rec = DriveSessionRecord.build(
            title: activeSessionTitle,
            startedAt: startedAt,
            endedAt: Date(),
            cornersCount: cornersCount,
            sensorSourceLabel: sourceLabel,
            weatherLabel: weatherSummary,
            detectedBumpsCount: bumps,
            samples: activeSessionSamples
        ) {
            sessions.insert(rec, at: 0)
            if !isUITestMode {
                sessionsStore.save(rec)
            }
        }
    }

    private func seedDemoSessionIfNeeded() {
        guard sessions.isEmpty,
              let url = Bundle.main.url(forResource: "col_du_turini_sample", withExtension: "gpx"),
              let data = try? Data(contentsOf: url),
              let track = try? GPXParser.parse(data: data),
              track.points.count >= 10 else { return }

        let pkg = PaceNotePipeline().compile(
            name: "Col de Turini — Spéciale",
            points: track.points,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            config: .enrichedRoute
        )
        guard pkg.samples.count >= 10 else { return }

        let step = max(1, pkg.samples.count / 90)
        var samples: [DriveSessionSample] = []
        var elapsed = 0.0
        var prevS = 0.0
        var bpm = 94.0
        var outIdx = 0

        for idx in stride(from: 0, to: pkg.samples.count, by: step) {
            let sPt = pkg.samples[idx]
            let vMPS = idx < pkg.speedProfile.count ? max(8.0, pkg.speedProfile[idx].vTargetMPS) : 16.0
            let ax = idx < pkg.speedProfile.count ? pkg.speedProfile[idx].axRecommendedMPS2 / 9.80665 : 0.0
            let latG = max(-1.35, min(1.35, (vMPS * vMPS * sPt.curvature) / 9.80665))
            let longG = max(-1.15, min(0.85, ax))
            let combG = hypot(latG, longG)
            if outIdx > 0 {
                let ds = max(0.0, sPt.s - prevS)
                elapsed += ds / vMPS
            }
            prevS = sPt.s
            let targetBPM = max(92.0, min(158.0, 90.0 + (vMPS * 3.6) * 0.28 + combG * 28.0))
            bpm = bpm * 0.72 + targetBPM * 0.28

            samples.append(DriveSessionSample(
                id: outIdx,
                timestampOffsetSeconds: elapsed,
                distanceMeters: sPt.s,
                latitude: sPt.latitude,
                longitude: sPt.longitude,
                altitudeMeters: sPt.elevation,
                speedKmh: vMPS * 3.6,
                lateralG: latG,
                longitudinalG: longG,
                combinedG: combG,
                heartRateBPM: Int(bpm.rounded()),
                rpm: min(6900, max(1600, Int((2300.0 + vMPS * 115.0).rounded()))),
                throttlePercent: min(100.0, max(0.0, 22.0 + longG * 90.0)),
                coolantTempC: 89
            ))
            outIdx += 1
        }

        // Build a second slightly slower comparison run (Passage #1) so 2-session comparison works out of the box
        var pass1Samples: [DriveSessionSample] = []
        var elapsed1 = 0.0
        for (idx, s) in samples.enumerated() {
            if idx > 0 {
                let ds = max(0.0, s.distanceMeters - samples[idx - 1].distanceMeters)
                let v1 = max(5.0, (s.speedKmh * 0.91) / 3.6)
                elapsed1 += ds / v1
            }
            pass1Samples.append(DriveSessionSample(
                id: s.id,
                timestampOffsetSeconds: elapsed1,
                distanceMeters: s.distanceMeters,
                latitude: s.latitude,
                longitude: s.longitude,
                altitudeMeters: s.altitudeMeters,
                speedKmh: s.speedKmh * 0.91,
                lateralG: s.lateralG * 0.86,
                longitudinalG: s.longitudinalG * 0.88,
                combinedG: s.combinedG * 0.87,
                heartRateBPM: s.heartRateBPM.map { max(70, $0 - 9) },
                rpm: s.rpm.map { max(1400, Int(Double($0) * 0.91)) },
                throttlePercent: s.throttlePercent.map { max(0.0, $0 * 0.88) },
                coolantTempC: 87
            ))
        }

        let endDate = Date().addingTimeInterval(-3600)
        let startDate = endDate.addingTimeInterval(-max(1.0, elapsed))
        var seeded: [DriveSessionRecord] = []
        if let demo2 = DriveSessionRecord.build(
            title: "Col de Turini — Passage #2 (Attaque)",
            startedAt: startDate,
            endedAt: endDate,
            cornersCount: pkg.paceNotes.count,
            sensorSourceLabel: "Démo Fitbit + OBD-II",
            samples: samples
        ) {
            seeded.append(demo2)
        }
        if let demo1 = DriveSessionRecord.build(
            title: "Col de Turini — Passage #1 (Sec)",
            startedAt: startDate.addingTimeInterval(-1800),
            endedAt: startDate.addingTimeInterval(-1800 + elapsed1),
            cornersCount: pkg.paceNotes.count,
            sensorSourceLabel: "Démo Fitbit + OBD-II",
            samples: pass1Samples
        ) {
            seeded.append(demo1)
        }
        if !seeded.isEmpty {
            sessions = seeded
            if !isUITestMode {
                for r in seeded { sessionsStore.save(r) }
            }
        }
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
        updateVisibleNavOverlays(aroundS: s)
        if let samples = activePackage?.samples,
           let idx = nearestSampleIndex(atS: s, in: samples) {
            let sPt = samples[idx]
            if hasElevationData {
                let nextAlt = Int(sPt.elevation.rounded())
                if currentAltitudeMeters != nextAlt { currentAltitudeMeters = nextAlt }
                let nextSlope = Int((sPt.slope * 100.0).rounded())
                if currentSlopePercent != nextSlope { currentSlopePercent = nextSlope }
            } else {
                let nextAlt = currentCoordinate?.altitude.flatMap { abs($0) > 1.0 ? Int($0.rounded()) : nil }
                if currentAltitudeMeters != nextAlt { currentAltitudeMeters = nextAlt }
                if currentSlopePercent != nil { currentSlopePercent = nil }
            }
        }

        if let notes = activePackage?.paceNotes, !notes.isEmpty {
            // O(log N) binary search for first note with distanceEnd >= s
            var lo = 0
            var hi = notes.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if notes[mid].distanceEnd < s {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            if lo < notes.count {
                let current = notes[lo]
                if upcomingPaceNote?.id != current.id {
                    upcomingPaceNote = current
                    nextPaceNotePreview = (lo + 1 < notes.count) ? notes[lo + 1] : nil
                    let seqStart = lo + 1
                    let seqEnd = min(notes.count, seqStart + 3)
                    upcomingPaceNotesSequence = seqStart < seqEnd ? Array(notes[seqStart..<seqEnd]) : []
                }
                let qDist = Double(Int(max(0.0, current.distanceStart - s).rounded()))
                if distanceToUpcomingNote != qDist {
                    distanceToUpcomingNote = qDist
                }
            } else if upcomingPaceNote != nil {
                upcomingPaceNote = nil
                distanceToUpcomingNote = nil
                nextPaceNotePreview = nil
                upcomingPaceNotesSequence = []
            }
        } else if upcomingPaceNote != nil {
            upcomingPaceNote = nil
            distanceToUpcomingNote = nil
            nextPaceNotePreview = nil
            upcomingPaceNotesSequence = []
        }

        if let navSteps = activePackage?.navigationSteps,
           let nextStep = navSteps.first(where: { $0.maneuver != .depart && $0.distanceS >= s - 10.0 }) {
            if upcomingNavigationStep?.id != nextStep.id {
                upcomingNavigationStep = nextStep
            }
            let qStepDist = Double(Int(max(0.0, nextStep.distanceS - s).rounded()))
            if distanceToUpcomingNavStep != qStepDist {
                distanceToUpcomingNavStep = qStepDist
            }
        } else if upcomingNavigationStep != nil {
            upcomingNavigationStep = nil
            distanceToUpcomingNavStep = nil
        }

        // Fixed radar / speed-camera countdown within 650 m ahead (quantized to 5 m buckets)
        let upcomingCam = routeSpeedCameras
            .compactMap { cam -> (SpeedCameraAlert, Double)? in
                guard let camS = cam.snappedRouteS else { return nil }
                let dist = camS - s
                guard dist >= 0.0 && dist <= 650.0 else { return nil }
                return (cam, dist)
            }
            .min { $0.1 < $1.1 }
        if let (cam, dist) = upcomingCam {
            let bucketDist = (dist / 5.0).rounded() * 5.0
            if upcomingSpeedCamera?.0.id != cam.id || upcomingSpeedCamera?.1 != bucketDist {
                upcomingSpeedCamera = (cam, bucketDist)
            }
        } else if upcomingSpeedCamera != nil {
            upcomingSpeedCamera = nil
        }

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
                clipTokens: ["attention", "radar"],
                estimatedDurationSeconds: 1.4,
                featureDistanceS: cam.snappedRouteS ?? s + dist
            )
            Task { [weak self] in
                await self?.audioOutput.speak(announcement, interruptCurrent: false)
            }
        }

        // Community alerts (Police / Danger / Bump / Custom Voice Note) ahead (quantized to 5 m buckets)
        let upcomingComm = nonRadarUserAlerts
            .filter { !$0.isExpired }
            .compactMap { alert -> (UserMapAlert, Double)? in
                guard let alertS = alert.snappedRouteS else { return nil }
                let dist = alertS - s
                let maxDist = alert.kind == .police ? 550.0 : 450.0
                guard dist >= -10.0 && dist <= maxDist else { return nil }
                return (alert, max(0.0, dist))
            }
            .min { $0.1 < $1.1 }
        if let (alert, dist) = upcomingComm {
            let bucketDist = (dist / 5.0).rounded() * 5.0
            if upcomingCommunityAlert?.0.id != alert.id || upcomingCommunityAlert?.1 != bucketDist {
                upcomingCommunityAlert = (alert, bucketDist)
            }
        } else if upcomingCommunityAlert != nil {
            upcomingCommunityAlert = nil
        }

        if isNavigating {
            for alert in nonRadarUserAlerts where !alert.isExpired && !alertedUserAlertIds.contains(alert.id) {
                guard let alertS = alert.snappedRouteS else { continue }
                let dist = alertS - s
                let triggerDist = alert.kind == .police ? 550.0 : 450.0
                if dist >= 0.0 && dist <= triggerDist {
                    alertedUserAlertIds.insert(alert.id)
                    let commTokens: [String] = switch alert.kind {
                    case .police: ["attention", "police"]
                    case .bump: ["attention", "bosse"]
                    case .radar: ["attention", "radar"]
                    default: []
                    }
                    let announcement = SpokenAnnouncement(
                        priority: alert.kind == .police ? .p0Critical : .p1TightCorner,
                        text: alert.spokenText,
                        urgentShortText: alert.spokenText,
                        clipTokens: commTokens,
                        estimatedDurationSeconds: commTokens.isEmpty ? 2.5 : 1.4,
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

    private static func shortestSignedAngleDelta(from a: Double, to b: Double) -> Double {
        var delta = (b - a).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 { delta -= 360.0 }
        if delta < -180.0 { delta += 360.0 }
        return delta
    }

    private static func blendAngles(_ a: Double, _ b: Double, weightSecond w: Double) -> Double {
        let delta = shortestSignedAngleDelta(from: a, to: b)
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

    // MARK: - Mode 1 Free Ride (No Destination Main-Road Rally Calls)

    public func startFreeRide(simulated: Bool = false) {
        dryRunTask?.cancel()
        dryRunTask = nil
        freeRideSimTask?.cancel()
        freeRideSimTask = nil
        roadContextTask?.cancel()
        trafficTask?.cancel()

        let runSimulated = simulated || isUITestMode
        lastErrorMessage = nil
        activeSpokenBanner = nil
        spokenFreeRideCorners.removeAll()
        freeRideHorizonSamples = []
        freeRidePaceNotes = []
        freeRideRoadLabel = runSimulated ? "D2566 • Route du Col de Turini" : "Recherche de la route..."
        freeRideHorizonMeters = 0.0
        isFreeRideAmbiguousFork = false
        isFreeRideOffRoadPaused = false
        upcomingFreeRideRoundaboutMeters = nil
        upcomingPaceNote = nil
        distanceToUpcomingNote = nil
        nextPaceNotePreview = nil
        upcomingPaceNotesSequence = []
        upcomingNavigationStep = nil
        distanceToUpcomingNavStep = nil
        upcomingSpeedCamera = nil
        upcomingCommunityAlert = nil
        lastFreeRideEvalDate = .distantPast
        tripMaxSpeedMPS = 0.0
        tripSpeedSumMPS = 0.0
        tripSpeedSampleCount = 0
        currentDistanceS = 0.0

        freeRideEngine = FreeRideEngine(
            horizonMeters: 750.0,
            vehicle: selectedVehicle,
            grip: selectedGrip,
            paceConfig: makeFreeRideConfig(),
            audioLatencySeconds: audioConfig.bluetoothLatencySeconds
        )

        isSimulatedDrive = runSimulated
        navigationPhase = .freeRide
        beginSessionRecording(title: runSimulated ? "Free Ride (Démo)" : "Free Ride", startCoord: currentCoordinate ?? displayCoordinate)
        UIApplication.shared.isIdleTimerDisabled = true
        audioOutput.configureAudioSession()

        Task {
            await self.scheduler.updateConfig(self.audioConfig)
            await self.scheduler.reset()
        }

        if runSimulated {
            sensorManager.startSimulationKeepAlive()
            startFreeRideSimulationLoop()
        } else {
            sensorManager.start()
            if let coord = currentCoordinate ?? displayCoordinate {
                maybeRefreshLocalRoadGraph(around: coord, force: true)
            }
        }
    }

    public func stopFreeRide() {
        finalizeActiveSessionIfReady(cornersCount: spokenFreeRideCorners.count)
        freeRideSimTask?.cancel()
        freeRideSimTask = nil
        sensorManager.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        isSimulatedDrive = false
        activeSpokenBanner = nil
        spokenFreeRideCorners.removeAll()
        freeRideHorizonSamples = []
        freeRidePaceNotes = []
        freeRideRouteChunks = []
        freeRideCornerOverlays = []
        freeRideHorizonMeters = 0.0
        isFreeRideAmbiguousFork = false
        isFreeRideOffRoadPaused = false
        upcomingFreeRideRoundaboutMeters = nil
        upcomingPaceNote = nil
        distanceToUpcomingNote = nil
        nextPaceNotePreview = nil
        upcomingPaceNotesSequence = []
        currentSpeedMPS = 0.0
        tripMaxSpeedMPS = 0.0
        tripSpeedSumMPS = 0.0
        tripSpeedSampleCount = 0
        navigationPhase = .idle

        Task {
            await self.scheduler.reset()
        }
    }

    public func switchLiveFreeRideToSimulation() {
        startFreeRide(simulated: true)
    }

    private func makeFreeRideConfig() -> PaceNoteEngineConfig {
        var cfg = PaceNoteEngineConfig.freeRide
        cfg.notationSystem = notationSystem
        cfg.segmentation = hudConfig.callDensity.makeSegmentationConfig()
        return cfg
    }

    private func maybeRefreshLocalRoadGraph(around coord: GeoCoordinate, force: Bool = false) {
        if isUITestMode || isSimulatedDrive { return }
        let now = Date()
        if !force,
           let prev = lastGraphFetchCoord,
           now.timeIntervalSince(lastGraphFetchDate) < 30.0,
           GeoMath.haversineDistance(from: prev, to: coord) < 900.0 {
            return
        }
        lastGraphFetchCoord = coord
        lastGraphFetchDate = now
        roadGraphFetchTask?.cancel()
        roadGraphFetchTask = Task { [weak self] in
            guard let self else { return }
            if let fetched = await self.localRoadGraphService.graph(around: coord, forceRefresh: force),
               !Task.isCancelled {
                self.localRoadGraph = fetched
            }
        }
    }

    private func startFreeRideSimulationLoop() {
        freeRideSimTask = Task { [weak self] in
            guard let self else { return }
            guard let url = Bundle.main.url(forResource: "col_du_turini_sample", withExtension: "gpx"),
                  let data = try? Data(contentsOf: url),
                  let track = try? GPXParser.parse(data: data),
                  track.points.count >= 6 else {
                self.lastErrorMessage = "Tracé de démonstration introuvable pour Free Ride."
                self.stopFreeRide()
                return
            }

            let demoGraph = LocalRoadGraphService.buildDemoGraph(from: track.points)
            self.localRoadGraph = demoGraph

            let refPkg = PaceNotePipeline().compile(
                name: "Free Ride Démo",
                points: track.points,
                vehicle: self.selectedVehicle,
                grip: self.selectedGrip,
                config: self.makeFreeRideConfig()
            )
            let simCfg = DryRunConfig(
                reactionTimeSeconds: self.audioConfig.reactionTimeSeconds,
                audioOutputLatencySeconds: self.audioConfig.bluetoothLatencySeconds,
                anticipationBrakeDecelMPS2: self.audioConfig.anticipationBrakeDecelMPS2,
                playbackSpeedMultiplier: self.simulationSpeedMultiplier
            )
            let timeline = RouteDryRunSimulator.buildTimeline(for: refPkg, config: simCfg)
            let baseDate = Date()

            for await frame in RouteDryRunSimulator.playbackStream(
                package: refPkg,
                timeline: timeline,
                config: simCfg,
                frameIntervalSimSeconds: 0.25
            ) {
                if Task.isCancelled { break }
                let frameTs = baseDate.addingTimeInterval(frame.elapsedSimSeconds)
                self.currentCoordinate = frame.coordinate
                self.currentSpeedMPS = frame.speedMPS
                self.currentDistanceS = frame.s
                self.trackingHealth = .nominal
                self.recordTripSpeedSample(frame.speedMPS)

                if let idx = self.nearestSampleIndex(atS: frame.s, in: refPkg.samples) {
                    let sPt = refPkg.samples[idx]
                    let simLatG = (frame.speedMPS * frame.speedMPS * sPt.curvature) / 9.80665
                    let simLongG = idx < refPkg.speedProfile.count ? refPkg.speedProfile[idx].axRecommendedMPS2 / 9.80665 : 0.0
                    self.currentLateralG = self.currentLateralG * 0.68 + max(-1.6, min(1.6, simLatG)) * 0.32
                    self.currentLongitudinalG = self.currentLongitudinalG * 0.68 + max(-1.4, min(1.2, simLongG)) * 0.32
                    self.currentAltitudeMeters = Int(sPt.elevation.rounded())
                    self.currentSlopePercent = Int((sPt.slope * 100.0).rounded())
                }

                let combG = hypot(self.currentLateralG, self.currentLongitudinalG)
                if let realBPM = self.wearableManager.latestBPM {
                    self.currentBPM = realBPM
                } else {
                    let targetBPM = max(68.0, min(178.0, 76.0 + (frame.speedMPS * 3.6) * 0.30 + combG * 34.0))
                    self.smoothedDemoBPM = self.smoothedDemoBPM * 0.86 + targetBPM * 0.14
                    self.currentBPM = Int(self.smoothedDemoBPM.rounded())
                }
                self.updateDemoOBDMetrics(speedMPS: frame.speedMPS, longG: self.currentLongitudinalG)

                self.appendSessionSampleIfNeeded(
                    coord: frame.coordinate,
                    speedMPS: frame.speedMPS,
                    lateralG: self.currentLateralG,
                    longitudinalG: self.currentLongitudinalG,
                    timestamp: Date()
                )

                let pose = FusedVehicleState(
                    coordinate: frame.coordinate,
                    east: 0.0,
                    north: 0.0,
                    speedMPS: frame.speedMPS,
                    headingDegrees: frame.headingDegrees,
                    positionStdDevMeters: 3.5,
                    health: .nominal,
                    timestamp: frameTs
                )
                self.evaluateFreeRide(pose: pose)
            }

            if !Task.isCancelled {
                self.stopFreeRide()
            }
        }
    }

    private func evaluateFreeRide(pose: FusedVehicleState) {
        freeRideEngine.vehicle = selectedVehicle
        freeRideEngine.grip = selectedGrip
        freeRideEngine.paceConfig = makeFreeRideConfig()

        let horizon = freeRideEngine.update(pose: pose, graph: localRoadGraph)
        freeRideHorizonSamples = horizon.horizonSamples
        freeRidePaceNotes = horizon.paceNotes
        if horizon.horizonSamples.count >= 2 {
            let coords = horizon.horizonSamples.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            freeRideRouteChunks = Self.chunkCoordinates(coords, chunkSize: 180)
            freeRideCornerOverlays = Self.computeTrimmedCornerOverlays(notes: horizon.paceNotes, in: horizon.horizonSamples)
        } else {
            freeRideRouteChunks = []
            freeRideCornerOverlays = []
        }
        freeRideHorizonMeters = horizon.predictedHorizonMeters
        isFreeRideAmbiguousFork = horizon.hasAmbiguousForkAhead
        isFreeRideOffRoadPaused = horizon.isPausedOnParkingOrOffRoad
        upcomingFreeRideRoundaboutMeters = horizon.upcomingRoundaboutDistanceMeters

        if let ref = horizon.currentRoadRef, !ref.isEmpty,
           let name = horizon.currentRoadName, !name.isEmpty {
            freeRideRoadLabel = "\(ref) • \(name)"
        } else if let ref = horizon.currentRoadRef, !ref.isEmpty {
            freeRideRoadLabel = ref
        } else if let name = horizon.currentRoadName, !name.isEmpty {
            freeRideRoadLabel = name
        } else {
            freeRideRoadLabel = horizon.isPausedOnParkingOrOffRoad ? "Hors route / Parking" : "Route principale"
        }
        currentRoadDisplayName = horizon.currentRoadRef ?? horizon.currentRoadName

        if let snapped = horizon.snappedCoordinate {
            displayCoordinate = snapped
        } else {
            displayCoordinate = pose.coordinate
        }
        if let roadHdg = horizon.snappedHeadingDegrees {
            let target = pose.speedMPS >= 2.5
                ? Self.blendAngles(roadHdg, pose.headingDegrees, weightSecond: 0.30)
                : pose.headingDegrees
            currentHeadingDegrees = Self.blendAngles(currentHeadingDegrees, target, weightSecond: 0.40)
        } else {
            currentHeadingDegrees = pose.headingDegrees
        }
        if let lim = horizon.currentSpeedLimitKmh {
            idleRoadSpeedLimitKmh = lim
        }

        // Horizon PaceNotes start at s = 0 directly at the vehicle position
        upcomingPaceNote = horizon.paceNotes.first
        distanceToUpcomingNote = horizon.paceNotes.first.map { max(0.0, $0.distanceStart) }
        nextPaceNotePreview = horizon.paceNotes.count > 1 ? horizon.paceNotes[1] : nil
        upcomingPaceNotesSequence = Array(horizon.paceNotes.dropFirst().prefix(3))

        // Geographic deduplication so Free Ride never re-speaks the same corner twice
        let now = pose.timestamp
        spokenFreeRideCorners.removeAll { now.timeIntervalSince($0.spokenAt) > 90.0 }
        let samples = horizon.horizonSamples
        let unspoken = horizon.paceNotes.filter { note in
            guard let apex = apexCoordinate(for: note, in: samples) else { return true }
            return !spokenFreeRideCorners.contains { entry in
                entry.direction == note.direction && GeoMath.haversineDistance(from: entry.coord, to: apex) <= 38.0
            }
        }
        guard !unspoken.isEmpty else { return }

        let chunks = PaceNoteChunker.buildChunks(from: unspoken, config: audioConfig, notationSystem: notationSystem)
        guard let chunk = chunks.first(where: { $0.featureStartS > -5.0 }) else { return }

        let requiredDist = audioConfig.callDistanceMeters(
            currentSpeedMPS: pose.speedMPS,
            targetSpeedMPS: chunk.targetSpeedMPS,
            speechDurationSeconds: chunk.estimatedDurationSeconds
        )
        guard chunk.featureStartS <= requiredDist else { return }

        let timeRemaining = pose.speedMPS > 1.0 ? (chunk.featureStartS / pose.speedMPS) : 99.0
        let needCompression = pose.speedMPS > 8.0
            && timeRemaining < (chunk.estimatedDurationSeconds + 0.65)
            && chunk.urgentShortText.count < chunk.fullText.count
        let chosenText = needCompression ? chunk.urgentShortText : chunk.fullText
        let chosenDur = needCompression
            ? PaceNoteChunker.estimateDuration(for: chunk.urgentShortText, cadence: audioConfig.speechCadenceMultiplier * 1.15)
            : chunk.estimatedDurationSeconds

        let noteIdsSet = Set(chunk.noteIds)
        for note in unspoken where noteIdsSet.contains(note.id) {
            if let apex = apexCoordinate(for: note, in: samples) {
                spokenFreeRideCorners.append((coord: apex, direction: note.direction, spokenAt: now))
            }
        }

        let announcement = SpokenAnnouncement(
            priority: needCompression ? max(chunk.priority, .p1TightCorner) : chunk.priority,
            text: chosenText,
            urgentShortText: chunk.urgentShortText,
            clipTokens: needCompression ? chunk.urgentClipTokens : chunk.clipTokens,
            estimatedDurationSeconds: chosenDur,
            wasCompressedForUrgency: needCompression,
            isCustomWaypointCall: false,
            featureDistanceS: chunk.featureStartS
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let spoken = await self.scheduler.speakDirect(announcement, now: now) {
                self.activeSpokenBanner = spoken
            }
        }
    }

    private func apexCoordinate(for note: PaceNote, in samples: [RoadSample]) -> GeoCoordinate? {
        guard let idx = nearestSampleIndex(atS: note.distanceApex, in: samples) else { return nil }
        let s = samples[idx]
        return GeoCoordinate(latitude: s.latitude, longitude: s.longitude, altitude: s.elevation)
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
