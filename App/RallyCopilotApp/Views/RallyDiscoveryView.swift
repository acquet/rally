import CoreGeo
import MapKit
import SwiftUI

// MARK: - Rally Events, Public Special Stages & Circuits Discovery Tab ("Spéciales")

struct RallyDiscoveryView: View {
    enum ViewMode: String, CaseIterable, Identifiable {
        case list = "Liste"
        case map = "Carte"
        var id: String { rawValue }
    }

    enum StageFilter: String, CaseIterable, Identifiable {
        case all = "Tous"
        case vaucluse = "Vaucluse (84)"
        case specialStage = "Spéciales ES"
        case publicTrack = "Pistes / Circuits"
        case mountainPass = "Cols"
        case asphalt = "Asphalte"
        case gravel = "Terre"
        var id: String { rawValue }
    }

    private static let isleSurLaSorgueCoord = GeoCoordinate(latitude: 43.9194, longitude: 5.0514)

    @Bindable var appState: RallyAppState
    @State private var viewMode: ViewMode = .list
    @State private var selectedFilter: StageFilter = .all
    @State private var selectedEventId: String?
    @State private var searchText: String = ""
    @State private var selectedStage: RallyStageEntry?
    @State private var mapCameraPosition: MapCameraPosition = .region(
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 44.8, longitude: 4.5),
            span: MKCoordinateSpan(latitudeDelta: 8.5, longitudeDelta: 8.5)
        )
    )

    private var userCoord: GeoCoordinate? {
        appState.coarseUserCoordinate ?? appState.displayCoordinate ?? appState.currentCoordinate
    }

    private var filteredStages: [RallyStageEntry] {
        var list = appState.rallyStagesCatalog

        if let evtId = selectedEventId,
           let evt = appState.rallyEventsCatalog.first(where: { $0.id == evtId }) {
            let allowed = Set(evt.stageIds)
            list = list.filter { allowed.contains($0.id) }
        }

        switch selectedFilter {
        case .all: break
        case .vaucluse:
            list = list.filter {
                $0.department == "84"
                    || GeoMath.haversineDistance(from: Self.isleSurLaSorgueCoord, to: $0.startCoordinate) <= 85_000.0
            }
        case .specialStage: list = list.filter { $0.category == .specialStage }
        case .publicTrack: list = list.filter { $0.category == .publicTrack }
        case .mountainPass: list = list.filter { $0.category == .mountainPass }
        case .asphalt: list = list.filter { $0.surface == .asphalt }
        case .gravel: list = list.filter { $0.surface == .gravel || $0.surface == .mixed }
        }

        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            list = list.filter {
                $0.name.lowercased().contains(q)
                    || $0.rallyName.lowercased().contains(q)
                    || $0.region.lowercased().contains(q)
                    || $0.department.lowercased().contains(q)
                    || $0.startName.lowercased().contains(q)
                    || $0.finishName.lowercased().contains(q)
            }
        }

        let sortOrigin: GeoCoordinate? = (selectedFilter == .vaucluse) ? Self.isleSurLaSorgueCoord : userCoord
        if let origin = sortOrigin {
            list.sort {
                GeoMath.haversineDistance(from: origin, to: $0.startCoordinate) <
                GeoMath.haversineDistance(from: origin, to: $1.startCoordinate)
            }
        }
        return list
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Top View Switcher + Filter Chips
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Picker("Vue", selection: $viewMode) {
                            ForEach(ViewMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("discoveryViewModePicker")

                        Button {
                            let target = userCoord ?? GeoCoordinate(latitude: 43.9775, longitude: 7.3917)
                            Task {
                                await appState.searchLiveTracksAround(target)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                if appState.isSearchingOSMTracks {
                                    ProgressView().controlSize(.mini).tint(.black)
                                } else {
                                    Image(systemName: "location.viewfinder")
                                        .font(.caption.bold())
                                }
                                Text("Autour")
                                    .font(.caption.bold())
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(appState.hudConfig.accentTheme.color, in: Capsule())
                        }
                        .disabled(appState.isSearchingOSMTracks)
                        .accessibilityIdentifier("discoveryScanOSMButton")
                    }
                    .padding(.horizontal, 12)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(StageFilter.allCases) { f in
                                let active = (selectedFilter == f)
                                Button {
                                    selectedFilter = f
                                    if f == .vaucluse {
                                        mapCameraPosition = .region(
                                            MKCoordinateRegion(
                                                center: CLLocationCoordinate2D(latitude: 43.96, longitude: 5.05),
                                                span: MKCoordinateSpan(latitudeDelta: 0.95, longitudeDelta: 1.05)
                                            )
                                        )
                                    }
                                } label: {
                                    Text(f.rawValue)
                                        .font(.caption.bold())
                                        .foregroundStyle(active ? .black : .white)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(
                                            active ? appState.hudConfig.accentTheme.color : Color.white.opacity(0.10),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("discoveryFilter_\(f.rawValue)")
                            }
                        }
                        .padding(.horizontal, 12)
                    }

                    if let evtId = selectedEventId,
                       let evt = appState.rallyEventsCatalog.first(where: { $0.id == evtId }) {
                        HStack(spacing: 6) {
                            Image(systemName: "calendar.badge.clock")
                                .font(.caption2.bold())
                                .foregroundStyle(.orange)
                            Text("Filtre événement : \(evt.name)")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Spacer()
                            Button("Tout voir") {
                                selectedEventId = nil
                            }
                            .font(.caption2.bold())
                            .foregroundStyle(.cyan)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                    }
                }
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.35))

                // Main Content: List or Interactive Map
                if viewMode == .map {
                    discoveryMapView
                } else {
                    discoveryListView
                }
            }
            .navigationTitle("Spéciales")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Spéciale, rallye, col, circuit, région...")
            .sheet(item: $selectedStage) { stage in
                RallyStageDetailSheet(appState: appState, stage: stage)
                    .preferredColorScheme(.dark)
            }
        }
    }

    // MARK: - List View

    private var discoveryListView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                // Horizontal Rally Events Calendar (shown when browsing All without text filter)
                if selectedFilter == .all && searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Événements Rallye", systemImage: "calendar.badge.clock")
                                .font(.subheadline.bold())
                                .foregroundStyle(.white)
                            Spacer()
                            Text("\(appState.rallyEventsCatalog.count) rallyes")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(appState.rallyEventsCatalog) { evt in
                                    eventCard(evt)
                                }
                            }
                            .padding(.horizontal, 12)
                        }
                    }
                }

                // Stages & Public Tracks List
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Spéciales & Pistes publiques", systemImage: "flag.checkered.2.crossed")
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                        Spacer()
                        Text("\(filteredStages.count)")
                            .font(.caption.bold().monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)

                    if filteredStages.isEmpty {
                        ContentUnavailableView(
                            "Aucune spéciale trouvée",
                            systemImage: "magnifyingglass",
                            description: Text("Essaie un autre mot-clé ou appuie sur « Autour » pour scanner les pistes OpenStreetMap.")
                        )
                        .padding(.top, 20)
                    } else {
                        ForEach(Array(filteredStages.enumerated()), id: \.element.id) { idx, stage in
                            stageCard(stage, index: idx)
                                .padding(.horizontal, 12)
                        }
                    }
                }
            }
            .padding(.vertical, 12)
        }
    }

    private func eventCard(_ evt: RallyEventItem) -> some View {
        let isSelected = (selectedEventId == evt.id)
        return Button {
            selectedEventId = isSelected ? nil : evt.id
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(evt.championship)
                        .font(.system(size: 9, weight: .black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(evt.championship == "WRC" ? Color.orange : Color.cyan, in: Capsule())
                    Spacer()
                    Text(evt.monthLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Text(evt.name)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Text("\(evt.stageIds.count) spéciale\(evt.stageIds.count > 1 ? "s" : "")")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.orange)
            }
            .padding(10)
            .frame(width: 170, height: 96, alignment: .topLeading)
            .background(isSelected ? Color.orange.opacity(0.20) : Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(isSelected ? Color.orange : Color.white.opacity(0.12), lineWidth: isSelected ? 1.8 : 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func stageCard(_ stage: RallyStageEntry, index: Int) -> some View {
        let distKm = userCoord.map { GeoMath.haversineDistance(from: $0, to: stage.startCoordinate) / 1000.0 }
        return Button {
            selectedStage = stage
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(stage.category.shortBadge)
                                .font(.system(size: 9, weight: .black))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(stage.category.badgeColor, in: Capsule())
                            if stage.isLiveOSM {
                                Text("LIVE OSM")
                                    .font(.system(size: 8, weight: .black))
                                    .foregroundStyle(.cyan)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.cyan.opacity(0.18), in: Capsule())
                            }
                            Text(stage.surface.labelFR)
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            if let distKm {
                                Text("• à \(distKm < 10 ? String(format: "%.1f", distKm) : "\(Int(distKm.rounded()))") km")
                                    .font(.caption2.bold().monospacedDigit())
                                    .foregroundStyle(.cyan)
                            }
                        }

                        Text(stage.name)
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        Text("\(stage.rallyName) • \(stage.startName) → \(stage.finishName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }

                HStack(spacing: 12) {
                    Label(String(format: "%.1f km", stage.lengthKm), systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(.white.opacity(0.9))
                    if stage.elevationGainM > 0 {
                        Label("+\(stage.elevationGainM) m", systemImage: "arrow.up.right")
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(.green)
                    }
                    if let top = stage.resolvedOfficialTimes.first {
                        HStack(spacing: 3) {
                            Image(systemName: "trophy.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(.yellow)
                            Text(top.formattedTime)
                                .font(.caption2.weight(.black).monospacedDigit())
                                .foregroundStyle(.yellow)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.yellow.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                    HStack(spacing: 2) {
                        ForEach(1...5, id: \.self) { star in
                            Image(systemName: star <= stage.difficulty ? "star.fill" : "star")
                                .font(.system(size: 8))
                                .foregroundStyle(star <= stage.difficulty ? .orange : .white.opacity(0.25))
                        }
                    }
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.11), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("discoveryStageCard_\(index)")
    }

    // MARK: - Interactive Map View

    private var discoveryMapView: some View {
        Map(position: $mapCameraPosition) {
            UserAnnotation()

            ForEach(filteredStages) { stage in
                MapPolyline(coordinates: stage.previewCoordinates.map {
                    CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                })
                .stroke(stage.category.badgeColor.opacity(0.85), style: StrokeStyle(lineWidth: 3.5, lineCap: .round, dash: [7, 4]))

                Annotation(stage.name, coordinate: CLLocationCoordinate2D(latitude: stage.startCoordinate.latitude, longitude: stage.startCoordinate.longitude)) {
                    Button {
                        selectedStage = stage
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 24, height: 24)
                            Image(systemName: "flag.fill")
                                .font(.system(size: 10, weight: .black))
                                .foregroundStyle(.white)
                        }
                        .overlay(Circle().stroke(.white, lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.55), radius: 3)
                    }
                    .buttonStyle(.plain)
                }

                if filteredStages.count <= 25 {
                    Annotation("", coordinate: CLLocationCoordinate2D(latitude: stage.finishCoordinate.latitude, longitude: stage.finishCoordinate.longitude)) {
                        ZStack {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 16, height: 16)
                            Image(systemName: "flag.checkered")
                                .font(.system(size: 8, weight: .black))
                                .foregroundStyle(.white)
                        }
                        .overlay(Circle().stroke(.white, lineWidth: 1))
                    }
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, emphasis: .muted))
        .onAppear {
            if selectedFilter == .vaucluse {
                mapCameraPosition = .region(
                    MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: 43.96, longitude: 5.05),
                        span: MKCoordinateSpan(latitudeDelta: 0.95, longitudeDelta: 1.05)
                    )
                )
            } else if let origin = userCoord {
                mapCameraPosition = .region(
                    MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: origin.latitude, longitude: origin.longitude),
                        span: MKCoordinateSpan(latitudeDelta: 1.8, longitudeDelta: 1.8)
                    )
                )
            }
        }
    }
}

// MARK: - Stage Detail & Action Sheet (Shared between "Spéciales" Tab and Main Navigation Map)

struct RallyStageDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState
    let stage: RallyStageEntry

    @State private var isWorking: Bool = false
    @State private var workingLabel: String = ""
    @State private var previewPos: MapCameraPosition = .automatic

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // Mini Map Preview showing Start -> Finish trace
                    Map(position: $previewPos) {
                        MapPolyline(coordinates: stage.previewCoordinates.map {
                            CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                        })
                        .stroke(stage.category.badgeColor, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))

                        Annotation("Départ", coordinate: CLLocationCoordinate2D(latitude: stage.startCoordinate.latitude, longitude: stage.startCoordinate.longitude)) {
                            Circle().fill(.green).frame(width: 18, height: 18)
                                .overlay(Image(systemName: "flag.fill").font(.system(size: 8)).foregroundStyle(.white))
                                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                        }
                        Annotation("Arrivée", coordinate: CLLocationCoordinate2D(latitude: stage.finishCoordinate.latitude, longitude: stage.finishCoordinate.longitude)) {
                            Circle().fill(.red).frame(width: 18, height: 18)
                                .overlay(Image(systemName: "flag.checkered").font(.system(size: 8)).foregroundStyle(.white))
                                .overlay(Circle().stroke(.white, lineWidth: 1.5))
                        }
                    }
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.14), lineWidth: 1))
                    .mapControls { }

                    // Metadata Badges
                    HStack(spacing: 8) {
                        Text(stage.category.labelFR)
                            .font(.caption2.weight(.black))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(stage.category.badgeColor, in: Capsule())
                        Text(stage.surface.labelFR)
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.14), in: Capsule())
                        Text("\(stage.rallyName)")
                            .font(.caption2.bold())
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    }

                    Text(stage.descriptionFR)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    // Stats Grid
                    HStack(spacing: 8) {
                        detailTile("Distance", String(format: "%.1f km", stage.lengthKm), .white)
                        detailTile("Dénivelé +", stage.elevationGainM > 0 ? "+\(stage.elevationGainM) m" : "—", .green)
                        detailTile("Difficulté", "\(stage.difficulty)/5", .orange)
                    }

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Départ", systemImage: "flag.fill").font(.caption2.bold()).foregroundStyle(.green)
                            Text(stage.startName).font(.caption.bold()).foregroundStyle(.white).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Label("Arrivée", systemImage: "flag.checkered").font(.caption2.bold()).foregroundStyle(.red)
                            Text(stage.finishName).font(.caption.bold()).foregroundStyle(.white).lineLimit(1)
                        }
                    }
                    .padding(10)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))

                    // Official Pro Driver Times Leaderboard
                    officialTimesSection

                    if isWorking {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(workingLabel)
                                .font(.caption.bold())
                                .foregroundStyle(.cyan)
                        }
                        .padding(.vertical, 4)
                    }

                    // 4 Crisp Action Buttons
                    VStack(spacing: 9) {
                        Button {
                            Task {
                                isWorking = true
                                workingLabel = "Calcul de l'itinéraire vers le départ..."
                                await appState.navigateToRallyStageAndArmChrono(stage)
                                isWorking = false
                                dismiss()
                            }
                        } label: {
                            Label("M'y amener + Chrono", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .disabled(isWorking)

                        Button {
                            Task {
                                isWorking = true
                                workingLabel = "Préparation de la spéciale & gates S1/S2/S3..."
                                await appState.launchRallyStageWithChrono(stage, simulate: false)
                                isWorking = false
                                dismiss()
                            }
                        } label: {
                            Label("Lancer la spéciale + Chrono", systemImage: "stopwatch.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .disabled(isWorking)

                        HStack(spacing: 8) {
                            Button {
                                Task {
                                    isWorking = true
                                    workingLabel = "Chargement simulation..."
                                    await appState.launchRallyStageWithChrono(stage, simulate: true)
                                    isWorking = false
                                    dismiss()
                                }
                            } label: {
                                Label("Simuler + Chrono", systemImage: "play.fill")
                                    .font(.caption.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)
                            .disabled(isWorking)
                            .accessibilityIdentifier("simulateDiscoveredStageButton")

                            Button {
                                Task {
                                    isWorking = true
                                    workingLabel = "Pré-téléchargement hors-ligne..."
                                    await appState.downloadAndEnrichRallyStage(stage)
                                    isWorking = false
                                    dismiss()
                                }
                            } label: {
                                Label("Hors-ligne", systemImage: "icloud.and.arrow.down.fill")
                                    .font(.caption.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .disabled(isWorking)
                        }
                    }
                }
                .padding(14)
            }
            .navigationTitle(stage.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
            .onAppear {
                fitPreviewCamera()
            }
        }
    }

    private var officialTimesSection: some View {
        let times = stage.resolvedOfficialTimes
        let matchingSegment = appState.savedSegments.first {
            $0.segment.name.lowercased() == stage.name.lowercased()
        }
        let userPBSeconds = matchingSegment?.stats.personalBestTimeSeconds
        let topProSeconds = times.first?.timeSeconds

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Temps des pilotes officiels", systemImage: "trophy.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(.yellow)
                Spacer()
                if times.contains(where: { $0.isOfficialArchive }) {
                    Text("Archive WRC/FFSA")
                        .font(.system(size: 9, weight: .black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.yellow, in: Capsule())
                } else {
                    Text("Réf. Pro")
                        .font(.system(size: 9, weight: .black))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.cyan, in: Capsule())
                }
            }

            ForEach(times) { entry in
                HStack(spacing: 8) {
                    Text(entry.rank == 1 ? "🥇" : (entry.rank == 2 ? "🥈" : "🥉"))
                        .font(.callout)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(entry.driverName)
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(entry.category)
                                .font(.system(size: 8, weight: .black))
                                .foregroundStyle(entry.isOfficialArchive ? .yellow : .cyan)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background((entry.isOfficialArchive ? Color.yellow : Color.cyan).opacity(0.16), in: Capsule())
                        }
                        Text("\(entry.car) • \(String(entry.year))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(entry.formattedTime)
                            .font(.caption.weight(.black).monospacedDigit())
                            .foregroundStyle(entry.rank == 1 ? .yellow : .white)
                        Text("\(entry.averageSpeedKmh(lengthKm: stage.lengthKm)) km/h moy.")
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 3)
            }

            if let pb = userPBSeconds {
                Divider().overlay(Color.white.opacity(0.14))
                let delta = topProSeconds.map { pb - $0 }
                HStack(spacing: 8) {
                    Image(systemName: "person.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Toi (Record PB)")
                            .font(.caption.bold())
                            .foregroundStyle(.green)
                        Text("Ton meilleur chrono sur ce segment")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(OfficialDriverTime(id: "user", rank: 0, driverName: "", car: "", category: "", timeSeconds: pb, year: 2026).formattedTime)
                            .font(.caption.weight(.black).monospacedDigit())
                            .foregroundStyle(.green)
                        if let delta {
                            Text(String(format: "%+.1fs vs #1", delta))
                                .font(.system(size: 9, weight: .bold).monospacedDigit())
                                .foregroundStyle(delta <= 0 ? .green : .orange)
                        }
                    }
                }
            }

            Text("Temps réalisés sur routes fermées en compétition officielle — respectez toujours le Code de la route.")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .padding(.top, 2)
        }
        .padding(12)
        .background(Color.yellow.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.yellow.opacity(0.28), lineWidth: 1))
        .accessibilityIdentifier("officialDriverTimesSection")
    }

    private func detailTile(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2.bold()).foregroundStyle(.secondary)
            Text(value).font(.subheadline.weight(.black).monospacedDigit()).foregroundStyle(color).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func fitPreviewCamera() {
        let coords = stage.previewCoordinates
        guard let minLat = coords.map(\.latitude).min(),
              let maxLat = coords.map(\.latitude).max(),
              let minLon = coords.map(\.longitude).min(),
              let maxLon = coords.map(\.longitude).max() else { return }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) * 0.5, longitude: (minLon + maxLon) * 0.5)
        let span = MKCoordinateSpan(latitudeDelta: max(0.03, (maxLat - minLat) * 1.45), longitudeDelta: max(0.03, (maxLon - minLon) * 1.45))
        previewPos = .region(MKCoordinateRegion(center: center, span: span))
    }
}
