import CoreGeo
import CoreLocation
import Enrichment
import MapKit
import SwiftUI
import Telemetry

/// Interactive Map Chrono Segment Builder:
/// Name your segment, drop Départ & Arrivée waypoints (plus optional passage point) directly on the map,
/// automatically snap the trace to the real road, preview Start/Split/Finish gates, and save.
struct SegmentBuilderSheet: View {
    enum GateTarget: String, CaseIterable, Identifiable {
        case start
        case via
        case finish

        var id: String { rawValue }
        var label: String {
            switch self {
            case .start: return "1. Départ"
            case .via: return "+ Passage"
            case .finish: return "2. Arrivée"
            }
        }
        var color: Color {
            switch self {
            case .start: return .green
            case .via: return .orange
            case .finish: return .red
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    @State private var segmentName: String = ""
    @State private var startMode: SegmentStartMode = .flyingStart
    @State private var activeTarget: GateTarget = .start
    @State private var startCoord: GeoCoordinate?
    @State private var viaCoords: [GeoCoordinate] = []
    @State private var finishCoord: GeoCoordinate?

    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var mapCenterCoord: GeoCoordinate?
    @State private var routedCoords: [GeoCoordinate] = []
    @State private var isRouting: Bool = false
    @State private var showSearchSheet: Bool = false
    @State private var errorMessage: String?

    private var computedDistanceMeters: Double {
        guard routedCoords.count >= 2 else { return 0.0 }
        var total = 0.0
        for i in 1..<routedCoords.count {
            total += GeoMath.haversineDistance(from: routedCoords[i - 1], to: routedCoords[i])
        }
        return total
    }

    private var canSave: Bool {
        !segmentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && routedCoords.count >= 2
            && computedDistanceMeters >= 40.0
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Interactive Map
                ZStack {
                    MapReader { proxy in
                        Map(position: $cameraPosition) {
                            if let s = startCoord {
                                Annotation("Départ", coordinate: CLLocationCoordinate2D(latitude: s.latitude, longitude: s.longitude)) {
                                    pinCircle("D", color: .green)
                                }
                            }
                            ForEach(Array(viaCoords.enumerated()), id: \.offset) { idx, v in
                                Annotation("Passage \(idx + 1)", coordinate: CLLocationCoordinate2D(latitude: v.latitude, longitude: v.longitude)) {
                                    pinCircle("\(idx + 1)", color: .orange)
                                }
                            }
                            if let f = finishCoord {
                                Annotation("Arrivée", coordinate: CLLocationCoordinate2D(latitude: f.latitude, longitude: f.longitude)) {
                                    pinCircle("A", color: .red)
                                }
                            }
                            if routedCoords.count >= 2 {
                                MapPolyline(coordinates: routedCoords.map {
                                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                                })
                                .stroke(appState.hudConfig.accentTheme.color, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))

                                // Preview perpendicular Start / Split / Finish gates
                                let startGate = GeodesicGateDetector.makePerpendicularGate(
                                    label: "Départ",
                                    center: routedCoords[0],
                                    headingDegrees: headingBetween(routedCoords[0], routedCoords[1]),
                                    widthMeters: 22.0
                                )
                                MapPolyline(coordinates: [
                                    CLLocationCoordinate2D(latitude: startGate.p1.latitude, longitude: startGate.p1.longitude),
                                    CLLocationCoordinate2D(latitude: startGate.p2.latitude, longitude: startGate.p2.longitude),
                                ])
                                .stroke(.green, style: StrokeStyle(lineWidth: 5, lineCap: .round))

                                let endIdx = routedCoords.count - 1
                                let finishGate = GeodesicGateDetector.makePerpendicularGate(
                                    label: "Arrivée",
                                    center: routedCoords[endIdx],
                                    headingDegrees: headingBetween(routedCoords[endIdx - 1], routedCoords[endIdx]),
                                    widthMeters: 22.0
                                )
                                MapPolyline(coordinates: [
                                    CLLocationCoordinate2D(latitude: finishGate.p1.latitude, longitude: finishGate.p1.longitude),
                                    CLLocationCoordinate2D(latitude: finishGate.p2.latitude, longitude: finishGate.p2.longitude),
                                ])
                                .stroke(.red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                            }
                        }
                        .mapStyle(.standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .excludingAll))
                        .mapControls { }
                        .onMapCameraChange(frequency: .continuous) { ctx in
                            mapCenterCoord = GeoCoordinate(latitude: ctx.region.center.latitude, longitude: ctx.region.center.longitude)
                        }
                        .onTapGesture { pt in
                            if let c = proxy.convert(pt, from: .local) {
                                placeWaypoint(at: GeoCoordinate(latitude: c.latitude, longitude: c.longitude))
                            }
                        }
                    }

                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white, activeTarget.color)
                        .shadow(color: .black.opacity(0.6), radius: 4)
                        .allowsHitTesting(false)

                    VStack {
                        HStack(spacing: 6) {
                            ForEach(GateTarget.allCases) { target in
                                let selected = (activeTarget == target)
                                Button {
                                    activeTarget = target
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle().fill(selected ? Color.black.opacity(0.65) : target.color).frame(width: 7, height: 7)
                                        Text(target.label)
                                            .font(.caption.bold())
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(selected ? .black : .white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(selected ? target.color : Color.black.opacity(0.84), in: Capsule())
                                    .overlay(Capsule().stroke(target.color.opacity(0.65), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.top, 10)

                        Spacer()

                        HStack {
                            Color.clear.frame(width: 38, height: 38)

                            Spacer()

                            Button {
                                if let c = mapCenterCoord {
                                    placeWaypoint(at: c)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "mappin.and.ellipse")
                                    Text("Placer \(activeTarget == .start ? "Départ" : (activeTarget == .finish ? "Arrivée" : "Passage"))")
                                }
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(activeTarget.color, in: Capsule())
                                .shadow(color: .black.opacity(0.5), radius: 6)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("segmentBuilderPlacePinButton")

                            Spacer()

                            Button {
                                showSearchSheet = true
                            } label: {
                                Image(systemName: "magnifyingglass")
                                    .font(.callout.bold())
                                    .foregroundStyle(.white)
                                    .frame(width: 38, height: 38)
                                    .background(.black.opacity(0.85), in: Circle())
                                    .overlay(Circle().stroke(Color.white.opacity(0.22), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Rechercher un lieu")
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                    }
                }
                .frame(height: 330)

                // Form
                Form {
                    Section("Nom & mode de départ") {
                        TextField("Ex: Montée Turini Nord", text: $segmentName)
                            .accessibilityIdentifier("segmentNameField")

                        Picker("Départ", selection: $startMode) {
                            Text("Départ lancé").tag(SegmentStartMode.flyingStart)
                            Text("Départ arrêté").tag(SegmentStartMode.standingStart)
                        }
                        .pickerStyle(.segmented)
                    }

                    Section("Points placés") {
                        HStack {
                            Circle().fill(.green).frame(width: 8, height: 8)
                            Text("Départ")
                            Spacer()
                            Text(startCoord.map { String(format: "%.4f, %.4f", $0.latitude, $0.longitude) } ?? "À placer")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if !viaCoords.isEmpty {
                            HStack {
                                Circle().fill(.orange).frame(width: 8, height: 8)
                                Text("\(viaCoords.count) passage(s)")
                                Spacer()
                                Button("Effacer") {
                                    viaCoords.removeAll()
                                    Task { await recomputeRoadTrace() }
                                }
                                .font(.caption.bold())
                                .foregroundStyle(.orange)
                            }
                        }
                        HStack {
                            Circle().fill(.red).frame(width: 8, height: 8)
                            Text("Arrivée")
                            Spacer()
                            Text(finishCoord.map { String(format: "%.4f, %.4f", $0.latitude, $0.longitude) } ?? "À placer")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        if isRouting {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Accrochage à la route...").font(.caption).foregroundStyle(.secondary)
                            }
                        } else if computedDistanceMeters >= 40.0 {
                            HStack {
                                Text("Longueur estimée")
                                Spacer()
                                Text(computedDistanceMeters >= 1000
                                     ? String(format: "%.2f km", computedDistanceMeters / 1000.0)
                                     : "\(Int(computedDistanceMeters.rounded())) m")
                                    .font(.subheadline.bold().monospacedDigit())
                                    .foregroundStyle(.green)
                            }
                        }

                        if let err = errorMessage {
                            Text(err).font(.caption).foregroundStyle(.red)
                        }
                    }

                    Section {
                        Button {
                            let cleanName = segmentName.trimmingCharacters(in: .whitespacesAndNewlines)
                            if appState.createCustomSegment(name: cleanName, coords: routedCoords, startMode: startMode) != nil {
                                dismiss()
                            } else {
                                errorMessage = "Impossible de créer ce segment (40 m minimum)."
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Spacer()
                                Image(systemName: "stopwatch.fill")
                                Text("Créer le segment")
                                Spacer()
                            }
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(canSave ? Color.green : Color.gray.opacity(0.35))
                        .disabled(!canSave)
                        .accessibilityIdentifier("segmentBuilderSaveButton")
                    }
                }
            }
            .navigationTitle("Nouveau segment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
            }
            .onAppear {
                let center = appState.currentCoordinate ?? appState.displayCoordinate ?? GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
                cameraPosition = .region(MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
                    latitudinalMeters: 3500,
                    longitudinalMeters: 3500
                ))
            }
            .sheet(isPresented: $showSearchSheet) {
                BuilderPlacePickerSheet(
                    title: "Centrer la carte sur...",
                    appState: appState,
                    presets: [
                        RoutePlanStop(label: "Col de Turini", coordinate: GeoCoordinate(latitude: 43.9775, longitude: 7.3917)),
                        RoutePlanStop(label: "Sospel", coordinate: GeoCoordinate(latitude: 43.8780, longitude: 7.4486)),
                    ]
                ) { stop in
                    cameraPosition = .region(MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: stop.coordinate.latitude, longitude: stop.coordinate.longitude),
                        latitudinalMeters: 3500,
                        longitudinalMeters: 3500
                    ))
                }
                .preferredColorScheme(.dark)
            }
        }
    }

    private func placeWaypoint(at coord: GeoCoordinate) {
        errorMessage = nil
        switch activeTarget {
        case .start:
            startCoord = coord
            activeTarget = .finish
        case .via:
            viaCoords.append(coord)
        case .finish:
            finishCoord = coord
        }
        Task { await recomputeRoadTrace() }
    }

    private func recomputeRoadTrace() async {
        guard let s = startCoord, let f = finishCoord else { return }
        isRouting = true
        defer { isRouting = false }

        let detours = viaCoords.enumerated().map { RoutePlanStop(label: "P\($0.offset + 1)", coordinate: $0.element) }
        if let cand = await appState.previewPlannedRoute(
            start: RoutePlanStop(label: "Départ", coordinate: s),
            detours: detours,
            destination: RoutePlanStop(label: "Arrivée", coordinate: f),
            preferSmall: true
        ), cand.points.count >= 2 {
            routedCoords = cand.points.map(\.coordinate)
        } else {
            // Offline fallback: straight polyline between placed pins
            routedCoords = [s] + viaCoords + [f]
        }
    }

    private func headingBetween(_ a: GeoCoordinate, _ b: GeoCoordinate) -> Double {
        let proj = LocalENUProjection(origin: a)
        let enu = proj.toENU(b)
        return GeoMath.compassHeadingDegrees(eastDelta: enu.east, northDelta: enu.north)
    }

    private func pinCircle(_ label: String, color: Color) -> some View {
        ZStack {
            Circle().fill(color).frame(width: 24, height: 24)
            Circle().stroke(.white, lineWidth: 2).frame(width: 24, height: 24)
            Text(label)
                .font(.system(size: 11, weight: .black))
                .foregroundStyle(.white)
        }
        .shadow(color: .black.opacity(0.55), radius: 3)
    }
}
