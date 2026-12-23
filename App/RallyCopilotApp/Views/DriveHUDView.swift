import AudioCoDriver
import CoreGeo
import PaceNoteEngine
import SensorFusion
import SwiftUI

struct DriveHUDView: View {
    @Bindable var appState: RallyAppState
    @State private var showQuickWaypointSheet = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 14) {
                topStatusBar

                if appState.thermalState == .critical {
                    Text("MODE THERMIQUE MINIMAL — GPS & AUDIO ACTIFS")
                        .font(.caption.bold())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(.orange.opacity(0.18), in: Capsule())
                }

                // Active spoken call banner (cyan/gold highlight for Custom Waypoint Calls)
                if let banner = appState.activeSpokenBanner {
                    HStack(spacing: 10) {
                        Image(systemName: banner.isCustomWaypointCall ? "mappin.and.ellipse" : "waveform")
                            .font(.title3.bold())
                            .foregroundStyle(banner.isCustomWaypointCall ? .cyan : .yellow)
                        Text(banner.text)
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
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

                // Primary Giant Corner Card
                primaryCornerCard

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
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }

                // Telemetry & Controls Row
                HStack(spacing: 12) {
                    speedCard
                    quickActionsColumn
                }

                // Start / Stop & Dry-Run Speed
                bottomDriveControls
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .sheet(isPresented: $showQuickWaypointSheet) {
            let coord = appState.currentCoordinate
                ?? appState.activePackage?.origin
                ?? GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
            CustomWaypointEditorSheet(
                coordinate: coord,
                defaultHeading: appState.currentHeadingDegrees,
                existingWaypoint: nil,
                hasActiveRoute: appState.activePackage != nil,
                onPreviewSpeech: { appState.audioOutput.previewText($0) },
                onSave: { wp, attachToRoute in
                    Task {
                        await appState.saveCustomWaypoint(wp, attachToActiveRoute: attachToRoute)
                    }
                },
                onDelete: nil
            )
        }
    }

    // MARK: - Subviews

    private var topStatusBar: some View {
        HStack(spacing: 8) {
            Picker("Source", selection: $appState.driveSource) {
                ForEach(ActiveDriveSource.allCases, id: \.self) { src in
                    Text(src == .dryRun ? "Dry-Run" : "GPS Réel").tag(src)
                }
            }
            .pickerStyle(.segmented)
            .disabled(appState.isDrivingActive)

            healthBadge
        }
    }

    private var healthBadge: some View {
        let (label, color): (String, Color) = switch appState.trackingHealth {
        case .nominal: ("OK", .green)
        case .degradedAccuracy: ("GPS ±", .yellow)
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

    private var primaryCornerCard: some View {
        Group {
            if let note = appState.upcomingPaceNote {
                let accent = RallyTheme.color(for: note.severity)
                let dist = Int((appState.distanceToUpcomingNote ?? 0.0).rounded())

                VStack(spacing: 12) {
                    HStack(alignment: .center, spacing: 18) {
                        Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                            .font(.system(size: 74, weight: .black))
                            .foregroundStyle(accent)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(note.severity == .hairpin ? "ÉPINGLE" : note.notationValue)
                                .font(.system(size: note.severity == .hairpin ? 40 : 64, weight: .black, design: .rounded))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)

                            Text(note.direction == .left ? "GAUCHE" : "DROITE")
                                .font(.title2.bold())
                                .foregroundStyle(.white)
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 4) {
                            Text("\(dist) m")
                                .font(.system(size: 34, weight: .heavy, design: .monospaced))
                                .foregroundStyle(.white)

                            if note.brakingLevel == .hardBrake || note.brakingLevel == .brake {
                                Text(note.brakingLevel == .hardBrake ? "GROS FREIN" : "FREIN")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(note.brakingLevel == .hardBrake ? .red : .orange, in: Capsule())
                                    .foregroundStyle(.white)
                            }
                        }
                    }

                    // Countdown progress bar (200 m -> 0 m)
                    ProgressView(value: min(1.0, max(0.0, 1.0 - (appState.distanceToUpcomingNote ?? 0.0) / 200.0)))
                        .tint(accent)

                    // Modifiers & blind flags strip
                    if !note.modifiers.isEmpty || !note.blindFlags.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(note.modifiers.enumerated()), id: \.offset) { _, mod in
                                    Text(RallyTheme.modifierLabelFR(mod))
                                        .font(.caption.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(accent.opacity(0.22), in: Capsule())
                                        .foregroundStyle(accent)
                                }
                                if !note.blindFlags.isEmpty {
                                    Text("AVEUGLE")
                                        .font(.caption.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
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
                .padding(18)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20))
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(accent.opacity(0.65), lineWidth: 2)
                )
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "road.lanes")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text(appState.activePackage?.name ?? "Aucun trajet chargé")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("Appuie sur Démarrer pour lancer le copilote.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 190)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 20))
            }
        }
    }

    private var speedCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("VITESSE")
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(Int((appState.currentSpeedMPS * 3.6).rounded()))")
                    .font(.system(size: 44, weight: .black, design: .monospaced))
                    .foregroundStyle(.white)
                Text("km/h")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            if let pkg = appState.activePackage {
                Text(String(format: "%.2f / %.2f km", appState.currentDistanceS / 1000.0, pkg.totalLengthMeters / 1000.0))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
    }

    private var quickActionsColumn: some View {
        VStack(spacing: 8) {
            Button {
                showQuickWaypointSheet = true
            } label: {
                Label("+ Call ici", systemImage: "mappin.and.ellipse")
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)

            Button {
                appState.sensorManager.recalibrateMount()
            } label: {
                let calText: String = switch appState.calibrationStatus.state {
                case .calibrated: "IMU OK"
                case .mountDisturbed: "IMU BOUGÉ !"
                default: "Calibrer IMU"
                }
                Label(calText, systemImage: "gyroscope")
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.bordered)
            .tint(appState.calibrationStatus.state == .mountDisturbed ? .red : .gray)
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
