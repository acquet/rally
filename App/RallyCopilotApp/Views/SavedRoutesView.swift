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
    @State private var editingCallsRouteId: UUID?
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
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showGPXImporter = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.subheadline.bold())
                    }
                    .accessibilityLabel("Importer un GPX")
                    .accessibilityIdentifier("savedRoutesImportGPXButton")

                    Button {
                        showNewRouteSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.headline.bold())
                    }
                    .accessibilityLabel("Nouvel itinéraire")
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
                RouteBuilderSheet(appState: appState) { saved, openCalls in
                    if openCalls {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            editingCallsRouteId = saved.id
                        }
                    }
                }
                .preferredColorScheme(.dark)
            }
            .sheet(isPresented: Binding(
                get: { editingCallsRouteId != nil },
                set: { if !$0 { editingCallsRouteId = nil } }
            )) {
                if let rid = editingCallsRouteId {
                    RouteCallsEditorView(appState: appState, routeId: rid)
                        .preferredColorScheme(.dark)
                }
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
                        editingCallsRouteId = route.id
                    } label: {
                        Label("Éditer mes calls", systemImage: "megaphone.fill")
                    }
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

            // Source Completeness Chips + Custom Calls Editor pill
            HStack(spacing: 5) {
                sourceChip(label: "OSM", state: route.statusForLayer("osm"))
                sourceChip(label: "Alti", state: route.statusForLayer("elevation"))
                sourceChip(label: "Météo", state: route.statusForLayer("weather"))
                sourceChip(label: "3D", state: route.isEnrichedOffline ? .ok : nil)
                Spacer(minLength: 4)
                Button {
                    editingCallsRouteId = route.id
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "megaphone.fill")
                            .font(.system(size: 9, weight: .bold))
                        Text(route.package.customWaypoints.isEmpty ? "Calls" : "Calls (\(route.package.customWaypoints.count))")
                            .font(.system(size: 10, weight: .bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.purple.opacity(0.18), in: Capsule())
                    .overlay(Capsule().stroke(.purple.opacity(0.55), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editRouteCallsButton")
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
                .accessibilityIdentifier("simulateSavedRouteButton")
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
