import Charts
import SwiftUI
import UniformTypeIdentifiers

/// Strava/AiM-style Sessions History & Global Telemetry Tab ("Sessions").
struct SessionsHistoryView: View {
    enum SessionFilter: String, CaseIterable, Identifiable {
        case all = "Toutes"
        case favorites = "Favoris ★"
        case withBPM = "BPM"
        case withOBD = "OBD-II"
        var id: String { rawValue }
    }

    enum SessionSort: String, CaseIterable, Identifiable {
        case recent = "Récentes"
        case maxSpeed = "V. Max"
        case distance = "Distance"
        case maxG = "G Max"
        case score = "Score"
        var id: String { rawValue }
    }

    @Bindable var appState: RallyAppState
    @State private var showImporter = false
    @State private var selectedSessionId: UUID?
    @State private var sessionToDelete: DriveSessionRecord?
    @State private var searchText: String = ""
    @State private var selectedFilter: SessionFilter = .all
    @State private var selectedSort: SessionSort = .recent

    private var filteredSessions: [DriveSessionRecord] {
        var list = appState.sessions
        switch selectedFilter {
        case .all: break
        case .favorites: list = list.filter { $0.isFavorite == true }
        case .withBPM: list = list.filter { $0.maxBPM != nil }
        case .withOBD: list = list.filter { $0.maxRPM != nil }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            list = list.filter {
                $0.title.lowercased().contains(q)
                    || ($0.notes?.lowercased().contains(q) ?? false)
                    || $0.sensorSourceLabel.lowercased().contains(q)
            }
        }
        switch selectedSort {
        case .recent: list.sort { $0.startedAt > $1.startedAt }
        case .maxSpeed: list.sort { $0.maxSpeedKmh > $1.maxSpeedKmh }
        case .distance: list.sort { $0.distanceMeters > $1.distanceMeters }
        case .maxG: list.sort { $0.maxCombinedG > $1.maxCombinedG }
        case .score: list.sort { $0.effectiveDrivingScore > $1.effectiveDrivingScore }
        }
        return list
    }

