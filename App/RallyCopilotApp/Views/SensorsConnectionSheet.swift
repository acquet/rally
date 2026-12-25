import SwiftUI

/// Pairing & live telemetry sheet for Google Fitbit (BLE Heart Rate broadcast),
/// standard Bluetooth HR straps (Polar/Garmin/Wahoo), and external 10–25 Hz BLE GPS (RaceBox).
struct SensorsConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    private var manager: WearableAndExternalSensorManager { appState.wearableManager }

    var body: some View {
        NavigationStack {
            Form {
                // Live Status Card
                Section("État en direct") {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(manager.connectionState.isConnected ? Color.green.opacity(0.18) : Color.white.opacity(0.08))
                                .frame(width: 44, height: 44)
                            Image(systemName: manager.connectionState.isConnected ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                                .font(.title3.bold())
                                .foregroundStyle(manager.connectionState.isConnected ? .green : .cyan)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(manager.connectionState.displayLabel)
                                .font(.subheadline.bold())
                                .foregroundStyle(.white)
                            if let bat = manager.latestBatteryPercent {
                                Text("Batterie capteur : \(bat)%")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if manager.connectionState.isConnected {
                            Button("Déconnecter") {
                                manager.disconnect()
                            }
                            .font(.caption.bold())
                            .foregroundStyle(.red)
                        }
                    }

                    if let bpm = appState.currentBPM {
                        HStack(spacing: 16) {
                            HStack(spacing: 6) {
                                Image(systemName: "heart.fill")
                                    .foregroundStyle(appState.currentHeartRateZone?.color ?? .red)
                                Text("\(bpm)")
                                    .font(.title2.weight(.black).monospacedDigit())
                                    .foregroundStyle(.white)
                                Text("BPM")
                                    .font(.caption.bold())
                                    .foregroundStyle(.secondary)
                            }

                            if let zone = appState.currentHeartRateZone {
                                Text("\(zone.shortCode) • \(zone.labelFR)")
                                    .font(.caption.bold())
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(zone.color, in: Capsule())
                            }

                            Spacer()

                            if let hrv = appState.currentHRVms {
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text("HRV")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                    Text("\(Int(hrv.rounded())) ms")
                                        .font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(.cyan)
                                }
                            }
                        }
                    }
                }

                // Scan Controls & Discovered Devices
                Section("Recherche Bluetooth LE") {
                    let isScanning = (manager.connectionState == .scanning)
                    Button {
                        if isScanning {
                            manager.stopScanning()
                        } else {
                            manager.startScanning()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if isScanning {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "magnifyingglass")
                            }
                            Text(isScanning ? "Arrêter la recherche" : "Rechercher Fitbit / Cardio / GPS BLE")
                                .font(.subheadline.bold())
                            Spacer()
                        }
                    }
                    .accessibilityIdentifier("scanBLEButton")

                    if manager.discoveredDevices.isEmpty {
                        Text("Aucun capteur détecté pour le moment. Assure-toi que le Bluetooth est actif et la diffusion cardio activée sur ton bracelet.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(manager.discoveredDevices) { device in
                            Button {
                                manager.connect(to: device)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: device.kind.systemImage)
                                        .foregroundStyle(device.kind == .externalGPS ? .cyan : .red)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("\(device.kind.labelFR) • \(device.rssi) dBm")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("Connecter")
                                        .font(.caption.bold())
                                        .foregroundStyle(.cyan)
                                }
                            }
                        }
                    }
                }

                // Heart Rate Zone & Demo Mode
                Section("Zones cardiaques & essai") {
                    Stepper("FC max : \(manager.maxHeartRateBPM) bpm", value: Bindable(manager).maxHeartRateBPM, in: 140...225, step: 5)
                    Toggle("Simuler BPM sans capteur (démo)", isOn: Bindable(manager).isDemoBiometricsEnabled)
                        .tint(.red)
                }

                // Transparent Compatibility Guide (Google Fitbit Air / Charge 6 / GPS)
                Section("Guide Google Fitbit & Précision GPS") {
                    VStack(alignment: .leading, spacing: 8) {
                        infoRow(
                            icon: "heart.text.square.fill",
                            color: .red,
                            title: "BPM en direct (Fitbit Air / Charge 6)",
                            detail: "Sur ton bracelet Fitbit compatible, active « Fréquence cardiaque sur équipement » (profil BLE 0x180D) pour recevoir ton pouls en temps réel sur l'HUD."
                        )
                        Divider()
                        infoRow(
                            icon: "arrow.down.doc.fill",
                            color: .cyan,
                            title: "Import Fitbit (.TCX / .GPX)",
                            detail: "Si ton modèle Fitbit ne diffuse pas en BLE ouvert, tu peux exporter ta séance depuis Fitbit et l'importer dans l'onglet Sessions pour fusionner les BPM avec ton trajet."
                        )
                        Divider()
                        infoRow(
                            icon: "location.north.circle.fill",
                            color: .green,
                            title: "Précision GPS, Vitesse & Forces G",
                            detail: "Les bracelets Fitbit ne partagent pas leurs trames GPS/IMU brutes aux apps tierces. Le moteur EKF iPhone (50 Hz) gère déjà la haute précision, et tu peux connecter un GPS externe BLE 10–25 Hz (ex: RaceBox Mini) pour passer à la précision piste."
                        )
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Fitbit & Capteurs BLE")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") {
                        manager.stopScanning()
                        dismiss()
                    }
                }
            }
        }
    }

    private func infoRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.callout.bold())
                .foregroundStyle(color)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
