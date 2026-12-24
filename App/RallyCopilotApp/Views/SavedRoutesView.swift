import CoreGeo
import SwiftUI
import UniformTypeIdentifiers

/// Predefined Routes & Offline Multi-Source Enrichment Tab ("Itinéraires").
/// Users define routes A->B or import GPX files ahead of time, then download
/// IGN altitude/crests/bumps, OSM road attributes, weather & 3D line-of-sight data.
struct SavedRoutesView: View {
    @Bindable var appState: RallyAppState
    @State private var showGPXImporter = false
    @State private var showNewRouteSheet = false
    @State private var routeToDelete: SavedRallyRoute?

    var body: some View {
        NavigationStack {
            Group {
                if appState.savedRoutes.isEmpty {
                    ContentUnavailableView(
                        "Aucun itinéraire préparé",
                        systemImage: "map.circle",
                        description: Text("Préparez un trajet à l'avance et téléchargez relief, bosses et météo pour des calls ultra-précis hors-ligne.")
                    )
                } else {
                    List {
                        Section {
                            ForEach(appState.savedRoutes) { route in
                                routeCard(route)
                                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Itinéraires")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            showNewRouteSheet = true
                        } label: {
                            Label("Nouvel itinéraire A → B", systemImage: "plus.circle")
                        }
                        Button {
                            showGPXImporter = true
                        } label: {
                            Label("Importer un fichier .GPX", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.headline.bold())
                    }
                    .accessibilityIdentifier("savedRoutesAddButton")
                }
            }
            .fileImporter(
                isPresented: $showGPXImporter,
                allowedContentTypes: [UTType(filenameExtension: "gpx") ?? .xml, .xml],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    appState.importGPXAsSavedRoute(url: url)
                }
            }
            .sheet(isPresented: $showNewRouteSheet) {
                NewSavedRouteSheet(appState: appState)
                    .preferredColorScheme(.dark)
            }
            .confirmationDialog(
                "Supprimer cet itinéraire ?",
                isPresented: Binding(
                    get: { routeToDelete != nil },
                    set: { if !$0 { routeToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Supprimer", role: .destructive) {
                    if let r = routeToDelete {
                        appState.deleteSavedRoute(id: r.id)
                    }
                    routeToDelete = nil
                }
                Button("Annuler", role: .cancel) {
                    routeToDelete = nil
                }
            }
        }
    }

    private func routeCard(_ route: SavedRallyRoute) -> some View {
        let accent = appState.hudConfig.accentTheme.color
        let isEnriching = (appState.enrichingRouteId == route.id)

        return VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(route.name)
                        .font(.headline.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text(formatDistance(route.package.totalLengthMeters))
                        Text("•")
                        Text("\(Int(route.sinuosityDegPerKm.rounded()))°/km")
                        Text("•")
                        Text("\(route.cornersCount) virages")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                Menu {
                    Button {
                        _ = appState.createSegmentFromSavedRoute(id: route.id)
                        appState.selectedTab = .chrono
                    } label: {
                        Label("Créer un segment Chrono", systemImage: "stopwatch")
                    }
                    Button(role: .destructive) {
                        routeToDelete = route
                    } label: {
                        Label("Supprimer", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }

            // Offline Enriched Badge
            if route.isEnrichedOffline {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Text("MODE PRÉCIS HORS-LIGNE")
                        .font(.system(size: 10, weight: .black))
                        .foregroundStyle(.green)
                    Spacer()
                    if route.bumpsCount > 0 {
                        Text("\(route.bumpsCount) bosses")
                            .font(.caption2.bold())
                            .foregroundStyle(.yellow)
                    }
                    if route.blindCornersCount > 0 {
                        Text("• \(route.blindCornersCount) aveugles")
                            .font(.caption2.bold())
                            .foregroundStyle(.purple)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.green.opacity(0.14), in: Capsule())
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "icloud.and.arrow.down")
                        .foregroundStyle(.orange)
                    Text("Non enrichi — téléchargez relief, bosses & météo")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }

            // Source Completeness Chips
            HStack(spacing: 6) {
                sourceChip(label: "OSM", state: route.statusForLayer("osm"))
                sourceChip(label: "Alti", state: route.statusForLayer("elevation"))
                sourceChip(label: "Météo", state: route.statusForLayer("weather"))
                sourceChip(label: "3D", state: route.isEnrichedOffline ? .ok : nil)
                Spacer()
            }

            // Enrichment Progress
            if isEnriching {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: appState.enrichmentProgress)
                        .tint(accent)
                    Text(appState.enrichmentStageMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            // Action Buttons (Single-line compact, explicit HStack so SwiftUI List never collapses text)
            HStack(spacing: 6) {
                Button {
                    Task { await appState.enrichSavedRoute(id: route.id) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.circle.fill")
                        Text(route.isEnrichedOffline ? "Actualiser" : "Enrichir")
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(isEnriching)

                Button {
                    appState.openSavedRouteForNavigation(id: route.id, simulate: false)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "location.north.fill")
                        Text("Y aller")
                    }
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)

                Button {
                    appState.openSavedRouteForNavigation(id: route.id, simulate: true)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                        Text("Simuler")
                    }
                    .font(.caption.bold())
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .tint(accent)
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(route.isEnrichedOffline ? Color.green.opacity(0.35) : Color.white.opacity(0.12), lineWidth: 1.2)
        )
    }

    private func sourceChip(label: String, state: SourceCompletenessState?) -> some View {
        let (color, icon): (Color, String) = switch state {
        case .ok: (.green, "checkmark.circle.fill")
        case .partial, .fallback: (.yellow, "exclamationmark.circle.fill")
        case .unavailable: (.red, "xmark.circle.fill")
        case nil: (.gray, "circle")
        }
        return HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .bold))
            Text(label)
                .font(.system(size: 10, weight: .bold))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
    }

    private func formatDistance(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.1f km", meters / 1000.0) : "\(Int(meters.rounded())) m"
    }
}

// MARK: - Create Predefined Route A -> B Sheet

private struct NewSavedRouteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    @State private var name: String = ""
    @State private var destQuery: String = ""
    @State private var preferSmall: Bool = true
    @State private var isCreating: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Nom de l'itinéraire") {
                    TextField("Ex: Col de la Bonette", text: $name)
                }

                Section("Destination") {
                    TextField("Ville, col ou adresse...", text: $destQuery)
                        .autocorrectionDisabled()
                    Toggle("Privilégier les petites routes", isOn: $preferSmall)
                        .tint(appState.hudConfig.accentTheme.color)
                }

                if let err = errorMessage {
                    Section {
                        Text(err)
                            .font(.caption.bold())
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task { await createRoute() }
                    } label: {
                        HStack {
                            Spacer()
                            if isCreating {
                                ProgressView().tint(.white)
                            } else {
                                Label("Calculer & enregistrer", systemImage: "checkmark.circle.fill")
                                    .font(.headline.bold())
                            }
                            Spacer()
                        }
                    }
                    .disabled(isCreating || destQuery.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .navigationTitle("Nouvel itinéraire")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
            }
        }
    }

    private func createRoute() async {
        guard let startCoord = appState.currentCoordinate ?? appState.displayCoordinate else {
            errorMessage = "Position GPS actuelle introuvable."
            return
        }
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }

        guard let dest = await appState.placeSearch.searchFirst(query: destQuery, near: startCoord) else {
            errorMessage = "Destination introuvable."
            return
        }
        let routeName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? dest.label
            : name.trimmingCharacters(in: .whitespacesAndNewlines)
        let start = RoutePlanStop(label: "Départ", coordinate: startCoord)
        if let saved = await appState.createSavedRouteFromPlan(
            name: routeName,
            start: start,
            destination: dest,
            preferSmall: preferSmall
        ) {
            dismiss()
            Task { await appState.enrichSavedRoute(id: saved.id) }
        } else {
            errorMessage = "Impossible de calculer le tracé."
        }
    }
}
