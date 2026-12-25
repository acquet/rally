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

                // OBD-II BLE Status Section
                Section("Boîtier OBD-II Bluetooth LE (RPM / Vitesse)") {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(manager.obdConnectionState.isConnected ? Color.green.opacity(0.18) : Color.white.opacity(0.08))
                                .frame(width: 40, height: 40)
                            Image(systemName: "gauge.with.dots.needle.67percent")
                                .font(.callout.bold())
                                .foregroundStyle(manager.obdConnectionState.isConnected ? .green : .orange)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(manager.obdConnectionState.displayLabel)
                                .font(.subheadline.bold())
                                .foregroundStyle(.white)
                            Text("ELM327 BLE, Veepeak, Vgate iCar Pro, OBDLink")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if manager.obdConnectionState.isConnected {
                            Button("Déco.") { manager.disconnectOBD() }
                                .font(.caption.bold())
                                .foregroundStyle(.red)
                        }
                    }

                    if let rpm = appState.currentOBDRPM {
                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("RPM").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                                Text("\(rpm)").font(.headline.weight(.black).monospacedDigit()).foregroundStyle(.green)
                            }
                            if let spd = manager.latestOBDSpeedKmh {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("VITESSE").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                                    Text("\(spd) km/h").font(.headline.weight(.black).monospacedDigit()).foregroundStyle(.cyan)
                                }
                            }
                            if let thr = appState.currentOBDThrottlePercent {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("GAZ").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                                    Text("\(Int(thr.rounded()))%").font(.headline.weight(.black).monospacedDigit()).foregroundStyle(.orange)
                                }
                            }
                            if let tmp = appState.currentOBDCoolantTempC {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("EAU").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                                    Text("\(tmp) °C").font(.headline.weight(.black).monospacedDigit()).foregroundStyle(.cyan)
                                }
                            }
                        }
                    }

                    Toggle("Simuler OBD-II sans boîtier (démo)", isOn: Bindable(manager).isDemoOBDEnabled)
                        .tint(.orange)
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
                            Text(isScanning ? "Arrêter la recherche" : "Rechercher Fitbit / OBD-II / GPS BLE")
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
                            detail: "Le moteur EKF iPhone (50 Hz) fusionne automatiquement la vitesse roue de ton boîtier OBD-II BLE (Veepeak, Vgate iCar Pro, ELM327) ou un GPS externe 10–25 Hz (RaceBox Mini) pour une précision maximale."
                        )
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Fitbit, OBD-II & BLE")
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
