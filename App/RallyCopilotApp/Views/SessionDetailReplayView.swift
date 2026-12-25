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
        case bpm = "BPM"
        case gForce = "Forces G"
        case altitude = "Altitude"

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

    private var session: DriveSessionRecord? {
        appState.sessions.first(where: { $0.id == sessionId })
    }

    private var activeSample: DriveSessionSample? {
        guard let s = session, !s.samples.isEmpty else { return nil }
        return s.samples[min(max(0, scrubbedIndex), s.samples.count - 1)]
    }

    var body: some View {
        Group {
            if let session {
                ScrollView {
                    VStack(spacing: 12) {
                        // 1. Heatmap Map + Synchronized Moving Marker
                        heatmapMap(for: session)
                            .frame(height: 260)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.14), lineWidth: 1))

                        // 2. Live Scrubbed Moment Readout
                        if let sample = activeSample {
                            scrubbedStatsStrip(sample)
                        }

                        // 3. Play / Pause + Speed + Timeline Slider
                        replayControls(for: session)

                        // 4. Interactive Swift Charts Graph with Metric Picker
                        metricChartCard(for: session)

                        // 5. Full Session Summary Grid
                        summaryStatsGrid(for: session)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .navigationTitle(session.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            showFitbitImporter = true
                        } label: {
                            Image(systemName: "heart.text.square")
                        }
                        .accessibilityLabel("Importer BPM Fitbit")

                        let doc = appState.makeShareableSessionGPX(for: session)
                        ShareLink(item: doc, preview: SharePreview(session.title)) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Exporter GPX")
                    }
                }
                .onAppear {
                    fitCamera(to: session.samples)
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
        let maxSpeed = max(20.0, session.maxSpeedKmh)
        let maxG = max(0.6, session.maxCombinedG)
        let maxBPM = Double(max(120, session.maxBPM ?? 160))

        return Map(position: $cameraPosition) {
            if session.samples.count >= 2 {
                ForEach(1..<session.samples.count, id: \.self) { i in
                    let p0 = session.samples[i - 1]
                    let p1 = session.samples[i]
                    let segColor = heatColor(for: p1, maxSpeed: maxSpeed, maxG: maxG, maxBPM: maxBPM)
                    MapPolyline(coordinates: [
                        CLLocationCoordinate2D(latitude: p0.latitude, longitude: p0.longitude),
                        CLLocationCoordinate2D(latitude: p1.latitude, longitude: p1.longitude),
                    ])
                    .stroke(segColor, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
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

    private func scrubbedStatsStrip(_ s: DriveSessionSample) -> some View {
        HStack(spacing: 8) {
            instantStat(label: "Temps", value: formatDuration(s.timestampOffsetSeconds), color: .white)
            instantStat(label: "Vitesse", value: "\(Int(s.speedKmh.rounded())) km/h", color: .cyan)
            instantStat(label: "G", value: String(format: "%.2f", s.combinedG), color: .yellow)
            if let bpm = s.heartRateBPM {
                let z = HeartRateZone.zone(for: bpm, maxBPM: appState.wearableManager.maxHeartRateBPM)
                instantStat(label: "BPM", value: "\(bpm) \(z.shortCode)", color: z.color)
            } else if let alt = s.altitudeMeters {
                instantStat(label: "Alt", value: "\(Int(alt.rounded())) m", color: .white)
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

    private func metricChartCard(for session: DriveSessionRecord) -> some View {
        let accent = chartColor(for: selectedMetric)
        return VStack(alignment: .leading, spacing: 10) {
            Picker("Métrique", selection: $selectedMetric) {
                ForEach(ReplayMetric.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            Chart {
                ForEach(session.samples) { sample in
                    if let val = metricValue(for: sample, metric: selectedMetric) {
                        AreaMark(
                            x: .value("Distance", sample.distanceMeters / 1000.0),
                            y: .value(selectedMetric.rawValue, val)
                        )
                        .foregroundStyle(accent.opacity(0.22))

                        LineMark(
                            x: .value("Distance", sample.distanceMeters / 1000.0),
                            y: .value(selectedMetric.rawValue, val)
                        )
                        .foregroundStyle(accent)
                        .lineStyle(StrokeStyle(lineWidth: 2.2))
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
            .frame(height: 185)
        }
        .padding(12)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
    }

    private func summaryStatsGrid(for session: DriveSessionRecord) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            summaryTile("V. moyenne", "\(Int(session.averageSpeedKmh.rounded())) km/h", .cyan)
            summaryTile("V. max", "\(Int(session.maxSpeedKmh.rounded())) km/h", .orange)
            summaryTile("G lat. max", String(format: "%.2f G", session.maxLateralG), .yellow)
            summaryTile("G frein max", String(format: "%.2f G", session.maxBrakingG), .red)
            summaryTile("BPM moyen", session.averageBPM.map { "\($0) bpm" } ?? "—", .pink)
            summaryTile("BPM max", session.maxBPM.map { "\($0) bpm" } ?? "—", .red)
            summaryTile("Dénivelé +", "+\(session.elevationGainMeters) m", .green)
            summaryTile("Durée", formatDuration(session.durationSeconds), .white)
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

    private func summaryTile(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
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
        case .bpm: return s.heartRateBPM.map(Double.init)
        case .gForce: return s.combinedG
        case .altitude: return s.altitudeMeters
        }
    }

    private func chartColor(for metric: ReplayMetric) -> Color {
        switch metric {
        case .speed: return .cyan
        case .bpm: return .red
        case .gForce: return .yellow
        case .altitude: return .green
        }
    }

    private func heatColor(for s: DriveSessionSample, maxSpeed: Double, maxG: Double, maxBPM: Double) -> Color {
        let ratio: Double
        switch selectedMetric {
        case .speed:
            ratio = s.speedKmh / maxSpeed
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
