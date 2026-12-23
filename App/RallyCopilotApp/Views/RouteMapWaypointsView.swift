import CoreGeo
import MapKit
import PaceNoteEngine
import SwiftUI

struct RouteMapWaypointsView: View {
    @Bindable var appState: RallyAppState
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var isPinPlacementMode = false
    @State private var tappedCoordinateForNewPin: GeoCoordinate?
    @State private var editingWaypoint: CustomCallWaypoint?
    @State private var showWaypointsList = false
    @State private var showNewProjectAlert = false
    @State private var quickProjectName = ""
    @State private var searchQuery = ""
    @State private var isSearchingPlace = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                MapReader { proxy in
                    Map(position: $cameraPosition) {
                        UserAnnotation()

                        // Base route centerline & severity-colored corner overlays (if project has a route)
                        if let pkg = appState.activePackage, pkg.samples.count >= 2 {
                            MapPolyline(coordinates: pkg.samples.map {
                                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                            })
                            .stroke(.white.opacity(0.35), lineWidth: 5)

                            ForEach(pkg.paceNotes) { note in
                                let segCoords = cornerCoordinates(for: note, in: pkg.samples)
                                if segCoords.count >= 2 {
                                    MapPolyline(coordinates: segCoords)
                                        .stroke(RallyTheme.color(for: note.severity), lineWidth: 7)
                                }
                            }

                            ForEach(pkg.hazards.filter { $0.severity >= .medium }) { hz in
                                Annotation("", coordinate: CLLocationCoordinate2D(latitude: hz.latitude, longitude: hz.longitude)) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.black)
                                        .padding(5)
                                        .background(.yellow, in: Circle())
                                }
                            }
                        }

