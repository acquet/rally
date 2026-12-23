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

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                MapReader { proxy in
                    Map(position: $cameraPosition) {
                        UserAnnotation()

                        // Base route centerline
                        if let pkg = appState.activePackage, pkg.samples.count >= 2 {
                            MapPolyline(coordinates: pkg.samples.map {
                                CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                            })
                            .stroke(.white.opacity(0.35), lineWidth: 5)

                            // Severity-colored corner overlays (6 -> 1 / Épingle)
                            ForEach(pkg.paceNotes) { note in
                                let segCoords = cornerCoordinates(for: note, in: pkg.samples)
                                if segCoords.count >= 2 {
                                    MapPolyline(coordinates: segCoords)
                                        .stroke(RallyTheme.color(for: note.severity), lineWidth: 7)
                                }
                            }

                            // Major hazards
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

                        // User Custom Geo-Triggered Waypoint Pins (Route + Global)
                        ForEach(appState.allVisibleWaypoints) { wp in
                            let cat = wp.calls.first?.category ?? .paceNote
                            Annotation(
                                wp.title ?? wp.calls.first?.spokenText ?? "Call",
                                coordinate: CLLocationCoordinate2D(latitude: wp.coordinate.latitude, longitude: wp.coordinate.longitude)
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

                // Bottom Overlay Bar
                VStack(spacing: 10) {
                    if isPinPlacementMode {
                        Text("Touche un endroit sur la carte pour poser ton waypoint vocal")
                            .font(.subheadline.bold())
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.cyan, in: Capsule())
                    }

                    HStack(spacing: 12) {
                        Button {
                            isPinPlacementMode.toggle()
                        } label: {
                            Label(
                                isPinPlacementMode ? "Annuler" : "Poser un Waypoint",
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
                            Label("\(appState.allVisibleWaypoints.count)", systemImage: "list.bullet")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.gray.opacity(0.45))
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
            }
            .navigationTitle("Carte & Waypoints")
            .navigationBarTitleDisplayMode(.inline)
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
                    coordinate: item.coord,
                    defaultHeading: inferredHdg,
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
            .sheet(item: $editingWaypoint) { existing in
                let attached: Bool = {
                    if case .route = existing.scope { return true }
                    return false
                }()
                CustomWaypointEditorSheet(
                    coordinate: existing.coordinate,
                    defaultHeading: appState.currentHeadingDegrees,
                    existingWaypoint: existing,
                    hasActiveRoute: appState.activePackage != nil,
                    defaultAttachToRoute: attached,
                    onPreviewSpeech: { appState.audioOutput.previewText($0) },
                    onSave: { wp, attachToRoute in
                        Task {
                            await appState.saveCustomWaypoint(wp, attachToActiveRoute: attachToRoute)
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
                        if appState.allVisibleWaypoints.isEmpty {
                            ContentUnavailableView(
                                "Aucun waypoint vocal",
                                systemImage: "mappin.slash",
                                description: Text("Appuie sur « Poser un Waypoint » puis touche la carte pour écrire tes propres calls.")
                            )
                        } else {
                            ForEach(appState.allVisibleWaypoints) { wp in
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
                                            Text(wp.scope == .global ? "Global" : "Trajet")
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
                    .navigationTitle("Mes Waypoints Vocaux")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Fermer") { showWaypointsList = false }
                        }
                    }
                }
            }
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

    let coordinate: GeoCoordinate
    let defaultHeading: Double
    let existingWaypoint: CustomCallWaypoint?
    let hasActiveRoute: Bool
    let onPreviewSpeech: (String) -> Void
    let onSave: (CustomCallWaypoint, Bool) -> Void
    let onDelete: ((UUID) -> Void)?

    @State private var title: String
    @State private var calls: [CustomCallEntry]
    @State private var isDirectional: Bool
    @State private var headingDegrees: Double
    @State private var attachToActiveRoute: Bool
    @State private var triggerKind: TriggerKindChoice
    @State private var fixedDistanceMeters: Double

    enum TriggerKindChoice: String, CaseIterable {
        case dynamic = "Anticipation vitesse"
        case fixed = "Distance fixe"
        case onZone = "À l'arrivée (rayon)"
    }

    init(
        coordinate: GeoCoordinate,
        defaultHeading: Double,
        existingWaypoint: CustomCallWaypoint?,
        hasActiveRoute: Bool,
        defaultAttachToRoute: Bool = true,
        onPreviewSpeech: @escaping (String) -> Void,
        onSave: @escaping (CustomCallWaypoint, Bool) -> Void,
        onDelete: ((UUID) -> Void)?
    ) {
        self.coordinate = coordinate
        self.defaultHeading = defaultHeading
        self.existingWaypoint = existingWaypoint
        self.hasActiveRoute = hasActiveRoute
        self.onPreviewSpeech = onPreviewSpeech
        self.onSave = onSave
        self.onDelete = onDelete

        _title = State(initialValue: existingWaypoint?.title ?? "")
        _calls = State(initialValue: existingWaypoint?.calls ?? [
            CustomCallEntry(spokenText: "", category: .danger, priority: .high),
        ])
        if case let .directional(hdg, _) = existingWaypoint?.headingConstraint {
            _isDirectional = State(initialValue: true)
            _headingDegrees = State(initialValue: hdg)
        } else {
            _isDirectional = State(initialValue: false)
            _headingDegrees = State(initialValue: defaultHeading)
        }
        _attachToActiveRoute = State(initialValue: hasActiveRoute && defaultAttachToRoute)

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
                Section("Position du Waypoint") {
                    TextField("Titre court (optionnel, ex. Pont glissant)", text: $title)
                    Text(String(format: "GPS : %.5f, %.5f", coordinate.latitude, coordinate.longitude))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    if hasActiveRoute {
                        Toggle("Lier à ce trajet (sinon Global / Free Ride)", isOn: $attachToActiveRoute)
                    }
                }

                Section("Calls vocaux à lire à cette position") {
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

                Section("Déclenchement & Directionnalité") {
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
            scope: attachToActiveRoute ? (existingWaypoint?.scope ?? .global) : .global,
            snappedRouteDistanceS: existingWaypoint?.snappedRouteDistanceS,
            calls: finalCalls
        )
        onSave(wp, attachToActiveRoute)
        dismiss()
    }
}
