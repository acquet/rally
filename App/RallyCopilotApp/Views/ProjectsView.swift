import CoreGeo
import SwiftUI
import UniformTypeIdentifiers

struct ProjectsView: View {
    @Bindable var appState: RallyAppState
    @State private var showNewProjectSheet = false
    @State private var renamingProject: RallyProject?
    @State private var importingGPXForProjectId: UUID?

    private var gpxContentTypes: [UTType] {
        var types: [UTType] = [.xml]
        if let gpx = UTType(filenameExtension: "gpx") {
            types.insert(gpx, at: 0)
        }
        return types
    }

    var body: some View {
        NavigationStack {
            List {
                if appState.projects.isEmpty {
                    ContentUnavailableView(
                        "Aucun projet rallye",
                        systemImage: "folder.badge.plus",
                        description: Text("Crée un projet nommé pour y poser tes calls vocaux personnalisés et pré-télécharger tes spéciales hors-ligne.")
                    )
                } else {
                    Section("Mes Projets (touche pour activer)") {
                        ForEach(appState.projects) { project in
                            let isActive = project.id == appState.activeProject?.id
                            projectRow(project, isActive: isActive)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("Supprimer", role: .destructive) {
                                        Task { await appState.deleteProject(id: project.id) }
                                    }
                                    Button("Renommer") {
                                        renamingProject = project
                                    }
                                    .tint(.orange)
                                }
                        }
                    }
                }

                if let active = appState.activeProject {
                    Section("Actions sur « \(active.name) »") {
                        Button {
                            appState.startDrivingAndOpenMap()
                        } label: {
                            Label("Démarrer le Copilote (Carte 3D Live)", systemImage: "location.north.fill")
                                .font(.headline.bold())
                                .foregroundStyle(.green)
                        }

                        Button {
                            appState.selectedTab = .routePlanner
                        } label: {
                            Label("Définir un itinéraire A→B (+ détours & petites routes)", systemImage: "point.topleft.down.to.point.bottomright.curvepath.fill")
                                .foregroundStyle(.cyan)
                        }

                        Button {
                            importingGPXForProjectId = active.id
                        } label: {
                            Label(
                                active.enrichedRoute == nil ? "Importer un tracé .GPX dans ce projet" : "Remplacer le tracé .GPX",
                                systemImage: "doc.badge.plus"
                            )
                        }

                        if active.enrichedRoute != nil {
                            if appState.isEnriching {
                                VStack(alignment: .leading, spacing: 6) {
                                    ProgressView(value: appState.enrichmentProgress)
                                        .tint(.cyan)
                                    Text(appState.enrichmentStatusMessage)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Button {
                                    Task { await appState.preDownloadActiveProjectOnline() }
                                } label: {
                                    Label(
                                        active.lastPreDownloadedAt == nil
                                            ? "Pré-télécharger les calls hors-ligne (Mode 2)"
                                            : "Mettre à jour le pré-téléchargement Mode 2",
                                        systemImage: "arrow.down.circle.fill"
                                    )
                                    .foregroundStyle(.cyan)
                                }
                            }
                        }

                        Button {
                            Task { await appState.createDemoColDeTuriniProject() }
                        } label: {
                            Label("Ajouter la spéciale démo Col de Turini", systemImage: "mountain.2.fill")
                        }
                    }
                }
            }
            .navigationTitle("Projets")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        appState.showSettingsSheet = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showNewProjectSheet = true
                    } label: {
                        Label("Nouveau", systemImage: "plus.circle.fill")
                    }
                }
            }
            .sheet(isPresented: $showNewProjectSheet) {
                NewProjectSheet(gpxContentTypes: gpxContentTypes) { name, notes, gpxData in
                    Task {
                        await appState.createProject(name: name, notes: notes, gpxData: gpxData)
                    }
                }
            }
            .sheet(item: $renamingProject) { proj in
                RenameProjectSheet(project: proj) { newName, newNotes in
                    Task {
                        await appState.renameProject(id: proj.id, newName: newName, newNotes: newNotes)
                    }
                }
            }
            .fileImporter(
                isPresented: Binding(
                    get: { importingGPXForProjectId != nil },
                    set: { if !$0 { importingGPXForProjectId = nil } }
                ),
                allowedContentTypes: gpxContentTypes
            ) { result in
                importingGPXForProjectId = nil
                switch result {
                case .success(let url):
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        Task { await appState.attachGPXToActiveProject(data) }
                    }
                case .failure(let error):
                    appState.lastErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private func projectRow(_ project: RallyProject, isActive: Bool) -> some View {
        Button {
            Task { await appState.selectProject(id: project.id) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(project.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Spacer()
                    if isActive {
                        Text("ACTIF")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.green.opacity(0.25), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }

                if !project.notes.isEmpty {
                    Text(project.notes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 12) {
                    Label("\(project.customWaypoints.count) waypoints (\(project.totalCustomCallsCount) calls)", systemImage: "mappin.and.ellipse")
                        .foregroundStyle(.cyan)

                    if let route = project.enrichedRoute {
                        Label("\(route.paceNotes.count) virages", systemImage: "road.lanes")
                            .foregroundStyle(.yellow)
                    } else {
                        Label("Waypoints libres", systemImage: "map")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption2.weight(.medium))

                HStack(spacing: 10) {
                    if project.lastPreDownloadedAt != nil {
                        Label("Pré-téléchargé hors-ligne", systemImage: "checkmark.icloud.fill")
                            .font(.caption2.bold())
                            .foregroundStyle(.green)
                    } else if project.enrichedRoute != nil {
                        Label("GPX local (enrichissement dispo)", systemImage: "icloud.and.arrow.down")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    if !project.segmentRuns.isEmpty {
                        Label("\(project.segmentRuns.count) chrono(s)", systemImage: "stopwatch")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

struct NewProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    let gpxContentTypes: [UTType]
    let onCreate: (String, String, Data?) -> Void

    @State private var name = ""
    @State private var notes = ""
    @State private var selectedGPXData: Data?
    @State private var selectedGPXFilename: String?
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Identité du projet") {
                    TextField("Nom du projet (ex. Col du Galibier, Ma route du soir)", text: $name)
                    TextField("Notes / conditions (optionnel)", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                }

                Section("Tracé GPX (optionnel)") {
                    Button {
                        showImporter = true
                    } label: {
                        Label(
                            selectedGPXFilename ?? "Associer un fichier .GPX (sinon projet Waypoints libres)",
                            systemImage: "doc.badge.plus"
                        )
                    }
                    if selectedGPXFilename != nil {
                        Button("Retirer le GPX", role: .destructive) {
                            selectedGPXData = nil
                            selectedGPXFilename = nil
                        }
                    }
                }
            }
            .navigationTitle("Nouveau Projet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Créer") {
                        onCreate(name, notes, selectedGPXData)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: gpxContentTypes) { result in
                if case .success(let url) = result {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        selectedGPXData = data
                        selectedGPXFilename = url.lastPathComponent
                    }
                }
            }
        }
    }
}

struct RenameProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    let project: RallyProject
    let onSave: (String, String) -> Void

    @State private var name: String
    @State private var notes: String

    init(project: RallyProject, onSave: @escaping (String, String) -> Void) {
        self.project = project
        self.onSave = onSave
        _name = State(initialValue: project.name)
        _notes = State(initialValue: project.notes)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Nom du projet", text: $name)
                TextField("Notes", text: $notes, axis: .vertical)
                    .lineLimit(2...4)
            }
            .navigationTitle("Renommer le Projet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Enregistrer") {
                        onSave(name, notes)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
