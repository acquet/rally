import Charts
import CoreGeo
import Enrichment
import PaceNoteEngine
import SwiftUI
import UniformTypeIdentifiers

struct BriefingView: View {
    @Bindable var appState: RallyAppState
    @State private var showGPXImporter = false
    @State private var editingNote: PaceNote?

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
                // Actions Section
                Section("Trajet & Enrichissement Mode 2") {
                    if let pkg = appState.activePackage {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(pkg.name)
                                .font(.title3.bold())
                            HStack(spacing: 14) {
                                Label(String(format: "%.2f km", pkg.totalLengthMeters / 1000.0), systemImage: "road.lanes")
                                Label("\(pkg.paceNotes.count) virages", systemImage: "arrow.triangle.turn.up.right.diamond")
                                Label("\(pkg.customWaypoints.count) calls perso", systemImage: "mappin.and.ellipse")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }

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
                            Task { await appState.enrichActiveRouteOnline() }
                        } label: {
                            Label("Enrichir Mode 2 (OSM + IGN 1m + Météo + LOS 3D)", systemImage: "sparkles")
                                .font(.subheadline.bold())
                        }
                        .disabled(appState.activePackage == nil)
                    }

                    HStack {
                        Button {
                            showGPXImporter = true
                        } label: {
                            Label("Importer .GPX", systemImage: "doc.badge.plus")
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button {
                            Task { await appState.loadBundledColDeTurini() }
                        } label: {
                            Label("Démo Turini", systemImage: "mountain.2.fill")
                        }
                        .buttonStyle(.bordered)
                    }

                    if let err = appState.lastErrorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                // Completeness table
                if let statuses = appState.activePackage?.sourceStatuses, !statuses.isEmpty {
                    Section("Complétude des Sources") {
                        ForEach(statuses, id: \.layer) { st in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(st.layer.uppercased())
                                        .font(.caption.bold())
                                    if let detail = st.detail {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                statusPill(st.state)
                            }
                        }
                    }
                }

                // Speed & Elevation Profile Chart
                if let pkg = appState.activePackage, pkg.samples.count >= 10 {
                    Section("Profil Vitesse Cible (km/h) & Altitude (m)") {
                        let strideStep = max(1, pkg.samples.count / 100)
                        let points = stride(from: 0, to: min(pkg.samples.count, pkg.speedProfile.count), by: strideStep).map { i in
                            ChartSamplePoint(
                                id: i,
                                sKm: pkg.samples[i].s / 1000.0,
                                vKmh: pkg.speedProfile[i].vTargetMPS * 3.6,
                                elev: pkg.samples[i].elevation
                            )
                        }

                        Chart(points) { pt in
                            LineMark(
                                x: .value("Distance (km)", pt.sKm),
                                y: .value("Vitesse (km/h)", pt.vKmh)
                            )
                            .foregroundStyle(.cyan)
                        }
                        .frame(height: 130)

                        Chart(points) { pt in
                            AreaMark(
                                x: .value("Distance (km)", pt.sKm),
                                y: .value("Altitude (m)", pt.elev)
                            )
                            .foregroundStyle(.orange.opacity(0.35))
                            LineMark(
                                x: .value("Distance (km)", pt.sKm),
                                y: .value("Altitude (m)", pt.elev)
                            )
                            .foregroundStyle(.orange)
                        }
                        .chartYScale(domain: .automatic(includesZero: false))
                        .frame(height: 110)
                    }
                }

                // Editable PaceNotes List
                if let notes = appState.activePackage?.paceNotes, !notes.isEmpty {
                    Section("Carnet de Notes (toucher pour éditer)") {
                        ForEach(notes) { note in
                            Button {
                                editingNote = note
                            } label: {
                                HStack(spacing: 12) {
                                    Text(note.severity == .hairpin ? "ÉP" : note.notationValue)
                                        .font(.headline.bold())
                                        .frame(width: 34, height: 34)
                                        .background(RallyTheme.color(for: note.severity).opacity(0.22), in: RoundedRectangle(cornerRadius: 8))
                                        .foregroundStyle(RallyTheme.color(for: note.severity))

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack {
                                            Text(note.spokenText)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.white)
                                            if note.isManuallyEdited {
                                                Image(systemName: "lock.fill")
                                                    .font(.caption2)
                                                    .foregroundStyle(.cyan)
                                            }
                                        }
                                        Text(String(format: "@ %d m • R=%.0f m • Cible %d km/h", Int(note.distanceStart), note.minRadius, Int((note.targetSpeedMPS * 3.6).rounded())))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Briefing & Trajets")
            .fileImporter(isPresented: $showGPXImporter, allowedContentTypes: gpxContentTypes) { result in
                switch result {
                case .success(let url):
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        Task { await appState.importGPXData(data, runOnlineEnrichment: false) }
                    }
                case .failure(let error):
                    appState.lastErrorMessage = error.localizedDescription
                }
            }
            .sheet(item: $editingNote) { note in
                PaceNoteQuickEditorSheet(
                    note: note,
                    onPreviewSpeech: { appState.audioOutput.previewText($0) },
                    onSave: { patch in
                        Task { await appState.editPaceNote(id: note.id, patch: patch) }
                    }
                )
            }
        }
    }

    private func statusPill(_ state: SourceCompletenessState) -> some View {
        let (text, color): (String, Color) = switch state {
        case .ok: ("OK", .green)
        case .partial: ("PARTIEL", .yellow)
        case .fallback: ("FALLBACK", .orange)
        case .unavailable: ("INDISPO", .gray)
        }
        return Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.2), in: Capsule())
            .foregroundStyle(color)
    }
}

