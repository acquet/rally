import AudioCoDriver
import CoreGeo
import MapKit
import PaceNoteEngine
import SensorFusion
import SwiftUI
import Telemetry

/// Live Driving View with:
/// 1. Full-screen 3D heading-up MapKit Navigation Map (road-snapped vehicle marker, severity-colored route, custom pins)
/// 2. Floating **Next Call Banner** pinned at the very top of the screen (PaceNote, Custom Waypoint Call, + Turn-by-Turn GPS step)
/// 3. Optional 1-tap switch to Pure OLED HUD (also auto-engaged on `.critical` thermal state)
/// 4. Compact bottom telemetry & quick actions (`+ Call ici`, `Bosse`, `IMU`, Start/Stop).
struct DriveHUDView: View {
    @Bindable var appState: RallyAppState

    @State private var showQuickWaypointSheet = false
    @State private var isMapMode = true
    @State private var followVehicleCamera = true
    @State private var cameraPosition: MapCameraPosition = .automatic

    private var effectiveMapMode: Bool {
        isMapMode && appState.thermalState != .critical
    }

    private var activeCarCoordinate: GeoCoordinate? {
        appState.displayCoordinate ?? appState.currentCoordinate ?? appState.activePackage?.origin
    }

    var body: some View {
        ZStack {
            if effectiveMapMode {
                live3DNavigationMap
                    .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
            }

            // Floating HUD Overlay (Top Next-Call Banner + Optional OLED Center + Bottom Controls)
            VStack(spacing: 8) {
                topStatusStrip
                topNextCallBanner

                if let navStep = appState.upcomingNavigationStep {
                    turnByTurnGPSStrip(navStep)
                }

                if let nextNote = appState.nextPaceNotePreview {
                    ensuiteNextCornerStrip(nextNote)
                }

                if appState.isReducedGPSAccuracy && appState.driveSource == .liveGPS {
                    reducedAccuracyWarningBanner
                }

                if appState.locationPermissionDenied && appState.driveSource == .liveGPS {
                    Text("Autorisation GPS refusée — active Localisation dans Réglages iOS > RallyCopilot.")
                        .font(.caption.bold())
                        .foregroundStyle(.black)
                        .padding(9)
                        .frame(maxWidth: .infinity)
                        .background(.orange, in: RoundedRectangle(cornerRadius: 12))
                }

                if let err = appState.lastErrorMessage {
                    Text(err)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
                }

                if appState.thermalState == .critical {
                    Text("MODE THERMIQUE MINIMAL — GPS & AUDIO ACTIFS")
                        .font(.caption2.bold())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.82), in: Capsule())
                }

                Spacer(minLength: 4)

                // Floating Right-Side Map Controls (Recenter / 3D Map <-> OLED HUD toggle)
                HStack {
                    Spacer()
                    VStack(spacing: 8) {
                        if effectiveMapMode && !followVehicleCamera {
                            Button {
                                followVehicleCamera = true
                                recenter3DCamera(animated: true)
                            } label: {
                                Label("Recentrer", systemImage: "location.north.fill")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(.black.opacity(0.84), in: Capsule())
                                    .overlay(Capsule().stroke(.cyan, lineWidth: 1.5))
                                    .foregroundStyle(.cyan)
                            }
                        }

                        Button {
                            isMapMode.toggle()
                            if isMapMode {
                                followVehicleCamera = true
                                recenter3DCamera(animated: false)
                            }
                        } label: {
                            Image(systemName: effectiveMapMode ? "gauge.with.needle.fill" : "map.fill")
                                .font(.callout.bold())
                                .foregroundStyle(.white)
                                .padding(11)
                                .background(.black.opacity(0.8), in: Circle())
                                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
                        }
                        .accessibilityLabel(effectiveMapMode ? "Vue HUD OLED" : "Vue Carte 3D")
                    }
                }

                if appState.audioConfig.drivingMode == .closedSession {
                    liveChronoStrip
                }

                bottomCompactDeck
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)
        }
        .onAppear {
            recenter3DCamera(animated: false)
        }
        .onChange(of: appState.isDrivingActive) { _, active in
            if active {
                isMapMode = true
                followVehicleCamera = true
                recenter3DCamera(animated: true)
            }
        }
        .onChange(of: appState.displayCoordinate) { _, _ in
            if followVehicleCamera && effectiveMapMode {
                recenter3DCamera(animated: true)
            }
        }
        .onChange(of: appState.currentHeadingDegrees) { _, _ in
            if followVehicleCamera && effectiveMapMode && appState.isDrivingActive {
                recenter3DCamera(animated: true)
            }
        }
        .onChange(of: appState.activeProjectId) { _, _ in
            followVehicleCamera = true
            recenter3DCamera(animated: false)
        }
        .sheet(isPresented: $showQuickWaypointSheet) {
            let coord = appState.currentCoordinate
                ?? appState.activePackage?.origin
                ?? GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
            CustomWaypointEditorSheet(
                projectName: appState.activeProject?.name ?? "Mon Projet",
                coordinate: coord,
                defaultHeading: appState.currentHeadingDegrees,
                existingWaypoint: nil,
                onPreviewSpeech: { appState.audioOutput.previewText($0) },
                onSave: { wp, alwaysGlobal in
                    Task {
                        await appState.saveCustomWaypoint(wp, alwaysActiveGlobal: alwaysGlobal)
                    }
                },
                onDelete: nil
            )
        }
    }

    // MARK: - Live 3D Heading-Up Map

    private var live3DNavigationMap: some View {
        Map(position: $cameraPosition) {
            UserAnnotation()

            // Route centerline + color-coded severity corners
            if let pkg = appState.activePackage, pkg.samples.count >= 2 {
                MapPolyline(coordinates: pkg.samples.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                })
                .stroke(.cyan.opacity(0.60), lineWidth: 7)

                ForEach(pkg.paceNotes) { note in
                    let segCoords = cornerCoordinates(for: note, in: pkg.samples)
                    if segCoords.count >= 2 {
                        MapPolyline(coordinates: segCoords)
                            .stroke(RallyTheme.color(for: note.severity), lineWidth: 8)
                    }
                }

                // Destination flag
                if let last = pkg.samples.last {
                    Annotation("Arrivée", coordinate: CLLocationCoordinate2D(latitude: last.latitude, longitude: last.longitude)) {
                        Image(systemName: "flag.checkered.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white, .red)
                    }
                }
            }

            // Active project custom voice waypoints & trigger rings
            ForEach(appState.activeCustomWaypoints) { wp in
                let cat = wp.calls.first?.category ?? .paceNote
                let coord2D = CLLocationCoordinate2D(latitude: wp.coordinate.latitude, longitude: wp.coordinate.longitude)

                MapCircle(center: coord2D, radius: 40.0)
                    .foregroundStyle(RallyTheme.color(for: cat).opacity(0.14))
                    .stroke(RallyTheme.color(for: cat).opacity(0.65), lineWidth: 1.5)

                Annotation(wp.title ?? wp.calls.first?.spokenText ?? "Call", coordinate: coord2D) {
                    Image(systemName: RallyTheme.iconName(for: cat))
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(RallyTheme.color(for: cat), in: Circle())
                        .overlay(Circle().stroke(.white, lineWidth: 1.5))
                }
            }

            // Road-snapped / EKF directional vehicle marker
            if let car = activeCarCoordinate {
                Annotation("", coordinate: CLLocationCoordinate2D(latitude: car.latitude, longitude: car.longitude)) {
                    ZStack {
                        Circle()
                            .fill(.black.opacity(0.85))
                            .frame(width: 38, height: 38)
                        Circle()
                            .stroke(.green, lineWidth: 2.5)
                            .frame(width: 38, height: 38)
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundStyle(.green)
                            .rotationEffect(.degrees(followVehicleCamera && appState.isDrivingActive ? 0 : appState.currentHeadingDegrees))
                    }
                    .shadow(color: .green.opacity(0.6), radius: 6)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .excludingAll))
        .onMapCameraChange(frequency: .onEnd) { _ in
            // If user dragged the map manually while driving, keep camera where they moved it until Recenter
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onChanged { _ in
                if followVehicleCamera {
                    followVehicleCamera = false
                }
            }
        )
    }

    private func recenter3DCamera(animated: Bool) {
        guard let car = activeCarCoordinate else { return }
        let coord2D = CLLocationCoordinate2D(latitude: car.latitude, longitude: car.longitude)
        let speedKmh = appState.currentSpeedMPS * 3.6
        // Dynamic zoom: closer in tight slow corners (~230 m), wider lookahead on fast stretches (~480 m)
        let cameraDistance = appState.isDrivingActive
            ? min(500.0, max(230.0, 220.0 + speedKmh * 2.4))
            : 450.0
        let pitch: Double = appState.isDrivingActive ? 56.0 : 35.0
        let heading: Double = appState.isDrivingActive ? appState.currentHeadingDegrees : 0.0

        let cam = MapCamera(
            centerCoordinate: coord2D,
            distance: cameraDistance,
            heading: heading,
            pitch: pitch
        )
        if animated {
            withAnimation(.linear(duration: 0.22)) {
                cameraPosition = .camera(cam)
            }
        } else {
            cameraPosition = .camera(cam)
        }
    }

    // MARK: - Top Status Bar & Prominent Top Next-Call Banner

    private var topStatusStrip: some View {
        HStack(spacing: 8) {
            Label(appState.activeProject?.name ?? "Aucun projet", systemImage: "folder.fill")
                .font(.caption.bold())
                .foregroundStyle(.cyan)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.82), in: Capsule())

            Spacer()

            healthBadge

            Button {
                appState.showSettingsSheet = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(7)
                    .background(.black.opacity(0.82), in: Circle())
            }
        }
    }

    /// Always pinned at the top of the driving screen so the next call is readable at a single glance!
    private var topNextCallBanner: some View {
        Group {
            if let spoken = appState.activeSpokenBanner, spoken.isCustomWaypointCall {
                // Active Custom Waypoint Call takes top priority in cyan!
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.title.bold())
                            .foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("CALL PERSO ACTIF")
                                .font(.caption2.bold())
                                .foregroundStyle(.cyan)
                            Text(spoken.text)
                                .font(.title3.bold())
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                }
                .padding(14)
                .background(.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(.cyan, lineWidth: 2.2))
                .shadow(color: .black.opacity(0.6), radius: 10)
            } else if let note = appState.upcomingPaceNote {
                topPaceNoteCard(note)
            } else if let nearest = appState.nearestUpcomingCustomWaypoint {
                topCustomWaypointCard(nearest.waypoint, distanceMeters: nearest.distanceMeters)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title3)
                        .foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.isDrivingActive ? "Copilote en veille — écoute des calls" : "Prêt à démarrer")
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                        Text("\(appState.activeCustomWaypoints.count) waypoint(s) vocal actif(s)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(12)
                .background(.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.2), lineWidth: 1))
            }
        }
    }

    private func topPaceNoteCard(_ note: PaceNote) -> some View {
        let accent = RallyTheme.color(for: note.severity)
        let dist = Int((appState.distanceToUpcomingNote ?? 0.0).rounded())
        let displayPhrase = (appState.activeSpokenBanner != nil && appState.isDrivingActive)
            ? appState.activeSpokenBanner!.text
            : note.spokenText

        return VStack(spacing: 7) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                    .font(.system(size: 46, weight: .black))
                    .foregroundStyle(accent)
                    .frame(width: 52)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(note.direction == .left ? "GAUCHE" : "DROITE")
                            .font(.headline.weight(.black))
                            .foregroundStyle(.white)
                        Text(note.severity == .hairpin ? "ÉPINGLE" : note.notationValue)
                            .font(.system(size: note.severity == .hairpin ? 24 : 34, weight: .black, design: .rounded))
                            .foregroundStyle(accent)
                    }
                    Text(displayPhrase)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 3) {
                    Text("\(dist) m")
                        .font(.system(size: 26, weight: .heavy, design: .monospaced))
                        .foregroundStyle(.white)

                    if note.brakingLevel == .hardBrake || note.brakingLevel == .brake {
                        Text(note.brakingLevel == .hardBrake ? "GROS FREIN" : "FREIN")
                            .font(.system(size: 10, weight: .black))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(note.brakingLevel == .hardBrake ? .red : .orange, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }

            // Approach bar + Modifiers
            ProgressView(value: min(1.0, max(0.0, 1.0 - (appState.distanceToUpcomingNote ?? 0.0) / 200.0)))
                .tint(accent)

            if !note.modifiers.isEmpty || !note.blindFlags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(Array(note.modifiers.enumerated()), id: \.offset) { _, mod in
                            Text(RallyTheme.modifierLabelFR(mod))
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(accent.opacity(0.24), in: Capsule())
                                .foregroundStyle(accent)
                        }
                        if !note.blindFlags.isEmpty {
                            Text("AVEUGLE")
                                .font(.system(size: 10, weight: .bold))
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

    private func topCustomWaypointCard(_ wp: CustomCallWaypoint, distanceMeters: Double) -> some View {
        let cat = wp.calls.first?.category ?? .paceNote
        let accent = RallyTheme.color(for: cat)
        return HStack(spacing: 12) {
            Image(systemName: RallyTheme.iconName(for: cat))
                .font(.system(size: 36))
                .foregroundStyle(accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("PROCHAIN CALL PERSO")
                    .font(.caption2.bold())
                    .foregroundStyle(accent)
                Text(wp.calls.first?.spokenText ?? wp.title ?? "Waypoint")
                    .font(.headline.bold())
                    .foregroundStyle(.white)
                    .lineLimit(2)
            }
            Spacer()
            Text("\(Int(distanceMeters.rounded())) m")
                .font(.system(size: 26, weight: .heavy, design: .monospaced))
                .foregroundStyle(accent)
        }
        .padding(14)
        .background(.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(accent, lineWidth: 2))
    }

    private func turnByTurnGPSStrip(_ step: NavigationStep) -> some View {
        let dist = Int((appState.distanceToUpcomingNavStep ?? 0.0).rounded())
        let distText = dist >= 1000
            ? String(format: "%.1f km", Double(dist) / 1000.0)
            : "\(dist) m"

        return HStack(spacing: 10) {
            Image(systemName: RallyTheme.navigationIconName(for: step.maneuver))
                .font(.callout.bold())
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(.blue, in: RoundedRectangle(cornerRadius: 8))

            Text(step.instructionText)
                .font(.caption.bold())
                .foregroundStyle(.white)
                .lineLimit(1)

            Spacer()

            Text(distText)
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(.cyan)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.blue.opacity(0.75), lineWidth: 1))
    }

    private func ensuiteNextCornerStrip(_ nextNote: PaceNote) -> some View {
        HStack(spacing: 8) {
            Text("ENSUITE")
                .font(.system(size: 10, weight: .black))
                .foregroundStyle(.secondary)
            Image(systemName: RallyTheme.arrowSystemName(direction: nextNote.direction, severity: nextNote.severity))
                .font(.caption.bold())
                .foregroundStyle(RallyTheme.color(for: nextNote.severity))
            Text(nextNote.spokenText)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.78), in: Capsule())
    }

    private var reducedAccuracyWarningBanner: some View {
        Button {
            appState.sensorManager.requestFullAccuracyIfNeeded()
        } label: {
            HStack {
                Image(systemName: "location.slash.fill")
                Text("GPS en précision réduite — Touche pour activer la Position Exacte")
                    .font(.caption.bold())
                Spacer()
            }
            .foregroundStyle(.black)
            .padding(9)
            .background(.orange, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var healthBadge: some View {
        let accText = appState.currentGPSAccuracyMeters.map { "±\(Int($0.rounded()))m" } ?? "GPS"
        let (label, color): (String, Color) = switch appState.trackingHealth {
        case .nominal: (accText, .green)
        case .degradedAccuracy: (accText, .yellow)
        case .deadReckoning: ("TUNNEL", .orange)
        case .lost: ("PERDU", .red)
        }
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.black.opacity(0.82), in: Capsule())
    }

    @ViewBuilder
    private var liveChronoStrip: some View {
        switch appState.liveSegmentState {
        case .running(let elapsed, _, let delta):
            HStack {
                Label(String(format: "%.2f s", elapsed), systemImage: "stopwatch.fill")
                    .font(.subheadline.bold().monospacedDigit())
                    .foregroundStyle(.white)
                Spacer()
                if let delta {
                    Text(String(format: "%+.2f s vs PB", delta))
                        .font(.subheadline.bold().monospacedDigit())
                        .foregroundStyle(delta <= 0 ? .green : .red)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        case .finished(let run):
            HStack {
                Label(String(format: "CHRONO : %.2f s", run.totalTimeSeconds), systemImage: "flag.checkered")
                    .font(.subheadline.bold().monospacedDigit())
                    .foregroundStyle(.green)
                Spacer()
                Text(String(format: "Moy %.0f km/h", run.averageSpeedMPS * 3.6))
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 12))
        default:
            EmptyView()
        }
    }

    // MARK: - Compact Floating Bottom Control Deck

    private var bottomCompactDeck: some View {
        VStack(spacing: 8) {
            // Source selector only shown when stopped so the driving map stays clean while moving!
            if !appState.isDrivingActive {
                Picker("Source", selection: $appState.driveSource) {
                    ForEach(ActiveDriveSource.allCases, id: \.self) { src in
                        Text(src == .dryRun ? "Simulation (Dry-Run)" : "GPS Réel").tag(src)
                    }
                }
                .pickerStyle(.segmented)

                if appState.driveSource == .dryRun {
                    HStack {
                        Text("Vitesse sim.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { mult in
                            Button("\(mult == floor(mult) ? "\(Int(mult))" : String(format: "%.1f", mult))x") {
                                appState.dryRunSpeedMultiplier = mult
                            }
                            .font(.caption2.bold())
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                appState.dryRunSpeedMultiplier == mult ? Color.yellow : Color.white.opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(appState.dryRunSpeedMultiplier == mult ? .black : .white)
                        }
                    }
                }
            }

            // Speed + Quick Actions Row
            HStack(spacing: 10) {
                // Speed Pill
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("\(Int((appState.currentSpeedMPS * 3.6).rounded()))")
                        .font(.system(size: 32, weight: .black, design: .monospaced))
                        .foregroundStyle(.white)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("km/h")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        if let pkg = appState.activePackage {
                            Text(String(format: "%.1f km", max(0, (pkg.totalLengthMeters - appState.currentDistanceS)) / 1000.0))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.cyan)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

                Spacer(minLength: 2)

                // Quick actions
                Button {
                    showQuickWaypointSheet = true
                } label: {
                    Label("+ Call", systemImage: "mappin.and.ellipse")
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)

                Button {
                    Task { await appState.dropQuickRecceTag(type: .bump, note: "Bosse marquée manuellement") }
                } label: {
                    Text("Bosse")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .tint(.orange)

                Button {
                    appState.sensorManager.recalibrateMount()
                } label: {
                    Image(systemName: "gyroscope")
                        .font(.caption.bold())
                        .padding(.vertical, 9)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.bordered)
                .tint(appState.calibrationStatus.state == .mountDisturbed ? .red : .gray)
            }

            // Start / Stop Button
            Button {
                if appState.isDrivingActive {
                    appState.stopDriving()
                } else {
                    isMapMode = true
                    followVehicleCamera = true
                    appState.startDriving()
                    recenter3DCamera(animated: true)
                }
            } label: {
                Label(
                    appState.isDrivingActive ? "ARRÊTER LE COPILOTE" : "DÉMARRER LE COPILOTE",
                    systemImage: appState.isDrivingActive ? "stop.fill" : "play.fill"
                )
                .font(.headline.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(appState.isDrivingActive ? .red : .green)
        }
        .padding(12)
        .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(.white.opacity(0.16), lineWidth: 1))
    }

    private func cornerCoordinates(for note: PaceNote, in samples: [RoadSample]) -> [CLLocationCoordinate2D] {
        samples
            .filter { $0.s >= note.distanceStart && $0.s <= note.distanceEnd }
            .map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
    }
}
