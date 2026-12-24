import CoreGeo
import SwiftUI

/// Waze-style destination search sheet with live `MKLocalSearchCompleter` suggestions,
/// map crosshair picker option, quick rally destinations, and recent history.
struct DestinationSearchSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState
    @State private var isResolving = false

    private let sospelStop = RoutePlanStop(
        label: "Sospel (via Col de Turini)",
        coordinate: GeoCoordinate(latitude: 43.8780, longitude: 7.4486)
    )

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Search Bar
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.cyan)
                    TextField("Où allez-vous ?", text: Bindable(appState.placeSearch).query)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("destinationSearchField")
                        .onSubmit {
                            Task { await submitRawSearch() }
                        }
                    if appState.placeSearch.isSearching || isResolving {
                        ProgressView().controlSize(.small)
                    } else if !appState.placeSearch.query.isEmpty {
                        Button {
                            appState.placeSearch.clearQuery()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)

                // Petites Routes toggle row
                Toggle(isOn: $appState.preferSmallRoads) {
                    HStack(spacing: 8) {
                        Image(systemName: "road.lanes.curved.right")
                            .foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Privilégier les petites routes")
                                .font(.subheadline.bold())
                            Text("Routes sinueuses avec détour raisonnable")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .tint(.cyan)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .accessibilityIdentifier("searchSmallRoadsToggle")

                Divider()

                List {
                    if !appState.placeSearch.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if appState.placeSearch.completions.isEmpty && !appState.placeSearch.isSearching {
                            Text("Aucun lieu trouvé pour « \(appState.placeSearch.query) »")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(appState.placeSearch.completions) { completion in
                            Button {
                                Task { await pickCompletion(completion) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "mappin.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.cyan)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(completion.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        if !completion.subtitle.isEmpty {
                                            Text(completion.subtitle)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                }
                            }
                        }
                    } else {
                        // Pick directly on map
                        Section {
                            Button {
                                appState.placeSearch.clearQuery()
                                dismiss()
                                appState.navigationPhase = .pickingOnMap
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "map.fill")
                                        .font(.title3)
                                        .foregroundStyle(.cyan)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Choisir sur la carte")
                                            .font(.subheadline.bold())
                                            .foregroundStyle(.white)
                                        Text("Déplacer le repère pour fixer l'arrivée")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("pickOnMapButton")
                        }

                        // Quick Rally / Test Destinations
                        Section("Destinations rapides") {
                            Button {
                                launchDestination(sospelStop)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath.fill")
                                        .font(.title3)
                                        .foregroundStyle(.green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Sospel (via Col de Turini)")
                                            .font(.subheadline.bold())
                                            .foregroundStyle(.white)
                                        Text("Itinéraire sinueux réel calculé depuis votre position")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                            .accessibilityIdentifier("quickDestSospelButton")

                            Button {
                                appState.placeSearch.clearQuery()
                                dismiss()
                                appState.loadDemoColDeTuriniRouteForPreview()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "mountain.2.fill")
                                        .font(.title3)
                                        .foregroundStyle(.yellow)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Spéciale Démo : Col de Turini")
                                            .font(.subheadline.bold())
                                            .foregroundStyle(.white)
                                        Text("Tracé GPX hors-ligne pour tester les calls immédiatement")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                            .accessibilityIdentifier("quickDestTuriniDemoButton")
                        }

                        // Recent Destinations
                        if !appState.placeSearch.recentDestinations.isEmpty {
                            Section("Récentes") {
                                ForEach(appState.placeSearch.recentDestinations) { stop in
                                    Button {
                                        launchDestination(stop)
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .foregroundStyle(.secondary)
                                            Text(stop.label)
                                                .font(.subheadline)
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle(appState.isPickingDetourStop ? "Ajouter une étape" : "Destination")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Fermer") {
                        appState.isPickingDetourStop = false
                        appState.placeSearch.clearQuery()
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let center = appState.currentCoordinate ?? appState.displayCoordinate {
                    appState.placeSearch.updateRegion(around: center)
                }
            }
        }
    }

    private func pickCompletion(_ completion: PlaceCompletion) async {
        isResolving = true
        defer { isResolving = false }
        let center = appState.currentCoordinate ?? appState.displayCoordinate
        if let resolved = await appState.placeSearch.resolve(completion: completion, near: center) {
            launchDestination(resolved)
        }
    }

    private func submitRawSearch() async {
        isResolving = true
        defer { isResolving = false }
        let center = appState.currentCoordinate ?? appState.displayCoordinate
        if let first = await appState.placeSearch.searchFirst(query: appState.placeSearch.query, near: center) {
            launchDestination(first)
        }
    }

    private func launchDestination(_ stop: RoutePlanStop) {
        let addingDetour = appState.isPickingDetourStop
        appState.placeSearch.clearQuery()
        dismiss()
        Task {
            if addingDetour {
                await appState.addDetour(stop)
            } else {
                await appState.planRoute(to: stop)
            }
        }
    }
}
