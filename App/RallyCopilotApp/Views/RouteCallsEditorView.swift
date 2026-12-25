import CoreGeo
import CoreLocation
import Enrichment
import MapKit
import PaceNoteEngine
import SwiftUI

/// Full editor allowing the user to author their OWN spoken rally calls on a saved route:
/// - Place custom geo-triggered voice waypoints directly on the map (`Carte` mode)
/// - Edit or delete auto-detected corner calls, or clear them for a 100% custom roadbook (`Liste` mode).
struct RouteCallsEditorView: View {
    enum EditorMode: String, CaseIterable {
        case map = "Carte"
        case list = "Liste"
    }

    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState
    let routeId: UUID

    @State private var mode: EditorMode = .map
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var mapCenterCoord: GeoCoordinate?
    @State private var composerCoordinate: GeoCoordinate?
    @State private var editingWaypoint: CustomCallWaypoint?
    @State private var editingPaceNote: PaceNote?

    private var route: SavedRallyRoute? {
        appState.savedRoutes.first(where: { $0.id == routeId })
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Vue", selection: $mode) {
                    ForEach(EditorMode.allCases, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                if let route {
                    if mode == .map {
                        mapEditorContent(route: route)
                    } else {
                        listEditorContent(route: route)
                    }
                } else {
                    ContentUnavailableView("Itinéraire introuvable", systemImage: "map")
                }
            }
            .navigationTitle(route?.name ?? "Éditer mes calls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(role: .destructive) {
                            clearAllAutoNotes()
                        } label: {
                            Label("Supprimer les calls auto (100% perso)", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .onAppear {
                if let pkg = route?.package {
                    fitCamera(to: pkg.samples.map { GeoCoordinate(latitude: $0.latitude, longitude: $0.longitude) })
                }
            }
            .sheet(isPresented: Binding(
                get: { composerCoordinate != nil || editingWaypoint != nil },
                set: { if !$0 { composerCoordinate = nil; editingWaypoint = nil } }
            )) {
                if let route {
                    CustomCallComposerSheet(
                        appState: appState,
                        existingWaypoint: editingWaypoint,
                        coordinate: editingWaypoint?.coordinate ?? composerCoordinate ?? route.package.origin
                    ) { wp, isNew in
                        let updatedPkg = isNew
                            ? RoutePackageEditor.addCustomWaypoint(wp, to: route.package, autoSnapToRoute: true, inferRouteHeadingIfAnyDirection: true)
                            : RoutePackageEditor.updateCustomWaypoint(wp, in: route.package, reSnapToRoute: true)
                        appState.updateSavedRoutePackage(routeId: routeId, newPackage: updatedPkg)
                    }
                    .preferredColorScheme(.dark)
                }
            }
            .sheet(item: $editingPaceNote) { note in
                if let route {
                    EditPaceNoteSheet(appState: appState, note: note) { patch in
                        let updatedPkg = RoutePackageEditor.editPaceNote(
                            id: note.id,
                            in: route.package,
                            patch: patch,
                            notationSystem: appState.notationSystem,
                            vehicle: appState.selectedVehicle,
                            languageCode: "fr"
                        )
                        appState.updateSavedRoutePackage(routeId: routeId, newPackage: updatedPkg)
                    } onDelete: {
                        var pkg = route.package
                        pkg.paceNotes.removeAll { $0.id == note.id }
                        appState.updateSavedRoutePackage(routeId: routeId, newPackage: pkg)
                    }
                    .preferredColorScheme(.dark)
                }
            }
        }
    }

    private func mapEditorContent(route: SavedRallyRoute) -> some View {
        ZStack {
            MapReader { proxy in
                Map(position: $cameraPosition) {
                    let chunks = chunked(route.package.samples.map {
                        CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                    }, size: 180)
                    ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                        MapPolyline(coordinates: chunk)
                            .stroke(appState.hudConfig.accentTheme.color.opacity(0.8), style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                    }

                    ForEach(route.package.paceNotes) { note in
                        let segCoords = cornerCoords(for: note, in: route.package.samples)
                        if segCoords.count >= 2 {
                            MapPolyline(coordinates: segCoords)
                                .stroke(RallyTheme.color(for: note.severity), style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                        }
                    }

                    ForEach(route.package.customWaypoints) { wp in
                        Annotation(wp.title ?? wp.calls.first?.spokenText ?? "Call", coordinate: CLLocationCoordinate2D(latitude: wp.coordinate.latitude, longitude: wp.coordinate.longitude)) {
                            Button {
                                editingWaypoint = wp
                            } label: {
                                ZStack {
                                    Circle().fill(Color.black.opacity(0.92)).frame(width: 30, height: 30)
                                    Circle().stroke(Color.purple, lineWidth: 2).frame(width: 30, height: 30)
                                    Image(systemName: "megaphone.fill")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.purple)
                                }
                            }
                            .buttonStyle(.plain)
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
                        composerCoordinate = GeoCoordinate(latitude: c.latitude, longitude: c.longitude)
                    }
                }
            }

            Image(systemName: "plus.circle.fill")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.white, .purple)
                .shadow(color: .black.opacity(0.6), radius: 4)
                .allowsHitTesting(false)

            VStack {
                HStack {
                    Text("\(route.package.customWaypoints.count) perso • \(route.package.paceNotes.count) auto")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.84), in: Capsule())
                    Spacer()
                }
                .padding(12)

                Spacer()

                Button {
                    composerCoordinate = mapCenterCoord ?? route.package.origin
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "megaphone.fill")
                        Text("Poser un call ici")
                    }
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(.purple, in: Capsule())
                    .shadow(color: .black.opacity(0.55), radius: 8)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("addCustomCallOnMapButton")
                .padding(.bottom, 16)
            }
        }
    }

    private func listEditorContent(route: SavedRallyRoute) -> some View {
        List {
            Section("Mes calls personnalisés (\(route.package.customWaypoints.count))") {
                if route.package.customWaypoints.isEmpty {
                    Text("Aucun call perso — bascule sur « Carte » ou appuie ci-dessous pour en ajouter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(route.package.customWaypoints) { wp in
                    Button {
                        editingWaypoint = wp
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "megaphone.fill")
                                .foregroundStyle(.purple)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(wp.calls.first?.spokenText ?? wp.title ?? "Call")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)
                                if let s = wp.snappedRouteDistanceS {
                                    Text(String(format: "km %.2f", s / 1000.0))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            let updated = RoutePackageEditor.removeCustomWaypoint(id: wp.id, from: route.package)
                            appState.updateSavedRoutePackage(routeId: routeId, newPackage: updated)
                        } label: {
                            Label("Supprimer", systemImage: "trash")
                        }
                    }
                }

                Button {
                    composerCoordinate = route.package.origin
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle.fill").foregroundStyle(.purple)
                        Text("Ajouter un call au départ")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.purple)
                    }
                }
            }

            Section("Notes de virages (\(route.package.paceNotes.count))") {
                ForEach(route.package.paceNotes) { note in
                    let accent = RallyTheme.color(for: note.severity)
                    Button {
                        editingPaceNote = note
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                                .font(.title3.weight(.black))
                                .foregroundStyle(accent)
                                .frame(width: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text("\(note.direction == .left ? "G" : "D") \(note.severity == .hairpin ? "ÉP" : note.notationValue)")
                                        .font(.subheadline.weight(.black))
                                        .foregroundStyle(.white)
                                    if note.isManuallyEdited {
                                        Text("PERSO")
                                            .font(.system(size: 8, weight: .black))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.purple, in: Capsule())
                                    }
                                }
                                Text(note.spokenText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(String(format: "%.1f km", note.distanceStart / 1000.0))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func clearAllAutoNotes() {
        guard let route else { return }
        var pkg = route.package
        pkg.paceNotes.removeAll()
        appState.updateSavedRoutePackage(routeId: routeId, newPackage: pkg)
    }

    private func cornerCoords(for note: PaceNote, in samples: [RoadSample]) -> [CLLocationCoordinate2D] {
        guard samples.count >= 2 else { return [] }
        return samples
            .filter { $0.s >= note.distanceStart - 2.0 && $0.s <= note.distanceEnd + 2.0 }
            .map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
    }

    private func fitCamera(to coords: [GeoCoordinate]) {
        guard let first = coords.first else { return }
        var minLat = first.latitude, maxLat = first.latitude
        var minLon = first.longitude, maxLon = first.longitude
        for c in coords {
            minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
            minLon = min(minLon, c.longitude); maxLon = max(maxLon, c.longitude)
        }
        cameraPosition = .region(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (minLat + maxLat) * 0.5, longitude: (minLon + maxLon) * 0.5),
            span: MKCoordinateSpan(
                latitudeDelta: max(0.01, (maxLat - minLat) * 1.45),
                longitudeDelta: max(0.01, (maxLon - minLon) * 1.45)
            )
        ))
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

// MARK: - Compose Custom Geo-Triggered Voice Call

private struct CustomCallComposerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState
    let existingWaypoint: CustomCallWaypoint?
    let coordinate: GeoCoordinate
    let onSave: (CustomCallWaypoint, Bool) -> Void

    @State private var spokenText: String = ""
    @State private var category: CustomCallCategory = .paceNote
    @State private var priority: CustomCallPriority = .high
    @State private var triggerDistanceChoice: Int = 0 // 0 = auto dynamic, else fixed meters

    private let triggerChoices = [0, 50, 100, 150, 200]

    var body: some View {
        NavigationStack {
            Form {
                Section("Annonce vocale") {
                    TextField("Ex: Attention gravier corde", text: $spokenText)
                    Button {
                        appState.audioOutput.previewText(spokenText)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "speaker.wave.2.fill")
                            Text("Écouter")
                        }
                        .font(.subheadline.bold())
                    }
                    .disabled(spokenText.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                Section("Type & priorité") {
                    Picker("Catégorie", selection: $category) {
                        Text("Note").tag(CustomCallCategory.paceNote)
                        Text("Danger").tag(CustomCallCategory.danger)
                        Text("Freinage").tag(CustomCallCategory.brakingPoint)
                        Text("Repère").tag(CustomCallCategory.landmark)
                    }
                    .pickerStyle(.segmented)

                    Picker("Priorité", selection: $priority) {
                        Text("Normal").tag(CustomCallPriority.normal)
                        Text("Important").tag(CustomCallPriority.high)
                        Text("Critique").tag(CustomCallPriority.critical)
                    }
                    .pickerStyle(.segmented)
                }

                Section("Déclenchement") {
                    Picker("Anticipation", selection: $triggerDistanceChoice) {
                        ForEach(triggerChoices, id: \.self) { m in
                            Text(m == 0 ? "Auto" : "\(m)m").tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle(existingWaypoint == nil ? "Nouveau call perso" : "Modifier le call")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") {
                        let mode: WaypointTriggerMode = triggerDistanceChoice == 0
                            ? .dynamicAnticipation()
                            : .fixedDistanceAhead(meters: Double(triggerDistanceChoice))
                        if var wp = existingWaypoint {
                            wp.calls = [CustomCallEntry(
                                spokenText: spokenText,
                                category: category,
                                priority: priority,
                                triggerMode: mode
                            )]
                            wp.title = spokenText
                            onSave(wp, false)
                        } else {
                            let wp = CustomCallWaypoint(
                                title: spokenText,
                                coordinate: coordinate,
                                spokenText: spokenText,
                                category: category,
                                priority: priority,
                                triggerMode: mode
                            )
                            onSave(wp, true)
                        }
                        dismiss()
                    }
                    .disabled(spokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let wp = existingWaypoint, let call = wp.calls.first {
                    spokenText = call.spokenText
                    category = call.category
                    priority = call.priority
                    if case .fixedDistanceAhead(let m) = call.triggerMode {
                        triggerDistanceChoice = Int(m.rounded())
                    }
                }
            }
        }
    }
}

// MARK: - Edit Auto-Generated Pace Note

private struct EditPaceNoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState
    let note: PaceNote
    let onApply: (PaceNoteEditPatch) -> Void
    let onDelete: () -> Void

    @State private var direction: TurnDirection = .left
    @State private var severity: CornerSeverity = .grade3
    @State private var braking: BrakingLevel = .none
    @State private var customText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Géométrie du virage") {
                    Picker("Sens", selection: $direction) {
                        Text("Gauche").tag(TurnDirection.left)
                        Text("Droite").tag(TurnDirection.right)
                    }
                    .pickerStyle(.segmented)

                    Picker("Sévérité", selection: $severity) {
                        Text("Épingle").tag(CornerSeverity.hairpin)
                        Text("1").tag(CornerSeverity.grade1)
                        Text("2").tag(CornerSeverity.grade2)
                        Text("3").tag(CornerSeverity.grade3)
                        Text("4").tag(CornerSeverity.grade4)
                        Text("5").tag(CornerSeverity.grade5)
                        Text("6").tag(CornerSeverity.grade6)
                    }

                    Picker("Freinage", selection: $braking) {
                        Text("Aucun").tag(BrakingLevel.none)
                        Text("Soulage").tag(BrakingLevel.lift)
                        Text("Frein").tag(BrakingLevel.brake)
                        Text("Gros frein").tag(BrakingLevel.hardBrake)
                    }
                }

                Section("Texte personnalisé (optionnel)") {
                    TextField("Laisser vide pour générer automatiquement", text: $customText)
                    Button {
                        let sample = customText.trimmingCharacters(in: .whitespaces).isEmpty ? note.spokenText : customText
                        appState.audioOutput.previewText(sample)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "speaker.wave.2.fill")
                            Text("Écouter")
                        }
                    }
                }

                Section {
                    Button(role: .destructive) {
                        onDelete()
                        dismiss()
                    } label: {
                        Text("Supprimer ce call")
                    }
                }
            }
            .navigationTitle("Modifier la note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Valider") {
                        onApply(PaceNoteEditPatch(
                            severity: severity,
                            direction: direction,
                            brakingLevel: braking,
                            customSpokenText: customText.trimmingCharacters(in: .whitespaces).isEmpty ? nil : customText
                        ))
                        dismiss()
                    }
                }
            }
            .onAppear {
                direction = note.direction
                severity = note.severity
                braking = note.brakingLevel
                customText = note.isManuallyEdited ? note.spokenText : ""
            }
        }
    }
}
