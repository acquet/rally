import Charts
import CoreLocation
import MapKit
import SwiftUI
import UniformTypeIdentifiers

/// Strava-style Interactive Session Replay & Telemetry Breakdown:
/// Scrub or play back any recorded drive with synchronized map heatmap, live marker,
/// instant speed/BPM/G/altitude readout, and Swift Charts graphs.
struct SessionDetailReplayView: View {
    enum ReplayMetric: String, CaseIterable, Identifiable {
        case speed = "Vitesse"
        case rpm = "RPM"
        case bpm = "BPM"
        case gForce = "G"
        case altitude = "Alt"

        var id: String { rawValue }
    }

    @Bindable var appState: RallyAppState
    let sessionId: UUID

    @State private var selectedMetric: ReplayMetric = .speed
    @State private var scrubbedIndex: Int = 0
    @State private var isPlaying: Bool = false
    @State private var playbackSpeed: Int = 1
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var showFitbitImporter: Bool = false
    @State private var compareSessionId: UUID?
    @State private var showComparePicker: Bool = false
    @State private var showEditSheet: Bool = false
    @State private var editedTitle: String = ""
    @State private var editedNotes: String = ""
    @State private var cachedHeatmapRuns: [HeatmapPolylineRun] = []
    @State private var cachedChartSamples: [DriveSessionSample] = []
    @State private var cachedCompareChartSamples: [DriveSessionSample] = []

    private struct HeatmapPolylineRun: Identifiable {
        let id: Int
        let color: Color
        let coordinates: [CLLocationCoordinate2D]
    }

    private var session: DriveSessionRecord? {
        appState.sessions.first(where: { $0.id == sessionId })
    }

    private var comparedSession: DriveSessionRecord? {
        guard let cid = compareSessionId else { return nil }
        return appState.sessions.first(where: { $0.id == cid })
    }

    private var comparableSessions: [DriveSessionRecord] {
        appState.sessions.filter { $0.id != sessionId }
    }

    private var activeSample: DriveSessionSample? {
        guard let s = session, !s.samples.isEmpty else { return nil }
        return s.samples[min(max(0, scrubbedIndex), s.samples.count - 1)]
    }

    private var activeComparedSample: DriveSessionSample? {
        guard let ref = comparedSession, let cur = activeSample else { return nil }
        return nearestSample(atDistanceMeters: cur.distanceMeters, in: ref.samples)
    }

