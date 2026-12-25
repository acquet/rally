import CoreGeo
import PaceNoteEngine
import SwiftUI
import UIKit

/// Fast, cockpit-friendly Quick-Tune sheet opened by tapping the live Rally Call card.
/// Lets drivers adjust anticipation timing (±0.5 s), driving pace, notation system,
/// and live IMU bump detection without digging through full Settings.
struct CoDriverQuickTuneSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    var body: some View {
        NavigationStack {
            Form {
                Section("Anticipation du copilote (Timing)") {
                    HStack(spacing: 12) {
                        Button {
                            triggerHaptic(.light)
                            appState.adjustReactionTime(delta: 0.5)
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: "arrow.left.to.line")
                                    .font(.callout.bold())
                                Text("Plus tôt (+0.5 s)")
                                    .font(.caption.bold())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .accessibilityIdentifier("quickTuneEarlierButton")

                        VStack(spacing: 1) {
                            Text(String(format: "%.1f s", appState.audioConfig.reactionTimeSeconds))
                                .font(.title3.weight(.black).monospacedDigit())
                                .foregroundStyle(.white)
                            Text("marge")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .frame(minWidth: 62)

                        Button {
                            triggerHaptic(.light)
                            appState.adjustReactionTime(delta: -0.5)
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: "arrow.right.to.line")
                                    .font(.callout.bold())
                                Text("Plus tard (-0.5 s)")
                                    .font(.caption.bold())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                        .accessibilityIdentifier("quickTuneLaterButton")
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                }

                Section("Rythme de conduite") {
                    Picker("Profil", selection: Binding(
                        get: { appState.drivingPacePreset },
                        set: { newPace in
                            triggerHaptic(.medium)
                            appState.applyDrivingPace(newPace)
                        }
                    )) {
                        ForEach(DrivingPacePreset.allCases) { p in
                            Text(p.labelFR).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Adapte les vitesses cibles en virage et l'avance des annonces.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("Notation des virages") {
                    Picker("Système", selection: Binding(
                        get: { appState.notationSystem },
                        set: { newSystem in
                            appState.notationSystem = newSystem
                            Task { await appState.recompileActivePackageWithCurrentSettings() }
                        }
                    )) {
                        Text("WRC (6 rapide → 1 serré)").tag(NotationSystem.sixToOne)
                        Text("Inversé (1 rapide → 6 serré)").tag(NotationSystem.oneToSixInverted)
                    }
                    .pickerStyle(.segmented)
                }

                Section("Options rapides") {
                    Toggle("Détection bosses IMU (50 Hz)", isOn: $appState.isAutoBumpDetectionEnabled)
                        .tint(.yellow)

                    Button {
                        triggerHaptic(.light)
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            appState.showWindshieldHUD = true
                        }
                    } label: {
                        Label("Passer en HUD Pare-brise (Miroir OLED)", systemImage: "rectangle.inset.filled.on.rectangle")
                            .foregroundStyle(appState.hudConfig.windshieldPalette.color)
                    }
                }
            }
            .navigationTitle("Réglage rapide Copilote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}
