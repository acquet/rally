import CoreGeo
import SwiftUI

/// Scrollable rally Roadbook previewing every compiled corner note, distance mark,
/// target speed, and braking level before or during a drive.
struct RouteRoadbookSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    private var notes: [PaceNote] {
        appState.activePackage?.paceNotes ?? []
    }

    private var hairpinCount: Int {
        notes.filter { $0.severity == .hairpin }.count
    }

    private var hardBrakeCount: Int {
        notes.filter { $0.brakingLevel == .hardBrake }.count
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Summary metrics strip
                HStack(spacing: 10) {
                    summaryCard(
                        value: String(format: "%.1f km", appState.totalRouteDistanceMeters / 1000.0),
                        label: "Distance",
                        color: .white
                    )
                    summaryCard(value: "\(notes.count)", label: "Virages", color: .cyan)
                    summaryCard(value: "\(hairpinCount)", label: "Épingles", color: .red)
                    summaryCard(value: "\(hardBrakeCount)", label: "Gros frein", color: .orange)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.05))

                Divider()

                if notes.isEmpty {
                    ContentUnavailableView(
                        "Aucune note disponible",
                        systemImage: "list.bullet.rectangle",
                        description: Text("Calcule d'abord un itinéraire pour afficher le roadbook.")
                    )
                } else {
                    List(notes) { note in
                        let accent = RallyTheme.color(for: note.severity)
                        HStack(spacing: 12) {
                            Image(systemName: RallyTheme.arrowSystemName(direction: note.direction, severity: note.severity))
                                .font(.title2.weight(.black))
                                .foregroundStyle(accent)
                                .frame(width: 34)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(note.direction == .left ? "GAUCHE" : "DROITE")
                                        .font(.subheadline.weight(.black))
                                        .foregroundStyle(.white)
                                    Text(note.severity == .hairpin ? "ÉPINGLE" : note.notationValue)
                                        .font(.subheadline.weight(.black))
                                        .foregroundStyle(accent)
                                    if note.brakingLevel == .hardBrake || note.brakingLevel == .brake {
                                        Text(note.brakingLevel == .hardBrake ? "GROS FREIN" : "FREIN")
                                            .font(.system(size: 9, weight: .black))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(note.brakingLevel == .hardBrake ? .red : .orange, in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                }
                                Text(cleanConnector(note.spokenText))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }

                            Spacer(minLength: 4)

                            VStack(alignment: .trailing, spacing: 2) {
                                Text(String(format: "km %.1f", note.distanceStart / 1000.0))
                                    .font(.caption2.bold().monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text("\(Int((note.targetSpeedMPS * 3.6).rounded())) km/h")
                                    .font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(accent)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Roadbook")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
    }

    private func summaryCard(value: String, label: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.subheadline.weight(.black).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func cleanConnector(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [", sur", ", et", " sur", " et", ","] {
            if s.lowercased().hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }
}
