import CoreGeo
import CoreLocation
import Enrichment
import MapKit
import PaceNoteEngine
import SensorFusion
import SwiftUI
import Telemetry

/// Primary Waze-style Navigation & Rally Co-Driver view:
/// - Full-screen interactive map (follows user in idle, frames route in preview, 3D heading-up in navigation)
/// - Floating search bar ("Où allez-vous ?") + "Petites routes" toggle in idle
/// - Crosshair picker mode ("Choisir sur la carte")
/// - Clean route preview card with candidate pills + single-line "Y aller" / "Simuler" actions
/// - Live 3D guidance HUD with top next-call rally card, turn-by-turn GPS strip, circular speedometer & ETA bar.
struct WazeNavigationView: View {
    @Bindable var appState: RallyAppState

    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var isFollowingUser: Bool = true
    @State private var is3DMode: Bool = true
    @State private var mapCenterCoordinate: GeoCoordinate?
    @State private var mapCameraHeading: Double = 0.0
    @State private var recenterNonce: Int = 0
    @State private var hasPerformedInitialCenter: Bool = false
    @State private var cameraSmoother = CameraSmootherBox()
    @State private var showSaveSegmentAlert: Bool = false
    @State private var newSegmentName: String = ""
    @State private var savedRouteToast: Bool = false

    private var accentColor: Color { appState.hudConfig.accentTheme.color }
    private var cardBgColor: Color {
        appState.hudConfig.isPureOLEDMode ? .black : .black.opacity(appState.hudConfig.cardOpacity.value)
    }
    private var cardStrokeWidth: CGFloat { appState.hudConfig.isPureOLEDMode ? 1.4 : 1.0 }

    private var activeCarCoordinate: GeoCoordinate? {
        appState.displayCoordinate ?? appState.currentCoordinate
    }

    private var isHeadingUpLocked: Bool {
        (appState.navigationPhase == .navigating || appState.navigationPhase == .freeRide || appState.navigationPhase == .idle)
            && isFollowingUser
            && is3DMode
    }

    private var arrowRotationDegrees: Double {
        isHeadingUpLocked ? 0.0 : (appState.currentHeadingDegrees - mapCameraHeading)
    }

    private var shouldShowRecenterButton: Bool {
        !isFollowingUser || ((appState.navigationPhase == .navigating || appState.navigationPhase == .freeRide) && !is3DMode)
    }

    var body: some View {
        ZStack {
            NavigationMapLayer(
                appState: appState,
                cameraPosition: $cameraPosition,
                isHeadingUpLocked: isHeadingUpLocked,
                arrowRotationDegrees: arrowRotationDegrees,
                onPickerCenterChange: { center in
                    mapCenterCoordinate = center
                },
                onCameraHeadingChange: { heading in
                    if abs(heading - mapCameraHeading) >= 1.5 {
                        mapCameraHeading = heading
                    }
                },
                onUserDetach: {
                    detachFromUserGesture()
                }
            )
            .ignoresSafeArea()

            // Crosshair overlay in map destination picker mode
            if appState.navigationPhase == .pickingOnMap {
                mapPickerCrosshair
            }

            // Phase-specific floating overlays (adapts cleanly to Landscape Cockpit in driving / Free Ride)
            GeometryReader { geo in
                let isLandscape = geo.size.width > geo.size.height

                Group {
                    if isLandscape && (appState.navigationPhase == .navigating || appState.navigationPhase == .freeRide) {
                        landscapeCockpitOverlay(
                            width: geo.size.width,
                            isFreeRide: appState.navigationPhase == .freeRide
                        )
                    } else {
                        VStack(spacing: 8) {
                            switch appState.navigationPhase {
                            case .idle:
                                idleTopStrip
                                errorAndPermissionBanners
                                Spacer(minLength: 4)
                                idleBottomSection
                            case .pickingOnMap:
                                pickerTopStrip
                                Spacer(minLength: 4)
                                pickerBottomCard
                            case .previewingRoute:
                                previewTopStrip
                                errorAndPermissionBanners
                                Spacer(minLength: 4)
                                previewBottomCard
                            case .navigating:
                                navigatingTopGuidanceStack
                                errorAndPermissionBanners
                                Spacer(minLength: 4)
                                navigatingFloatingControls
                                navigatingBottomTripBar
                            case .freeRide:
                                freeRideTopGuidanceStack
                                errorAndPermissionBanners
                                Spacer(minLength: 4)
                                navigatingFloatingControls
                                freeRideBottomBar
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 10)
            }
        }
        .onAppear {
            if !hasPerformedInitialCenter, activeCarCoordinate != nil {
                hasPerformedInitialCenter = true
                lockCameraToVehicle(forceImmediate: true)
            } else if !hasPerformedInitialCenter {
                let france = CLLocationCoordinate2D(latitude: 43.9775, longitude: 7.3917)
                cameraPosition = .region(MKCoordinateRegion(
                    center: france,
                    latitudinalMeters: 18_000,
                    longitudinalMeters: 18_000
                ))
            }
        }
        .task(id: isHeadingUpLocked) {
            guard isHeadingUpLocked else { return }
            while !Task.isCancelled && isHeadingUpLocked {
                tickSmoothedCamera()
                try? await Task.sleep(nanoseconds: 66_000_000) // ~15 Hz with linear MapKit interpolation -> silky 60/120 fps
            }
        }
        .onChange(of: appState.displayCoordinate) { _, newCoord in
            guard newCoord != nil else { return }
            if !hasPerformedInitialCenter && appState.navigationPhase == .idle {
                hasPerformedInitialCenter = true
                lockCameraToVehicle(forceImmediate: true)
            }
        }
        .onChange(of: appState.navigationPhase) { _, phase in
            switch phase {
            case .idle:
                recenterNonce &+= 1
                isFollowingUser = true
                is3DMode = true
                lockCameraToVehicle(forceImmediate: true)
            case .pickingOnMap:
                isFollowingUser = false
                if mapCenterCoordinate == nil {
                    mapCenterCoordinate = activeCarCoordinate
                }
            case .previewingRoute:
                isFollowingUser = false
                fitRoutePreview(animated: false)
            case .navigating, .freeRide:
                recenterNonce &+= 1
                isFollowingUser = true
                is3DMode = true
                lockCameraToVehicle(forceImmediate: true)
            }
        }
        .onChange(of: appState.selectedCandidateId) { _, _ in
            if appState.navigationPhase == .previewingRoute {
                fitRoutePreview(animated: false)
            }
        }
        .onChange(of: appState.activePackage?.id) { _, _ in
            if appState.navigationPhase == .previewingRoute {
                fitRoutePreview(animated: false)
            }
        }
        .alert("Nommer le segment chrono", isPresented: $showSaveSegmentAlert) {
            TextField("Ex: Montée Turini Sud", text: $newSegmentName)
            Button("Enregistrer") {
                let finalName = newSegmentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Nouveau segment"
                    : newSegmentName.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = appState.finishRecordingSegment(name: finalName)
                newSegmentName = ""
                appState.selectedTab = .chrono
            }
            Button("Annuler", role: .cancel) {}
        }
    }

    // MARK: - Full-Screen Interactive Map (Isolated Subview)
    // Moved to `NavigationMapLayer` below so high-frequency HUD telemetry writes never invalidate the Map body.

    private func detachFromUserGesture() {
        if isFollowingUser && appState.navigationPhase != .previewingRoute && appState.navigationPhase != .pickingOnMap {
            isFollowingUser = false
        }
    }

    // MARK: - Camera Framing Helpers

    /// Waze-style 3D heading-up magnet lock for BOTH Idle free-driving and Active navigation.
    /// Uses a 15 Hz critically-damped smoother paired with linear MapKit animation for 60/120 fps fluidity.
    private func lockCameraToVehicle(forceImmediate: Bool = false) {
        guard let car = activeCarCoordinate else { return }
        if forceImmediate {
            cameraSmoother.smoothedCarCoordinate = car
            cameraSmoother.smoothedHeadingDegrees = appState.currentHeadingDegrees
        }
        let targetCoord = cameraSmoother.smoothedCarCoordinate ?? car
        let targetHeading = forceImmediate ? appState.currentHeadingDegrees : cameraSmoother.smoothedHeadingDegrees
        applyCamera(at: targetCoord, heading: targetHeading, forced: forceImmediate)
    }

    private func tickSmoothedCamera() {
        guard let car = activeCarCoordinate else { return }
        if let prevCoord = cameraSmoother.smoothedCarCoordinate {
            let alpha = appState.isSimulatedDrive ? 0.42 : 0.34
            let nextCoord = GeoCoordinate(
                latitude: prevCoord.latitude + (car.latitude - prevCoord.latitude) * alpha,
                longitude: prevCoord.longitude + (car.longitude - prevCoord.longitude) * alpha,
                altitude: car.altitude
            )
            let nextHeading = Self.shortestAngleLerp(cameraSmoother.smoothedHeadingDegrees, appState.currentHeadingDegrees, alpha: alpha)
            cameraSmoother.smoothedCarCoordinate = nextCoord
            cameraSmoother.smoothedHeadingDegrees = nextHeading

            // Deadband to avoid redundant MapKit camera updates on sub-pixel / stationary jitter
            let isStationary = appState.currentSpeedMPS < 0.5
            let minDist = isStationary ? 1.5 : 0.35
            let minDeg = isStationary ? 2.0 : 0.45
            if let lastC = cameraSmoother.lastAppliedCamCoord {
                let dMeters = GeoMath.haversineDistance(from: lastC, to: nextCoord)
                let dDeg = Self.absAngleDiff(cameraSmoother.lastAppliedCamHeading, nextHeading)
                if dMeters <= minDist && dDeg <= minDeg {
                    return
                }
            }
            applyCamera(at: nextCoord, heading: nextHeading, forced: false)
        } else {
            lockCameraToVehicle(forceImmediate: true)
        }
    }

    private func applyCamera(at car: GeoCoordinate, heading: Double, forced: Bool) {
        let speedKmh = appState.currentSpeedMPS * 3.6
        let isNav = (appState.navigationPhase == .navigating || appState.navigationPhase == .freeRide)
        let lookaheadMeters = isNav
            ? min(90.0, max(28.0, 28.0 + speedKmh * 0.55))
            : min(65.0, max(20.0, 20.0 + speedKmh * 0.45))
        let headingRad = heading * .pi / 180.0
        let proj = LocalENUProjection(origin: car)
        let lookaheadGeo = proj.toGeodetic(ENUCoordinate(
            east: sin(headingRad) * lookaheadMeters,
            north: cos(headingRad) * lookaheadMeters,
            up: 0.0
        ))
        let baseDistance = min(560.0, max(260.0, 260.0 + speedKmh * 2.8))
        let epsilon = forced ? ((recenterNonce % 2 == 0) ? 0.0 : 0.05) : 0.0
        let pitch: Double = isNav ? 56.0 : 48.0

        cameraSmoother.lastAppliedCamCoord = car
        cameraSmoother.lastAppliedCamHeading = heading

        let nextCamera = MapCameraPosition.camera(MapCamera(
            centerCoordinate: CLLocationCoordinate2D(latitude: lookaheadGeo.latitude, longitude: lookaheadGeo.longitude),
            distance: baseDistance + epsilon,
            heading: heading,
            pitch: pitch
        ))
        if forced {
            cameraPosition = nextCamera
        } else {
            withAnimation(.linear(duration: 0.09)) {
                cameraPosition = nextCamera
            }
        }
    }

    private static func shortestAngleLerp(_ a: Double, _ b: Double, alpha: Double) -> Double {
        var delta = (b - a).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 { delta -= 360.0 }
        if delta < -180.0 { delta += 360.0 }
        var out = (a + delta * alpha).truncatingRemainder(dividingBy: 360.0)
        if out < 0.0 { out += 360.0 }
        return out
    }

    private static func absAngleDiff(_ a: Double, _ b: Double) -> Double {
        var delta = (b - a).truncatingRemainder(dividingBy: 360.0)
        if delta > 180.0 { delta -= 360.0 }
        if delta < -180.0 { delta += 360.0 }
        return abs(delta)
    }

    private func fitRoutePreview(animated: Bool) {
        let coords: [GeoCoordinate]
        if let samples = appState.activePackage?.samples, samples.count >= 2 {
            coords = samples.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
        } else if let pts = appState.selectedCandidate?.points, pts.count >= 2 {
            coords = pts.map(\.coordinate)
        } else {
            return
        }
        guard let region = boundingRegion(for: coords, paddingFactor: 1.95, southShiftRatio: 0.06) else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.35)) {
                cameraPosition = .region(region)
            }
        } else {
            cameraPosition = .region(region)
        }
    }

