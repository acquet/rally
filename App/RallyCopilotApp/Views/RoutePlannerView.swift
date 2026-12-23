import CoreGeo
import Enrichment
import MapKit
import SwiftUI

/// Full A -> B (+ Intermediate Detours + "Petites Routes" scenic toggle) GPS Route Planner
/// & Pre-Downloadable Project Creator directly inside the iPhone app.
struct RoutePlannerView: View {
    @Bindable var appState: RallyAppState

    @State private var startStop: RoutePlanStop?
    @State private var destinationStop: RoutePlanStop?
    @State private var detours: [RoutePlanStop] = []

    @State private var preferSmallRoads = true
    @State private var maxDetourPercent: Double = 30.0 // +30% reasonable detour cap
    @State private var avoidTolls = true

    @State private var activeSearchTarget: StopPickerTarget?
    @State private var showSaveProjectSheet = false
    @State private var newProjectName = ""
    @State private var preDownloadOnline = true
    @State private var previewCamera: MapCameraPosition = .automatic

    enum StopPickerTarget: Identifiable {
        case start
        case destination
        case newDetour

        var id: String {
            switch self {
            case .start: return "start"
            case .destination: return "destination"
            case .newDetour: return "detour"
            }
        }

        var title: String {
            switch self {
            case .start: return "Point de Départ"
            case .destination: return "Destination (Arrivée)"
            case .newDetour: return "Ajouter un Détour"
            }
        }
    }

    private var selectedCandidate: PlannedRouteCandidate? {
        if let id = appState.selectedCandidateId {
            return appState.plannedCandidates.first { $0.id == id }
        }
        return appState.plannedCandidates.first
    }

