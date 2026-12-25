import CoreGeo
import SwiftUI
import Telemetry
import UniformTypeIdentifiers

/// Timed Course Segments Tab ("Chrono"):
/// Record custom course segments, share/import `.rallysegment.json`, and replay them
/// with automatic geodesic Start/Split/Finish stopwatch and live delta vs Personal Best.
struct ChronoSegmentsView: View {
    @Bindable var appState: RallyAppState
    @State private var showImporter = false
    @State private var showSegmentBuilder = false
    @State private var expandedSegmentIds: Set<UUID> = []
    @State private var segmentToDelete: TimedSegmentBundle?

    var body: some View {
        NavigationStack {
            List {
                // Top Action Controls
                Section {
                    HStack(spacing: 6) {
                        Button {
                            showSegmentBuilder = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "plus.circle.fill")
                                Text("Créer")
                            }
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .accessibilityIdentifier("createSegmentMapButton")

                        Button {
                            appState.startRecordingSegment()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "record.circle.fill")
                                Text("Enreg.")
                            }
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .accessibilityIdentifier("recordSegmentButton")

                        Button {
                            showImporter = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "square.and.arrow.down")
                                Text("Importer")
                            }
                            .font(.caption.bold())
                            .foregroundStyle(appState.hudConfig.accentTheme.color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .tint(appState.hudConfig.accentTheme.color)
                        .accessibilityIdentifier("importSegmentButton")
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 4, trailing: 12))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                    Toggle(isOn: $appState.autoDetectAllSegments) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Détection automatique en roulant")
                                .font(.subheadline.weight(.semibold))
                            Text("Déclenche le chrono dès le passage sur la ligne de départ")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(appState.hudConfig.accentTheme.color)
                }

                // Saved Segments
                if appState.savedSegments.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "Aucun segment chrono",
                            systemImage: "stopwatch",
                            description: Text("Enregistrez un tracé ou importez un fichier .rallysegment.json partagé par un ami.")
                        )
                    }
                } else {
                    Section("Segments enregistrés (\(appState.savedSegments.count))") {
                        ForEach(appState.savedSegments) { bundle in
                            segmentCard(bundle)
                                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Chrono")
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    appState.importSharedSegment(from: url)
                }
            }
            .sheet(isPresented: $showSegmentBuilder) {
                SegmentBuilderSheet(appState: appState)
                    .preferredColorScheme(.dark)
            }
            .confirmationDialog(
                "Supprimer ce segment et ses chronos ?",
                isPresented: Binding(
                    get: { segmentToDelete != nil },
                    set: { if !$0 { segmentToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Supprimer", role: .destructive) {
                    if let seg = segmentToDelete {
                        appState.deleteSegment(id: seg.id)
                    }
                    segmentToDelete = nil
                }
                Button("Annuler", role: .cancel) {
                    segmentToDelete = nil
                }
            }
        }
    }

    private func segmentCard(_ bundle: TimedSegmentBundle) -> some View {
        let stats = bundle.stats
        let accent = appState.hudConfig.accentTheme.color
        let isArmed = (appState.armedSegmentId == bundle.id)
        let isExpanded = expandedSegmentIds.contains(bundle.id)

        return VStack(alignment: .leading, spacing: 10) {
            // Title & Delete
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(bundle.segment.name)
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        if isArmed {
                            Text("ARMÉ")
                                .font(.system(size: 9, weight: .black))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.green, in: Capsule())
                        }
                    }
                    HStack(spacing: 6) {
                        Text(formatDistance(bundle.segment.nominalLengthMeters))
                        Text("•")
                        Text("\(stats.totalRuns) passage\(stats.totalRuns > 1 ? "s" : "")")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Menu {
                    if let doc = appState.makeShareableDocument(for: bundle) {
                        ShareLink(
                            item: doc,
                            preview: SharePreview(bundle.segment.name)
                        ) {
                            Label("Partager le segment", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button(role: .destructive) {
                        segmentToDelete = bundle
                    } label: {
                        Label("Supprimer", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }

            // PB & Best Theoretical Stats
            HStack(spacing: 12) {
                statBox(
                    title: "Record (PB)",
                    value: stats.personalBestTimeSeconds.map { formatChrono($0) } ?? "--:--.--",
                    color: .green
                )
                statBox(
                    title: "Théorique",
                    value: stats.bestTheoreticalTimeSeconds.map { formatChrono($0) } ?? "--:--.--",
                    color: accent
                )
            }

            // Primary Actions
            HStack(spacing: 6) {
                Button {
                    appState.armSegment(id: bundle.id, openMap: true, simulate: false)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stopwatch.fill")
                        Text("Refaire")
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
                    appState.armSegment(id: bundle.id, openMap: true, simulate: true)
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
                .accessibilityIdentifier("simulateSegmentButton_\(bundle.segment.name)")

                if let doc = appState.makeShareableDocument(for: bundle) {
                    ShareLink(item: doc, preview: SharePreview(bundle.segment.name)) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .accessibilityLabel("Partager \(bundle.segment.name)")
                }
            }

            // Expandable Run History
            if !bundle.runs.isEmpty {
                Button {
                    if isExpanded {
                        expandedSegmentIds.remove(bundle.id)
                    } else {
                        expandedSegmentIds.insert(bundle.id)
                    }
                } label: {
                    HStack {
                        Text(isExpanded ? "Masquer l'historique" : "Voir les passages (\(bundle.runs.count))")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)

                if isExpanded {
                    VStack(spacing: 6) {
                        ForEach(bundle.runs.sorted(by: { $0.startedAt > $1.startedAt })) { run in
                            let isPB = (run.id == stats.personalBestRunId)
                            HStack {
                                Text(formatChrono(run.totalTimeSeconds))
                                    .font(.caption.weight(.black).monospacedDigit())
                                    .foregroundStyle(isPB ? .green : .white)
                                if isPB {
                                    Text("PB")
                                        .font(.system(size: 9, weight: .black))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(.green, in: Capsule())
                                }
                                Spacer()
                                Text(String(format: "Moy %.0f • Max %.0f km/h", run.averageSpeedMPS * 3.6, run.maxSpeedMPS * 3.6))
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(isArmed ? Color.green.opacity(0.65) : Color.white.opacity(0.12), lineWidth: isArmed ? 2 : 1)
        )
    }

    private func statBox(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.black).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }

    private func formatDistance(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.2f km", meters / 1000.0) : "\(Int(meters.rounded())) m"
    }

    private func formatChrono(_ seconds: Double) -> String {
        let mins = Int(seconds) / 60
        let secs = seconds - Double(mins * 60)
        return String(format: "%02d:%05.2f", mins, secs)
    }
}
