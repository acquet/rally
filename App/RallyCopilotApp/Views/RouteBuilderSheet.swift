import CoreGeo
import CoreLocation
import Enrichment
import MapKit
import SwiftUI

/// Interactive Map Route Builder for the "Itinéraires" tab.
/// Lets the user set Départ, optional Étapes/Détours, and Arrivée by panning/tapping the map
/// OR via live place search autocomplete, previews the real road route, and saves it (optionally
/// jumping straight into the Custom Calls Editor or downloading offline enrichment).
struct RouteBuilderSheet: View {
    enum PinTarget: String, CaseIterable, Identifiable {
        case start
        case detour
        case destination

        var id: String { rawValue }
        var label: String {
            switch self {
            case .start: return "Départ"
            case .detour: return "+ Étape"
            case .destination: return "Arrivée"
            }
        }
        var color: Color {
            switch self {
            case .start: return .green
            case .detour: return .orange
            case .destination: return .red
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState
    var onCreated: ((SavedRallyRoute, Bool) -> Void)?

    @State private var routeName: String = ""
    @State private var preferSmallRoads: Bool = true
    @State private var startStop: RoutePlanStop?
    @State private var detourStops: [RoutePlanStop] = []
    @State private var destinationStop: RoutePlanStop?

    @State private var activePinTarget: PinTarget = .destination
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var mapCenterCoord: GeoCoordinate?
    @State private var previewCandidate: PlannedRouteCandidate?
    @State private var isRouting: Bool = false
    @State private var errorMessage: String?

    @State private var searchTarget: PinTarget?
    @State private var openCallsAfterSave: Bool = false

    private let turiniPreset = RoutePlanStop(
        label: "Col de Turini",
        coordinate: GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
    )
    private let sospelPreset = RoutePlanStop(
        label: "Sospel",
        coordinate: GeoCoordinate(latitude: 43.8780, longitude: 7.4486)
    )

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Interactive Map Picker (Top ~46%)
                ZStack {
                    MapReader { proxy in
                        Map(position: $cameraPosition) {
                            if let s = startStop {
                                Annotation("Départ", coordinate: CLLocationCoordinate2D(latitude: s.coordinate.latitude, longitude: s.coordinate.longitude)) {
                                    numberedPin(label: "D", color: .green)
                                }
                            }
                            ForEach(Array(detourStops.enumerated()), id: \.element.id) { idx, d in
                                Annotation("Étape \(idx + 1)", coordinate: CLLocationCoordinate2D(latitude: d.coordinate.latitude, longitude: d.coordinate.longitude)) {
                                    numberedPin(label: "\(idx + 1)", color: .orange)
                                }
                            }
                            if let end = destinationStop {
                                Annotation("Arrivée", coordinate: CLLocationCoordinate2D(latitude: end.coordinate.latitude, longitude: end.coordinate.longitude)) {
                                    numberedPin(label: "A", color: .red)
                                }
                            }
                            if let cand = previewCandidate, cand.points.count >= 2 {
                                let chunks = chunked(cand.points.map {
                                    CLLocationCoordinate2D(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
                                }, size: 180)
                                ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                                    MapPolyline(coordinates: chunk)
                                        .stroke(appState.hudConfig.accentTheme.color, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                                }
                            }
                        }
                        .mapStyle(.standard(elevation: .realistic, emphasis: .muted, pointsOfInterest: .excludingAll))
                        .mapControls { }
                        .onMapCameraChange(frequency: .continuous) { ctx in
                            mapCenterCoord = GeoCoordinate(latitude: ctx.region.center.latitude, longitude: ctx.region.center.longitude)
                        }
                        .onTapGesture { pt in
                            if let c = proxy.convert(pt, from: .local) {
                                placePin(at: GeoCoordinate(latitude: c.latitude, longitude: c.longitude))
                            }
                        }
                    }

                    // Crosshair center target
                    VStack(spacing: 0) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white, activePinTarget.color)
                            .shadow(color: .black.opacity(0.6), radius: 4)
                    }
                    .allowsHitTesting(false)

                    // Top Mode Selector Pills
                    VStack {
                        HStack(spacing: 6) {
                            ForEach(PinTarget.allCases) { target in
                                let selected = activePinTarget == target
                                Button {
                                    activePinTarget = target
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle().fill(selected ? Color.black.opacity(0.65) : target.color).frame(width: 7, height: 7)
                                        Text(target.label)
                                            .font(.caption.bold())
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(selected ? .black : .white)
                                    .padding(.horizontal, 11)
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
                            Spacer()
                            Button {
                                if let c = mapCenterCoord {
                                    placePin(at: c)
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "mappin.and.ellipse")
                                    Text("Placer \(activePinTarget.label)")
                                }
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(activePinTarget.color, in: Capsule())
                                .shadow(color: .black.opacity(0.5), radius: 6)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("routeBuilderPlacePinButton")
                            Spacer()
                        }
                        .padding(.bottom, 10)
                    }
                }
                .frame(height: 310)

                // Stops, Search & Options Form
                Form {
                    Section("Nom & options") {
                        TextField("Nom (ex: Boucle Turini)", text: $routeName)
                            .accessibilityIdentifier("routeBuilderNameField")
                        Toggle("Privilégier les petites routes", isOn: $preferSmallRoads)
                            .tint(appState.hudConfig.accentTheme.color)
                            .onChange(of: preferSmallRoads) { _, _ in
                                Task { await recomputePreview() }
                            }
                    }

                    Section("Points du trajet (recherche ou carte)") {
                        stopRow(title: "Départ", stop: startStop, color: .green, onSearch: {
                            searchTarget = .start
                        }, onUseGPS: {
                            if let gps = appState.currentCoordinate ?? appState.displayCoordinate {
                                startStop = RoutePlanStop(label: "Ma position", coordinate: gps)
                                Task { await recomputePreview() }
                            }
                        })

                        ForEach(Array(detourStops.enumerated()), id: \.element.id) { idx, detour in
                            HStack(spacing: 10) {
                                Circle().fill(.orange).frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("Étape \(idx + 1)")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.orange)
                                    Text(detour.label)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button {
                                    detourStops.removeAll { $0.id == detour.id }
                                    Task { await recomputePreview() }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        Button {
                            searchTarget = .detour
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill").foregroundStyle(.orange)
                                Text("Ajouter un détour / une étape")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }

                        stopRow(title: "Arrivée", stop: destinationStop, color: .red, onSearch: {
                            searchTarget = .destination
                        }, onUseGPS: nil)
                    }

                    if isRouting || previewCandidate != nil || errorMessage != nil {
                        Section("Aperçu") {
                            if isRouting {
                                HStack(spacing: 10) {
                                    ProgressView().tint(appState.hudConfig.accentTheme.color)
                                    Text("Calcul du tracé routier...")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else if let cand = previewCandidate {
                                HStack {
                                    metricPill(value: String(format: "%.1f km", cand.distanceMeters / 1000.0), color: .white)
                                    metricPill(value: formatDuration(cand.durationSeconds), color: .green)
                                    metricPill(value: "\(Int(cand.sinuosityDegPerKm.rounded()))°/km", color: .yellow)
                                    Spacer()
                                }
                            }
                            if let err = errorMessage {
                                Text(err).font(.caption).foregroundStyle(.red)
                            }
                        }
                    }

                    Section("Actions") {
                        Button {
                            saveRoute(openCalls: false)
                        } label: {
                            HStack(spacing: 6) {
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                Text("Enregistrer l'itinéraire")
                                Spacer()
                            }
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(canSave ? Color.green : Color.gray.opacity(0.35))
                        .disabled(!canSave)
                        .accessibilityIdentifier("routeBuilderSaveButton")

                        Button {
                            saveRoute(openCalls: true)
                        } label: {
                            HStack(spacing: 6) {
                                Spacer()
                                Image(systemName: "megaphone.fill")
                                Text("Enregistrer & ajouter mes calls")
                                Spacer()
                            }
                            .font(.subheadline.bold())
                            .foregroundStyle(.purple)
                        }
                        .disabled(!canSave)
                    }
                }
            }
            .navigationTitle("Nouvel itinéraire")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
            }
            .onAppear {
                if startStop == nil, let gps = appState.currentCoordinate ?? appState.displayCoordinate {
                    startStop = RoutePlanStop(label: "Ma position", coordinate: gps)
                }
                let center = startStop?.coordinate ?? turiniPreset.coordinate
                cameraPosition = .region(MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
                    latitudinalMeters: 12_000,
                    longitudinalMeters: 12_000
                ))
            }
            .sheet(item: $searchTarget) { target in
                BuilderPlacePickerSheet(
                    title: "Choisir : \(target.label)",
                    appState: appState,
                    presets: [turiniPreset, sospelPreset]
                ) { stop in
                    applyStop(stop, to: target)
                }
                .preferredColorScheme(.dark)
            }
        }
    }

    private var canSave: Bool {
        previewCandidate != nil && !isRouting
    }

    private func placePin(at coord: GeoCoordinate) {
        let label = String(format: "%.4f, %.4f", coord.latitude, coord.longitude)
        let stop = RoutePlanStop(label: label, coordinate: coord)
        applyStop(stop, to: activePinTarget)
    }

    private func applyStop(_ stop: RoutePlanStop, to target: PinTarget) {
        switch target {
        case .start:
            startStop = stop
        case .detour:
            detourStops.append(stop)
        case .destination:
            destinationStop = stop
            if routeName.isEmpty { routeName = stop.label }
        }
        Task { await recomputePreview() }
    }

    private func recomputePreview() async {
        guard let start = startStop, let dest = destinationStop else { return }
        isRouting = true
        errorMessage = nil
        defer { isRouting = false }
        if let cand = await appState.previewPlannedRoute(
            start: start,
            detours: detourStops,
            destination: dest,
            preferSmall: preferSmallRoads
        ) {
            previewCandidate = cand
            fitCamera(to: cand.points.map(\.coordinate))
        } else {
            previewCandidate = nil
            errorMessage = "Itinéraire introuvable entre ces points."
        }
    }

    private func saveRoute(openCalls: Bool) {
        guard let cand = previewCandidate else { return }
        let finalName = routeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (destinationStop?.label ?? "Itinéraire perso")
            : routeName.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = appState.saveBuiltRoute(name: finalName, candidate: cand)
        dismiss()
        onCreated?(saved, openCalls)
        if !openCalls {
            Task { await appState.enrichSavedRoute(id: saved.id) }
        }
    }

    private func fitCamera(to coords: [GeoCoordinate]) {
        guard let first = coords.first else { return }
        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        for c in coords {
            minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (minLat + maxLat) * 0.5, longitude: (minLon + maxLon) * 0.5),
            span: MKCoordinateSpan(
                latitudeDelta: max(0.012, (maxLat - minLat) * 1.45),
                longitudeDelta: max(0.012, (maxLon - minLon) * 1.45)
            )
        )
        cameraPosition = .region(region)
    }

    private func stopRow(
        title: String,
        stop: RoutePlanStop?,
        color: Color,
        onSearch: @escaping () -> Void,
        onUseGPS: (() -> Void)?
    ) -> some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 9, height: 9)
            Button(action: onSearch) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption2.bold())
                        .foregroundStyle(color)
                    Text(stop?.label ?? "Rechercher ou placer sur la carte")
                        .font(.subheadline)
                        .foregroundStyle(stop == nil ? Color.secondary : Color.white)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if let onUseGPS {
                Button(action: onUseGPS) {
                    Image(systemName: "location.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.cyan)
                }
                .buttonStyle(.plain)
            }
            Button(action: onSearch) {
                Image(systemName: "magnifyingglass")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func numberedPin(label: String, color: Color) -> some View {
        ZStack {
            Circle().fill(color).frame(width: 24, height: 24)
            Circle().stroke(.white, lineWidth: 2).frame(width: 24, height: 24)
            Text(label)
                .font(.system(size: 11, weight: .black))
                .foregroundStyle(.white)
        }
        .shadow(color: .black.opacity(0.55), radius: 3)
    }

    private func metricPill(value: String, color: Color) -> some View {
        Text(value)
            .font(.caption.weight(.black).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func formatDuration(_ seconds: Double) -> String {
        let mins = max(1, Int((seconds / 60.0).rounded()))
        return mins >= 60 ? "\(mins / 60)h \(String(format: "%02d", mins % 60))" : "\(mins) min"
    }

    private func chunked(_ coords: [CLLocationCoordinate2D], size: Int) -> [[CLLocationCoordinate2D]] {
        guard coords.count > size else { return coords.isEmpty ? [] : [coords] }
        var out: [[CLLocationCoordinate2D]] = []
        var i = 0
        while i < coords.count - 1 {
            let end = min(coords.count, i + size)
            out.append(Array(coords[i..<end]))
            if end == coords.count { break }
            i = end - 1
        }
        return out
    }
}

// MARK: - Reusable Embedded Place Search Sheet

struct BuilderPlacePickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @Bindable var appState: RallyAppState
    let presets: [RoutePlanStop]
    let onSelect: (RoutePlanStop) -> Void
    @State private var isResolving = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.cyan)
                    TextField("Ville, col, route...", text: Bindable(appState.placeSearch).query)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit {
                            Task {
                                isResolving = true
                                defer { isResolving = false }
                                let center = appState.currentCoordinate ?? appState.displayCoordinate
                                if let first = await appState.placeSearch.searchFirst(query: appState.placeSearch.query, near: center) {
                                    appState.placeSearch.clearQuery()
                                    onSelect(first)
                                    dismiss()
                                }
                            }
                        }
                    if appState.placeSearch.isSearching || isResolving {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                .padding(12)

                List {
                    if !appState.placeSearch.query.trimmingCharacters(in: .whitespaces).isEmpty {
                        ForEach(appState.placeSearch.completions) { comp in
                            Button {
                                Task {
                                    isResolving = true
                                    defer { isResolving = false }
                                    let center = appState.currentCoordinate ?? appState.displayCoordinate
                                    if let stop = await appState.placeSearch.resolve(completion: comp, near: center) {
                                        appState.placeSearch.clearQuery()
                                        onSelect(stop)
                                        dismiss()
                                    }
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(comp.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                                    if !comp.subtitle.isEmpty {
                                        Text(comp.subtitle).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } else {
                        Section("Suggestions rapides") {
                            ForEach(presets) { p in
                                Button {
                                    appState.placeSearch.clearQuery()
                                    onSelect(p)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "mountain.2.fill").foregroundStyle(.yellow)
                                        Text(p.label).foregroundStyle(.white)
                                    }
                                }
                            }
                        }
                        if !appState.placeSearch.recentDestinations.isEmpty {
                            Section("Récentes") {
                                ForEach(appState.placeSearch.recentDestinations) { r in
                                    Button {
                                        appState.placeSearch.clearQuery()
                                        onSelect(r)
                                        dismiss()
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: "clock").foregroundStyle(.secondary)
                                            Text(r.label).foregroundStyle(.white).lineLimit(1)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") {
                        appState.placeSearch.clearQuery()
                        dismiss()
                    }
                }
            }
        }
    }
}