                        // Live / Simulated Vehicle Marker
                        if let car = appState.currentCoordinate {
                            Annotation("Voiture", coordinate: CLLocationCoordinate2D(latitude: car.latitude, longitude: car.longitude)) {
                                Image(systemName: "location.north.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.green)
                                    .rotationEffect(.degrees(appState.currentHeadingDegrees))
                                    .background(Color.black, in: Circle())
                            }
                        }

                        // Project Custom Waypoint Pins + Visual Trigger Zone Circles
                        ForEach(appState.activeCustomWaypoints) { wp in
                            let cat = wp.calls.first?.category ?? .paceNote
                            let coord2D = CLLocationCoordinate2D(latitude: wp.coordinate.latitude, longitude: wp.coordinate.longitude)
                            let triggerRadius = visualTriggerRadius(for: wp)

                            MapCircle(center: coord2D, radius: triggerRadius)
                                .foregroundStyle(RallyTheme.color(for: cat).opacity(0.14))
                                .stroke(RallyTheme.color(for: cat).opacity(0.65), lineWidth: 1.5)

                            Annotation(
                                wp.title ?? wp.calls.first?.spokenText ?? "Call",
                                coordinate: coord2D
                            ) {
                                Button {
                                    editingWaypoint = wp
                                } label: {
                                    VStack(spacing: 2) {
                                        Image(systemName: RallyTheme.iconName(for: cat))
                                            .font(.callout.bold())
                                            .foregroundStyle(.white)
                                            .padding(7)
                                            .background(RallyTheme.color(for: cat), in: Circle())
                                            .overlay(Circle().stroke(.white, lineWidth: 2))
                                        if wp.calls.count > 1 {
                                            Text("\(wp.calls.count) calls")
                                                .font(.system(size: 9, weight: .bold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(.black.opacity(0.85), in: Capsule())
                                                .foregroundStyle(.cyan)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .mapStyle(.standard(elevation: .realistic, emphasis: .muted))
                    .onTapGesture { screenPoint in
                        guard isPinPlacementMode,
                              let coord = proxy.convert(screenPoint, from: .local) else { return }
                        isPinPlacementMode = false
                        tappedCoordinateForNewPin = GeoCoordinate(
                            latitude: coord.latitude,
                            longitude: coord.longitude
                        )
                    }
                }

                // Top Project Selector & Map Search Bar
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Menu {
                            ForEach(appState.projects) { proj in
                                Button {
                                    Task {
                                        await appState.selectProject(id: proj.id)
                                        centerMapOnProject()
                                    }
                                } label: {
                                    if proj.id == appState.activeProject?.id {
                                        Label(proj.name, systemImage: "checkmark")
                                    } else {
                                        Text(proj.name)
                                    }
                                }
                            }
                            Divider()
                            Button {
                                quickProjectName = ""
                                showNewProjectAlert = true
                            } label: {
                                Label("Nouveau Projet...", systemImage: "folder.badge.plus")
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(.cyan)
                                Text(appState.activeProject?.name ?? "Choisir un projet")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.caption.bold())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                        }

                        Spacer()

                        Button {
                            centerOnUserLocation()
                        } label: {
                            Image(systemName: "location.fill")
                                .font(.subheadline.bold())
                                .padding(9)
                                .background(.ultraThinMaterial, in: Circle())
                                .foregroundStyle(.cyan)
                        }

                        if appState.activePackage != nil {
                            Button {
                                centerMapOnProject()
                            } label: {
                                Image(systemName: "road.lanes")
                                    .font(.subheadline.bold())
                                    .padding(9)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .foregroundStyle(.yellow)
                            }
                        }
                    }

                    // Search road / pass / city
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Aller à un col, une ville, une route...", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .submitLabel(.search)
                            .onSubmit {
                                Task { await searchPlaceAndCenter() }
                            }
                        if isSearchingPlace {
                            ProgressView().controlSize(.small)
                        } else if !searchQuery.isEmpty {
                            Button {
                                searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)

                // Bottom Waypoint Placement Overlay
                VStack {
                    Spacer()
                    if isPinPlacementMode {
                        Text("Touche un point sur la carte pour ajouter tes calls à « \(appState.activeProject?.name ?? "Projet") »")
                            .font(.caption.bold())
                            .foregroundStyle(.black)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.cyan, in: Capsule())
                    }

                    HStack(spacing: 10) {
                        Button {
                            isPinPlacementMode.toggle()
                        } label: {
                            Label(
                                isPinPlacementMode ? "Annuler" : "Poser un Call sur la carte",
                                systemImage: isPinPlacementMode ? "xmark" : "mappin.and.ellipse"
                            )
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isPinPlacementMode ? .red : .cyan)

                        Button {
                            showWaypointsList = true
                        } label: {
                            Label("\(appState.activeCustomWaypoints.count)", systemImage: "list.bullet")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.gray.opacity(0.5))
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
            .navigationTitle("Carte & Calls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        appState.startDrivingAndOpenMap()
                    } label: {
                        Label("Conduire", systemImage: "play.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
            }
            .alert("Nouveau Projet", isPresented: $showNewProjectAlert) {
                TextField("Nom du projet", text: $quickProjectName)
                Button("Créer") {
                    let name = quickProjectName
                    Task { await appState.createProject(name: name) }
                }
                Button("Annuler", role: .cancel) {}
            } message: {
                Text("Tous les waypoints vocaux que tu poseras ensuite appartiendront à ce projet.")
            }
            .sheet(item: Binding(
                get: { tappedCoordinateForNewPin.map { IdentifiableCoord(coord: $0) } },
                set: { if $0 == nil { tappedCoordinateForNewPin = nil } }
            )) { item in
                let inferredHdg: Double = {
                    if let pkg = appState.activePackage,
                       let snapped = CustomCallTriggerEngine.snapToRoute(
                           coordinate: item.coord,
                           origin: pkg.origin,
                           samples: pkg.samples
                       ),
                       snapped.lateralOffsetMeters <= 80.0 {
                        return snapped.routeHeadingDegrees
                    }
                    return appState.currentHeadingDegrees
                }()

                CustomWaypointEditorSheet(
                    projectName: appState.activeProject?.name ?? "Mon Projet",
                    coordinate: item.coord,
                    defaultHeading: inferredHdg,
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
            .sheet(item: $editingWaypoint) { existing in
                CustomWaypointEditorSheet(
                    projectName: appState.activeProject?.name ?? "Mon Projet",
                    coordinate: existing.coordinate,
                    defaultHeading: appState.currentHeadingDegrees,
                    existingWaypoint: existing,
                    defaultAlwaysGlobal: existing.scope == .global,
                    onPreviewSpeech: { appState.audioOutput.previewText($0) },
                    onSave: { wp, alwaysGlobal in
                        Task {
                            await appState.saveCustomWaypoint(wp, alwaysActiveGlobal: alwaysGlobal)
                        }
                    },
                    onDelete: { id in
                        Task {
                            await appState.deleteCustomWaypoint(id: id)
                        }
                    }
                )
            }
            .sheet(isPresented: $showWaypointsList) {
                NavigationStack {
                    List {
                        if appState.activeCustomWaypoints.isEmpty {
                            ContentUnavailableView(
                                "Aucun call personnalisé dans ce projet",
                                systemImage: "mappin.slash",
                                description: Text("Appuie sur « Poser un Call sur la carte » puis touche la route pour enregistrer tes propres annonces.")
                            )
                        } else {
                            ForEach(appState.activeCustomWaypoints) { wp in
                                Button {
                                    showWaypointsList = false
                                    editingWaypoint = wp
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(wp.title ?? wp.calls.first?.spokenText ?? "Waypoint")
                                                .font(.headline)
                                                .foregroundStyle(.white)
                                            Spacer()
                                            Text(wp.scope == .global ? "Tous projets" : (appState.activeProject?.name ?? "Projet"))
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.cyan.opacity(0.2), in: Capsule())
                                                .foregroundStyle(.cyan)
                                        }
                                        ForEach(wp.calls) { call in
                                            Text("• \(call.spokenText)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .navigationTitle("Calls — \(appState.activeProject?.name ?? "Projet")")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Fermer") { showWaypointsList = false }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Map Camera & Search Helpers

    private func centerOnUserLocation() {
        appState.sensorManager.requestOneShotLocation()
        if let coord = appState.currentCoordinate {
            cameraPosition = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: coord.latitude, longitude: coord.longitude),
                latitudinalMeters: 1200,
                longitudinalMeters: 1200
            ))
        } else {
            cameraPosition = .userLocation(fallback: .automatic)
        }
    }

    private func centerMapOnProject() {
        if let origin = appState.activePackage?.origin {
            cameraPosition = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: origin.latitude, longitude: origin.longitude),
                latitudinalMeters: 2200,
                longitudinalMeters: 2200
            ))
        } else if let firstWp = appState.activeProject?.customWaypoints.first {
            cameraPosition = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: firstWp.coordinate.latitude, longitude: firstWp.coordinate.longitude),
                latitudinalMeters: 1500,
                longitudinalMeters: 1500
            ))
        }
    }

    private func searchPlaceAndCenter() async {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearchingPlace = true
        defer { isSearchingPlace = false }

        if let found = await Self.lookupFirstCoordinate(query: q) {
            cameraPosition = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: found.latitude, longitude: found.longitude),
                latitudinalMeters: 2500,
                longitudinalMeters: 2500
            ))
        }
    }

    private nonisolated static func lookupFirstCoordinate(query: String) async -> GeoCoordinate? {
        await withCheckedContinuation { continuation in
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            let search = MKLocalSearch(request: request)
            search.start { response, _ in
                if let coord = response?.mapItems.first?.placemark.coordinate {
                    continuation.resume(returning: GeoCoordinate(latitude: coord.latitude, longitude: coord.longitude))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func visualTriggerRadius(for wp: CustomCallWaypoint) -> CLLocationDistance {
        guard let first = wp.calls.first else { return 35.0 }
        switch first.triggerMode {
        case .dynamicAnticipation(_, let minDist, _):
            return max(30.0, minDist)
        case .fixedDistanceAhead(let m):
            return max(20.0, m)
        case .onZoneEntry(let r):
            return max(15.0, r)
        }
    }

    private func cornerCoordinates(for note: PaceNote, in samples: [RoadSample]) -> [CLLocationCoordinate2D] {
        samples
            .filter { $0.s >= note.distanceStart && $0.s <= note.distanceEnd }
            .map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
    }
}

private struct IdentifiableCoord: Identifiable {
    let id = UUID()
    let coord: GeoCoordinate
}

// MARK: - Custom Waypoint & Multiple Written Calls Editor Sheet

struct CustomWaypointEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let projectName: String
    let coordinate: GeoCoordinate
    let defaultHeading: Double
    let existingWaypoint: CustomCallWaypoint?
    let onPreviewSpeech: (String) -> Void
    let onSave: (CustomCallWaypoint, Bool) -> Void
    let onDelete: ((UUID) -> Void)?

    @State private var title: String
    @State private var calls: [CustomCallEntry]
    @State private var isDirectional: Bool
    @State private var headingDegrees: Double
    @State private var alwaysActiveGlobal: Bool
    @State private var triggerKind: TriggerKindChoice
    @State private var fixedDistanceMeters: Double

    enum TriggerKindChoice: String, CaseIterable {
        case dynamic = "Anticipation vitesse (recommandé)"
        case fixed = "Distance fixe avant le point"
        case onZone = "À l'entrée du rayon"
    }

    init(
        projectName: String,
        coordinate: GeoCoordinate,
        defaultHeading: Double,
        existingWaypoint: CustomCallWaypoint?,
        defaultAlwaysGlobal: Bool = false,
        onPreviewSpeech: @escaping (String) -> Void,
        onSave: @escaping (CustomCallWaypoint, Bool) -> Void,
        onDelete: ((UUID) -> Void)?
    ) {
        self.projectName = projectName
        self.coordinate = coordinate
        self.defaultHeading = defaultHeading
        self.existingWaypoint = existingWaypoint
        self.onPreviewSpeech = onPreviewSpeech
        self.onSave = onSave
        self.onDelete = onDelete

        _title = State(initialValue: existingWaypoint?.title ?? "")
        _calls = State(initialValue: existingWaypoint?.calls ?? [
            CustomCallEntry(spokenText: "", category: .paceNote, priority: .high),
        ])
        if case let .directional(hdg, _) = existingWaypoint?.headingConstraint {
            _isDirectional = State(initialValue: true)
            _headingDegrees = State(initialValue: hdg)
        } else {
            _isDirectional = State(initialValue: false)
            _headingDegrees = State(initialValue: defaultHeading)
        }
        _alwaysActiveGlobal = State(initialValue: defaultAlwaysGlobal)

        if let firstMode = existingWaypoint?.calls.first?.triggerMode {
            switch firstMode {
            case .dynamicAnticipation:
                _triggerKind = State(initialValue: .dynamic)
                _fixedDistanceMeters = State(initialValue: 80.0)
            case .fixedDistanceAhead(let m):
                _triggerKind = State(initialValue: .fixed)
                _fixedDistanceMeters = State(initialValue: m)
            case .onZoneEntry(let r):
                _triggerKind = State(initialValue: .onZone)
                _fixedDistanceMeters = State(initialValue: r)
            }
        } else {
            _triggerKind = State(initialValue: .dynamic)
            _fixedDistanceMeters = State(initialValue: 80.0)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Projet : \(projectName)") {
                    TextField("Nom du repère (optionnel, ex. Pont glissant)", text: $title)
                    Text(String(format: "GPS : %.5f, %.5f", coordinate.latitude, coordinate.longitude))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Toggle("Actif dans TOUS les projets (alerte globale)", isOn: $alwaysActiveGlobal)
                }

                Section("Calls vocaux lus à cette position") {
                    ForEach($calls) { $call in
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Ex: Attention gravier sortie virage, ne pas couper", text: $call.spokenText, axis: .vertical)
                                .lineLimit(2...4)

                            HStack {
                                Picker("Type", selection: $call.category) {
                                    ForEach(CustomCallCategory.allCases, id: \.self) { cat in
                                        Text(RallyTheme.categoryLabelFR(cat)).tag(cat)
                                    }
                                }
                                .labelsHidden()

                                Picker("Priorité", selection: $call.priority) {
                                    ForEach(CustomCallPriority.allCases, id: \.self) { p in
                                        Text(RallyTheme.priorityLabelFR(p)).tag(p)
                                    }
                                }
                                .labelsHidden()
                            }

                            HStack {
                                Button {
                                    onPreviewSpeech(call.spokenText)
                                } label: {
                                    Label("Tester la voix", systemImage: "speaker.wave.2.fill")
                                        .font(.caption.bold())
                                }
                                .buttonStyle(.bordered)
                                .tint(.cyan)
                                .disabled(call.spokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                                Spacer()

                                if calls.count > 1 {
                                    Button(role: .destructive) {
                                        calls.removeAll { $0.id == call.id }
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    Button {
                        calls.append(CustomCallEntry(spokenText: "", category: .paceNote, priority: .high))
                    } label: {
                        Label("Ajouter un autre call sur ce waypoint", systemImage: "plus.circle.fill")
                    }
                }

                Section("Déclenchement & Sens d'approche") {
                    Picker("Mode", selection: $triggerKind) {
                        ForEach(TriggerKindChoice.allCases, id: \.self) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }

                    if triggerKind != .dynamic {
                        HStack {
                            Text(triggerKind == .fixed ? "Annoncer avant" : "Rayon de zone")
                            Spacer()
                            Text("\(Int(fixedDistanceMeters)) m")
                                .monospacedDigit()
                        }
                        Slider(value: $fixedDistanceMeters, in: 15...250, step: 5)
                    }

                    Toggle("Uniquement dans le sens d'approche (±55°)", isOn: $isDirectional)
                    if isDirectional {
                        HStack {
                            Text("Cap d'approche")
                            Spacer()
                            Text("\(Int(headingDegrees.rounded()))°")
                                .monospacedDigit()
                        }
                        Slider(value: $headingDegrees, in: 0...359, step: 5)
                    }
                }

                if let existing = existingWaypoint, let onDelete {
                    Section {
                        Button("Supprimer ce waypoint", role: .destructive) {
                            onDelete(existing.id)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(existingWaypoint == nil ? "Nouveau Waypoint Vocal" : "Modifier Waypoint")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") {
                        saveAndClose()
                    }
                    .disabled(validCalls.isEmpty)
                }
            }
        }
    }

    private var validCalls: [CustomCallEntry] {
        let mode: WaypointTriggerMode = switch triggerKind {
        case .dynamic: .dynamicAnticipation()
        case .fixed: .fixedDistanceAhead(meters: fixedDistanceMeters)
        case .onZone: .onZoneEntry(radiusMeters: fixedDistanceMeters)
        }
        return calls.compactMap { entry in
            let text = entry.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var copy = entry
            copy.spokenText = text
            copy.triggerMode = mode
            return copy
        }
    }

    private func saveAndClose() {
        let finalCalls = validCalls
        guard !finalCalls.isEmpty else { return }

        let constraint: HeadingConstraint = isDirectional
            ? .directional(headingDegrees: headingDegrees, toleranceDegrees: 55.0)
            : .anyDirection
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)

        let wp = CustomCallWaypoint(
            id: existingWaypoint?.id ?? UUID(),
            title: cleanTitle.isEmpty ? nil : cleanTitle,
            coordinate: coordinate,
            headingConstraint: constraint,
            scope: alwaysActiveGlobal ? .global : (existingWaypoint?.scope ?? .global),
            snappedRouteDistanceS: existingWaypoint?.snappedRouteDistanceS,
            calls: finalCalls
        )
        onSave(wp, alwaysActiveGlobal)
        dismiss()
    }
}
