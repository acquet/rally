import SwiftUI

/// Compact Waze-style quick reporting sheet allowing 1-tap alerts (Radar, Danger, Bosse)
/// or a custom spoken rally note anchored at the vehicle's current GPS position.
struct QuickReportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    @State private var showRadarSpeedPicker = false
    @State private var selectedRadarSpeed: Int = 80
    @State private var showCustomTextField = false
    @State private var customCallText = ""

    private let radarSpeeds = [50, 70, 80, 90, 110, 130]

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                if showRadarSpeedPicker {
                    radarSpeedSection
                } else if showCustomTextField {
                    customNoteSection
                } else {
                    quickButtonsGrid
                }
                Spacer(minLength: 4)
            }
            .padding(16)
            .navigationTitle("Signaler")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(showRadarSpeedPicker || showCustomTextField ? "Retour" : "Fermer") {
                        if showRadarSpeedPicker || showCustomTextField {
                            showRadarSpeedPicker = false
                            showCustomTextField = false
                        } else {
                            dismiss()
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private var quickButtonsGrid: some View {
        VStack(spacing: 12) {
            Text("Poser une alerte à votre position actuelle")
                .font(.caption)
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                reportTile(
                    title: "Radar",
                    icon: "camera.metering.center.weighted",
                    color: .orange,
                    identifier: "reportRadarButton"
                ) {
                    showRadarSpeedPicker = true
                }

                reportTile(
                    title: "Police",
                    icon: "shield.lefthalf.filled",
                    color: .blue,
                    identifier: "reportPoliceButton"
                ) {
                    appState.addQuickUserAlert(kind: .police)
                    dismiss()
                }

                reportTile(
                    title: "Danger",
                    icon: "exclamationmark.triangle.fill",
                    color: .red,
                    identifier: "reportDangerButton"
                ) {
                    appState.addQuickUserAlert(kind: .danger)
                    dismiss()
                }

                reportTile(
                    title: "Bosse",
                    icon: "road.lanes",
                    color: .yellow,
                    identifier: "reportBumpButton"
                ) {
                    appState.addQuickUserAlert(kind: .bump)
                    dismiss()
                }
            }

            Button {
                showCustomTextField = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "megaphone.fill")
                        .foregroundStyle(.cyan)
                    Text("Note perso / Call vocal")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(Color.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.cyan.opacity(0.60), lineWidth: 1.4))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reportCustomCallButton")
        }
    }

    private var radarSpeedSection: some View {
        VStack(spacing: 16) {
            Text("Limitation de vitesse du radar")
                .font(.subheadline.bold())
                .foregroundStyle(.white)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                ForEach(radarSpeeds, id: \.self) { speed in
                    let isSelected = selectedRadarSpeed == speed
                    Button {
                        selectedRadarSpeed = speed
                    } label: {
                        ZStack {
                            Circle()
                                .fill(.white)
                                .frame(width: 58, height: 58)
                            Circle()
                                .stroke(isSelected ? .orange : .red, lineWidth: isSelected ? 6 : 4.5)
                                .frame(width: 58, height: 58)
                            Text("\(speed)")
                                .font(.system(size: 20, weight: .black, design: .rounded))
                                .foregroundStyle(.black)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                appState.addQuickUserAlert(kind: .radar, speedLimitKmh: selectedRadarSpeed)
                dismiss()
            } label: {
                Label("Signaler radar \(selectedRadarSpeed) km/h", systemImage: "checkmark.circle.fill")
                    .font(.headline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
        }
    }

    private var customNoteSection: some View {
        VStack(spacing: 14) {
            Text("Annonce vocale personnalisée")
                .font(.subheadline.bold())
                .foregroundStyle(.white)

            TextField("Ex. Pont glissant sortie droite", text: $customCallText)
                .textFieldStyle(.roundedBorder)
                .submitLabel(.done)

            Button {
                appState.addQuickUserAlert(kind: .customCall, customText: customCallText)
                dismiss()
            } label: {
                Label("Enregistrer la note", systemImage: "megaphone.fill")
                    .font(.headline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .disabled(customCallText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func reportTile(
        title: String,
        icon: String,
        color: Color,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(color)
                Text(title)
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(color.opacity(0.65), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}