    var body: some View {
        NavigationStack {
            List {
                // 1. Start, Detours & Destination stops
                Section("Itinéraire GPS (Départ → Détours → Arrivée)") {
                    // Start stop
                    HStack {
                        Image(systemName: "circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                        Button {
                            activeSearchTarget = .start
                        } label: {
                            VStack(alignment: .leading) {
                                Text("Départ")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(startStop?.label ?? "Ma position GPS actuelle")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        Spacer()
                        if startStop != nil {
                            Button {
                                startStop = nil
                            } label: {
                                Text("GPS").font(.caption2.bold())
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    // Intermediate detours (reorderable / deletable)
                    ForEach(Array(detours.enumerated()), id: \.element.id) { idx, detour in
                        HStack {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading) {
                                Text("Détour \(idx + 1)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(detour.label)
                                    .font(.subheadline)
                                    .foregroundStyle(.white)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                detours.removeAll { $0.id == detour.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Button {
                        activeSearchTarget = .newDetour
                    } label: {
                        Label("Ajouter un détour / col / étape", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.orange)
                    }

                    // Destination stop
                    HStack {
                        Image(systemName: "flag.checkered")
                            .font(.caption)
                            .foregroundStyle(.red)
                        Button {
                            activeSearchTarget = .destination
                        } label: {
                            VStack(alignment: .leading) {
                                Text("Destination")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(destinationStop?.label ?? "Choisir une destination...")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(destinationStop == nil ? .cyan : .white)
                            }
                        }
                    }
                }

                // 2. Option Petites Routes (Scenic Winding Roads with Reasonable Detour Cap)
                Section("Option Petites Routes") {
                    Toggle(isOn: $preferSmallRoads) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Privilégier les petites routes")
                                .font(.subheadline.bold())
                            Text("Passe par des départementales sinueuses même si ça rajoute un petit détour raisonnable.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(.cyan)

                    if preferSmallRoads {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Détour max accepté")
                                    .font(.caption)
                                Spacer()
                                Text("+\(Int(maxDetourPercent)) %")
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.cyan)
                            }
                            Slider(value: $maxDetourPercent, in: 10...60, step: 5)
                                .tint(.cyan)
                        }
                    }

                    Toggle("Éviter les péages", isOn: $avoidTolls)
                }

                // 3. Calculate Route Button
                Section {
                    Button {
                        Task { await calculateRoute() }
                    } label: {
                        HStack {
                            Spacer()
                            if appState.isPlanningRoute {
                                ProgressView().padding(.trailing, 6)
                                Text("Calcul de l'itinéraire...")
                            } else {
                                Label("Calculer l'itinéraire", systemImage: "map.fill")
                                    .font(.headline.bold())
                            }
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .disabled(destinationStop == nil || appState.isPlanningRoute)

                    if let err = appState.lastErrorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                // 4. Route Candidates & Mini Map Preview + Launch / Save as Pre-Downloaded Project
                if !appState.plannedCandidates.isEmpty {
                    Section("Itinéraires proposés") {
                        ForEach(appState.plannedCandidates) { cand in
                            let isSelected = cand.id == selectedCandidate?.id
                            Button {
                                appState.selectedCandidateId = cand.id
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(cand.label)
                                                .font(.subheadline.bold())
                                                .foregroundStyle(.white)
                                            if cand.isSmallRoadsChoice {
                                                Text("PETITES ROUTES")
                                                    .font(.system(size: 9, weight: .black))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(.cyan.opacity(0.25), in: Capsule())
                                                    .foregroundStyle(.cyan)
                                            }
                                        }
                                        HStack(spacing: 12) {
                                            Text(String(format: "%.1f km", cand.distanceMeters / 1000.0))
                                            Text(formatDuration(cand.durationSeconds))
                                            Text("Sinuosité \(Int(cand.sinuosityDegPerKm))°/km")
                                                .foregroundStyle(.yellow)
                                        }
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                            .font(.title3)
                                    }
                                }
                            }
                        }

                        if let chosen = selectedCandidate, chosen.points.count >= 2 {
                            Map(position: $previewCamera) {
                                MapPolyline(coordinates: chosen.points.map {
                                    CLLocationCoordinate2D(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
                                })
                                .stroke(.cyan, lineWidth: 5)
                            }
                            .mapStyle(.standard(elevation: .realistic, emphasis: .muted))
                            .frame(height: 180)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

                            // Action 1: Go straight to Live 3D Driving GPS!
                            Button {
                                let autoName = destinationStop?.label ?? "Navigation GPS"
                                Task {
                                    await appState.applyPlannedRoute(
                                        candidate: chosen,
                                        projectName: autoName,
                                        saveIntoExistingActiveProject: false,
                                        runMode2PreDownload: false,
                                        startNavigationImmediately: true
                                    )
                                }
                            } label: {
                                Label("Démarrer le GPS & Copilote maintenant", systemImage: "location.north.fill")
                                    .font(.headline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)

                            // Action 2: Save as Named Project + Pre-Download Offline Mode 2!
                            Button {
                                newProjectName = destinationStop?.label ?? "Mon Trajet Rallye"
                                showSaveProjectSheet = true
                            } label: {
                                Label("Enregistrer & Pré-télécharger en Projet hors-ligne", systemImage: "arrow.down.circle.fill")
                                    .font(.subheadline.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.cyan)
                        }
                    }
                }
            }
            .navigationTitle("GPS & Itinéraire")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        appState.showSettingsSheet = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                }
            }
            .sheet(item: $activeSearchTarget) { target in
                StopPlacePickerSheet(
                    title: target.title,
                    currentGPS: appState.currentCoordinate,
                    onPick: { picked in
                        switch target {
                        case .start: startStop = picked
                        case .destination: destinationStop = picked
                        case .newDetour: detours.append(picked)
                        }
                    }
                )
            }
            .sheet(isPresented: $showSaveProjectSheet) {
                NavigationStack {
                    Form {
                        Section("Nom du Projet à pré-télécharger") {
                            TextField("Ex. Boucle du Vercors", text: $newProjectName)
                            Toggle("Pré-télécharger Mode 2 (OSM + IGN 1m + Météo + 3D)", isOn: $preDownloadOnline)
                        }
                    }
                    .navigationTitle("Créer le Projet")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Annuler") { showSaveProjectSheet = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Enregistrer") {
                                if let chosen = selectedCandidate {
                                    let name = newProjectName
                                    let enrich = preDownloadOnline
                                    showSaveProjectSheet = false
                                    Task {
                                        await appState.applyPlannedRoute(
                                            candidate: chosen,
                                            projectName: name,
                                            saveIntoExistingActiveProject: false,
                                            runMode2PreDownload: enrich,
                                            startNavigationImmediately: false
                                        )
                                        appState.selectedTab = .mapWaypoints
                                    }
                                }
                            }
                            .disabled(newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
        }
    }

    private func calculateRoute() async {
        guard let dest = destinationStop else { return }
        let start: RoutePlanStop
        if let explicitStart = startStop {
            start = explicitStart
        } else if let gps = appState.currentCoordinate {
            start = RoutePlanStop(label: "Ma position GPS", coordinate: gps)
        } else {
            appState.sensorManager.requestOneShotLocation()
            appState.lastErrorMessage = "Position GPS en cours d'acquisition — réessaie dans 2 secondes ou choisis un point de départ."
            return
        }

        let opts = RoutePlanOptions(
            preferSmallRoads: preferSmallRoads,
            maxReasonableDetourRatio: 1.0 + (maxDetourPercent / 100.0),
            avoidMotorways: preferSmallRoads,
            avoidTolls: avoidTolls
        )
        await appState.planNavigationRoute(start: start, detours: detours, destination: dest, options: opts)
        previewCamera = .automatic
    }

    private func formatDuration(_ seconds: Double) -> String {
        let mins = Int((seconds / 60.0).rounded())
        if mins >= 60 {
            return "\(mins / 60)h \(String(format: "%02d", mins % 60))"
        }
        return "\(max(1, mins)) min"
    }
}

// MARK: - Search Address OR Tap-on-Map Stop Picker Sheet

struct StopPlacePickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let currentGPS: GeoCoordinate?
    let onPick: (RoutePlanStop) -> Void

    @State private var query = ""
    @State private var results: [PlaceSearchHit] = []
    @State private var isSearching = false
    @State private var mapCamera: MapCameraPosition = .automatic
    @State private var mapPickedCoord: GeoCoordinate?

    struct PlaceSearchHit: Identifiable, Sendable {
        let id = UUID()
        let title: String
        let subtitle: String
        let coordinate: GeoCoordinate
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Rechercher ville, col, adresse...", text: $query)
                        .submitLabel(.search)
                        .onSubmit { Task { await runSearch() } }
                    if isSearching {
                        ProgressView().controlSize(.small)
                    } else if !query.isEmpty {
                        Button("Chercher") { Task { await runSearch() } }
                            .font(.caption.bold())
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.08))

                // Interactive map tap option
                ZStack(alignment: .bottom) {
                    MapReader { proxy in
                        Map(position: $mapCamera) {
                            UserAnnotation()
                            if let c = mapPickedCoord {
                                Marker("Point choisi", coordinate: CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude))
                                    .tint(.cyan)
                            }
                        }
                        .mapStyle(.standard(elevation: .realistic, emphasis: .muted))
                        .onTapGesture { pt in
                            if let c = proxy.convert(pt, from: .local) {
                                mapPickedCoord = GeoCoordinate(latitude: c.latitude, longitude: c.longitude)
                            }
                        }
                    }
                    .frame(height: 200)

                    if let c = mapPickedCoord {
                        Button {
                            onPick(RoutePlanStop(
                                label: String(format: "Point carte (%.4f, %.4f)", c.latitude, c.longitude),
                                coordinate: c
                            ))
                            dismiss()
                        } label: {
                            Label("Valider ce point sur la carte", systemImage: "checkmark.circle.fill")
                                .font(.caption.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .padding(.bottom, 8)
                    } else {
                        Text("Ou touche directement la carte pour pointer un lieu")
                            .font(.caption2.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.75), in: Capsule())
                            .padding(.bottom, 8)
                    }
                }

                List {
                    if let gps = currentGPS {
                        Button {
                            onPick(RoutePlanStop(label: "Ma position GPS", coordinate: gps))
                            dismiss()
                        } label: {
                            Label("Utiliser ma position GPS actuelle", systemImage: "location.fill")
                                .foregroundStyle(.cyan)
                        }
                    }

                    ForEach(results) { hit in
                        Button {
                            onPick(RoutePlanStop(label: hit.title, coordinate: hit.coordinate))
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hit.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                if !hit.subtitle.isEmpty {
                                    Text(hit.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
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
                    Button("Annuler") { dismiss() }
                }
            }
        }
    }

    private func runSearch() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        results = await Self.searchPlaces(query: q)
        if let first = results.first {
            mapCamera = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: first.coordinate.latitude, longitude: first.coordinate.longitude),
                latitudinalMeters: 6000,
                longitudinalMeters: 6000
            ))
        }
    }

    private nonisolated static func searchPlaces(query: String) async -> [PlaceSearchHit] {
        await withCheckedContinuation { continuation in
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = query
            let search = MKLocalSearch(request: req)
            search.start { response, _ in
                let items = (response?.mapItems ?? []).prefix(8).map { item -> PlaceSearchHit in
                    let c = item.placemark.coordinate
                    let name = item.name ?? item.placemark.locality ?? query
                    let sub = [item.placemark.locality, item.placemark.administrativeArea]
                        .compactMap { $0 }
                        .joined(separator: ", ")
                    return PlaceSearchHit(
                        title: name,
                        subtitle: sub,
                        coordinate: GeoCoordinate(latitude: c.latitude, longitude: c.longitude)
                    )
                }
                continuation.resume(returning: items)
            }
        }
    }
}
