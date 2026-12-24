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

    // MARK: - Core Services (Reusing RallyKit Algorithms)
    public let audioOutput = IOSAudioOutput()
    public let sensorManager = IOSLocationAndMotionManager()
    public let routePlanner = RoutePlannerService()
    public let placeSearch = PlaceSearchService()

    private let scheduler: CoDriverScheduler
    private var routeMatcher = RouteMapMatcher()
    private var dryRunTask: Task<Void, Never>?
    private var offRouteSecondsCounter: Double = 0.0
    private var isRerouting: Bool = false

    // MARK: - Route Planning & Preview State
    public var preferSmallRoads: Bool = true
    public var avoidTolls: Bool = true
    public var destinationStop: RoutePlanStop?
    public var plannedCandidates: [PlannedRouteCandidate] = []
    public var selectedCandidateId: UUID?
    public var isPlanningRoute: Bool = false
    public var activePackage: EnrichedRoutePackage?
    public var lastErrorMessage: String?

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
    public var currentGPSAccuracyMeters: Double?
    public var isReducedGPSAccuracy: Bool = false
    public var trackingHealth: TrackingHealth = .nominal
    public var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState

    public var upcomingPaceNote: PaceNote?
    public var distanceToUpcomingNote: Double?
    public var nextPaceNotePreview: PaceNote?
    public var upcomingNavigationStep: NavigationStep?
    public var distanceToUpcomingNavStep: Double?
    public var activeSpokenBanner: SpokenAnnouncement?

    public let isUITestMode: Bool

    // MARK: - Computed Trip Metrics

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

    public var locationPermissionDenied: Bool {
        sensorManager.authorizationStatus == .denied || sensorManager.authorizationStatus == .restricted
    }

    public var totalRouteDistanceMeters: Double {
        activePackage?.totalLengthMeters ?? selectedCandidate?.distanceMeters ?? 0.0
    }

    public var remainingDistanceMeters: Double {
        max(0.0, totalRouteDistanceMeters - currentDistanceS)
    }

    public var remainingDurationSeconds: Double {
        let totalDist = totalRouteDistanceMeters
        guard totalDist > 1.0 else { return 0.0 }
        let ratio = min(1.0, max(0.0, remainingDistanceMeters / totalDist))
        if let cand = selectedCandidate, cand.durationSeconds > 1.0 {
            return cand.durationSeconds * ratio
        }
        // Fallback average 55 km/h (~15.3 m/s) for winding roads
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
            self.currentGPSAccuracyMeters = 4.0
            self.simulationSpeedMultiplier = 2.0
            self.placeSearch.updateRegion(around: turiniStart)
        }

        setupSensorCallbacks()
        observeThermalState()
        sensorManager.startPassiveTracking()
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
                detours: [],
                destination: destination,
                options: options
            )
            applyCandidates(results, destinationName: destination.label)
        } catch {
            if let appleCandidates = await planViaAppleMKDirectionsFallback(
                start: start,
                detours: [],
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
        plannedCandidates = []
        selectedCandidateId = nil
        activePackage = nil
        destinationStop = nil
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
        offRouteSecondsCounter = 0.0
        currentDistanceS = 0.0
        isSimulatedDrive = simulated
        navigationPhase = .navigating
        UIApplication.shared.isIdleTimerDisabled = true
        audioOutput.configureAudioSession()
        refreshUpcomingFeatures(atS: 0.0)

        Task {
            await scheduler.updateConfig(audioConfig)
            await scheduler.loadRoute(pkg, notationSystem: notationSystem)
        }

        if simulated {
            sensorManager.stop() // Stop active IMU/background updates while simulating
            startDryRunPlayback(package: pkg)
        } else {
            routeMatcher.reset()
            sensorManager.start()
        }
    }

    public func stopNavigation() {
        dryRunTask?.cancel()
        dryRunTask = nil
        sensorManager.stop() // Returns to passive foreground GPS tracking
        UIApplication.shared.isIdleTimerDisabled = false
        isSimulatedDrive = false
        activeSpokenBanner = nil
        offRouteSecondsCounter = 0.0
        currentDistanceS = 0.0
        currentSpeedMPS = 0.0
        upcomingPaceNote = nil
        distanceToUpcomingNote = nil
        nextPaceNotePreview = nil
        upcomingNavigationStep = nil
        distanceToUpcomingNavStep = nil
        plannedCandidates = []
        selectedCandidateId = nil
        activePackage = nil
        destinationStop = nil
        navigationPhase = .idle

        Task {
            await scheduler.reset()
        }
    }

    public func toggleMute() {
        isMuted.toggle()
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
        }
    }

    // MARK: - Dry-Run Simulation Loop

    private func startDryRunPlayback(package pkg: EnrichedRoutePackage) {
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
                self.currentCoordinate = frame.coordinate
                self.displayCoordinate = frame.coordinate
                self.currentHeadingDegrees = frame.headingDegrees
                self.currentSpeedMPS = frame.speedMPS
                self.currentDistanceS = frame.s
                self.trackingHealth = .nominal

                self.refreshUpcomingFeatures(atS: frame.s)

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
        sensorManager.onStateUpdate = { [weak self] fused, _ in
            guard let self else { return }
            // During active simulation, ignore real GPS fixes so they don't hijack the simulated car
            if self.navigationPhase == .navigating && self.isSimulatedDrive {
                return
            }

            self.currentCoordinate = fused.coordinate
            self.currentGPSAccuracyMeters = self.sensorManager.latestHorizontalAccuracyMeters
            self.isReducedGPSAccuracy = self.sensorManager.isReducedAccuracy
            self.trackingHealth = fused.health
            self.placeSearch.updateRegion(around: fused.coordinate)

            guard self.navigationPhase == .navigating, !self.isSimulatedDrive else {
                // Passive tracking keeps the Waze map, chevron, heading, and speedometer alive!
                self.displayCoordinate = fused.coordinate
                self.currentSpeedMPS = fused.speedMPS
                self.currentHeadingDegrees = fused.headingDegrees
                return
            }

            self.currentSpeedMPS = fused.speedMPS
            self.currentHeadingDegrees = fused.headingDegrees

            var matchedS: Double?
            if let pkg = self.activePackage,
               let m = self.routeMatcher.match(pose: fused, origin: pkg.origin, samples: pkg.samples) {
                if !m.isOffRoute {
                    self.offRouteSecondsCounter = 0.0
                    matchedS = m.matchedS
                    self.currentDistanceS = m.matchedS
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
                    if self.offRouteSecondsCounter >= 6.0,
                       !self.isRerouting,
                       let dest = self.destinationStop {
                        self.triggerAutomaticReroute(from: fused.coordinate, to: dest)
                    }
                }
            } else {
                self.displayCoordinate = fused.coordinate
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
                if let spoken = await self.scheduler.tick(pose: pose, globalWaypoints: []) {
                    self.activeSpokenBanner = spoken
                }
            }
        }
    }

    private func triggerAutomaticReroute(from currentCoord: GeoCoordinate, to destination: RoutePlanStop) {
        isRerouting = true
        offRouteSecondsCounter = 0.0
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
                }
            }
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

        // Realistic average speed ~48 km/h (13.3 m/s) for a tight mountain stage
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
