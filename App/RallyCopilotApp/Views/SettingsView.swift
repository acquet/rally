import AudioCoDriver
import CoreGeo
import PaceNoteEngine
import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    @State private var selectedVoiceId: String
    @State private var speechRate: Float
    @State private var installedVoices: [InstalledVoiceOption] = []

    private let vehicles: [VehicleProfile] = [.sportRoadCar, .touring, .rallyTarmac]
    private let grips: [GripProfile] = [.dryAsphalt, .dampAsphalt, .wetColdAsphalt, .gravel]

    init(appState: RallyAppState) {
        self.appState = appState
        _selectedVoiceId = State(initialValue: appState.audioOutput.selectedVoiceIdentifier ?? "__auto__")
        _speechRate = State(initialValue: appState.audioOutput.baseSpeechRate)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Précision GPS & Capteurs") {
                    HStack {
                        Text("Précision GPS")
                        Spacer()
                        let accText = appState.currentGPSAccuracyMeters.map { "±\(Int($0.rounded())) m • " } ?? ""
                        Text("\(accText)\(appState.sensorManager.accuracyStatusLabel)")
                            .font(.caption.bold())
                            .foregroundStyle(appState.isReducedGPSAccuracy ? .orange : .green)
                            .lineLimit(1)
                    }

                    if appState.isReducedGPSAccuracy {
                        Button {
                            appState.sensorManager.requestFullAccuracyIfNeeded()
                        } label: {
                            Label("Activer la Position Exacte", systemImage: "location.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                    }

                    HStack {
                        Text("Calibration IMU")
                        Spacer()
                        let (calLabel, calColor): (String, Color) = switch appState.calibrationStatus.state {
                        case .calibrated: ("Calibré", .green)
                        case .gravityOnly: ("Gravité OK", .yellow)
                        case .uncalibrated: ("En attente", .secondary)
                        case .mountDisturbed: ("Support bougé", .red)
                        }
                        Text(calLabel)
                            .font(.caption.bold())
                            .foregroundStyle(calColor)
                    }

                    Button {
                        appState.sensorManager.recalibrateMount()
                    } label: {
                        Label("Recalibrer le support IMU", systemImage: "gyroscope")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.cyan)
                    }

                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            appState.showSensorsSheet = true
                        }
                    } label: {
                        HStack {
                            Label("Bracelet Fitbit & Capteurs BLE", systemImage: "heart.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.red)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("openSensorsSheetButton")

                    if !appState.userAlerts.isEmpty {
                        Button(role: .destructive) {
                            appState.clearUserAlerts()
                        } label: {
                            Label("Effacer mes signalements (\(appState.userAlerts.count))", systemImage: "trash")
                        }
                    }
                }

                Section("Arrière-plan & Carte") {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            appState.showHUDCustomizerSheet = true
                        }
                    } label: {
                        HStack {
                            Label("Personnaliser l'HUD & Carte", systemImage: "paintbrush.pointed.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(appState.hudConfig.accentTheme.color)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.bold())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("openHUDCustomizerButton")

                    Picker("Densité des calls", selection: $appState.hudConfig.callDensity) {
                        ForEach(CallDensityPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }

                    Toggle("Afficher le trafic en direct", isOn: $appState.showTraffic)
                        .tint(appState.hudConfig.accentTheme.color)

                    HStack {
                        Text("Navigation écran éteint")
                        Spacer()
                        let bgActive = appState.sensorManager.authorizationStatus == .authorizedAlways
                            || appState.sensorManager.authorizationStatus == .authorizedWhenInUse
                        Text(bgActive ? "Actif" : "GPS requis")
                            .font(.caption.bold())
                            .foregroundStyle(bgActive ? .green : .orange)
                    }

                    if appState.sensorManager.authorizationStatus == .authorizedWhenInUse {
                        Button {
                            appState.sensorManager.requestAlwaysAuthorization()
                        } label: {
                            Label("Autoriser « Toujours » (arrière-plan)", systemImage: "location.fill.viewfinder")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.cyan)
                        }
                    }
                }

                Section("Voix Copilote Studio & Secours") {
                    Toggle(isOn: Binding(
                        get: { appState.audioOutput.isNeuralStudioVoiceEnabled },
                        set: { appState.audioOutput.isNeuralStudioVoiceEnabled = $0 }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Voix Copilote Studio (Hors-ligne)")
                                .font(.subheadline.weight(.semibold))
                            Text("Voix neurale Henri • Latence nulle • 100% hors-ligne")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(appState.hudConfig.accentTheme.color)
                    .accessibilityIdentifier("studioVoiceToggle")

                    HStack {
                        Text("Voix active")
                        Spacer()
                        Text(appState.audioOutput.activeVoiceDisplayName)
                            .font(.caption.bold())
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                    }

                    Button {
                        appState.audioOutput.previewStudioRallySample()
                    } label: {
                        Label("Écouter un call copilote", systemImage: "speaker.wave.3.fill")
                            .font(.subheadline.bold())
                    }

                    if !appState.audioOutput.isNeuralStudioVoiceEnabled {
                        Picker("Voix de secours iOS", selection: $selectedVoiceId) {
                            Text("Auto (FR)").tag("__auto__")
                            ForEach(installedVoices) { v in
                                Text("\(v.name) — \(v.qualityBadge)").tag(v.id)
                            }
                        }
                        .onChange(of: selectedVoiceId) { _, newValue in
                            appState.audioOutput.selectedVoiceIdentifier = (newValue == "__auto__") ? nil : newValue
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Fluidité / Débit vocal")
                                Spacer()
                                Text(String(format: "%.2fx", Double(speechRate) / 0.48))
                                    .monospacedDigit()
                                    .foregroundStyle(.cyan)
                            }
                            Slider(value: $speechRate, in: 0.42...0.56, step: 0.01)
                                .tint(.cyan)
                                .onChange(of: speechRate) { _, newRate in
                                    appState.audioOutput.baseSpeechRate = newRate
                                }
                        }
                    }
                }

                Section("Audio Copilote & Latence Bluetooth") {
                    Toggle(isOn: Binding(
                        get: { appState.audioConfig.speakTurnByTurnInstructions },
                        set: { newVal in
                            appState.audioConfig.speakTurnByTurnInstructions = newVal
                            appState.syncAudioConfigToScheduler()
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Guidage vocal GPS (noms de rues)")
                                .font(.subheadline.weight(.semibold))
                            Text("Désactivé : uniquement les calls de rallye")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .tint(appState.hudConfig.accentTheme.color)
                    .accessibilityIdentifier("spokenTurnByTurnToggle")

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
                        Slider(value: $appState.audioConfig.reactionTimeSeconds, in: 0.8...3.5, step: 0.1)
                            .onChange(of: appState.audioConfig.reactionTimeSeconds) { _, _ in
                                appState.syncAudioConfigToScheduler()
                            }
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Compensation latence Bluetooth")
                            Spacer()
                            Text("\(Int((appState.audioConfig.bluetoothLatencySeconds * 1000.0).rounded())) ms")
                                .monospacedDigit()
                        }
                        Slider(value: $appState.audioConfig.bluetoothLatencySeconds, in: 0.0...0.45, step: 0.025)
                            .onChange(of: appState.audioConfig.bluetoothLatencySeconds) { _, _ in
                                appState.syncAudioConfigToScheduler()
                            }
                    }

                    Toggle("Bip intercom avant alerte critique", isOn: Binding(
                        get: { appState.audioOutput.isIntercomChimeEnabled },
                        set: { appState.audioOutput.isIntercomChimeEnabled = $0 }
                    ))
                    .tint(appState.hudConfig.accentTheme.color)
                    .accessibilityIdentifier("intercomChimeToggle")
                }

                Section("Mode d'Affichage & Sécurité") {
                    Picker("Environnement", selection: $appState.audioConfig.drivingMode) {
                        Text("Route Ouverte").tag(DrivingDisplayMode.openRoad)
                        Text("Circuit / Session").tag(DrivingDisplayMode.closedSession)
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

                Section {
                    Label {
                        Text("Les calls vocaux sont une aide indicative à la lecture de route. Ils ne remplacent jamais votre visibilité réelle ni le strict respect du Code de la route.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                            .foregroundStyle(.yellow)
                    }
                }
            }
            .navigationTitle("Réglages & Voix")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
            .onAppear {
                installedVoices = appState.audioOutput.availableFrenchVoices()
            }
        }
    }
}
