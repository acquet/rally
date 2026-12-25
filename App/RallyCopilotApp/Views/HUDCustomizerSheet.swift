import SwiftUI

// MARK: - Full HUD & Map Customizer Sheet

struct HUDCustomizerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    var body: some View {
        NavigationStack {
            Form {
                // Quick Presets
                Section("Préréglages rapides") {
                    HStack(spacing: 8) {
                        presetButton(
                            title: "Waze",
                            subtitle: "Équilibré",
                            icon: "location.north.fill",
                            active: appState.hudConfig == .wazeClassic,
                            id: "hudPresetWazeButton"
                        ) {
                            appState.hudConfig = .wazeClassic
                        }
                        presetButton(
                            title: "Rallye Pro",
                            subtitle: "Complet + G",
                            icon: "flag.checkered",
                            active: appState.hudConfig == .rallyPro,
                            id: "hudPresetRallyProButton"
                        ) {
                            appState.hudConfig = .rallyPro
                        }
                        presetButton(
                            title: "OLED",
                            subtitle: "Minimal",
                            icon: "moon.stars.fill",
                            active: appState.hudConfig == .minimalOLED,
                            id: "hudPresetOLEDButton"
                        ) {
                            appState.hudConfig = .minimalOLED
                        }
                    }
                    .padding(.vertical, 2)
                }

                // Map Template
                Section("Template de carte") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(MapTemplateStyle.allCases) { style in
                                mapTemplateCard(style: style)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                // Visual Style
                Section("Style visuel & Thème") {
                    HStack(spacing: 12) {
                        Text("Couleur")
                        Spacer()
                        ForEach(HUDAccentTheme.allCases) { theme in
                            Button {
                                appState.hudConfig.accentTheme = theme
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(theme.color)
                                        .frame(width: 28, height: 28)
                                    if appState.hudConfig.accentTheme == theme {
                                        Circle()
                                            .stroke(.white, lineWidth: 2.5)
                                            .frame(width: 34, height: 34)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(theme.label)
                        }
                    }

                    Toggle("Mode OLED noir pur", isOn: $appState.hudConfig.isPureOLEDMode)
                        .tint(appState.hudConfig.accentTheme.color)

                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            appState.showWindshieldHUD = true
                        }
                    } label: {
                        Label("Ouvrir HUD Pare-brise (Miroir OLED)", systemImage: "rectangle.inset.filled.on.rectangle")
                            .font(.subheadline.bold())
                            .foregroundStyle(appState.hudConfig.windshieldPalette.color)
                    }
                    .accessibilityIdentifier("openWindshieldFromSettingsButton")

                    Picker("Mode miroir pare-brise", selection: $appState.hudConfig.windshieldMirrorMode) {
                        ForEach(WindshieldMirrorMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 12) {
                        Text("Couleur HUD Nuit")
                        Spacer()
                        ForEach(WindshieldHUDPalette.allCases) { p in
                            Button {
                                appState.hudConfig.windshieldPalette = p
                            } label: {
                                ZStack {
                                    Circle().fill(p.color).frame(width: 24, height: 24)
                                    if appState.hudConfig.windshieldPalette == p {
                                        Circle().stroke(.white, lineWidth: 2.2).frame(width: 30, height: 30)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(p.label)
                        }
                    }

                    Picker("Taille du compteur", selection: $appState.hudConfig.speedometerSize) {
                        ForEach(SpeedometerSize.allCases) { sz in
                            Text(sz.label).tag(sz)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("Opacité des cartes", selection: $appState.hudConfig.cardOpacity) {
                        ForEach(HUDCardOpacity.allCases) { op in
                            Text(op.label).tag(op)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                // Rally Call Density
                Section {
                    Picker("Densité des calls", selection: $appState.hudConfig.callDensity) {
                        ForEach(CallDensityPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(appState.hudConfig.callDensity.descriptionFR)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Détection des virages")
                }

                // Module Toggles (13 options grouped cleanly)
                Section("Affichage haut & alertes") {
                    Toggle("Météo / Temp / Pluie récente", isOn: $appState.hudConfig.showWeatherPill)
                    Toggle("Séquence 3 virages (Horizon WRC)", isOn: $appState.hudConfig.showCornerSequenceStrip)
                    Toggle("Alertes zones radars", isOn: $appState.hudConfig.showRadarAlerts)
                    Toggle("Guidage GPS rue par rue", isOn: $appState.hudConfig.showTurnByTurnStrip)
                    Toggle("Bandeau « ENSUITE »", isOn: $appState.hudConfig.showEnsuiteStrip)
                    Toggle("Bandeau Chrono segment", isOn: $appState.hudConfig.showChronoStrip)
                    Toggle("Trafic en direct", isOn: $appState.hudConfig.showTraffic)
                }
                .tint(appState.hudConfig.accentTheme.color)

                Section("Compteur & télémétrie") {
                    Toggle("Panneau de limitation", isOn: $appState.hudConfig.showSpeedLimitSign)
                    Toggle("Vitesse cible du virage", isOn: $appState.hudConfig.showTargetCornerSpeed)
                    Toggle("Bandeau Moy / Max / Alt / Pente", isOn: $appState.hudConfig.showTelemetryStrip)
                    Toggle("G-Mètre (Forces G en direct)", isOn: $appState.hudConfig.showGForceWidget)
                    Toggle("Widget BPM (Fitbit / Cardio)", isOn: $appState.hudConfig.showHeartRateWidget)
                    Toggle("Zone cardiaque (Z1–Z5)", isOn: $appState.hudConfig.showHeartRateZoneBar)
                    Toggle("Widget OBD-II (RPM / Temp)", isOn: $appState.hudConfig.showOBDWidget)
                    Toggle("Spéciales de rallye sur la carte", isOn: $appState.hudConfig.showNearbyRallyStagesOnMap)
                    Toggle("Boussole numérique (Cap)", isOn: $appState.hudConfig.showCompassPill)
                    Toggle("Barre de progression trajet", isOn: $appState.hudConfig.showProgressBar)
                    Toggle("Virages colorés par gravité", isOn: $appState.hudConfig.showCornerSeverityColors)
                }
                .tint(appState.hudConfig.accentTheme.color)
            }
            .navigationTitle("Personnaliser l'HUD")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fermer") { dismiss() }
                }
            }
        }
    }

    private func presetButton(
        title: String,
        subtitle: String,
        icon: String,
        active: Bool,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        let accent = appState.hudConfig.accentTheme.color
        return Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.subheadline.bold())
                    .foregroundStyle(active ? .black : accent)
                Text(title)
                    .font(.caption.bold())
                    .foregroundStyle(active ? .black : .white)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(active ? .black.opacity(0.75) : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(active ? accent : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(active ? accent : Color.white.opacity(0.14), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func mapTemplateCard(style: MapTemplateStyle) -> some View {
        let selected = (appState.hudConfig.mapTemplate == style)
        let accent = appState.hudConfig.accentTheme.color
        return Button {
            appState.hudConfig.mapTemplate = style
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(selected ? accent.opacity(0.22) : Color.white.opacity(0.07))
                        .frame(width: 82, height: 52)
                    Image(systemName: style.systemImage)
                        .font(.title3.bold())
                        .foregroundStyle(selected ? accent : .white.opacity(0.85))
                }
                Text(style.label)
                    .font(.caption2.bold())
                    .foregroundStyle(selected ? accent : .white)
                    .lineLimit(1)
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(selected ? accent : Color.white.opacity(0.12), lineWidth: selected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Quick Map Template Picker Sheet (From Map Button)

struct MapTemplateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(MapTemplateStyle.allCases) { style in
                            let selected = (appState.hudConfig.mapTemplate == style)
                            let accent = appState.hudConfig.accentTheme.color
                            Button {
                                appState.hudConfig.mapTemplate = style
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Image(systemName: style.systemImage)
                                            .font(.title2.bold())
                                            .foregroundStyle(selected ? accent : .white)
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(accent)
                                        }
                                    }
                                    Text(style.label)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(style.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    selected ? accent.opacity(0.16) : Color.white.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 14)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(selected ? accent : Color.white.opacity(0.14), lineWidth: selected ? 2 : 1)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("mapTemplate_\(style.rawValue)")
                        }
                    }

                    Toggle(isOn: $appState.hudConfig.showTraffic) {
                        Label("Trafic en direct", systemImage: "car.2.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(appState.hudConfig.accentTheme.color)
                    .padding(12)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))

                    Toggle(isOn: $appState.hudConfig.showCornerSeverityColors) {
                        Label("Virages colorés par gravité", systemImage: "paintpalette.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(appState.hudConfig.accentTheme.color)
                    .padding(12)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))

                    Button {
                        dismiss()
                        appState.showHUDCustomizerSheet = true
                    } label: {
                        Label("Personnaliser tout l'HUD", systemImage: "slider.horizontal.3")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(appState.hudConfig.accentTheme.color)
                }
                .padding(16)
            }
            .navigationTitle("Affichage de la carte")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("OK") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