    private func update2DOverviewCamera() {
        // 2D North-Up overview of remaining route (explicit pitch: 0 & heading: 0 resets 3D tilt cleanly)
        if let samples = appState.activePackage?.samples, !samples.isEmpty {
            let remaining = samples.filter { $0.s >= max(0.0, appState.currentDistanceS - 50.0) }
            let coords = (remaining.count >= 2 ? remaining : samples).map {
                GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude)
            }
            if let region = boundingRegion(for: coords, paddingFactor: 1.95, southShiftRatio: -0.08) {
                let latMeters = region.span.latitudeDelta * 111_000.0
                let lonMeters = region.span.longitudeDelta * 111_000.0 * cos(region.center.latitude * .pi / 180.0)
                let camDistance = max(1800.0, max(latMeters * 2.25, lonMeters * 2.9))
                cameraPosition = .camera(MapCamera(
                    centerCoordinate: region.center,
                    distance: camDistance,
                    heading: 0.0,
                    pitch: 0.0
                ))
            }
        } else {
            lockCameraToVehicle()
        }
    }

    private func boundingRegion(
        for coords: [GeoCoordinate],
        paddingFactor: Double,
        southShiftRatio: Double
    ) -> MKCoordinateRegion? {
        guard let first = coords.first else { return nil }
        var minLat = first.latitude
        var maxLat = first.latitude
        var minLon = first.longitude
        var maxLon = first.longitude
        for c in coords {
            minLat = min(minLat, c.latitude)
            maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude)
            maxLon = max(maxLon, c.longitude)
        }
        let latSpan = max(0.008, (maxLat - minLat) * paddingFactor)
        let lonSpan = max(0.008, (maxLon - minLon) * paddingFactor)
        let centerLat = (minLat + maxLat) * 0.5 - latSpan * southShiftRatio
        let centerLon = (minLon + maxLon) * 0.5
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: centerLat, longitude: centerLon),
            span: MKCoordinateSpan(latitudeDelta: latSpan, longitudeDelta: lonSpan)
        )
    }

    // MARK: - Phase 1: Idle Waze Map Overlays

    private var idleTopStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                gpsStatusBadge
                Spacer()
                mapTemplateCircleButton(identifier: "mapTemplateButton")
                trafficToggleCircleButton(identifier: "trafficToggleButton")
                muteCircleButton(identifier: "audioToggleButton")
                settingsCircleButton
            }
            weatherAndCompassSubRow
            weatherGripAdvisorBanner
            if appState.isRecordingFreeSession {
                HStack(spacing: 8) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text("REC Session • \(Int(appState.activeSessionElapsedSeconds))s")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Arrêter") {
                        appState.stopFreeSession()
                        appState.selectedTab = .sessions
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.red, in: Capsule())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(cardBgColor, in: Capsule())
                .overlay(Capsule().stroke(.red, lineWidth: 1.4))
            }
            if appState.isRecordingNewSegment {
                recordingSegmentPill
            } else if appState.hudConfig.showChronoStrip {
                chronoLiveStripIfNeeded
            }
        }
    }

    private var idleBottomSection: some View {
        VStack(spacing: 10) {
            // Speed Cluster (Speedometer + French Speed Sign + optional G-meter) & Floating Right Actions
            HStack(alignment: .bottom) {
                speedClusterView
                Spacer()
                VStack(alignment: .trailing, spacing: 8) {
                    if !isFollowingUser {
                        recenterCapsuleButton
                    }
                    windshieldHUDCircleButton(identifier: "idleWindshieldHUDButton")
                    quickReportCircleButton
                }
            }

            // Clean Waze-style bottom search card
            VStack(spacing: 10) {
                Button {
                    appState.showDestinationSearchSheet = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .font(.headline.bold())
                            .foregroundStyle(.cyan)
                        Text("Où allez-vous ?")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.subheadline.bold())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                }
                .accessibilityIdentifier("whereToButton")

                HStack(spacing: 8) {
                    Button {
                        appState.preferSmallRoads.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "road.lanes.curved.right")
                                .font(.caption.bold())
                            Text("Petites routes")
                                .font(.caption.bold())
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            appState.preferSmallRoads ? Color.cyan.opacity(0.24) : Color.white.opacity(0.08),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().stroke(appState.preferSmallRoads ? Color.cyan : Color.white.opacity(0.18), lineWidth: 1.2)
                        )
                        .foregroundStyle(appState.preferSmallRoads ? Color.cyan : Color.secondary)
                    }
                    .accessibilityIdentifier("smallRoadsPill")

                    Spacer(minLength: 4)

                    Button {
                        appState.startFreeRide()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.caption.bold())
                            Text("Free Ride")
                                .font(.caption.weight(.black))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.green.opacity(0.24), in: Capsule())
                        .overlay(Capsule().stroke(Color.green, lineWidth: 1.4))
                        .foregroundStyle(Color.green)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("startFreeRideButton")
                }
            }
            .padding(12)
            .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.16), lineWidth: 1))
            .shadow(color: .black.opacity(0.55), radius: 12)
        }
    }

    // MARK: - Phase 2: Map Crosshair Destination Picker

    private var mapPickerCrosshair: some View {
        VStack(spacing: 0) {
            Image(systemName: "mappin.circle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.white, .red)
                .shadow(color: .black.opacity(0.65), radius: 6)
            Circle()
                .fill(.black.opacity(0.45))
                .frame(width: 8, height: 4)
        }
        .offset(y: -18)
        .allowsHitTesting(false)
    }

    private var pickerTopStrip: some View {
        HStack {
            Image(systemName: "hand.draw.fill")
                .foregroundStyle(.cyan)
            Text("Déplacez la carte pour placer la destination")
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.black.opacity(0.88), in: Capsule())
        .overlay(Capsule().stroke(.cyan.opacity(0.6), lineWidth: 1))
    }

    private var pickerBottomCard: some View {
        HStack(spacing: 10) {
            Button {
                appState.navigationPhase = .idle
            } label: {
                Text("Annuler")
                    .font(.subheadline.bold())
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
            .tint(.gray)
            .accessibilityIdentifier("cancelPickOnMapButton")

            Button {
                let target = mapCenterCoordinate ?? activeCarCoordinate ?? GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
                let stop = RoutePlanStop(
                    label: String(format: "Point carte (%.4f, %.4f)", target.latitude, target.longitude),
                    coordinate: target
                )
                Task { await appState.planRoute(to: stop) }
            } label: {
                Label("Valider ce point", systemImage: "checkmark.circle.fill")
                    .font(.headline.bold())
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .accessibilityIdentifier("confirmPickOnMapButton")
        }
        .padding(12)
        .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.16), lineWidth: 1))
    }

    // MARK: - Phase 3: Route Preview Overlays

    private var previewTopStrip: some View {
        HStack(spacing: 8) {
            Button {
                appState.cancelRoutePreview()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.callout.bold())
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.86), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 1))
            }
            .accessibilityIdentifier("closePreviewButton")

            HStack(spacing: 6) {
                Image(systemName: "flag.checkered")
                    .font(.caption.bold())
                    .foregroundStyle(.red)
                Text(appState.destinationStop?.label ?? "Itinéraire")
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.black.opacity(0.86), in: Capsule())

            Spacer(minLength: 4)

            Button {
                appState.preferSmallRoads.toggle()
                Task { await appState.recalculateCurrentRouteIfPreviewing() }
            } label: {
                Label("Petites routes", systemImage: "road.lanes.curved.right")
                    .font(.caption2.bold())
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.86), in: Capsule())
                    .overlay(
                        Capsule()
                            .fill(appState.preferSmallRoads ? Color.cyan.opacity(0.20) : Color.clear)
                    )
                    .overlay(
                        Capsule().stroke(appState.preferSmallRoads ? Color.cyan : Color.white.opacity(0.24), lineWidth: 1.2)
                    )
                    .foregroundStyle(appState.preferSmallRoads ? .cyan : .white)
            }
            .accessibilityIdentifier("previewSmallRoadsButton")
        }
    }

    private var previewBottomCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if appState.isPlanningRoute {
                HStack(spacing: 10) {
                    ProgressView().tint(.cyan)
                    Text("Calcul du meilleur itinéraire...")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.vertical, 8)
            } else {
                // Candidate pills if multiple options returned
                if appState.plannedCandidates.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(appState.plannedCandidates) { cand in
                                let selected = cand.id == appState.selectedCandidate?.id
                                Button {
                                    appState.selectCandidate(id: cand.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cand.label)
                                            .font(.caption.bold())
                                            .lineLimit(1)
                                            .foregroundStyle(selected ? .black : .white)
                                        Text("\(formatDuration(cand.durationSeconds)) • \(formatDistance(cand.distanceMeters)) • \(Int(cand.sinuosityDegPerKm))°/km")
                                            .font(.system(size: 10, weight: .semibold))
                                            .lineLimit(1)
                                            .foregroundStyle(selected ? .black.opacity(0.8) : .secondary)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 7)
                                    .background(selected ? Color.cyan : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                                }
                            }
                        }
                    }
                }

                // Removable intermediate detour chips (if any)
                if !appState.detourStops.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(appState.detourStops) { detour in
                                HStack(spacing: 4) {
                                    Text("Via \(detour.label)")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.orange)
                                        .lineLimit(1)
                                    Button {
                                        Task { await appState.removeDetour(id: detour.id) }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange.opacity(0.85))
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(.orange.opacity(0.16), in: Capsule())
                                .overlay(Capsule().stroke(.orange.opacity(0.5), lineWidth: 1))
                            }
                        }
                    }
                }

                // Compact utility chips: + Étape & Notes (Roadbook)
                HStack(spacing: 8) {
                    Button {
                        appState.isPickingDetourStop = true
                        appState.showDestinationSearchSheet = true
                    } label: {
                        Label("Étape", systemImage: "plus.circle.fill")
                            .font(.caption2.bold())
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.orange.opacity(0.16), in: Capsule())
                            .overlay(Capsule().stroke(.orange.opacity(0.55), lineWidth: 1))
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("addDetourButton")

                    Button {
                        appState.showRoadbookSheet = true
                    } label: {
                        Label("Notes", systemImage: "list.bullet.rectangle")
                            .font(.caption2.bold())
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(accentColor.opacity(0.16), in: Capsule())
                            .overlay(Capsule().stroke(accentColor.opacity(0.55), lineWidth: 1))
                            .foregroundStyle(accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.activePackage == nil)
                    .accessibilityIdentifier("roadbookButton")

                    Button {
                        if appState.saveCurrentPreviewRoute() != nil {
                            savedRouteToast = true
                            Task {
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                savedRouteToast = false
                            }
                        }
                    } label: {
                        Label(savedRouteToast ? "Enregistré" : "Enregistrer", systemImage: savedRouteToast ? "checkmark.circle.fill" : "bookmark.fill")
                            .font(.caption2.bold())
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background((savedRouteToast ? Color.green : Color.purple).opacity(0.18), in: Capsule())
                            .overlay(Capsule().stroke((savedRouteToast ? Color.green : Color.purple).opacity(0.55), lineWidth: 1))
                            .foregroundStyle(savedRouteToast ? .green : .purple)
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.activePackage == nil)
                    .accessibilityIdentifier("saveRouteFromPreviewButton")

                    Spacer()
                }

                // Selected Route Summary Metrics
                if let cand = appState.selectedCandidate {
                    let cornerCount = appState.activePackage?.paceNotes.count ?? 0
                    HStack(alignment: .center, spacing: 6) {
                        Text(formatDuration(cand.durationSeconds))
                            .font(.title3.weight(.black))
                            .foregroundStyle(.green)
                            .lineLimit(1)
                            .fixedSize()
                        Text(formatDistance(cand.distanceMeters))
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .fixedSize()
                        Text("• \(cornerCount) vir.")
                            .font(.caption.bold())
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                            .fixedSize()
                        Spacer(minLength: 2)
                        if appState.trafficStatus != .unknown {
                            trafficStatusPill
                                .fixedSize()
                        }
                        Text("\(Int(cand.sinuosityDegPerKm))°/km")
                            .font(.caption2.bold().monospacedDigit())
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.yellow.opacity(0.16), in: Capsule())
                    }
                }

                // Single-line Actions: "Y aller" (Live GPS) & "Simuler" (Dry-Run)
                HStack(spacing: 10) {
                    Button {
                        appState.startNavigation(simulated: false)
                    } label: {
                        Label("Y aller", systemImage: "location.north.fill")
                            .font(.headline.bold())
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(appState.activePackage == nil)
                    .accessibilityIdentifier("startLiveNavButton")

                    Button {
                        appState.startNavigation(simulated: true)
                    } label: {
                        Label("Simuler", systemImage: "play.fill")
                            .font(.headline.bold())
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.bordered)
                    .tint(.cyan)
                    .disabled(appState.activePackage == nil)
                    .accessibilityIdentifier("startSimNavButton")
                }
            }
        }
        .padding(14)
        .background(.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 12)
    }

    // MARK: - Phase 4: Active 3D Navigation & Co-Driver Calls

    private var navigatingTopGuidanceStack: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Mini top strip: Mode/GPS pill + Traffic status + Controls
            HStack(spacing: 6) {
                if appState.isSimulatedDrive {
                    Button {
                        appState.toggleSimulationSpeed()
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(.yellow).frame(width: 7, height: 7)
                            Text("SIM \(Int(appState.simulationSpeedMultiplier))x")
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.yellow)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(cardBgColor, in: Capsule())
                        .overlay(Capsule().stroke(.yellow.opacity(0.5), lineWidth: 1))
                    }
                } else {
                    gpsStatusBadge
                }

                if appState.trafficStatus != .unknown {
                    trafficStatusPill
                        .fixedSize()
                }

                Spacer(minLength: 2)
                mapTemplateCircleButton(identifier: "navMapTemplateButton")
                trafficToggleCircleButton(identifier: "navTrafficToggleButton")
                muteCircleButton(identifier: "navAudioToggleButton")
                settingsCircleButton
            }

            // Dedicated slim Weather + Compass micro-row (never crowds the 390 pt top bar)
            weatherAndCompassSubRow
            weatherGripAdvisorBanner

            // Recording segment or live Chrono strip
            if appState.isRecordingNewSegment {
                recordingSegmentPill
            } else if appState.hudConfig.showChronoStrip {
                chronoLiveStripIfNeeded
            }

            // Primary Rally Next-Call Card (tap to open live Quick-Tune Timing / Pace / Notation)
            if let note = appState.upcomingPaceNote {
                topPaceNoteCard(note, distanceOverride: nil)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        appState.showCoDriverQuickTuneSheet = true
                    }
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(accentColor)
                    Text("Route droite — écoute du copilote")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(12)
                .background(cardBgColor, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.2), lineWidth: cardStrokeWidth))
            }

            // WRC 3-Corner Visual Horizon Strip ("Séquence Virages")
            if appState.hudConfig.showCornerSequenceStrip && !appState.upcomingPaceNotesSequence.isEmpty {
                wrcCornerSequenceStrip(notes: appState.upcomingPaceNotesSequence, referenceS: appState.currentDistanceS)
            }

            // Transient IMU vertical shock bump alert banner
            if let bump = appState.latestDetectedBumpBanner {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption.bold())
                        .foregroundStyle(.yellow)
                    Text(bump)
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(cardBgColor, in: Capsule())
                .overlay(Capsule().stroke(.yellow.opacity(0.75), lineWidth: 1.2))
            }

            // Custom Waypoint Call live banner (purple accent)
            if let spoken = appState.activeSpokenBanner, spoken.isCustomWaypointCall {
                HStack(spacing: 8) {
                    Image(systemName: "megaphone.fill")
                        .foregroundStyle(.purple)
                    Text(spoken.text)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(cardBgColor, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(.purple, lineWidth: 1.5))
            }

            // Interactive Waze-style Community Alert Banner (Police / Danger / Bump with voting)
            if let comm = appState.upcomingCommunityAlert {
                upcomingCommunityAlertBanner(alert: comm.alert, distanceMeters: comm.distanceMeters)
            }

            // Fixed Radar / Speed Camera Alert Banner
            if appState.hudConfig.showRadarAlerts, let radar = appState.upcomingSpeedCamera {
                upcomingRadarBanner(camera: radar.camera, distanceMeters: radar.distanceMeters)
            }

            // Turn-by-turn GPS instruction strip
            if appState.hudConfig.showTurnByTurnStrip, let navStep = appState.upcomingNavigationStep {
                turnByTurnGPSStrip(navStep)
            }

            // Fallback single-line next corner preview ("ENSUITE") only when 3-Corner WRC strip is hidden
            if appState.hudConfig.showEnsuiteStrip,
               !(appState.hudConfig.showCornerSequenceStrip && !appState.upcomingPaceNotesSequence.isEmpty),
               !(appState.hudConfig.showRadarAlerts && appState.upcomingSpeedCamera != nil),
               let nextNote = appState.nextPaceNotePreview {
                ensuiteNextCornerStrip(nextNote)
            }
        }
    }

    // MARK: - Phase 5: Mode 1 Free Ride Overlays (No Destination Main-Road Rally Calls)

    private var freeRideTopGuidanceStack: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if appState.isSimulatedDrive {
                    Button {
                        appState.toggleSimulationSpeed()
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(.yellow).frame(width: 7, height: 7)
                            Text("SIM \(Int(appState.simulationSpeedMultiplier))x")
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.yellow)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(cardBgColor, in: Capsule())
                        .overlay(Capsule().stroke(.yellow.opacity(0.5), lineWidth: 1))
                    }
                } else {
                    gpsStatusBadge
                }

                HStack(spacing: 4) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text("FREE RIDE")
                        .font(.caption2.weight(.black))
                        .foregroundStyle(.green)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(cardBgColor, in: Capsule())
                .overlay(Capsule().stroke(.green.opacity(0.6), lineWidth: 1.2))
                .accessibilityIdentifier("freeRideBadge")

                Spacer(minLength: 2)
                mapTemplateCircleButton(identifier: "frMapTemplateButton")
                trafficToggleCircleButton(identifier: "frTrafficToggleButton")
                muteCircleButton(identifier: "frAudioToggleButton")
                settingsCircleButton
            }

            weatherAndCompassSubRow
            weatherGripAdvisorBanner

            if let note = appState.upcomingPaceNote {
                topPaceNoteCard(note, distanceOverride: max(0.0, note.distanceStart))
            } else {
                HStack(spacing: 10) {
                    Image(systemName: appState.isFreeRideOffRoadPaused ? "parkingsign.circle.fill" : "waveform.path.ecg")
                        .foregroundStyle(appState.isFreeRideOffRoadPaused ? .orange : .green)
                    Text(
                        appState.isFreeRideOffRoadPaused
                            ? "Free Ride en pause (parking / hors route)"
                            : (appState.upcomingFreeRideRoundaboutMeters.map { "Rond-point dans \(Int($0.rounded())) m" } ?? "Route principale — Free Ride actif")
                    )
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    Spacer()
                }
                .padding(12)
                .background(cardBgColor, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.green.opacity(0.45), lineWidth: cardStrokeWidth))
            }

            if appState.hudConfig.showCornerSequenceStrip && !appState.upcomingPaceNotesSequence.isEmpty {
                wrcCornerSequenceStrip(notes: appState.upcomingPaceNotesSequence, referenceS: 0.0)
            }

            if let comm = appState.upcomingCommunityAlert {
                upcomingCommunityAlertBanner(alert: comm.alert, distanceMeters: comm.distanceMeters)
            }
            if appState.hudConfig.showRadarAlerts, let radar = appState.upcomingSpeedCamera {
                upcomingRadarBanner(camera: radar.camera, distanceMeters: radar.distanceMeters)
            }
            if appState.isFreeRideAmbiguousFork {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.caption.bold())
                        .foregroundStyle(.yellow)
                    Text("Bifurcation devant — suivi de l'axe principal")
                        .font(.caption2.bold())
                        .foregroundStyle(.yellow)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(cardBgColor, in: Capsule())
                .overlay(Capsule().stroke(.yellow.opacity(0.5), lineWidth: 1))
            }
        }
    }

    private var freeRideBottomBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(appState.freeRideRoadLabel)
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text(appState.freeRideHorizonMeters > 0 ? "Horizon \(Int(appState.freeRideHorizonMeters.rounded())) m" : "Acquisition carte...")
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(.green)
                        .lineLimit(1)
                    if appState.freeRidePaceNotes.count > 0 {
                        Text("• \(appState.freeRidePaceNotes.count) vir.")
                            .font(.caption2.bold())
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            if !appState.isSimulatedDrive {
                Button {
                    appState.switchLiveFreeRideToSimulation()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.caption2.bold())
                        Text("Simuler")
                            .font(.caption.bold())
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
                .accessibilityIdentifier("simulateFreeRideButton")
            }

            Button {
                appState.stopFreeRide()
            } label: {
                Label("Arrêter", systemImage: "stop.fill")
                    .font(.subheadline.bold())
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .accessibilityIdentifier("stopFreeRideButton")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBgColor, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.green.opacity(0.45), lineWidth: cardStrokeWidth))
        .shadow(color: .black.opacity(0.6), radius: 10)
    }

    private var navigatingFloatingControls: some View {
        HStack(alignment: .bottom) {
            speedClusterView
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                if shouldShowRecenterButton {
                    recenterCapsuleButton
                }
                windshieldHUDCircleButton(identifier: "windshieldHUDButton")
                quickReportCircleButton
                Button {
                    is3DMode.toggle()
                    if is3DMode {
                        recenterNonce &+= 1
                        isFollowingUser = true
                        lockCameraToVehicle(forceImmediate: true)
                    } else {
                        update2DOverviewCamera()
                    }
                } label: {
                    Text(is3DMode ? "2D" : "3D")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(cardBgColor, in: Circle())
                        .overlay(Circle().stroke(accentColor.opacity(0.55), lineWidth: 1.4))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("toggle2D3DButton")
                .accessibilityLabel(is3DMode ? "Vue 2D" : "Vue 3D")
            }
        }
    }

    private var navigatingBottomTripBar: some View {
        VStack(spacing: 8) {
            // Compact Speed Telemetry Strip (Moy / Max / Alt / Pente — hides Alt/Pente if route lacks DEM)
            if appState.hudConfig.showTelemetryStrip {
                HStack(spacing: 12) {
                    telemetryStat(icon: "speedometer", label: "Moy", value: "\(appState.tripAverageSpeedKmh) km/h", tint: accentColor)
                    telemetryStat(icon: "flame.fill", label: "Max", value: "\(appState.tripMaxSpeedKmh) km/h", tint: .orange)
                    if let alt = appState.currentAltitudeMeters, alt != 0 {
                        telemetryStat(icon: "mountain.2.fill", label: "Alt", value: "\(alt) m", tint: .white)
                    }
                    if appState.hasElevationData, let slope = appState.currentSlopePercent {
                        let sign = slope > 0 ? "+" : ""
                        telemetryStat(icon: "arrow.up.right", label: "Pente", value: "\(sign)\(slope)%", tint: abs(slope) >= 7 ? .yellow : .secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 2)
            }

            if appState.hudConfig.showProgressBar {
                ProgressView(value: appState.tripProgressRatio)
                    .tint(accentColor)
                    .scaleEffect(x: 1, y: 0.75, anchor: .center)
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(formatDuration(appState.remainingDurationSeconds))
                            .font(.title3.weight(.black))
                            .foregroundStyle(.green)
                            .lineLimit(1)
                        Text(formatDistance(appState.remainingDistanceMeters))
                            .font(.subheadline.bold().monospacedDigit())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    if let eta = appState.estimatedArrivalDate {
                        Text("Arrivée \(formatTime(eta))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    appState.stopNavigation()
                } label: {
                    Label("Arrêter", systemImage: "stop.fill")
                        .font(.subheadline.bold())
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .accessibilityIdentifier("stopNavButton")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cardBgColor, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.18), lineWidth: cardStrokeWidth))
        .shadow(color: .black.opacity(0.6), radius: 10)
    }

    // MARK: - Shared HUD Components

    private var speedClusterView: some View {
        let kmh = appState.currentSpeedKmh
        let overLimit = appState.isOverSpeedLimit
        let sz = appState.hudConfig.speedometerSize
        return VStack(alignment: .leading, spacing: 6) {
            if (appState.hudConfig.showHeartRateWidget && appState.currentBPM != nil)
                || (appState.hudConfig.showOBDWidget && appState.currentOBDRPM != nil) {
                HStack(spacing: 6) {
                    if appState.hudConfig.showHeartRateWidget, let bpm = appState.currentBPM {
                        heartRateHUDWidget(bpm: bpm)
                    }
                    if appState.hudConfig.showOBDWidget, let rpm = appState.currentOBDRPM {
                        obdRPMHUDWidget(rpm: rpm)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                VStack(spacing: -2) {
                    Text("\(kmh)")
                        .font(.system(size: sz.fontSize, weight: .black, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(overLimit ? .red : .white)
                    Text("km/h")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(overLimit ? .red.opacity(0.9) : .secondary)
                }
                .frame(width: sz.diameter, height: sz.diameter)
                .background(cardBgColor, in: Circle())
                .overlay(
                    Circle().stroke(
                        overLimit ? Color.red : (appState.isNavigating ? accentColor : Color.white.opacity(0.28)),
                        lineWidth: overLimit ? 3 : 2
                    )
                )
                .shadow(color: overLimit ? .red.opacity(0.65) : .black.opacity(0.55), radius: overLimit ? 10 : 6)

                if appState.hudConfig.showSpeedLimitSign, let limit = appState.currentSpeedLimitKmh {
                    speedLimitSign(limit: limit, size: 46)
                        .shadow(color: .black.opacity(0.55), radius: 6)
                }

                if appState.hudConfig.showGForceWidget {
                    gForceWidget
                }
            }
        }
    }

    private func heartRateHUDWidget(bpm: Int) -> some View {
        let zone = appState.currentHeartRateZone
        let zoneColor = zone?.color ?? .red
        return Button {
            appState.showSensorsSheet = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(zoneColor)
                Text("\(bpm)")
                    .font(.system(size: 14, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                Text("BPM")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                if appState.hudConfig.showHeartRateZoneBar, let zone {
                    Text(zone.shortCode)
                        .font(.system(size: 9, weight: .black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(zoneColor, in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(cardBgColor, in: Capsule())
            .overlay(Capsule().stroke(zoneColor.opacity(0.65), lineWidth: 1.3))
            .shadow(color: .black.opacity(0.5), radius: 4)
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("heartRateHUDWidget")
    }

    private func obdRPMHUDWidget(rpm: Int) -> some View {
        let ratio = min(1.0, max(0.0, Double(rpm) / 7200.0))
        let shiftColor: Color = rpm >= 6100 ? .red : (rpm >= 4800 ? .orange : .green)
        return Button {
            appState.showSensorsSheet = true
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(shiftColor)
                    Text("\(rpm)")
                        .font(.system(size: 13, weight: .black, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                    Text("tr/m")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                    if let temp = appState.currentOBDCoolantTempC {
                        Text("\(temp)°")
                            .font(.system(size: 9, weight: .bold).monospacedDigit())
                            .foregroundStyle(temp >= 102 ? .red : .cyan)
                    }
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16)).frame(height: 3)
                        Capsule().fill(shiftColor).frame(width: geo.size.width * ratio, height: 3)
                    }
                }
                .frame(height: 3)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(width: 138)
            .background(cardBgColor, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(shiftColor.opacity(0.65), lineWidth: 1.2))
            .shadow(color: .black.opacity(0.5), radius: 4)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("obdRPMHUDWidget")
    }

    private var gForceWidget: some View {
        let latG = max(-1.5, min(1.5, appState.currentLateralG))
        let longG = max(-1.5, min(1.5, appState.currentLongitudinalG))
        let mag = hypot(latG, longG)
        let dotOffsetX = CGFloat(latG / 1.5) * 18.0
        let dotOffsetY = CGFloat(-longG / 1.5) * 18.0
        return ZStack {
            Circle()
                .fill(cardBgColor)
                .frame(width: 56, height: 56)
            Circle()
                .stroke(Color.white.opacity(0.22), lineWidth: 1)
                .frame(width: 56, height: 56)
            Circle()
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                .frame(width: 28, height: 28)
            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 44, height: 0.7)
            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 0.7, height: 44)
            Circle()
                .fill(mag >= 0.8 ? Color.red : accentColor)
                .frame(width: 10, height: 10)
                .offset(x: dotOffsetX, y: dotOffsetY)
            Text(String(format: "%.1fG", mag))
                .font(.system(size: 8, weight: .black, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .offset(y: 19)
        }
        .accessibilityIdentifier("gForceWidget")
    }

    @ViewBuilder
    private var weatherAndCompassSubRow: some View {
        let showWeather = appState.hudConfig.showWeatherPill && appState.liveWeather != nil
        let showCompass = appState.hudConfig.showCompassPill
        if showWeather || showCompass {
            HStack(spacing: 6) {
                if showWeather, let w = appState.liveWeather {
                    HStack(spacing: 5) {
                        Image(systemName: w.sfSymbolName)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(w.hadRecentRain ? .cyan : .yellow)
                        Text("\(Int(w.temperatureC.rounded()))°C")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                        Text("• \(w.humidityPercent)%")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        if let rainLabel = w.rainShortLabel {
                            Text("• \(rainLabel)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.cyan)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(cardBgColor, in: Capsule())
                    .overlay(Capsule().stroke(w.hadRecentRain ? Color.cyan.opacity(0.55) : Color.white.opacity(0.18), lineWidth: 1))
                    .accessibilityIdentifier("weatherTopPill")
                }

                if showCompass {
                    HStack(spacing: 4) {
                        Image(systemName: "safari.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(accentColor)
                        Text("\(Int(appState.currentHeadingDegrees.rounded()))° \(Self.cardinalLabel(for: appState.currentHeadingDegrees))")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(cardBgColor, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var recordingSegmentPill: some View {
        HStack(spacing: 8) {
            Circle().fill(.red).frame(width: 8, height: 8)
            Text("REC Segment • \(appState.recordingSegmentPoints.count) pts")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Annuler") {
                appState.cancelRecordingSegment()
            }
            .font(.caption2.bold())
            .foregroundStyle(.secondary)
            Button("Sauver") {
                showSaveSegmentAlert = true
            }
            .font(.caption.bold())
            .foregroundStyle(.black)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.green, in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(cardBgColor, in: Capsule())
        .overlay(Capsule().stroke(.red, lineWidth: 1.5))
    }

    @ViewBuilder
    private var chronoLiveStripIfNeeded: some View {
        switch appState.liveSegmentState {
        case .armedStandingStart:
            HStack(spacing: 6) {
                Image(systemName: "stopwatch.fill").foregroundStyle(.yellow)
                Text("AUTO • \(appState.activeChronoSegmentName ?? "Segment")")
                    .font(.caption.bold())
                    .foregroundStyle(.yellow)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    appState.manualStartArmedSegment()
                } label: {
                    Text("Top")
                        .font(.caption2.weight(.black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.green, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("manualStartChronoButton")
                Button("Quitter") { appState.disarmSegment() }
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(cardBgColor, in: Capsule())
            .overlay(Capsule().stroke(.yellow.opacity(0.7), lineWidth: 1.2))
            .accessibilityIdentifier("chronoLiveStrip")

        case .running(let elapsed, let dist, let delta):
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                    Text(formatChronoTime(elapsed))
                        .font(.callout.weight(.black).monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let delta {
                        let isAhead = delta <= 0.0
                        Text(String(format: "%+.2fs", delta))
                            .font(.caption.weight(.black).monospacedDigit())
                            .foregroundStyle(isAhead ? .green : .red)
                            .lineLimit(1)
                    }
                    if let gap = appState.liveGhostGapMeters {
                        let ahead = gap >= 0
                        Text(String(format: "%@%.0fm", ahead ? "+" : "", gap))
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .foregroundStyle(.purple)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Text("\(Int(dist.rounded())) m")
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button {
                        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                        appState.manualStopActiveSegment()
                    } label: {
                        Text("Stop")
                            .font(.caption2.weight(.black))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(.red, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("manualStopChronoButton")
                }

                if !appState.liveSectorSummaries.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(appState.liveSectorSummaries) { sec in
                            sectorBadge(sec)
                        }
                        Spacer()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(cardBgColor, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.green, lineWidth: 1.6))
            .accessibilityIdentifier("chronoLiveStrip")

        case .finished(let run):
            HStack(spacing: 8) {
                Image(systemName: "flag.checkered").foregroundStyle(.green)
                Text("ARRIVÉE \(formatChronoTime(run.totalTimeSeconds))")
                    .font(.caption.weight(.black).monospacedDigit())
                    .foregroundStyle(.green)
                    .lineLimit(1)
                if let last = appState.lastCompletedSegmentRun, last.isNewPB {
                    Text("PB!")
                        .font(.system(size: 10, weight: .black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.green, in: Capsule())
                }
                Spacer()
                Button("OK") { appState.disarmSegment() }
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(cardBgColor, in: Capsule())
            .overlay(Capsule().stroke(.green, lineWidth: 1.5))
            .accessibilityIdentifier("chronoLiveStrip")

        case .idle:
            if appState.armedSegmentId != nil {
                HStack(spacing: 6) {
                    Image(systemName: "stopwatch").foregroundStyle(.cyan)
                    Text("AUTO • \(appState.activeChronoSegmentName ?? "Chrono")")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        appState.manualStartArmedSegment()
                    } label: {
                        Text("Top")
                            .font(.caption2.weight(.black))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.green, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("manualStartChronoButton")
                    Button("Quitter") { appState.disarmSegment() }
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(cardBgColor, in: Capsule())
                .overlay(Capsule().stroke(.cyan.opacity(0.7), lineWidth: 1.2))
                .accessibilityIdentifier("chronoLiveStrip")
            } else {
                EmptyView()
            }
        }
    }

    private func sectorBadge(_ sec: SectorSplitSummary) -> some View {
        let (color, text): (Color, String) = {
            switch sec.state {
            case .pending:
                return (.white.opacity(0.28), sec.label)
            case .active:
                return (.yellow, "\(sec.label) •")
            case .completed(_, let delta, let isBest):
                if isBest {
                    let d = delta.map { String(format: "%+.1f", $0) } ?? "PB"
                    return (.purple, "\(sec.label) \(d)")
                }
                if let delta {
                    return (delta <= 0 ? .green : .red, String(format: "%@ %+.1f", sec.label, delta))
                }
                return (.green, "\(sec.label) OK")
            }
        }()
        return Text(text)
            .font(.system(size: 9, weight: .black).monospacedDigit())
            .foregroundStyle(color == .white.opacity(0.28) ? Color.secondary : Color.black)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color, in: Capsule())
    }

    private func windshieldHUDCircleButton(identifier: String) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            appState.showWindshieldHUD = true
        } label: {
            Text("HUD")
                .font(.system(size: 11, weight: .black))
                .foregroundStyle(appState.hudConfig.windshieldPalette.color)
                .frame(width: 44, height: 44)
                .background(cardBgColor, in: Circle())
                .overlay(Circle().stroke(appState.hudConfig.windshieldPalette.color.opacity(0.65), lineWidth: 1.4))
                .shadow(color: .black.opacity(0.55), radius: 5)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel("HUD Pare-brise miroir nuit")
    }

    // MARK: - Dedicated Landscape Cockpit Layout (Horizontal Dashboard Mount)

    private func landscapeCockpitOverlay(width: CGFloat, isFreeRide: Bool) -> some View {
        let leftWidth = min(300.0, max(240.0, width * 0.37))
        return HStack(alignment: .top, spacing: 10) {
            // Left Panel: Rally Call, Weather, Chrono, 3-Corner Horizon & Alerts
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if appState.isSimulatedDrive {
                        Button {
                            appState.toggleSimulationSpeed()
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(.yellow).frame(width: 6, height: 6)
                                Text("SIM \(Int(appState.simulationSpeedMultiplier))x")
                                    .font(.caption2.bold().monospacedDigit())
                                    .foregroundStyle(.yellow)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(cardBgColor, in: Capsule())
                            .overlay(Capsule().stroke(.yellow.opacity(0.5), lineWidth: 1))
                        }
                    } else {
                        gpsStatusBadge
                    }
                    if let w = appState.liveWeather, appState.hudConfig.showWeatherPill {
                        Text("\(Int(w.temperatureC.rounded()))°C • \(w.humidityPercent)%")
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(cardBgColor, in: Capsule())
                    }
                    Spacer(minLength: 0)
                }

                if appState.hudConfig.showChronoStrip {
                    chronoLiveStripIfNeeded
                }

                if let note = appState.upcomingPaceNote {
                    topPaceNoteCard(note, distanceOverride: nil)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.path.ecg").foregroundStyle(accentColor)
                        Text(isFreeRide ? "Mode libre — écoute de la route" : "Route droite — écoute du copilote")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(10)
                    .background(cardBgColor, in: RoundedRectangle(cornerRadius: 14))
                }

                if appState.hudConfig.showCornerSequenceStrip && !appState.upcomingPaceNotesSequence.isEmpty {
                    wrcCornerSequenceStrip(notes: appState.upcomingPaceNotesSequence, referenceS: appState.currentDistanceS)
                }

                if appState.hudConfig.showRadarAlerts, let radar = appState.upcomingSpeedCamera {
                    upcomingRadarBanner(camera: radar.camera, distanceMeters: radar.distanceMeters)
                }

                Spacer(minLength: 0)
            }
            .frame(width: leftWidth)

            // Right Area: Clear 3D Road View + Top Utility Bar + Bottom Cockpit Instrument Strip
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 6) {
                    Spacer()
                    windshieldHUDCircleButton(identifier: "windshieldHUDButton")
                    mapTemplateCircleButton(identifier: "navMapTemplateButton")
                    trafficToggleCircleButton(identifier: "navTrafficToggleButton")
                    muteCircleButton(identifier: "navAudioToggleButton")
                    settingsCircleButton
                }

                Spacer(minLength: 4)

                HStack(alignment: .bottom, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        if (appState.hudConfig.showHeartRateWidget && appState.currentBPM != nil)
                            || (appState.hudConfig.showOBDWidget && appState.currentOBDRPM != nil) {
                            HStack(spacing: 6) {
                                if appState.hudConfig.showHeartRateWidget, let bpm = appState.currentBPM {
                                    heartRateHUDWidget(bpm: bpm)
                                }
                                if appState.hudConfig.showOBDWidget, let rpm = appState.currentOBDRPM {
                                    obdRPMHUDWidget(rpm: rpm)
                                }
                            }
                        }
                        HStack(alignment: .bottom, spacing: 8) {
                            VStack(spacing: -2) {
                                Text("\(appState.currentSpeedKmh)")
                                    .font(.system(size: 22, weight: .black, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(appState.isOverSpeedLimit ? .red : .white)
                                Text("km/h")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 56, height: 56)
                            .background(cardBgColor, in: Circle())
                            .overlay(Circle().stroke(appState.isOverSpeedLimit ? Color.red : accentColor, lineWidth: 2))

                            if appState.hudConfig.showSpeedLimitSign, let limit = appState.currentSpeedLimitKmh {
                                speedLimitSign(limit: limit, size: 40)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 6) {
                            if shouldShowRecenterButton {
                                recenterCapsuleButton
                            }
                            quickReportCircleButton
                            Button {
                                is3DMode.toggle()
                                if is3DMode {
                                    recenterNonce &+= 1
                                    isFollowingUser = true
                                    lockCameraToVehicle(forceImmediate: true)
                                } else {
                                    update2DOverviewCamera()
                                }
                            } label: {
                                Text(is3DMode ? "2D" : "3D")
                                    .font(.caption.bold())
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(cardBgColor, in: Circle())
                                    .overlay(Circle().stroke(accentColor.opacity(0.55), lineWidth: 1.4))
                            }
                            .buttonStyle(.plain)
                        }

                        HStack(spacing: 8) {
                            if !isFreeRide {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(formatDuration(appState.remainingDurationSeconds))
                                        .font(.caption.weight(.black).monospacedDigit())
                                        .foregroundStyle(.green)
                                        .lineLimit(1)
                                    Text(formatDistance(appState.remainingDistanceMeters))
                                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                }
                                .fixedSize(horizontal: true, vertical: false)
                            }
                            Button {
                                if isFreeRide {
                                    appState.stopFreeRide()
                                } else {
                                    appState.stopNavigation()
                                }
                            } label: {
                                Label("Arrêter", systemImage: "stop.fill")
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .accessibilityIdentifier(isFreeRide ? "stopFreeRideButton" : "stopNavButton")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(cardBgColor, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.18), lineWidth: cardStrokeWidth))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func mapTemplateCircleButton(identifier: String) -> some View {
        Button {
            appState.showMapTemplateSheet = true
        } label: {
            Image(systemName: "map.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(accentColor)
                .frame(width: 38, height: 38)
                .background(cardBgColor, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 1.2))
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel("Template de carte")
    }

    private func speedLimitSign(limit: Int, size: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(.white)
                .frame(width: size, height: size)
            Circle()
                .stroke(.red, lineWidth: max(3.0, size * 0.10))
                .frame(width: size, height: size)
            Text("\(limit)")
                .font(.system(size: size * 0.40, weight: .black, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.black)
                .minimumScaleFactor(0.75)
                .lineLimit(1)
        }
    }

    private var trafficStatusPill: some View {
        let (label, color, icon): (String, Color, String) = switch appState.trafficStatus {
        case .fluid: ("Fluide", .green, "car.2.fill")
        case .moderate(let d): ("+\(d)m", .orange, "car.2.fill")
        case .heavy(let d): ("+\(d)m", .red, "exclamationmark.triangle.fill")
        case .unknown: ("", .clear, "car.2.fill")
        }
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
            Text(label)
                .font(.caption2.bold().monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.black.opacity(0.86), in: Capsule())
        .overlay(Capsule().stroke(color.opacity(0.5), lineWidth: 1))
    }

    private func trafficToggleCircleButton(identifier: String) -> some View {
        Button {
            appState.toggleTraffic()
        } label: {
            Image(systemName: "car.2.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(appState.showTraffic ? .cyan : .secondary)
                .frame(width: 38, height: 38)
                .background(.black.opacity(0.84), in: Circle())
                .overlay(Circle().stroke(appState.showTraffic ? .cyan.opacity(0.7) : .white.opacity(0.22), lineWidth: 1.2))
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(appState.showTraffic ? "Masquer le trafic" : "Afficher le trafic")
    }

    private func telemetryStat(icon: String, label: String, value: String, tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(tint)
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .minimumScaleFactor(0.80)
    }

    private func upcomingCommunityAlertBanner(alert: UserMapAlert, distanceMeters: Double) -> some View {
        let dist = max(0, Int((distanceMeters / 10.0).rounded()) * 10)
        let color: Color = switch alert.kind {
        case .police: .blue
        case .danger: .red
        case .bump: .yellow
        case .customCall: .cyan
        case .radar: .orange
        }
        return HStack(spacing: 8) {
            Image(systemName: alert.kind.systemImage)
                .font(.callout.bold())
                .foregroundStyle(color)
                .frame(width: 28, height: 28)
                .background(color.opacity(0.20), in: Circle())

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(alert.kind.titleFR.uppercased())
                        .font(.caption.weight(.black))
                        .foregroundStyle(color)
                        .lineLimit(1)
                    Text("• \(dist) m")
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(.white)
                }
                Text("\(alert.spokenText) (\(alert.confirmationsCount)×)")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }

            Spacer(minLength: 2)

            Button {
                appState.confirmUserAlert(id: alert.id)
            } label: {
                Image(systemName: "hand.thumbsup.fill")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(.green.opacity(0.85), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Toujours là")

            Button {
                appState.dismissUserAlert(id: alert.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.18), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Plus là")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(cardBgColor, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(color, lineWidth: 1.6))
    }

    private func upcomingRadarBanner(camera: SpeedCameraAlert, distanceMeters: Double) -> some View {
        let dist = max(0, Int((distanceMeters / 10.0).rounded()) * 10)
        return HStack(spacing: 10) {
            Image(systemName: "camera.metering.center.weighted")
                .font(.callout.bold())
                .foregroundStyle(.orange)
                .frame(width: 28, height: 28)
                .background(.orange.opacity(0.2), in: Circle())

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(camera.radarTypeLabel.uppercased())
                        .font(.caption.weight(.black))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Text(camera.sourceName)
                        .font(.system(size: 8, weight: .black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(camera.sourceName == "Officiel FR" ? Color.green : Color.orange, in: Capsule())
                        .fixedSize()
                }
                Text(camera.maxSpeedKmh.map { "Limitation \($0) km/h" } ?? "Contrôle vitesse")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let limit = camera.maxSpeedKmh {
                speedLimitSign(limit: limit, size: 30)
            }

            Text("\(dist) m")
                .font(.callout.weight(.heavy).monospacedDigit())
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.black.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.orange, lineWidth: 1.8))
    }

    private var quickReportCircleButton: some View {
        Button {
            appState.showQuickReportSheet = true
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 44, height: 44)
                .background(.orange, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.5), lineWidth: 1.2))
                .shadow(color: .black.opacity(0.55), radius: 6)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("quickReportButton")
        .accessibilityLabel("Signaler une alerte")
    }

    private var recenterCapsuleButton: some View {
        Button {
            recenterNonce &+= 1
            isFollowingUser = true
            is3DMode = true
            lockCameraToVehicle(forceImmediate: true)
        } label: {
            Label("Recentrer", systemImage: "location.north.fill")
                .font(.caption.bold())
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(cardBgColor, in: Capsule())
                .overlay(Capsule().stroke(accentColor, lineWidth: 1.5))
                .foregroundStyle(accentColor)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("recenterButton")
    }

    private func muteCircleButton(identifier: String) -> some View {
        Button {
            appState.toggleMute()
        } label: {
            Image(systemName: appState.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.callout.bold())
                .foregroundStyle(appState.isMuted ? .orange : .white)
                .frame(width: 38, height: 38)
                .background(.black.opacity(0.84), in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 1))
        }
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(appState.isMuted ? "Activer le son" : "Couper le son")
    }

    private var settingsCircleButton: some View {
        Button {
            appState.showSettingsSheet = true
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.callout.bold())
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(.black.opacity(0.84), in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.22), lineWidth: 1))
        }
        .accessibilityIdentifier("settingsButton")
        .accessibilityLabel("Réglages")
    }

    private var gpsStatusBadge: some View {
        let accText = appState.currentGPSAccuracyMeters.map { "GPS ±\(Int($0.rounded()))m" } ?? "GPS"
        let (label, color): (String, Color) = switch appState.trackingHealth {
        case .nominal: (accText, .green)
        case .degradedAccuracy: (accText, .yellow)
        case .deadReckoning: ("TUNNEL", .orange)
        case .lost: ("PERDU", .red)
        }
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.84), in: Capsule())
        .overlay(Capsule().stroke(color.opacity(0.45), lineWidth: 1))
    }

    @ViewBuilder
    private var errorAndPermissionBanners: some View {
        if appState.isReducedGPSAccuracy && !appState.isSimulatedDrive {
            Button {
                appState.sensorManager.requestFullAccuracyIfNeeded()
            } label: {
                HStack {
                    Image(systemName: "location.slash.fill")
                    Text("GPS en précision réduite — Touche pour la Position Exacte")
                        .font(.caption.bold())
                        .lineLimit(2)
                    Spacer()
                }
                .foregroundStyle(.black)
                .padding(9)
                .background(.orange, in: RoundedRectangle(cornerRadius: 12))
            }
        }

        if appState.locationPermissionDenied && !appState.isSimulatedDrive {
            Text("Autorisation GPS refusée — active Localisation dans Réglages iOS > RallyCopilot.")
                .font(.caption.bold())
                .foregroundStyle(.black)
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange, in: RoundedRectangle(cornerRadius: 12))
        }

        if let err = appState.lastErrorMessage {
            Text(err)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.86), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func topPaceNoteCard(_ note: PaceNote, distanceOverride: Double? = nil) -> some View {
        let accent = RallyTheme.color(for: note.severity)
        let rawDist = distanceOverride ?? (appState.distanceToUpcomingNote ?? 0.0)
        let dist = Int(max(0.0, rawDist).rounded())
        let displayPhrase = cleanTrailingConnector(note.spokenText)

        return VStack(spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                    .font(.system(size: 42, weight: .black))
                    .foregroundStyle(accent)
                    .frame(width: 48)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(note.direction == .left ? "GAUCHE" : "DROITE")
                            .font(.headline.weight(.black))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(note.severity == .hairpin ? "ÉPINGLE" : note.notationValue)
                            .font(.system(size: note.severity == .hairpin ? 18 : 28, weight: .black, design: .rounded))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                            .minimumScaleFactor(0.68)
                    }
                    Text(displayPhrase)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 3) {
                    Text("\(dist) m")
                        .font(.system(size: 24, weight: .heavy, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if appState.hudConfig.showTargetCornerSpeed, let targetKmh = appState.recommendedCornerSpeedKmh {
                            Text("\(targetKmh) km/h")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.white.opacity(0.16), in: Capsule())
                                .foregroundStyle(.white)
                        }
                        if note.brakingLevel == .hardBrake || note.brakingLevel == .brake {
                            Text(note.brakingLevel == .hardBrake ? "GROS FREIN" : "FREIN")
                                .font(.system(size: 10, weight: .black))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(note.brakingLevel == .hardBrake ? .red : .orange, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                }
            }

            ProgressView(value: min(1.0, max(0.0, 1.0 - rawDist / 200.0)))
                .tint(accent)

            if !note.modifiers.isEmpty || !note.blindFlags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(note.modifiers.enumerated()), id: \.offset) { _, mod in
                            Text(RallyTheme.modifierLabelFR(mod))
                                .font(.system(size: 10, weight: .bold))
                                .lineLimit(1)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(accent.opacity(0.24), in: Capsule())
                                .foregroundStyle(accent)
                        }
                        if !note.blindFlags.isEmpty {
                            Text("AVEUGLE")
                                .font(.system(size: 10, weight: .bold))
                                .lineLimit(1)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(.purple.opacity(0.40), in: Capsule())
                                .foregroundStyle(.purple)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(accent, lineWidth: 2))
        .shadow(color: .black.opacity(0.65), radius: 10)
    }

    // MARK: - WRC 3-Corner Visual Horizon Strip & Auto Wet/Cold Grip Advisor

    private func wrcCornerSequenceStrip(notes: [PaceNote], referenceS: Double) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(notes.prefix(3))) { note in
                let col = RallyTheme.color(for: note.severity)
                let distM = max(0, Int(((note.distanceStart - referenceS) / 10.0).rounded()) * 10)
                let gradeText = note.severity == .hairpin ? "ÉP" : note.notationValue
                HStack(spacing: 4) {
                    Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                        .font(.system(size: 11, weight: .black))
                        .foregroundStyle(col)
                    Text(gradeText)
                        .font(.system(size: 12, weight: .black, design: .rounded))
                        .foregroundStyle(col)
                    Text("• \(distM)m")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .background(cardBgColor, in: Capsule())
                .overlay(Capsule().stroke(col.opacity(0.65), lineWidth: 1.2))
            }
        }
        .accessibilityIdentifier("wrcCornerSequenceStrip")
    }

    @ViewBuilder
    private var weatherGripAdvisorBanner: some View {
        if let rec = appState.recommendedWeatherGrip {
            HStack(spacing: 8) {
                Image(systemName: "drop.fill")
                    .font(.caption.bold())
                    .foregroundStyle(.cyan)
                Text("Chaussée humide → \(rec.name)")
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                Button {
                    appState.applyRecommendedWeatherGrip()
                } label: {
                    Text("Adapter")
                        .font(.caption2.weight(.black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.cyan, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("applyWeatherGripButton")
                Button {
                    appState.dismissedWeatherGripBanner = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Ignorer")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(cardBgColor, in: Capsule())
            .overlay(Capsule().stroke(Color.cyan.opacity(0.65), lineWidth: 1.2))
        }
    }

    private func turnByTurnGPSStrip(_ step: NavigationStep) -> some View {
        let dist = Int((appState.distanceToUpcomingNavStep ?? 0.0).rounded())
        let distText = dist >= 1000
            ? String(format: "%.1f km", Double(dist) / 1000.0)
            : "\(dist) m"

        return HStack(spacing: 10) {
            Image(systemName: RallyTheme.navigationIconName(for: step.maneuver))
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(.blue, in: RoundedRectangle(cornerRadius: 7))

            Text(step.instructionText)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer()

            Text(distText)
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.cyan)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.blue.opacity(0.70), lineWidth: 1))
    }

    private func ensuiteNextCornerStrip(_ nextNote: PaceNote) -> some View {
        HStack(spacing: 8) {
            Text("ENSUITE")
                .font(.system(size: 10, weight: .black))
                .foregroundStyle(.secondary)
            Image(systemName: RallyTheme.arrowSystemName(direction: nextNote.direction, severity: nextNote.severity))
                .font(.caption.bold())
                .foregroundStyle(RallyTheme.color(for: nextNote.severity))
            Text(cleanTrailingConnector(nextNote.spokenText))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.black.opacity(0.78), in: Capsule())
    }

    // MARK: - Formatting Helpers

    private func cleanTrailingConnector(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [", sur", ", et", " sur", " et", ","] {
            if s.lowercased().hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    private func activeRoutePolylineChunks(for pkg: EnrichedRoutePackage) -> [[CLLocationCoordinate2D]] {
        let samples = pkg.samples
        guard samples.count >= 2 else { return [] }
        let coords: [CLLocationCoordinate2D]
        if appState.navigationPhase == .navigating {
            let startIdx = firstSampleIndex(atLeastS: max(0.0, appState.currentDistanceS - 250.0), in: samples)
            let endIdx = min(samples.count - 1, firstSampleIndex(atLeastS: appState.currentDistanceS + 2500.0, in: samples))
            let lo = min(startIdx, endIdx)
            coords = samples[lo...endIdx].map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        } else {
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
            coords = sampled
        }
        return chunkedCoordinates(coords, chunkSize: 180)
    }

    private func chunkedCoordinates(_ coords: [CLLocationCoordinate2D], chunkSize: Int) -> [[CLLocationCoordinate2D]] {
        guard coords.count > chunkSize, chunkSize >= 2 else { return coords.isEmpty ? [] : [coords] }
        var chunks: [[CLLocationCoordinate2D]] = []
        var start = 0
        while start < coords.count - 1 {
            let end = min(coords.count, start + chunkSize)
            chunks.append(Array(coords[start..<end]))
            if end == coords.count { break }
            start = end - 1 // 1-vertex overlap keeps segments joined seamlessly
        }
        return chunks
    }

    private func visiblePaceNotes(for pkg: EnrichedRoutePackage) -> [PaceNote] {
        guard appState.navigationPhase == .navigating else { return pkg.paceNotes }
        let lo = appState.currentDistanceS - 200.0
        let hi = appState.currentDistanceS + 2500.0
        return pkg.paceNotes.filter { $0.distanceEnd >= lo && $0.distanceStart <= hi }
    }

    /// Trims corner overlay polylines strictly to the actual curved body of the turn using a
    /// short-baseline (~12 m chord) local turning curvature computed directly on the unsmoothed
    /// centerline so Whittaker tails never bleed colored paint onto straight lead-ins/lead-outs.
    private func cornerCoordinates(for note: PaceNote, in samples: [RoadSample]) -> [CLLocationCoordinate2D] {
        guard samples.count >= 2 else { return [] }
        let startIdx = min(samples.count - 1, firstSampleIndex(atLeastS: note.distanceStart, in: samples))
        let endIdx = min(samples.count - 1, max(startIdx, firstSampleIndex(atLeastS: note.distanceEnd, in: samples)))
        guard endIdx > startIdx else { return [] }

        let apexIdx = min(endIdx, max(startIdx, firstSampleIndex(atLeastS: note.distanceApex, in: samples)))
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
        while trimLo < apexIdx && metric[trimLo - startIdx] < thresh {
            trimLo += 1
        }
        while trimHi > apexIdx && metric[trimHi - startIdx] < thresh {
            trimHi -= 1
        }

        // Guarantee a crisp minimum ±6 m visible arc around the apex for sharp hairpins
        let apexS = samples[apexIdx].s
        while trimLo > startIdx && (apexS - samples[trimLo].s) < 6.0 {
            trimLo -= 1
        }
        while trimHi < endIdx && (samples[trimHi].s - apexS) < 6.0 {
            trimHi += 1
        }

        guard trimLo < trimHi else {
            let lo = max(startIdx, apexIdx - 1)
            let hi = min(endIdx, apexIdx + 1)
            guard lo < hi else { return [] }
            return samples[lo...hi].map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        }
        return samples[trimLo...trimHi].map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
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

    private func formatDuration(_ seconds: Double) -> String {
        let mins = Int((seconds / 60.0).rounded())
        if mins >= 60 {
            return "\(mins / 60)h \(String(format: "%02d", mins % 60))"
        }
        return "\(max(1, mins)) min"
    }

    private func formatDistance(_ meters: Double) -> String {
        if meters >= 1000 {
            return String(format: "%.1f km", meters / 1000.0)
        }
        return "\(Int(meters.rounded())) m"
    }

    private func formatChronoTime(_ seconds: Double) -> String {
        let mins = Int(seconds) / 60
        let secs = seconds - Double(mins * 60)
        return String(format: "%02d:%05.2f", mins, secs)
    }

    private static func cardinalLabel(for degrees: Double) -> String {
        let dirs = ["N", "NE", "E", "SE", "S", "SO", "O", "NO"]
        let norm = (degrees.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let idx = Int(((norm + 22.5) / 45.0).rounded(.down)) % 8
        return dirs[idx]
    }

    private static let cachedTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private func formatTime(_ date: Date) -> String {
        Self.cachedTimeFormatter.string(from: date)
    }
}

// MARK: - Non-Observable Camera Smoother State Box

@MainActor
private final class CameraSmootherBox {
    var smoothedCarCoordinate: GeoCoordinate?
    var smoothedHeadingDegrees: Double = 0.0
    var lastAppliedCamCoord: GeoCoordinate?
    var lastAppliedCamHeading: Double = -999.0
}

// MARK: - Isolated Full-Screen Interactive Map Layer
// Strictly reads map-only properties so high-frequency HUD telemetry writes (speed, G, BPM, RPM,
// distances, banners) NEVER invalidate or diff the MapKit layer.

private struct NavigationMapLayer: View {
    let appState: RallyAppState
    @Binding var cameraPosition: MapCameraPosition
    let isHeadingUpLocked: Bool
    let arrowRotationDegrees: Double
    let onPickerCenterChange: (GeoCoordinate) -> Void
    let onCameraHeadingChange: (Double) -> Void
    let onUserDetach: () -> Void

    private var accentColor: Color { appState.hudConfig.accentTheme.color }

    private var activeCarCoordinate: GeoCoordinate? {
        appState.displayCoordinate ?? appState.currentCoordinate
    }

    private var resolvedMapStyle: MapStyle {
        let traffic = appState.showTraffic
        switch appState.hudConfig.mapTemplate {
        case .standard3D:
            return .standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .excludingAll, showsTraffic: traffic)
        case .standardFlat:
            return .standard(elevation: .flat, emphasis: .automatic, pointsOfInterest: .including([.gasStation, .parking]), showsTraffic: traffic)
        case .standardDetailed:
            return .standard(elevation: .realistic, emphasis: .automatic, pointsOfInterest: .all, showsTraffic: traffic)
        case .hybridSatellite:
            return .hybrid(elevation: .realistic, pointsOfInterest: .excludingAll, showsTraffic: traffic)
        case .imageryPure:
            return .imagery(elevation: .realistic)
        }
    }

    var body: some View {
        let phase = appState.navigationPhase
        let carCoord = activeCarCoordinate
        Map(position: $cameraPosition) {
            if !appState.isSimulatedDrive && carCoord == nil {
                UserAnnotation()
            }

            // Free Ride Live Forward Horizon & Severity-Colored Curves (precomputed at ~1 Hz)
            if phase == .freeRide {
                ForEach(Array(appState.freeRideRouteChunks.enumerated()), id: \.offset) { _, chunk in
                    if chunk.count >= 2 {
                        MapPolyline(coordinates: chunk)
                            .stroke(
                                accentColor.opacity(0.82),
                                style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
                            )
                    }
                }
                if appState.hudConfig.showCornerSeverityColors {
                    ForEach(appState.freeRideCornerOverlays) { overlay in
                        if overlay.coordinates.count >= 2 {
                            MapPolyline(coordinates: overlay.coordinates)
                                .stroke(
                                    RallyTheme.color(for: overlay.severity),
                                    style: StrokeStyle(lineWidth: 7.5, lineCap: .round, lineJoin: .round)
                                )
                        }
                    }
                }
            }

            // Active Route Polyline & Severity-Colored Corners (precomputed once / windowed every 140 m!)
            if (phase == .previewingRoute || phase == .navigating),
               let pkg = appState.activePackage, pkg.samples.count >= 2 {
                let chunks = phase == .navigating
                    ? appState.visibleNavRouteChunks
                    : appState.previewRouteChunks
                ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                    if chunk.count >= 2 {
                        MapPolyline(coordinates: chunk)
                            .stroke(
                                accentColor.opacity(0.75),
                                style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
                            )
                    }
                }

                if appState.hudConfig.showCornerSeverityColors {
                    let overlays = phase == .navigating
                        ? appState.visibleNavCornerOverlays
                        : appState.allRouteCornerOverlays
                    ForEach(overlays) { overlay in
                        if overlay.coordinates.count >= 2 {
                            MapPolyline(coordinates: overlay.coordinates)
                                .stroke(
                                    RallyTheme.color(for: overlay.severity),
                                    style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round)
                                )
                        }
                    }
                }

                // Custom User-Authored Waypoint Voice Calls attached to this route
                ForEach(pkg.customWaypoints) { wp in
                    let label = wp.title ?? wp.calls.first?.spokenText ?? "Call perso"
                    Annotation(label, coordinate: CLLocationCoordinate2D(latitude: wp.coordinate.latitude, longitude: wp.coordinate.longitude)) {
                        ZStack {
                            Circle()
                                .fill(Color.black.opacity(0.92))
                                .frame(width: 28, height: 28)
                            Circle()
                                .stroke(Color.purple, lineWidth: 2)
                                .frame(width: 28, height: 28)
                            Image(systemName: "megaphone.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.purple)
                        }
                    }
                }

                if phase == .previewingRoute, let first = pkg.samples.first {
                    Annotation("Départ", coordinate: CLLocationCoordinate2D(latitude: first.latitude, longitude: first.longitude)) {
                        Circle()
                            .fill(.green)
                            .frame(width: 14, height: 14)
                            .overlay(Circle().stroke(.white, lineWidth: 2.5))
                    }
                }

                if let last = pkg.samples.last {
                    Annotation("Arrivée", coordinate: CLLocationCoordinate2D(latitude: last.latitude, longitude: last.longitude)) {
                        Image(systemName: "flag.checkered.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white, .red)
                    }
                }
            }

            // User-Reported Alerts (cached non-radar array avoids filtering inside body)
            ForEach(appState.nonRadarUserAlerts) { alert in
                let alertColor: Color = switch alert.kind {
                case .police: .blue
                case .danger: .red
                case .bump: .yellow
                case .customCall: .cyan
                case .radar: .orange
                }
                Annotation(alert.kind.titleFR, coordinate: CLLocationCoordinate2D(latitude: alert.coordinate.latitude, longitude: alert.coordinate.longitude)) {
                    ZStack {
                        Circle()
                            .fill(Color.black.opacity(0.90))
                            .frame(width: 28, height: 28)
                        Circle()
                            .stroke(alertColor, lineWidth: 2)
                            .frame(width: 28, height: 28)
                        Image(systemName: alert.kind.systemImage)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(alertColor)
                    }
                }
            }

            // Fixed Radar / Speed-Camera Pins (OSM + demo in UITestMode)
            ForEach(appState.routeSpeedCameras) { cam in
                Annotation(cam.label, coordinate: CLLocationCoordinate2D(latitude: cam.coordinate.latitude, longitude: cam.coordinate.longitude)) {
                    VStack(spacing: 1) {
                        ZStack {
                            Circle()
                                .fill(Color.black.opacity(0.90))
                                .frame(width: 28, height: 28)
                            Circle()
                                .stroke(Color.orange, lineWidth: 2)
                                .frame(width: 28, height: 28)
                            Image(systemName: "camera.metering.center.weighted")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(.orange)
                        }
                        if let limit = cam.maxSpeedKmh {
                            Text("\(limit)")
                                .font(.system(size: 9, weight: .black, design: .rounded))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(.white, in: Capsule())
                                .overlay(Capsule().stroke(.red, lineWidth: 1.5))
                        }
                    }
                }
            }

            // Armed Segment Start / Split / Finish Gate Markers
            if let armedId = appState.armedSegmentId,
               let bundle = appState.savedSegments.first(where: { $0.id == armedId }) {
                MapPolyline(coordinates: [
                    CLLocationCoordinate2D(latitude: bundle.segment.startGate.p1.latitude, longitude: bundle.segment.startGate.p1.longitude),
                    CLLocationCoordinate2D(latitude: bundle.segment.startGate.p2.latitude, longitude: bundle.segment.startGate.p2.longitude),
                ])
                .stroke(.green, style: StrokeStyle(lineWidth: 5, lineCap: .round))

                ForEach(bundle.segment.splitGates) { split in
                    MapPolyline(coordinates: [
                        CLLocationCoordinate2D(latitude: split.p1.latitude, longitude: split.p1.longitude),
                        CLLocationCoordinate2D(latitude: split.p2.latitude, longitude: split.p2.longitude),
                    ])
                    .stroke(.yellow, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                }

                MapPolyline(coordinates: [
                    CLLocationCoordinate2D(latitude: bundle.segment.finishGate.p1.latitude, longitude: bundle.segment.finishGate.p1.longitude),
                    CLLocationCoordinate2D(latitude: bundle.segment.finishGate.p2.latitude, longitude: bundle.segment.finishGate.p2.longitude),
                ])
                .stroke(.red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
            }

            // Nearby Public Rally Stages Overlay on Main Navigation Map (precomputed CLLocationCoordinate2D cache)
            if appState.hudConfig.showNearbyRallyStagesOnMap,
               phase == .idle || phase == .freeRide {
                ForEach(appState.nearbyRallyStagesForMap) { stage in
                    if let coords = appState.nearbyStagePreviewCoords[stage.id], coords.count >= 2 {
                        MapPolyline(coordinates: coords)
                            .stroke(stage.category.badgeColor.opacity(0.65), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [6, 5]))
                    }

                    Annotation("", coordinate: CLLocationCoordinate2D(latitude: stage.startCoordinate.latitude, longitude: stage.startCoordinate.longitude)) {
                        Button {
                            appState.selectedMapRallyStage = stage
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(stage.category.badgeColor)
                                    .frame(width: 22, height: 22)
                                Image(systemName: "flag.checkered")
                                    .font(.system(size: 10, weight: .black))
                                    .foregroundStyle(.black)
                            }
                            .overlay(Circle().stroke(.white, lineWidth: 1.3))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Live PB Ghost Car Marker during active Chrono run
            if let ghost = appState.liveGhostCoordinate {
                Annotation("PB", coordinate: CLLocationCoordinate2D(latitude: ghost.latitude, longitude: ghost.longitude)) {
                    ZStack {
                        Circle()
                            .fill(Color.purple.opacity(0.28))
                            .frame(width: 34, height: 34)
                        Circle()
                            .fill(Color.purple.opacity(0.88))
                            .frame(width: 22, height: 22)
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 11, weight: .black))
                            .foregroundStyle(.white)
                            .rotationEffect(.degrees(appState.liveGhostHeadingDegrees))
                    }
                    .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1.5))
                }
            }

            // Directional Waze-style Vehicle Chevron
            if let car = carCoord {
                Annotation("", coordinate: CLLocationCoordinate2D(latitude: car.latitude, longitude: car.longitude)) {
                    ZStack {
                        Circle()
                            .fill(accentColor.opacity(0.22))
                            .frame(width: 48, height: 48)
                        Circle()
                            .fill(Color(red: 0.04, green: 0.14, blue: 0.24).opacity(0.95))
                            .frame(width: 36, height: 36)
                        Circle()
                            .stroke(accentColor, lineWidth: 2.5)
                            .frame(width: 36, height: 36)
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 18, weight: .black))
                            .foregroundStyle(.white)
                            .rotationEffect(.degrees(arrowRotationDegrees))
                    }
                }
            }
        }
        .mapStyle(resolvedMapStyle)
        .mapControls { }
        .onMapCameraChange(frequency: phase == .pickingOnMap ? .continuous : .onEnd) { context in
            if phase == .pickingOnMap {
                let c = context.region.center
                onPickerCenterChange(GeoCoordinate(latitude: c.latitude, longitude: c.longitude))
            }
            if !isHeadingUpLocked {
                onCameraHeadingChange(context.camera.heading)
            }
        }
        .onChange(of: cameraPosition) { _, newPos in
            if newPos.positionedByUser {
                onUserDetach()
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 6).onChanged { _ in
                onUserDetach()
            }
        )
        .simultaneousGesture(
            MagnifyGesture().onChanged { _ in
                onUserDetach()
            }
        )
        .simultaneousGesture(
            RotateGesture().onChanged { _ in
                onUserDetach()
            }
        )
    }
}