    var body: some View {
        NavigationStack {
            List {
                // Fitbit / BLE Sensor Quick Status Card (isolated so live BPM never churns the whole List!)
                Section {
                    FitbitLiveStatusCard(appState: appState)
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

                // Lifetime Stats Summary (6-tile Dashboard + Recent Activity Chart)
                let summary = appState.lifetimeSessionsSummary
                Section("Statistiques globales") {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        lifetimeTile(title: "Trajets", value: "\(summary.totalSessions)", color: appState.hudConfig.accentTheme.color)
                        lifetimeTile(title: "Distance", value: String(format: "%.1f km", summary.totalDistanceKm), color: .white)
                        lifetimeTile(title: "Temps", value: formatTotalDuration(summary.totalDurationSeconds), color: .cyan)
                        lifetimeTile(title: "Dénivelé +", value: "+\(summary.totalElevationGainM)m", color: .green)
                        lifetimeTile(title: "V. Max", value: "\(Int(summary.bestMaxSpeedKmh.rounded())) km/h", color: .orange)
                        lifetimeTile(title: "Score moy.", value: summary.totalSessions > 0 ? "\(summary.averageDrivingScore)/100" : "—", color: .yellow)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 4, trailing: 12))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                    if !appState.sessions.isEmpty {
                        recentActivityChart(sessions: Array(appState.sessions.prefix(8).reversed()))
                            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 6, trailing: 12))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }

                // Filter Chips
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(SessionFilter.allCases) { f in
                                let active = (selectedFilter == f)
                                Button {
                                    selectedFilter = f
                                } label: {
                                    Text(f.rawValue)
                                        .font(.caption.bold())
                                        .foregroundStyle(active ? .black : .white)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(
                                            active ? appState.hudConfig.accentTheme.color : Color.white.opacity(0.10),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                // Recorded Sessions History (Strava Feed)
                let visible = filteredSessions
                Section("Historique des trajets (\(visible.count))") {
                    if visible.isEmpty {
                        ContentUnavailableView(
                            "Aucune session trouvée",
                            systemImage: "chart.xyaxis.line",
                            description: Text("Lance un trajet ou ajuste tes filtres pour afficher tes courbes vitesse, forces G, RPM et BPM.")
                        )
                    } else {
                        ForEach(Array(visible.enumerated()), id: \.element.id) { idx, session in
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
                            .swipeActions(edge: .leading) {
                                Button {
                                    appState.toggleFavoriteSession(id: session.id)
                                } label: {
                                    Label(session.isFavorite == true ? "Retirer" : "Favori", systemImage: "star.fill")
                                }
                                .tint(.yellow)
                            }
                            .swipeActions(edge: .trailing) {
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
            .searchable(text: $searchText, prompt: "Rechercher une session...")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        ForEach(SessionSort.allCases) { s in
                            Button {
                                selectedSort = s
                            } label: {
                                HStack {
                                    Text(s.rawValue)
                                    if selectedSort == s { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.circle")
                    }
                    .accessibilityLabel("Trier les sessions")
                }
            }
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
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.subheadline.weight(.black).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private func recentActivityChart(sessions: [DriveSessionRecord]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Vitesse max récente (km/h)")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            Chart(Array(sessions.enumerated()), id: \.element.id) { idx, s in
                BarMark(
                    x: .value("Session", "#\(idx + 1)"),
                    y: .value("km/h", s.maxSpeedKmh)
                )
                .foregroundStyle(appState.hudConfig.accentTheme.color.gradient)
                .cornerRadius(4)
            }
            .chartYAxis(.hidden)
            .frame(height: 62)
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private func formatTotalDuration(_ seconds: Double) -> String {
        let totalMins = Int(seconds / 60.0)
        let hrs = totalMins / 60
        let mins = totalMins % 60
        return hrs > 0 ? "\(hrs)h\(String(format: "%02d", mins))" : "\(mins) min"
    }

    private func sessionCard(_ session: DriveSessionRecord) -> some View {
        let score = session.effectiveDrivingScore
        let scoreColor: Color = score >= 82 ? .green : (score >= 68 ? .yellow : .orange)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if session.isFavorite == true {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.yellow)
                        }
                        Text(session.title)
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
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
                Text("\(score)/100")
                    .font(.system(size: 10, weight: .black).monospacedDigit())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(scoreColor, in: Capsule())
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
                if session.elevationGainMeters > 0 {
                    miniStat("D+", "+\(session.elevationGainMeters)", .green)
                }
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

// MARK: - Isolated Fitbit Live Status Card (Prevents 10 Hz BPM invalidating History List)

private struct FitbitLiveStatusCard: View {
    let appState: RallyAppState

    var body: some View {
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
}

// MARK: - Lightweight Speed-Colored Route Canvas (Batched 3-Path GPU Draw, Downsampled)

private struct SessionMiniRouteCanvas: View {
    let samples: [DriveSessionSample]

    var body: some View {
        Canvas { ctx, size in
            guard samples.count >= 2 else { return }
            let strideStep = max(1, samples.count / 70)
            var reduced: [DriveSessionSample] = []
            reduced.reserveCapacity(min(samples.count, 72))
            var idx = 0
            while idx < samples.count {
                reduced.append(samples[idx])
                idx += strideStep
            }
            if let last = samples.last, (samples.count - 1) % strideStep != 0 {
                reduced.append(last)
            }
            guard reduced.count >= 2 else { return }

            let pad: CGFloat = 12
            var minLat = Double.greatestFiniteMagnitude, maxLat = -Double.greatestFiniteMagnitude
            var minLon = Double.greatestFiniteMagnitude, maxLon = -Double.greatestFiniteMagnitude
            var maxSpd = 20.0
            for s in reduced {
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

            var cyanPath = Path()
            var greenPath = Path()
            var orangePath = Path()

            var prevPt = point(for: reduced[0])
            for i in 1..<reduced.count {
                let nextPt = point(for: reduced[i])
                let ratio = min(1.0, max(0.0, reduced[i].speedKmh / maxSpd))
                if ratio > 0.72 {
                    orangePath.move(to: prevPt)
                    orangePath.addLine(to: nextPt)
                } else if ratio > 0.42 {
                    greenPath.move(to: prevPt)
                    greenPath.addLine(to: nextPt)
                } else {
                    cyanPath.move(to: prevPt)
                    cyanPath.addLine(to: nextPt)
                }
                prevPt = nextPt
            }

            let style = StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
            ctx.stroke(cyanPath, with: .color(.cyan), style: style)
            ctx.stroke(greenPath, with: .color(.green), style: style)
            ctx.stroke(orangePath, with: .color(.orange), style: style)

            let startPt = point(for: reduced[0])
            ctx.fill(Path(ellipseIn: CGRect(x: startPt.x - 4, y: startPt.y - 4, width: 8, height: 8)), with: .color(.green))
            let endPt = point(for: reduced[reduced.count - 1])
            ctx.fill(Path(ellipseIn: CGRect(x: endPt.x - 4, y: endPt.y - 4, width: 8, height: 8)), with: .color(.red))
        }
    }
}
