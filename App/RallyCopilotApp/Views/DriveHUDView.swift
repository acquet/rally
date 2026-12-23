import AudioCoDriver
import CoreGeo
import PaceNoteEngine
import SensorFusion
import SwiftUI
import Telemetry

struct DriveHUDView: View {
    @Bindable var appState: RallyAppState
    @State private var showQuickWaypointSheet = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 12) {
                // Active Project Header + GPS / Dry-Run selector
                HStack {
                    Label(appState.activeProject?.name ?? "Aucun projet", systemImage: "folder.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(.cyan)
                        .lineLimit(1)
                    Spacer()
                    healthBadge
                }

                Picker("Source", selection: $appState.driveSource) {
                    ForEach(ActiveDriveSource.allCases, id: \.self) { src in
                        Text(src == .dryRun ? "Dry-Run" : "GPS Réel").tag(src)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(appState.isDrivingActive)

                if appState.locationPermissionDenied && appState.driveSource == .liveGPS {
                    Text("Autorisation GPS refusée — active Localisation dans Réglages iOS > RallyCopilot.")
                        .font(.caption.bold())
                        .foregroundStyle(.black)
                        .padding(10)
                        .frame(maxWidth: .infinity)
                        .background(.orange, in: RoundedRectangle(cornerRadius: 10))
                }

                if let err = appState.lastErrorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if appState.thermalState == .critical {
                    Text("MODE THERMIQUE MINIMAL — GPS & AUDIO ACTIFS")
                        .font(.caption.bold())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(.orange.opacity(0.18), in: Capsule())
                }

                // Active spoken call banner (cyan for Custom Waypoint Calls, yellow for PaceNotes)
                if let banner = appState.activeSpokenBanner {
                    HStack(spacing: 10) {
                        Image(systemName: banner.isCustomWaypointCall ? "mappin.and.ellipse" : "waveform")
                            .font(.title3.bold())
                            .foregroundStyle(banner.isCustomWaypointCall ? .cyan : .yellow)
                        Text(banner.text)
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Spacer()
                        if banner.wasCompressedForUrgency {
                            Text("URGENT")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.red, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(12)
                    .background(
                        (banner.isCustomWaypointCall ? Color.cyan : Color.yellow).opacity(0.18),
                        in: RoundedRectangle(cornerRadius: 14)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(banner.isCustomWaypointCall ? .cyan : .yellow, lineWidth: 1.5)
                    )
                }

                // Primary Giant Card (PaceNote OR Nearest Custom Waypoint for Waypoint-Only Projects!)
                primaryCard

                // Phase 5 Live Segment Chrono Bar (Session mode only, hidden in Open Road mode!)
                if appState.audioConfig.drivingMode == .closedSession {
                    liveChronoStrip
                }

                // Next corner preview strip
                if let nextNote = appState.nextPaceNotePreview {
                    HStack {
                        Text("ENSUITE")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Image(systemName: RallyTheme.arrowSystemName(direction: nextNote.direction, severity: nextNote.severity))
                            .foregroundStyle(RallyTheme.color(for: nextNote.severity))
                        Text(nextNote.spokenText)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }

                // Telemetry & Quick Actions Row
                HStack(spacing: 12) {
                    speedCard
                    quickActionsColumn
                }

                // Start / Stop & Dry-Run Speed
                bottomDriveControls
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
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

    // MARK: - Subviews

    private var healthBadge: some View {
        let accText = appState.currentGPSAccuracyMeters.map { "±\(Int($0.rounded()))m" } ?? "GPS"
        let (label, color): (String, Color) = switch appState.trackingHealth {
        case .nominal: (accText, .green)
        case .degradedAccuracy: (accText, .yellow)
        case .deadReckoning: ("TUNNEL", .orange)
        case .lost: ("PERDU", .red)
        }
        return Text(appState.audioConfig.drivingMode == .openRoad ? "ROUTE • \(label)" : "SESSION • \(label)")
            .font(.caption2.bold())
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(color.opacity(0.18), in: Capsule())
    }

    private var primaryCard: some View {
        Group {
            if let note = appState.upcomingPaceNote {
                paceNoteCard(note)
            } else if let nearest = appState.nearestUpcomingCustomWaypoint {
                // Dedicated Waypoint-Only Project HUD card!
                let cat = nearest.waypoint.calls.first?.category ?? .paceNote
                let accent = RallyTheme.color(for: cat)
                VStack(spacing: 12) {
                    HStack {
                        Image(systemName: RallyTheme.iconName(for: cat))
                            .font(.system(size: 46))
                            .foregroundStyle(accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("PROCHAIN CALL PERSO")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                            Text(nearest.waypoint.title ?? nearest.waypoint.calls.first?.spokenText ?? "Waypoint")
                                .font(.title3.bold())
                                .foregroundStyle(.white)
                                .lineLimit(2)
                        }
                        Spacer()
                        Text("\(Int(nearest.distanceMeters.rounded())) m")
                            .font(.system(size: 32, weight: .heavy, design: .monospaced))
                            .foregroundStyle(accent)
                    }
                    if let firstText = nearest.waypoint.calls.first?.spokenText {
                        Text("« \(firstText) »")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(18)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(accent.opacity(0.65), lineWidth: 2))
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "road.lanes")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text(appState.activeProject?.name ?? "Aucun projet")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("\(appState.activeCustomWaypoints.count) waypoint(s) vocal actif(s). Appuie sur Démarrer.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 165)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
            }
        }
    }

    private func paceNoteCard(_ note: PaceNote) -> some View {
        let accent = RallyTheme.color(for: note.severity)
        let dist = Int((appState.distanceToUpcomingNote ?? 0.0).rounded())

        return VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                    .font(.system(size: 70, weight: .black))
                    .foregroundStyle(accent)

                VStack(alignment: .leading, spacing: 4) {
                    Text(note.severity == .hairpin ? "ÉPINGLE" : note.notationValue)
                        .font(.system(size: note.severity == .hairpin ? 38 : 60, weight: .black, design: .rounded))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)

                    Text(note.direction == .left ? "GAUCHE" : "DROITE")
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 4) {
                    Text("\(dist) m")
                        .font(.system(size: 32, weight: .heavy, design: .monospaced))
                        .foregroundStyle(.white)

                    if note.brakingLevel == .hardBrake || note.brakingLevel == .brake {
                        Text(note.brakingLevel == .hardBrake ? "GROS FREIN" : "FREIN")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(note.brakingLevel == .hardBrake ? .red : .orange, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }

            ProgressView(value: min(1.0, max(0.0, 1.0 - (appState.distanceToUpcomingNote ?? 0.0) / 200.0)))
                .tint(accent)

            if !note.modifiers.isEmpty || !note.blindFlags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(note.modifiers.enumerated()), id: \.offset) { _, mod in
                            Text(RallyTheme.modifierLabelFR(mod))
                                .font(.caption2.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(accent.opacity(0.22), in: Capsule())
                                .foregroundStyle(accent)
                        }
                        if !note.blindFlags.isEmpty {
                            Text("AVEUGLE")
                                .font(.caption2.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.purple.opacity(0.35), in: Capsule())
                                .foregroundStyle(.purple)
                        }
                    }
                }
            }

            Text(note.spokenText)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(accent.opacity(0.65), lineWidth: 2))
    }

    @ViewBuilder
    private var liveChronoStrip: some View {
        switch appState.liveSegmentState {
        case .running(let elapsed, _, let delta):
            HStack {
                Label(String(format: "%.2f s", elapsed), systemImage: "stopwatch.fill")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                Spacer()
                if let delta {
                    Text(String(format: "%+.2f s vs PB", delta))
                        .font(.headline.bold().monospacedDigit())
                        .foregroundStyle(delta <= 0 ? .green : .red)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        case .finished(let run):
            HStack {
                Label(String(format: "CHRONO : %.2f s", run.totalTimeSeconds), systemImage: "flag.checkered")
                    .font(.headline.bold().monospacedDigit())
                    .foregroundStyle(.green)
                Spacer()
                Text(String(format: "Moy %.0f km/h", run.averageSpeedMPS * 3.6))
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
        default:
            EmptyView()
        }
    }

    private var speedCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("VITESSE")
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(Int((appState.currentSpeedMPS * 3.6).rounded()))")
                    .font(.system(size: 42, weight: .black, design: .monospaced))
                    .foregroundStyle(.white)
                Text("km/h")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if let pkg = appState.activePackage {
                    Text(String(format: "%.2f/%.2f km", appState.currentDistanceS / 1000.0, pkg.totalLengthMeters / 1000.0))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if appState.detectedRecceCountThisDrive > 0 {
                    Text("Recce: \(appState.detectedRecceCountThisDrive)")
                        .font(.caption2.bold())
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    }

    private var quickActionsColumn: some View {
        VStack(spacing: 6) {
            Button {
                showQuickWaypointSheet = true
            } label: {
                Label("+ Call ici", systemImage: "mappin.and.ellipse")
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)

            HStack(spacing: 6) {
                Button {
                    Task { await appState.dropQuickRecceTag(type: .bump, note: "Bosse marquée manuellement") }
                } label: {
                    Text("Bosse")
                        .font(.caption2.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.bordered)
                .tint(.orange)

                Button {
                    appState.sensorManager.recalibrateMount()
                } label: {
                    Image(systemName: "gyroscope")
                        .font(.caption.bold())
                        .padding(.vertical, 7)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.bordered)
                .tint(appState.calibrationStatus.state == .mountDisturbed ? .red : .gray)
            }
        }
        .frame(width: 145)
    }

    private var bottomDriveControls: some View {
        VStack(spacing: 8) {
            if appState.driveSource == .dryRun {
                HStack {
                    Text("Vitesse simulation")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { mult in
                        Button("\(mult == floor(mult) ? "\(Int(mult))" : String(format: "%.1f", mult))x") {
                            appState.dryRunSpeedMultiplier = mult
                        }
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            appState.dryRunSpeedMultiplier == mult ? Color.yellow : Color.white.opacity(0.12),
                            in: Capsule()
                        )
                        .foregroundStyle(appState.dryRunSpeedMultiplier == mult ? .black : .white)
                    }
                }
            }

            Button {
                if appState.isDrivingActive {
                    appState.stopDriving()
                } else {
                    appState.startDriving()
                }
            } label: {
                Label(
                    appState.isDrivingActive ? "ARRÊTER LE COPILOTE" : "DÉMARRER LE COPILOTE",
                    systemImage: appState.isDrivingActive ? "stop.fill" : "play.fill"
                )
                .font(.headline.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(appState.isDrivingActive ? .red : .green)
        }
    }
}