struct ChartSamplePoint: Identifiable {
    let id: Int
    let sKm: Double
    let vKmh: Double
    let elev: Double
}

struct PaceNoteQuickEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let note: PaceNote
    let onPreviewSpeech: (String) -> Void
    let onSave: (PaceNoteEditPatch) -> Void

    @State private var severity: CornerSeverity
    @State private var dontCut: Bool
    @State private var customText: String

    init(note: PaceNote, onPreviewSpeech: @escaping (String) -> Void, onSave: @escaping (PaceNoteEditPatch) -> Void) {
        self.note = note
        self.onPreviewSpeech = onPreviewSpeech
        self.onSave = onSave
        _severity = State(initialValue: note.severity)
        _dontCut = State(initialValue: note.modifiers.contains(.dontCut))
        _customText = State(initialValue: note.isManuallyEdited ? note.spokenText : "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Ajustement Manuel (Verrouillé)") {
                    Picker("Note virage", selection: $severity) {
                        Text("Épingle").tag(CornerSeverity.hairpin)
                        Text("1 (très serré)").tag(CornerSeverity.grade1)
                        Text("2").tag(CornerSeverity.grade2)
                        Text("3").tag(CornerSeverity.grade3)
                        Text("4").tag(CornerSeverity.grade4)
                        Text("5").tag(CornerSeverity.grade5)
                        Text("6 (très rapide)").tag(CornerSeverity.grade6)
                    }
                    Toggle("Ne pas couper", isOn: $dontCut)
                }

                Section("Texte vocal personnalisé (optionnel)") {
                    TextField(note.spokenText, text: $customText, axis: .vertical)
                        .lineLimit(2...4)
                    Button {
                        onPreviewSpeech(customText.isEmpty ? note.spokenText : customText)
                    } label: {
                        Label("Écouter le call", systemImage: "speaker.wave.2.fill")
                    }
                }
            }
            .navigationTitle("Éditer la note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annuler") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Verrouiller") {
                        let patch = PaceNoteEditPatch(
                            severity: severity,
                            addModifiers: dontCut ? [.dontCut] : [],
                            removeModifiers: dontCut ? [] : [.dontCut],
                            customSpokenText: customText.isEmpty ? nil : customText
                        )
                        onSave(patch)
                        dismiss()
                    }
                }
            }
        }
    }
}