    var body: some View {
        Group {
            if let session {
                ScrollView {
                    VStack(spacing: 12) {
                        // 0. Comparison Banner (when comparing 2 sessions)
                        if let cmp = comparedSession {
                            comparisonBanner(sessionA: session, sessionB: cmp)
                        }

                        // 1. Heatmap Map + Synchronized Moving Marker
                        heatmapMap(for: session)
                            .frame(height: 260)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.14), lineWidth: 1))

                        // 2. Live Scrubbed Moment Readout
                        if let sample = activeSample {
                            scrubbedStatsStrip(sample, compared: activeComparedSample)
                        }

                        // 3. Play / Pause + Speed + Timeline Slider
                        replayControls(for: session)

                        // 4. Interactive Swift Charts Graph with Metric Picker
                        metricChartCard(for: session, compared: comparedSession)

                        // 5. Full Session Summary Grid
                        summaryStatsGrid(for: session, compared: comparedSession)

                        // 6. Driving Score + Speed Zones Breakdown + Debrief Notes
                        drivingScoreAndZonesCard(for: session)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .navigationTitle(session.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            appState.toggleFavoriteSession(id: session.id)
                        } label: {
                            Image(systemName: session.isFavorite == true ? "star.fill" : "star")
                                .foregroundStyle(session.isFavorite == true ? .yellow : .white)
                        }
                        .accessibilityLabel("Mettre en favori")

                        Button {
                            editedTitle = session.title
                            editedNotes = session.notes ?? ""
                            showEditSheet = true
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("Modifier notes")
                        .accessibilityIdentifier("editSessionNotesButton")

                        Button {
                            if comparedSession != nil {
                                compareSessionId = nil
                            } else {
                                showComparePicker = true
                            }
                        } label: {
                            Image(systemName: comparedSession != nil ? "square.split.2x1.fill" : "square.split.2x1")
                                .foregroundStyle(comparedSession != nil ? .orange : .white)
                        }
                        .disabled(comparableSessions.isEmpty)
                        .accessibilityLabel("Comparer deux sessions")
                        .accessibilityIdentifier("compareSessionButton")

                        let doc = appState.makeShareableSessionGPX(for: session)
                        ShareLink(item: doc, preview: SharePreview(session.title)) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Exporter GPX")
                    }
                }
                .sheet(isPresented: $showEditSheet) {
                    NavigationStack {
                        Form {
                            Section("Titre du trajet") {
                                TextField("Nom de la session", text: $editedTitle)
                            }
                            Section("Notes de roulage (pneus, météo, ressenti)") {
                                TextField("Ex: Pression 2.1 bar, route humide...", text: $editedNotes, axis: .vertical)
                                    .lineLimit(4...8)
                            }
                            Section {
                                Button {
                                    showEditSheet = false
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                        showFitbitImporter = true
                                    }
                                } label: {
                                    Label("Importer BPM Fitbit (.TCX / .GPX)", systemImage: "heart.text.square")
                                }
                            }
                        }
                        .navigationTitle("Modifier la session")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Annuler") { showEditSheet = false }
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Enregistrer") {
                                    appState.updateSessionMetadata(id: session.id, title: editedTitle, notes: editedNotes)
                                    showEditSheet = false
                                }
                            }
                        }
                    }
                    .preferredColorScheme(.dark)
                    .presentationDetents([.medium])
                }
                .sheet(isPresented: $showComparePicker) {
                    NavigationStack {
                        List(comparableSessions) { candidate in
                            Button {
                                compareSessionId = candidate.id
                                showComparePicker = false
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(candidate.title)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.white)
                                    Text("\(String(format: "%.1f km", candidate.distanceMeters / 1000.0)) • \(formatDuration(candidate.durationSeconds)) • Max \(Int(candidate.maxSpeedKmh.rounded())) km/h")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("comparePick_\(candidate.title)")
                        }
                        .navigationTitle("Comparer avec...")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Annuler") { showComparePicker = false }
                            }
                        }
                    }
                    .preferredColorScheme(.dark)
                    .presentationDetents([.medium, .large])
                }
                .onAppear {
                    fitCamera(to: session.samples)
                    rebuildCachedVisualizationData(for: session, compared: comparedSession)
                }
                .onChange(of: selectedMetric) { _, _ in
                    rebuildHeatmapRuns(for: session)
                }
                .onChange(of: sessionId) { _, _ in
                    fitCamera(to: session.samples)
                    rebuildCachedVisualizationData(for: session, compared: comparedSession)
                }
                .onChange(of: compareSessionId) { _, _ in
                    cachedCompareChartSamples = comparedSession.map { Self.downsampleSamples($0.samples, maxPoints: 180) } ?? []
                }
                .task(id: isPlaying) {
                    guard isPlaying, let s = self.session, s.samples.count > 1 else { return }
                    while !Task.isCancelled && isPlaying {
                        let next = scrubbedIndex + playbackSpeed
                        if next >= s.samples.count - 1 {
                            scrubbedIndex = s.samples.count - 1
                            isPlaying = false
                            break
                        }
                        scrubbedIndex = next
                        try? await Task.sleep(nanoseconds: 140_000_000)
                    }
                }
                .fileImporter(
                    isPresented: $showFitbitImporter,
                    allowedContentTypes: [UTType(filenameExtension: "tcx") ?? .xml, UTType(filenameExtension: "gpx") ?? .xml, .xml],
                    allowsMultipleSelection: false
                ) { result in
                    if case .success(let urls) = result, let url = urls.first {
                        appState.mergeFitbitHeartRate(from: url, into: sessionId)
                    }
                }
            } else {
                ContentUnavailableView("Session introuvable", systemImage: "chart.xyaxis.line")
            }
        }
    }

    private func heatmapMap(for session: DriveSessionRecord) -> some View {
        Map(position: $cameraPosition) {
            if !cachedHeatmapRuns.isEmpty {
                ForEach(cachedHeatmapRuns) { run in
                    MapPolyline(coordinates: run.coordinates)
                        .stroke(run.color, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
            }

            if let first = session.samples.first {
                Annotation("Départ", coordinate: CLLocationCoordinate2D(latitude: first.latitude, longitude: first.longitude)) {
                    Circle().fill(.green).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                }
            }
            if let last = session.samples.last {
                Annotation("Arrivée", coordinate: CLLocationCoordinate2D(latitude: last.latitude, longitude: last.longitude)) {
                    Circle().fill(.red).frame(width: 12, height: 12)
                        .overlay(Circle().stroke(.white, lineWidth: 2))
                }
            }
            if let cmp = comparedSession, cmp.samples.count >= 2 {
                MapPolyline(coordinates: cmp.samples.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                })
                .stroke(.orange.opacity(0.85), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, dash: [6, 4]))

                if let cmpCur = activeComparedSample {
                    Annotation("", coordinate: CLLocationCoordinate2D(latitude: cmpCur.latitude, longitude: cmpCur.longitude)) {
                        ZStack {
                            Circle().fill(Color.orange.opacity(0.30)).frame(width: 22, height: 22)
                            Circle().fill(Color.orange).frame(width: 11, height: 11)
                            Circle().stroke(Color.white, lineWidth: 2).frame(width: 11, height: 11)
                        }
                    }
                }
            }

            if let cur = activeSample {
                Annotation("", coordinate: CLLocationCoordinate2D(latitude: cur.latitude, longitude: cur.longitude)) {
                    ZStack {
                        Circle().fill(Color.white.opacity(0.32)).frame(width: 28, height: 28)
                        Circle().fill(Color.cyan).frame(width: 14, height: 14)
                        Circle().stroke(Color.white, lineWidth: 2.5).frame(width: 14, height: 14)
                    }
                    .shadow(color: .cyan, radius: 6)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .excludingAll))
        .mapControls { }
    }

    private func comparisonBanner(sessionA: DriveSessionRecord, sessionB: DriveSessionRecord) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle().fill(.cyan).frame(width: 7, height: 7)
                    Text(sessionA.title).font(.caption2.bold()).foregroundStyle(.cyan).lineLimit(1)
                }
                HStack(spacing: 5) {
                    Circle().fill(.orange).frame(width: 7, height: 7)
                    Text(sessionB.title).font(.caption2.bold()).foregroundStyle(.orange).lineLimit(1)
                }
            }
            Spacer()
            Button("Arrêter") {
                compareSessionId = nil
            }
            .font(.caption2.bold())
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.14), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.45), lineWidth: 1))
    }

    private func scrubbedStatsStrip(_ s: DriveSessionSample, compared cmp: DriveSessionSample?) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                instantStat(label: "Temps", value: formatDuration(s.timestampOffsetSeconds), color: .white)
                instantStat(label: "Vitesse", value: "\(Int(s.speedKmh.rounded())) km/h", color: .cyan)
                if let rpm = s.rpm {
                    instantStat(label: "RPM", value: "\(rpm)", color: .green)
                } else {
                    instantStat(label: "G", value: String(format: "%.2f", s.combinedG), color: .yellow)
                }
                if let bpm = s.heartRateBPM {
                    let z = HeartRateZone.zone(for: bpm, maxBPM: appState.wearableManager.maxHeartRateBPM)
                    instantStat(label: "BPM", value: "\(bpm) \(z.shortCode)", color: z.color)
                } else if let alt = s.altitudeMeters {
                    instantStat(label: "Alt", value: "\(Int(alt.rounded())) m", color: .white)
                }
            }

            if let cmp {
                let dt = s.timestampOffsetSeconds - cmp.timestampOffsetSeconds
                let dv = s.speedKmh - cmp.speedKmh
                HStack(spacing: 12) {
                    Text(String(format: "Δ Temps %+.1fs", dt))
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(dt <= 0 ? .green : .red)
                    Text(String(format: "Δ Vitesse %+.0f km/h", dv))
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(dv >= 0 ? .green : .red)
                    if let r1 = s.rpm, let r2 = cmp.rpm {
                        Text(String(format: "Δ %+d tr/m", r1 - r2))
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
    }

    private func replayControls(for session: DriveSessionRecord) -> some View {
        let maxIdx = max(1, session.samples.count - 1)
        return VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    if scrubbedIndex >= maxIdx { scrubbedIndex = 0 }
                    isPlaying.toggle()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.callout.bold())
                        .foregroundStyle(.black)
                        .frame(width: 36, height: 36)
                        .background(appState.hudConfig.accentTheme.color, in: Circle())
                }
                .buttonStyle(.plain)

                Slider(
                    value: Binding(
                        get: { Double(scrubbedIndex) },
                        set: { scrubbedIndex = Int($0.rounded()) }
                    ),
                    in: 0...Double(maxIdx),
                    step: 1
                )
                .tint(appState.hudConfig.accentTheme.color)
                .accessibilityIdentifier("sessionReplaySlider")

                Button {
                    playbackSpeed = playbackSpeed == 1 ? 3 : 1
                } label: {
                    Text("\(playbackSpeed)x")
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    private func metricChartCard(for session: DriveSessionRecord, compared cmp: DriveSessionRecord?) -> some View {
        let accent = chartColor(for: selectedMetric)
        return VStack(alignment: .leading, spacing: 10) {
            Picker("Métrique", selection: $selectedMetric) {
                ForEach(ReplayMetric.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            Chart {
                ForEach(cachedChartSamples.isEmpty ? session.samples : cachedChartSamples) { sample in
                    if let val = metricValue(for: sample, metric: selectedMetric) {
                        AreaMark(
                            x: .value("Distance", sample.distanceMeters / 1000.0),
                            y: .value(selectedMetric.rawValue, val)
                        )
                        .foregroundStyle(accent.opacity(cmp == nil ? 0.22 : 0.10))

                        LineMark(
                            x: .value("Distance", sample.distanceMeters / 1000.0),
                            y: .value(selectedMetric.rawValue, val),
                            series: .value("Session", "A")
                        )
                        .foregroundStyle(accent)
                        .lineStyle(StrokeStyle(lineWidth: 2.2))
                    }
                }

                if let cmp {
                    ForEach(cachedCompareChartSamples.isEmpty ? cmp.samples : cachedCompareChartSamples) { sample in
                        if let val = metricValue(for: sample, metric: selectedMetric) {
                            LineMark(
                                x: .value("Distance", sample.distanceMeters / 1000.0),
                                y: .value(selectedMetric.rawValue, val),
                                series: .value("Session", "B")
                            )
                            .foregroundStyle(.orange)
                            .lineStyle(StrokeStyle(lineWidth: 2.0, dash: [5, 4]))
                        }
                    }
                }

                if let cur = activeSample, let val = metricValue(for: cur, metric: selectedMetric) {
                    RuleMark(x: .value("Position", cur.distanceMeters / 1000.0))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineStyle(StrokeStyle(lineWidth: 1.2, dash: [4, 4]))

                    PointMark(
                        x: .value("Position", cur.distanceMeters / 1000.0),
                        y: .value(selectedMetric.rawValue, val)
                    )
                    .foregroundStyle(.white)
                    .symbolSize(60)
                }
            }
            .chartXAxisLabel("km")
            .frame(height: 195)
        }
        .padding(12)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
    }

    private func summaryStatsGrid(for session: DriveSessionRecord, compared cmp: DriveSessionRecord?) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            summaryTile(
                "V. moyenne",
                "\(Int(session.averageSpeedKmh.rounded())) km/h",
                .cyan,
                delta: cmp.map { String(format: "%+.0f", session.averageSpeedKmh - $0.averageSpeedKmh) }
            )
            summaryTile(
                "V. max",
                "\(Int(session.maxSpeedKmh.rounded())) km/h",
                .orange,
                delta: cmp.map { String(format: "%+.0f", session.maxSpeedKmh - $0.maxSpeedKmh) }
            )
            summaryTile(
                "G lat. max",
                String(format: "%.2f G", session.maxLateralG),
                .yellow,
                delta: cmp.map { String(format: "%+.2f", session.maxLateralG - $0.maxLateralG) }
            )
            summaryTile(
                "G frein max",
                String(format: "%.2f G", session.maxBrakingG),
                .red,
                delta: cmp.map { String(format: "%+.2f", session.maxBrakingG - $0.maxBrakingG) }
            )
            summaryTile("BPM moyen", session.averageBPM.map { "\($0) bpm" } ?? "—", .pink, delta: nil)
            summaryTile("RPM max", session.maxRPM.map { "\($0) tr/m" } ?? "—", .green, delta: nil)
            summaryTile("Dénivelé +", "+\(session.elevationGainMeters) m", .green, delta: nil)
            summaryTile(
                "Durée",
                formatDuration(session.durationSeconds),
                .white,
                delta: cmp.map { String(format: "%+.1fs", session.durationSeconds - $0.durationSeconds) }
            )
        }
    }

    private func drivingScoreAndZonesCard(for session: DriveSessionRecord) -> some View {
        let score = session.effectiveDrivingScore
        let scoreColor: Color = score >= 82 ? .green : (score >= 68 ? .yellow : .orange)
        let zones = session.speedZonePercentages
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Score de pilotage")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Text("Fluidité, rythme & maîtrise des forces G")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(score)/100")
                    .font(.title3.weight(.black).monospacedDigit())
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(scoreColor, in: Capsule())
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Répartition des zones de vitesse")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                GeometryReader { geo in
                    HStack(spacing: 2) {
                        if zones.low > 0.01 { RoundedRectangle(cornerRadius: 3).fill(.cyan).frame(width: max(4, geo.size.width * zones.low)) }
                        if zones.medium > 0.01 { RoundedRectangle(cornerRadius: 3).fill(.green).frame(width: max(4, geo.size.width * zones.medium)) }
                        if zones.fast > 0.01 { RoundedRectangle(cornerRadius: 3).fill(.orange).frame(width: max(4, geo.size.width * zones.fast)) }
                        if zones.attack > 0.01 { RoundedRectangle(cornerRadius: 3).fill(.red).frame(width: max(4, geo.size.width * zones.attack)) }
                    }
                }
                .frame(height: 12)

                HStack(spacing: 10) {
                    zoneLegend("<50", zones.low, .cyan)
                    zoneLegend("50-80", zones.medium, .green)
                    zoneLegend("80-110", zones.fast, .orange)
                    zoneLegend(">110", zones.attack, .red)
                }
            }

            if let weather = session.weatherLabel {
                Label(weather, systemImage: "cloud.sun.fill")
                    .font(.caption2.bold())
                    .foregroundStyle(.cyan)
            }
            if let bumps = session.detectedBumpsCount, bumps > 0 {
                Label("\(bumps) bosse\(bumps > 1 ? "s" : "") détectée\(bumps > 1 ? "s" : "") (IMU)", systemImage: "waveform.path.ecg")
                    .font(.caption2.bold())
                    .foregroundStyle(.yellow)
            }
            if let notes = session.notes, !notes.isEmpty {
                Divider().overlay(Color.white.opacity(0.12))
                Text(notes)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .padding(12)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
    }

    private func zoneLegend(_ label: String, _ frac: Double, _ color: Color) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(label) \(Int((frac * 100.0).rounded()))%")
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func instantStat(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.black).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summaryTile(_ title: String, _ value: String, _ color: Color, delta: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                if let delta {
                    Text(delta)
                        .font(.system(size: 10, weight: .black).monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }
            Text(value)
                .font(.headline.weight(.black).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private func metricValue(for s: DriveSessionSample, metric: ReplayMetric) -> Double? {
        switch metric {
        case .speed: return s.speedKmh
        case .rpm: return s.rpm.map(Double.init)
        case .bpm: return s.heartRateBPM.map(Double.init)
        case .gForce: return s.combinedG
        case .altitude: return s.altitudeMeters
        }
    }

    private func chartColor(for metric: ReplayMetric) -> Color {
        switch metric {
        case .speed: return .cyan
        case .rpm: return .green
        case .bpm: return .red
        case .gForce: return .yellow
        case .altitude: return .mint
        }
    }

    private func heatColor(for s: DriveSessionSample, maxSpeed: Double, maxG: Double, maxBPM: Double) -> Color {
        let ratio: Double
        switch selectedMetric {
        case .speed:
            ratio = s.speedKmh / maxSpeed
        case .rpm:
            ratio = Double(s.rpm ?? 2500) / 7000.0
        case .bpm:
            ratio = Double(s.heartRateBPM ?? 90) / maxBPM
        case .gForce:
            ratio = s.combinedG / maxG
        case .altitude:
            ratio = s.speedKmh / maxSpeed
        }
        if ratio > 0.78 { return .red }
        if ratio > 0.55 { return .orange }
        if ratio > 0.35 { return .yellow }
        return .green
    }

    private func rebuildCachedVisualizationData(for session: DriveSessionRecord, compared cmp: DriveSessionRecord?) {
        cachedChartSamples = Self.downsampleSamples(session.samples, maxPoints: 180)
        cachedCompareChartSamples = cmp.map { Self.downsampleSamples($0.samples, maxPoints: 180) } ?? []
        rebuildHeatmapRuns(for: session)
    }

    private func rebuildHeatmapRuns(for session: DriveSessionRecord) {
        let reduced = Self.downsampleSamples(session.samples, maxPoints: 160)
        guard reduced.count >= 2 else {
            cachedHeatmapRuns = []
            return
        }
        let maxSpeed = max(20.0, session.maxSpeedKmh)
        let maxG = max(0.6, session.maxCombinedG)
        let maxBPM = Double(max(120, session.maxBPM ?? 160))

        var runs: [HeatmapPolylineRun] = []
        var currentColor = heatColor(for: reduced[1], maxSpeed: maxSpeed, maxG: maxG, maxBPM: maxBPM)
        var currentCoords: [CLLocationCoordinate2D] = [
            CLLocationCoordinate2D(latitude: reduced[0].latitude, longitude: reduced[0].longitude),
            CLLocationCoordinate2D(latitude: reduced[1].latitude, longitude: reduced[1].longitude),
        ]
        var nextId = 0

        for i in 2..<reduced.count {
            let p = reduced[i]
            let c = heatColor(for: p, maxSpeed: maxSpeed, maxG: maxG, maxBPM: maxBPM)
            let coord = CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude)
            if c == currentColor {
                currentCoords.append(coord)
            } else {
                runs.append(HeatmapPolylineRun(id: nextId, color: currentColor, coordinates: currentCoords))
                nextId += 1
                let prevCoord = currentCoords[currentCoords.count - 1]
                currentColor = c
                currentCoords = [prevCoord, coord]
            }
        }
        if currentCoords.count >= 2 {
            runs.append(HeatmapPolylineRun(id: nextId, color: currentColor, coordinates: currentCoords))
        }
        cachedHeatmapRuns = runs
    }

    private static func downsampleSamples(_ samples: [DriveSessionSample], maxPoints: Int) -> [DriveSessionSample] {
        guard samples.count > maxPoints, maxPoints >= 4 else { return samples }
        let stride = max(1, samples.count / maxPoints)
        var out: [DriveSessionSample] = []
        out.reserveCapacity(maxPoints + 4)
        var i = 0
        while i < samples.count {
            out.append(samples[i])
            i += stride
        }
        if let last = samples.last, out.last?.id != last.id {
            out.append(last)
        }
        return out
    }

    private func nearestSample(atDistanceMeters d: Double, in samples: [DriveSessionSample]) -> DriveSessionSample? {
        guard !samples.isEmpty else { return nil }
        var lo = 0
        var hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].distanceMeters < d {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo > 0 && abs(samples[lo - 1].distanceMeters - d) < abs(samples[lo].distanceMeters - d) {
            return samples[lo - 1]
        }
        return samples[lo]
    }

    private func fitCamera(to samples: [DriveSessionSample]) {
        guard let first = samples.first else { return }
        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        for s in samples {
            minLat = min(minLat, s.latitude); maxLat = max(maxLat, s.latitude)
            minLon = min(minLon, s.longitude); maxLon = max(maxLon, s.longitude)
        }
        cameraPosition = .region(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (minLat + maxLat) * 0.5, longitude: (minLon + maxLon) * 0.5),
            span: MKCoordinateSpan(
                latitudeDelta: max(0.008, (maxLat - minLat) * 1.45),
                longitudeDelta: max(0.008, (maxLon - minLon) * 1.45)
            )
        ))
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
