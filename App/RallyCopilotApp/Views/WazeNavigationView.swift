import CoreGeo
import CoreLocation
import Enrichment
import MapKit
import PaceNoteEngine
import SensorFusion
import SwiftUI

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

    private var activeCarCoordinate: GeoCoordinate? {
        appState.displayCoordinate ?? appState.currentCoordinate
    }

    private var isHeadingUpLocked: Bool {
        (appState.navigationPhase == .navigating || appState.navigationPhase == .idle)
            && isFollowingUser
            && is3DMode
    }

    private var arrowRotationDegrees: Double {
        isHeadingUpLocked ? 0.0 : (appState.currentHeadingDegrees - mapCameraHeading)
    }

    private var shouldShowRecenterButton: Bool {
        !isFollowingUser || (appState.navigationPhase == .navigating && !is3DMode)
    }

    var body: some View {
        ZStack {
            navigationMap
                .ignoresSafeArea()

            // Crosshair overlay in map destination picker mode
            if appState.navigationPhase == .pickingOnMap {
                mapPickerCrosshair
            }

            // Phase-specific floating overlays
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
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 10)
        }
        .onAppear {
            if !hasPerformedInitialCenter, activeCarCoordinate != nil {
                hasPerformedInitialCenter = true
                lockCameraToVehicle()
            } else if !hasPerformedInitialCenter {
                // Default fallback camera framed on southern France instead of world view
                let france = CLLocationCoordinate2D(latitude: 43.9775, longitude: 7.3917)
                cameraPosition = .region(MKCoordinateRegion(
                    center: france,
                    latitudinalMeters: 18_000,
                    longitudinalMeters: 18_000
                ))
            }
        }
        .onChange(of: appState.displayCoordinate) { _, newCoord in
            guard newCoord != nil else { return }
            if !hasPerformedInitialCenter && appState.navigationPhase == .idle {
                hasPerformedInitialCenter = true
                lockCameraToVehicle()
                return
            }
            if isHeadingUpLocked {
                lockCameraToVehicle()
            }
        }
        .onChange(of: appState.currentHeadingDegrees) { _, _ in
            if isHeadingUpLocked {
                lockCameraToVehicle()
            }
        }
        .onChange(of: appState.navigationPhase) { _, phase in
            switch phase {
            case .idle:
                recenterNonce &+= 1
                isFollowingUser = true
                is3DMode = true
                lockCameraToVehicle()
            case .pickingOnMap:
                isFollowingUser = false
                if mapCenterCoordinate == nil {
                    mapCenterCoordinate = activeCarCoordinate
                }
            case .previewingRoute:
                isFollowingUser = false
                fitRoutePreview(animated: false)
            case .navigating:
                recenterNonce &+= 1
                isFollowingUser = true
                is3DMode = true
                lockCameraToVehicle()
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
    }

    // MARK: - Full-Screen Interactive Map

    private var navigationMap: some View {
        Map(position: $cameraPosition) {
            if !appState.isSimulatedDrive {
                UserAnnotation()
            }

            // Active Route Polyline & Severity-Colored Corners (round joins avoid hairpin miter spikes)
            if (appState.navigationPhase == .previewingRoute || appState.navigationPhase == .navigating),
               let pkg = appState.activePackage, pkg.samples.count >= 2 {
                MapPolyline(coordinates: pkg.samples.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                })
                .stroke(
                    .cyan.opacity(0.75),
                    style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
                )

                ForEach(pkg.paceNotes) { note in
                    let segCoords = cornerCoordinates(for: note, in: pkg.samples)
                    if segCoords.count >= 2 {
                        MapPolyline(coordinates: segCoords)
                            .stroke(
                                RallyTheme.color(for: note.severity),
                                style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round)
                            )
                    }
                }

                if appState.navigationPhase == .previewingRoute || appState.currentDistanceS < 30.0,
                   let first = pkg.samples.first {
                    Annotation("Départ", coordinate: CLLocationCoordinate2D(latitude: first.latitude, longitude: first.longitude)) {
                        Circle()
                            .fill(.green)
                            .frame(width: 14, height: 14)
                            .overlay(Circle().stroke(.white, lineWidth: 2.5))
                            .shadow(color: .black.opacity(0.5), radius: 3)
                    }
                }

                if let last = pkg.samples.last {
                    Annotation("Arrivée", coordinate: CLLocationCoordinate2D(latitude: last.latitude, longitude: last.longitude)) {
                        Image(systemName: "flag.checkered.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white, .red)
                            .shadow(color: .black.opacity(0.5), radius: 4)
                    }
                }
            }

            // User-Reported Alerts (Danger / Bump / Custom Voice Note)
            ForEach(appState.userAlerts.filter { $0.kind != .radar }) { alert in
                let alertColor: Color = switch alert.kind {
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
                    .shadow(color: .black.opacity(0.6), radius: 4)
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
                    .shadow(color: .black.opacity(0.6), radius: 4)
                }
            }

            // Directional Waze-style Vehicle Chevron
            if let car = activeCarCoordinate {
                Annotation("", coordinate: CLLocationCoordinate2D(latitude: car.latitude, longitude: car.longitude)) {
                    ZStack {
                        Circle()
                            .fill(Color.cyan.opacity(0.22))
                            .frame(width: 48, height: 48)
                        Circle()
                            .fill(Color(red: 0.04, green: 0.14, blue: 0.24).opacity(0.95))
                            .frame(width: 36, height: 36)
                        Circle()
                            .stroke(.cyan, lineWidth: 2.5)
                            .frame(width: 36, height: 36)
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 18, weight: .black))
                            .foregroundStyle(.white)
                            .rotationEffect(.degrees(arrowRotationDegrees))
                    }
                    .shadow(color: .cyan.opacity(0.55), radius: 6)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .excludingAll, showsTraffic: appState.showTraffic))
        .onMapCameraChange(frequency: .continuous) { context in
            let c = context.region.center
            mapCenterCoordinate = GeoCoordinate(latitude: c.latitude, longitude: c.longitude)
            mapCameraHeading = context.camera.heading
        }
        .onChange(of: cameraPosition) { _, newPos in
            if newPos.positionedByUser {
                detachFromUserGesture()
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 6).onChanged { _ in
                detachFromUserGesture()
            }
        )
        .simultaneousGesture(
            MagnifyGesture().onChanged { _ in
                detachFromUserGesture()
            }
        )
        .simultaneousGesture(
            RotateGesture().onChanged { _ in
                detachFromUserGesture()
            }
        )
    }

    private func detachFromUserGesture() {
        if isFollowingUser && appState.navigationPhase != .previewingRoute && appState.navigationPhase != .pickingOnMap {
            isFollowingUser = false
        }
    }

    // MARK: - Camera Framing Helpers

    /// Waze-style 3D heading-up magnet lock for BOTH Idle free-driving and Active navigation.
    /// Uses a tiny alternating epsilon keyed by `recenterNonce` so SwiftUI's `MapCameraPosition`
    /// Equatable check never drops a forced recenter tap when the car is stationary.
    private func lockCameraToVehicle() {
        guard let car = activeCarCoordinate else { return }
        let speedKmh = appState.currentSpeedMPS * 3.6
        let isNav = (appState.navigationPhase == .navigating)
        let lookaheadMeters = isNav
            ? min(90.0, max(28.0, 28.0 + speedKmh * 0.55))
            : min(65.0, max(20.0, 20.0 + speedKmh * 0.45))
        let headingRad = appState.currentHeadingDegrees * .pi / 180.0
        let proj = LocalENUProjection(origin: car)
        let lookaheadGeo = proj.toGeodetic(ENUCoordinate(
            east: sin(headingRad) * lookaheadMeters,
            north: cos(headingRad) * lookaheadMeters,
            up: 0.0
        ))
        let baseDistance = min(560.0, max(260.0, 260.0 + speedKmh * 2.8))
        let epsilon = (recenterNonce % 2 == 0) ? 0.0 : 0.05
        let pitch: Double = isNav ? 56.0 : 48.0

        cameraPosition = .camera(MapCamera(
            centerCoordinate: CLLocationCoordinate2D(latitude: lookaheadGeo.latitude, longitude: lookaheadGeo.longitude),
            distance: baseDistance + epsilon,
            heading: appState.currentHeadingDegrees,
            pitch: pitch
        ))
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
        HStack(spacing: 8) {
            gpsStatusBadge
            Spacer()
            trafficToggleCircleButton(identifier: "trafficToggleButton")
            muteCircleButton(identifier: "audioToggleButton")
            settingsCircleButton
        }
    }

    private var idleBottomSection: some View {
        VStack(spacing: 10) {
            // Speed Cluster (Speedometer + French Speed Sign) & Floating Right Actions above bottom search card
            HStack(alignment: .bottom) {
                speedClusterView
                Spacer()
                VStack(spacing: 8) {
                    if !isFollowingUser {
                        recenterCapsuleButton
                    }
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
                        Label("Petites routes", systemImage: "road.lanes.curved.right")
                            .font(.caption.bold())
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                appState.preferSmallRoads ? Color.cyan.opacity(0.24) : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().stroke(appState.preferSmallRoads ? Color.cyan : Color.white.opacity(0.18), lineWidth: 1.2)
                            )
                            .foregroundStyle(appState.preferSmallRoads ? .cyan : .secondary)
                    }
                    .accessibilityIdentifier("smallRoadsPill")

                    Spacer()

                    Text(appState.preferSmallRoads ? "Routes sinueuses privilégiées" : "Trajet le plus rapide")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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
                            .background(.cyan.opacity(0.16), in: Capsule())
                            .overlay(Capsule().stroke(.cyan.opacity(0.55), lineWidth: 1))
                            .foregroundStyle(.cyan)
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.activePackage == nil)
                    .accessibilityIdentifier("roadbookButton")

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
        VStack(spacing: 6) {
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
                        .background(.black.opacity(0.84), in: Capsule())
                        .overlay(Capsule().stroke(.yellow.opacity(0.5), lineWidth: 1))
                    }
                } else {
                    gpsStatusBadge
                }

                if appState.trafficStatus != .unknown {
                    trafficStatusPill
                }

                Spacer(minLength: 2)
                trafficToggleCircleButton(identifier: "navTrafficToggleButton")
                muteCircleButton(identifier: "navAudioToggleButton")
                settingsCircleButton
            }

            // Primary Rally Next-Call Card
            if let note = appState.upcomingPaceNote {
                topPaceNoteCard(note)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(.cyan)
                    Text("Route droite — écoute du copilote")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(12)
                .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.2), lineWidth: 1))
            }

            // Fixed Radar / Speed Camera Alert Banner (takes slot above ENSUITE when approaching)
            if let radar = appState.upcomingSpeedCamera {
                upcomingRadarBanner(camera: radar.camera, distanceMeters: radar.distanceMeters)
            }

            // Turn-by-turn GPS instruction strip
            if let navStep = appState.upcomingNavigationStep {
                turnByTurnGPSStrip(navStep)
            }

            // Next corner preview ("ENSUITE") — hidden temporarily while radar alert is shown to keep 3D road clear
            if appState.upcomingSpeedCamera == nil, let nextNote = appState.nextPaceNotePreview {
                ensuiteNextCornerStrip(nextNote)
            }
        }
    }

    private var navigatingFloatingControls: some View {
        HStack(alignment: .bottom) {
            speedClusterView
            Spacer()
            VStack(spacing: 8) {
                if shouldShowRecenterButton {
                    recenterCapsuleButton
                }
                quickReportCircleButton
                Button {
                    is3DMode.toggle()
                    if is3DMode {
                        recenterNonce &+= 1
                        isFollowingUser = true
                        lockCameraToVehicle()
                    } else {
                        update2DOverviewCamera()
                    }
                } label: {
                    Text(is3DMode ? "2D" : "3D")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.88), in: Circle())
                        .overlay(Circle().stroke(.cyan.opacity(0.55), lineWidth: 1.4))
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
            HStack(spacing: 12) {
                telemetryStat(icon: "speedometer", label: "Moy", value: "\(appState.tripAverageSpeedKmh) km/h", tint: .cyan)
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

            ProgressView(value: appState.tripProgressRatio)
                .tint(.cyan)
                .scaleEffect(x: 1, y: 0.75, anchor: .center)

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
        .background(.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 10)
    }

    // MARK: - Shared HUD Components

    private var speedClusterView: some View {
        let kmh = appState.currentSpeedKmh
        let overLimit = appState.isOverSpeedLimit
        return HStack(alignment: .bottom, spacing: 8) {
            VStack(spacing: -2) {
                Text("\(kmh)")
                    .font(.system(size: 24, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(overLimit ? .red : .white)
                Text("km/h")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(overLimit ? .red.opacity(0.9) : .secondary)
            }
            .frame(width: 62, height: 62)
            .background(.black.opacity(0.90), in: Circle())
            .overlay(
                Circle().stroke(
                    overLimit ? Color.red : (appState.isNavigating ? Color.cyan : Color.white.opacity(0.28)),
                    lineWidth: overLimit ? 3 : 2
                )
            )
            .shadow(color: overLimit ? .red.opacity(0.65) : .black.opacity(0.55), radius: overLimit ? 10 : 6)

            if let limit = appState.currentSpeedLimitKmh {
                speedLimitSign(limit: limit, size: 46)
                    .shadow(color: .black.opacity(0.55), radius: 6)
            }
        }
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

    private func upcomingRadarBanner(camera: SpeedCameraAlert, distanceMeters: Double) -> some View {
        let dist = max(0, Int((distanceMeters / 10.0).rounded()) * 10)
        return HStack(spacing: 10) {
            Image(systemName: "camera.metering.center.weighted")
                .font(.callout.bold())
                .foregroundStyle(.orange)
                .frame(width: 28, height: 28)
                .background(.orange.opacity(0.2), in: Circle())

            VStack(alignment: .leading, spacing: 1) {
                Text("ZONE RADAR")
                    .font(.caption.weight(.black))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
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
            lockCameraToVehicle()
        } label: {
            Label("Recentrer", systemImage: "location.north.fill")
                .font(.caption.bold())
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(.black.opacity(0.88), in: Capsule())
                .overlay(Capsule().stroke(.cyan, lineWidth: 1.5))
                .foregroundStyle(.cyan)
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

    private func topPaceNoteCard(_ note: PaceNote) -> some View {
        let accent = RallyTheme.color(for: note.severity)
        let dist = Int((appState.distanceToUpcomingNote ?? 0.0).rounded())
        let displayPhrase: String = {
            if let spoken = appState.activeSpokenBanner,
               appState.isNavigating,
               abs(spoken.featureDistanceS - note.distanceStart) < 15.0 {
                return cleanTrailingConnector(spoken.text)
            }
            return cleanTrailingConnector(note.spokenText)
        }()

        return VStack(spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                    .font(.system(size: 42, weight: .black))
                    .foregroundStyle(accent)
                    .frame(width: 48)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(note.direction == .left ? "GAUCHE" : "DROITE")
                            .font(.headline.weight(.black))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(note.severity == .hairpin ? "ÉPINGLE" : note.notationValue)
                            .font(.system(size: note.severity == .hairpin ? 22 : 30, weight: .black, design: .rounded))
                            .foregroundStyle(accent)
                            .lineLimit(1)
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
                        if let targetKmh = appState.recommendedCornerSpeedKmh {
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

            ProgressView(value: min(1.0, max(0.0, 1.0 - (appState.distanceToUpcomingNote ?? 0.0) / 200.0)))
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

    private func cornerCoordinates(for note: PaceNote, in samples: [RoadSample]) -> [CLLocationCoordinate2D] {
        samples
            .filter { $0.s >= note.distanceStart && $0.s <= note.distanceEnd }
            .map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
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

    private func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
