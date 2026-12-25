import SwiftUI
import UniformTypeIdentifiers

/// Strava-style Sessions History & Global Telemetry Tab ("Sessions").
struct SessionsHistoryView: View {
    @Bindable var appState: RallyAppState
    @State private var showImporter = false
    @State private var selectedSessionId: UUID?
    @State private var sessionToDelete: DriveSessionRecord?

    var body: some View {
        NavigationStack {
            List {
                // Fitbit / BLE Sensor Quick Status Card
                Section {
                    Button {
                        appState.showSensorsSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Circle()
                                    .fill((appState.wearableManager.connectionState.isConnected ? Color.green : Color.red).opacity(0.18))
                                    .frame(width: 40, height: 40)
                                Image(systemName: "heart.fill")
                                    .foregroundStyle(appState.wearableManager.connectionState.isConnected ? .green : .red)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(appState.wearableManager.connectionState.isConnected ? "Capteur connecté" : "Connecter Fitbit / Capteur BLE")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(appState.currentBPM.map { "\($0) BPM en direct • \(appState.currentHeartRateZone?.labelFR ?? "")" } ?? "BPM live, GPS externe 25 Hz & import TCX")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sessionsConnectSensorButton")
                }

                // Start/Stop Free Session & Import Controls
                Section {
                    HStack(spacing: 8) {
                        Button {
                            if appState.isRecordingFreeSession {
                                appState.stopFreeSession()
                            } else {
                                appState.startFreeSession()
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: appState.isRecordingFreeSession ? "stop.fill" : "record.circle.fill")
                                Text(appState.isRecordingFreeSession ? "Arrêter session" : "Démarrer session")
                            }
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(appState.isRecordingFreeSession ? .red : .green)
                        .accessibilityIdentifier("toggleFreeSessionButton")

                        Button {
                            showImporter = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "square.and.arrow.down")
                                Text("Importer")
                            }
                            .font(.caption.bold())
                            .foregroundStyle(appState.hudConfig.accentTheme.color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .tint(appState.hudConfig.accentTheme.color)
                        .accessibilityIdentifier("importSessionButton")
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                // Lifetime Stats Summary
                let summary = appState.lifetimeSessionsSummary
                Section("Statistiques globales") {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        lifetimeTile(title: "Trajets", value: "\(summary.totalSessions)", color: appState.hudConfig.accentTheme.color)
                        lifetimeTile(title: "Distance", value: String(format: "%.1f km", summary.totalDistanceKm), color: .white)
                        lifetimeTile(title: "V. Max", value: "\(Int(summary.bestMaxSpeedKmh.rounded())) km/h", color: .orange)
                        lifetimeTile(title: "G Max", value: String(format: "%.2f G", summary.bestCombinedG), color: .yellow)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                // Recorded Sessions History (Strava Feed)
                Section("Historique des trajets (\(appState.sessions.count))") {
                    if appState.sessions.isEmpty {
                        ContentUnavailableView(
                            "Aucune session enregistrée",
                            systemImage: "chart.xyaxis.line",
                            description: Text("Lance un trajet ou une session libre pour voir tes courbes vitesse, forces G et BPM.")
                        )
                    } else {
                        ForEach(Array(appState.sessions.enumerated()), id: \.element.id) { idx, session in
                            Button {
                                selectedSessionId = session.id
                            } label: {
                                sessionCard(session)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("sessionCard_\(idx)")
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .swipeActions {
                                Button(role: .destructive) {
                                    sessionToDelete = session
                                } label: {
                                    Label("Supprimer", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Sessions")
            .navigationDestination(item: $selectedSessionId) { sid in
                SessionDetailReplayView(appState: appState, sessionId: sid)
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [UTType(filenameExtension: "gpx") ?? .xml, UTType(filenameExtension: "tcx") ?? .xml, .xml],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    appState.importSessionFile(url: url)
                }
            }
            .confirmationDialog(
                "Supprimer cette session ?",
                isPresented: Binding(
                    get: { sessionToDelete != nil },
                    set: { if !$0 { sessionToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Supprimer", role: .destructive) {
                    if let s = sessionToDelete {
                        appState.deleteSession(id: s.id)
                    }
                    sessionToDelete = nil
                }
                Button("Annuler", role: .cancel) {
                    sessionToDelete = nil
                }
            }
        }
    }

    private func lifetimeTile(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.weight(.black).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private func sessionCard(_ session: DriveSessionRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.title)
                        .font(.headline.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(Self.dateFormatter.string(from: session.startedAt))
                        Text("•")
                        Text(session.sensorSourceLabel)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }

            // Fast GPU Mini-Route Preview Canvas colored by speed
            SessionMiniRouteCanvas(samples: session.samples)
                .frame(height: 82)
                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.10), lineWidth: 1))

            // Compact Stats Strip
            HStack(spacing: 10) {
                miniStat("Dist", String(format: "%.1f km", session.distanceMeters / 1000.0), .white)
                miniStat("Moy", "\(Int(session.averageSpeedKmh.rounded()))", .cyan)
                miniStat("Max", "\(Int(session.maxSpeedKmh.rounded()))", .orange)
                miniStat("G max", String(format: "%.1f", session.maxCombinedG), .yellow)
                if let maxBPM = session.maxBPM {
                    miniStat("BPM", "\(maxBPM)", .red)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.12), lineWidth: 1))
    }

    private func miniStat(_ label: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.black).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.locale = Locale(identifier: "fr_FR")
        return f
    }()
}

// MARK: - Lightweight Speed-Colored Route Canvas (Zero MapKit List Overhead)

private struct SessionMiniRouteCanvas: View {
    let samples: [DriveSessionSample]

    var body: some View {
        Canvas { ctx, size in
            guard samples.count >= 2 else { return }
            let pad: CGFloat = 12
            var minLat = Double.greatestFiniteMagnitude, maxLat = -Double.greatestFiniteMagnitude
            var minLon = Double.greatestFiniteMagnitude, maxLon = -Double.greatestFiniteMagnitude
            var maxSpd = 20.0
            for s in samples {
                minLat = min(minLat, s.latitude); maxLat = max(maxLat, s.latitude)
                minLon = min(minLon, s.longitude); maxLon = max(maxLon, s.longitude)
                maxSpd = max(maxSpd, s.speedKmh)
            }
            let latSpan = max(1e-5, maxLat - minLat)
            let lonSpan = max(1e-5, maxLon - minLon)
            let drawW = max(10, size.width - pad * 2)
            let drawH = max(10, size.height - pad * 2)
            let scale = min(drawW / CGFloat(lonSpan), drawH / CGFloat(latSpan))
            let offsetX = pad + (drawW - CGFloat(lonSpan) * scale) * 0.5
            let offsetY = pad + (drawH - CGFloat(latSpan) * scale) * 0.5

            func point(for s: DriveSessionSample) -> CGPoint {
                CGPoint(
                    x: offsetX + CGFloat(s.longitude - minLon) * scale,
                    y: size.height - (offsetY + CGFloat(s.latitude - minLat) * scale)
                )
            }

            for i in 1..<samples.count {
                let p0 = point(for: samples[i - 1])
                let p1 = point(for: samples[i])
                var path = Path()
                path.move(to: p0)
                path.addLine(to: p1)
                let ratio = min(1.0, max(0.0, samples[i].speedKmh / maxSpd))
                let color: Color = ratio > 0.72 ? .orange : (ratio > 0.42 ? .green : .cyan)
                ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round))
            }

            if let first = samples.first {
                let pt = point(for: first)
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)), with: .color(.green))
            }
            if let last = samples.last {
                let pt = point(for: last)
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8)), with: .color(.red))
            }
        }
    }
}
