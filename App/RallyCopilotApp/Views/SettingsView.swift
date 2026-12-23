import AudioCoDriver
import CoreGeo
import PaceNoteEngine
import SwiftUI

struct SettingsView: View {
    @Bindable var appState: RallyAppState

    private let vehicles: [VehicleProfile] = [.sportRoadCar, .touring, .rallyTarmac]
    private let grips: [GripProfile] = [.dryAsphalt, .dampAsphalt, .wetColdAsphalt, .gravel]

    var body: some View {
        NavigationStack {
            Form {
                Section("Mode d'Affichage & Sécurité") {
                    Picker("Environnement", selection: $appState.audioConfig.drivingMode) {
                        Text("Route Ouverte (défensif)").tag(DrivingDisplayMode.openRoad)
                        Text("Session / Circuit").tag(DrivingDisplayMode.closedSession)
                    }
                }

                Section("Véhicule & Adhérence") {
                    Picker("Véhicule", selection: $appState.selectedVehicle) {
                        ForEach(vehicles) { v in
                            Text(v.name).tag(v)
                        }
                    }

                    Picker("Adhérence", selection: $appState.selectedGrip) {
                        ForEach(grips) { g in
                            Text(g.name).tag(g)
                        }
                    }

                    Picker("Notation", selection: $appState.notationSystem) {
                        Text("6 (rapide) → 1 + Épingle").tag(NotationSystem.sixToOne)
                        Text("1 (rapide) → 6 + Épingle").tag(NotationSystem.oneToSixInverted)
                        Text("Rapport de boîte conseillé").tag(NotationSystem.suggestedGear)
                        Text("Vitesse cible (km/h)").tag(NotationSystem.targetSpeedKmh)
                    }

                    Button("Recalculer les vitesses & notes") {
                        Task { await appState.recompileActivePackageWithCurrentSettings() }
                    }
                }

                Section("Audio Copilote & Latence Bluetooth") {
                    Picker("Verbosité", selection: $appState.audioConfig.verbosity) {
                        Text("Essentiel").tag(VerbosityLevel.essential)
                        Text("Rallye (standard)").tag(VerbosityLevel.rally)
                        Text("Complet").tag(VerbosityLevel.complete)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Marge d'anticipation")
                            Spacer()
                            Text(String(format: "%.1f s", appState.audioConfig.reactionTimeSeconds))
                                .monospacedDigit()
                        }
                        Slider(value: $appState.audioConfig.reactionTimeSeconds, in: 1.5...4.5, step: 0.1)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Compensation latence Bluetooth")
                            Spacer()
                            Text("\(Int((appState.audioConfig.bluetoothLatencySeconds * 1000.0).rounded())) ms")
                                .monospacedDigit()
                        }
                        Slider(value: $appState.audioConfig.bluetoothLatencySeconds, in: 0.0...0.45, step: 0.025)
                    }

                    Button {
                        appState.audioOutput.previewText("80 mètres, droite 4 referme 2 tard, sur gauche 3, attention dos-d'âne")
                    } label: {
                        Label("Tester la voix copilote", systemImage: "speaker.wave.3.fill")
                    }
                }
            }
            .navigationTitle("Réglages")
        }
    }
}
