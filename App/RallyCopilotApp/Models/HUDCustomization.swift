import Foundation
import PaceNoteEngine
import SwiftUI

// MARK: - Map Template Style

public enum MapTemplateStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard3D
    case standardFlat
    case standardDetailed
    case hybridSatellite
    case imageryPure

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .standard3D: return "3D Épuré"
        case .standardFlat: return "Plat"
        case .standardDetailed: return "Détaillé"
        case .hybridSatellite: return "Satellite"
        case .imageryPure: return "Photo"
        }
    }

    public var subtitle: String {
        switch self {
        case .standard3D: return "Bâtiments 3D sombres"
        case .standardFlat: return "Carte route 2D lisible"
        case .standardDetailed: return "Relief & repères visibles"
        case .hybridSatellite: return "Satellite + noms des routes"
        case .imageryPure: return "Imagerie aérienne pure"
        }
    }

    public var systemImage: String {
        switch self {
        case .standard3D: return "building.2.fill"
        case .standardFlat: return "map.fill"
        case .standardDetailed: return "mountain.2.fill"
        case .hybridSatellite: return "globe.europe.africa.fill"
        case .imageryPure: return "photo.fill"
        }
    }
}

// MARK: - HUD Accent Theme

public enum HUDAccentTheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case rallyCyan
    case racingRed
    case neonGreen
    case porscheAmber
    case pureWhite

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .rallyCyan: return "Cyan"
        case .racingRed: return "Rouge"
        case .neonGreen: return "Vert"
        case .porscheAmber: return "Ambre"
        case .pureWhite: return "Blanc"
        }
    }

    public var color: Color {
        switch self {
        case .rallyCyan: return .cyan
        case .racingRed: return Color(red: 1.0, green: 0.25, blue: 0.24)
        case .neonGreen: return Color(red: 0.22, green: 0.92, blue: 0.45)
        case .porscheAmber: return Color(red: 1.0, green: 0.72, blue: 0.14)
        case .pureWhite: return .white
        }
    }
}

// MARK: - Rally Call Density Preset

public enum CallDensityPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case essential
    case balanced
    case detailed

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .essential: return "Essentiel"
        case .balanced: return "Équilibré"
        case .detailed: return "Détaillé"
        }
    }

    public var descriptionFR: String {
        switch self {
        case .essential: return "Uniquement les virages marqués"
        case .balanced: return "Bon équilibre route ouverte & rallye"
        case .detailed: return "Toutes les courbes et légers plis"
        }
    }

    public func makeSegmentationConfig() -> SegmentationConfig {
        switch self {
        case .essential:
            return SegmentationConfig(
                enterCurvatureThreshold: 0.0068,
                exitCurvatureThreshold: 0.0040,
                sameDirectionMergeGapMeters: 16.0,
                minArcLengthMeters: 14.0,
                minTotalAngleDegrees: 22.0,
                suppressGentleKinks: true,
                kinkMaxAngleDegrees: 24.0,
                laneMarginMeters: 0.8
            )
        case .balanced:
            return SegmentationConfig(
                enterCurvatureThreshold: 0.0040,
                exitCurvatureThreshold: 0.0024,
                sameDirectionMergeGapMeters: 11.0,
                minArcLengthMeters: 9.0,
                minTotalAngleDegrees: 11.0,
                suppressGentleKinks: false,
                kinkMaxAngleDegrees: 14.0,
                laneMarginMeters: 0.5
            )
        case .detailed:
            return SegmentationConfig(
                enterCurvatureThreshold: 0.0030,
                exitCurvatureThreshold: 0.0018,
                sameDirectionMergeGapMeters: 8.0,
                minArcLengthMeters: 7.0,
                minTotalAngleDegrees: 8.0,
                suppressGentleKinks: false,
                kinkMaxAngleDegrees: 10.0,
                laneMarginMeters: 0.25
            )
        }
    }
}

// MARK: - Speedometer Size & Card Opacity

public enum SpeedometerSize: String, Codable, CaseIterable, Identifiable, Sendable {
    case compact
    case standard
    case large

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .compact: return "Compact"
        case .standard: return "Standard"
        case .large: return "Grand"
        }
    }

    public var diameter: CGFloat {
        switch self {
        case .compact: return 54
        case .standard: return 62
        case .large: return 74
        }
    }

    public var fontSize: CGFloat {
        switch self {
        case .compact: return 20
        case .standard: return 24
        case .large: return 29
        }
    }
}

public enum HUDCardOpacity: String, Codable, CaseIterable, Identifiable, Sendable {
    case light
    case balanced
    case solid

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .light: return "Translucide"
        case .balanced: return "Équilibré"
        case .solid: return "Opaque"
        }
    }

    public var value: Double {
        switch self {
        case .light: return 0.76
        case .balanced: return 0.90
        case .solid: return 0.97
        }
    }
}

// MARK: - Windshield Mirror HUD Mode & Night Palette

public enum WindshieldMirrorMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case verticalMirror
    case horizontalMirror
    case normal

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .verticalMirror: return "Miroir V"
        case .horizontalMirror: return "Miroir H"
        case .normal: return "Normal"
        }
    }

    public var descriptionFR: String {
        switch self {
        case .verticalMirror: return "Posé à plat sous le pare-brise"
        case .horizontalMirror: return "Inversion horizontale (gauche ↔ droite)"
        case .normal: return "HUD Nuit OLED sans miroir"
        }
    }
}

public enum WindshieldHUDPalette: String, Codable, CaseIterable, Identifiable, Sendable {
    case nightAmber
    case phosphorGreen
    case rallyCyan
    case pureWhite

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .nightAmber: return "Ambre"
        case .phosphorGreen: return "Vert"
        case .rallyCyan: return "Cyan"
        case .pureWhite: return "Blanc"
        }
    }

    public var color: Color {
        switch self {
        case .nightAmber: return Color(red: 1.0, green: 0.72, blue: 0.12)
        case .phosphorGreen: return Color(red: 0.25, green: 1.0, blue: 0.45)
        case .rallyCyan: return Color(red: 0.20, green: 0.90, blue: 1.0)
        case .pureWhite: return .white
        }
    }
}

// MARK: - Complete HUD Customization Config

public struct HUDCustomizationConfig: Codable, Equatable, Sendable {
    private static let storageKey = "rally.hudCustomizationConfig.v1"

    public var mapTemplate: MapTemplateStyle
    public var accentTheme: HUDAccentTheme
    public var callDensity: CallDensityPreset
    public var isPureOLEDMode: Bool
    public var speedometerSize: SpeedometerSize
    public var cardOpacity: HUDCardOpacity

    // 13 Module Toggles
    public var showWeatherPill: Bool
    public var showSpeedLimitSign: Bool
    public var showTargetCornerSpeed: Bool
    public var showRadarAlerts: Bool
    public var showTurnByTurnStrip: Bool
    public var showEnsuiteStrip: Bool
    public var showTelemetryStrip: Bool
    public var showGForceWidget: Bool
    public var showCompassPill: Bool
    public var showProgressBar: Bool
    public var showChronoStrip: Bool
    public var showCornerSeverityColors: Bool
    public var showTraffic: Bool
    public var showHeartRateWidget: Bool
    public var showHeartRateZoneBar: Bool
    public var showCornerSequenceStrip: Bool
    public var showOBDWidget: Bool
    public var showNearbyRallyStagesOnMap: Bool
    public var windshieldMirrorMode: WindshieldMirrorMode
    public var windshieldPalette: WindshieldHUDPalette

    public init(
        mapTemplate: MapTemplateStyle = .standard3D,
        accentTheme: HUDAccentTheme = .rallyCyan,
        callDensity: CallDensityPreset = .balanced,
        isPureOLEDMode: Bool = false,
        speedometerSize: SpeedometerSize = .standard,
        cardOpacity: HUDCardOpacity = .balanced,
        showWeatherPill: Bool = true,
        showSpeedLimitSign: Bool = true,
        showTargetCornerSpeed: Bool = true,
        showRadarAlerts: Bool = true,
        showTurnByTurnStrip: Bool = true,
        showEnsuiteStrip: Bool = true,
        showTelemetryStrip: Bool = true,
        showGForceWidget: Bool = false,
        showCompassPill: Bool = false,
        showProgressBar: Bool = true,
        showChronoStrip: Bool = true,
        showCornerSeverityColors: Bool = true,
        showTraffic: Bool = true,
        showHeartRateWidget: Bool = true,
        showHeartRateZoneBar: Bool = true,
        showCornerSequenceStrip: Bool = true,
        showOBDWidget: Bool = true,
        showNearbyRallyStagesOnMap: Bool = true,
        windshieldMirrorMode: WindshieldMirrorMode = .verticalMirror,
        windshieldPalette: WindshieldHUDPalette = .nightAmber
    ) {
        self.mapTemplate = mapTemplate
        self.accentTheme = accentTheme
        self.callDensity = callDensity
        self.isPureOLEDMode = isPureOLEDMode
        self.speedometerSize = speedometerSize
        self.cardOpacity = cardOpacity
        self.showWeatherPill = showWeatherPill
        self.showSpeedLimitSign = showSpeedLimitSign
        self.showTargetCornerSpeed = showTargetCornerSpeed
        self.showRadarAlerts = showRadarAlerts
        self.showTurnByTurnStrip = showTurnByTurnStrip
        self.showEnsuiteStrip = showEnsuiteStrip
        self.showTelemetryStrip = showTelemetryStrip
        self.showGForceWidget = showGForceWidget
        self.showCompassPill = showCompassPill
        self.showProgressBar = showProgressBar
        self.showChronoStrip = showChronoStrip
        self.showCornerSeverityColors = showCornerSeverityColors
        self.showTraffic = showTraffic
        self.showHeartRateWidget = showHeartRateWidget
        self.showHeartRateZoneBar = showHeartRateZoneBar
        self.showCornerSequenceStrip = showCornerSequenceStrip
        self.showOBDWidget = showOBDWidget
        self.showNearbyRallyStagesOnMap = showNearbyRallyStagesOnMap
        self.windshieldMirrorMode = windshieldMirrorMode
        self.windshieldPalette = windshieldPalette
    }

    private enum CodingKeys: String, CodingKey {
        case mapTemplate, accentTheme, callDensity, isPureOLEDMode, speedometerSize, cardOpacity
        case showWeatherPill, showSpeedLimitSign, showTargetCornerSpeed, showRadarAlerts
        case showTurnByTurnStrip, showEnsuiteStrip, showTelemetryStrip, showGForceWidget
        case showCompassPill, showProgressBar, showChronoStrip, showCornerSeverityColors, showTraffic
        case showHeartRateWidget, showHeartRateZoneBar, showCornerSequenceStrip
        case showOBDWidget, showNearbyRallyStagesOnMap
        case windshieldMirrorMode, windshieldPalette
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mapTemplate = try c.decodeIfPresent(MapTemplateStyle.self, forKey: .mapTemplate) ?? .standard3D
        accentTheme = try c.decodeIfPresent(HUDAccentTheme.self, forKey: .accentTheme) ?? .rallyCyan
        callDensity = try c.decodeIfPresent(CallDensityPreset.self, forKey: .callDensity) ?? .balanced
        isPureOLEDMode = try c.decodeIfPresent(Bool.self, forKey: .isPureOLEDMode) ?? false
        speedometerSize = try c.decodeIfPresent(SpeedometerSize.self, forKey: .speedometerSize) ?? .standard
        cardOpacity = try c.decodeIfPresent(HUDCardOpacity.self, forKey: .cardOpacity) ?? .balanced
        showWeatherPill = try c.decodeIfPresent(Bool.self, forKey: .showWeatherPill) ?? true
        showSpeedLimitSign = try c.decodeIfPresent(Bool.self, forKey: .showSpeedLimitSign) ?? true
        showTargetCornerSpeed = try c.decodeIfPresent(Bool.self, forKey: .showTargetCornerSpeed) ?? true
        showRadarAlerts = try c.decodeIfPresent(Bool.self, forKey: .showRadarAlerts) ?? true
        showTurnByTurnStrip = try c.decodeIfPresent(Bool.self, forKey: .showTurnByTurnStrip) ?? true
        showEnsuiteStrip = try c.decodeIfPresent(Bool.self, forKey: .showEnsuiteStrip) ?? true
        showTelemetryStrip = try c.decodeIfPresent(Bool.self, forKey: .showTelemetryStrip) ?? true
        showGForceWidget = try c.decodeIfPresent(Bool.self, forKey: .showGForceWidget) ?? false
        showCompassPill = try c.decodeIfPresent(Bool.self, forKey: .showCompassPill) ?? false
        showProgressBar = try c.decodeIfPresent(Bool.self, forKey: .showProgressBar) ?? true
        showChronoStrip = try c.decodeIfPresent(Bool.self, forKey: .showChronoStrip) ?? true
        showCornerSeverityColors = try c.decodeIfPresent(Bool.self, forKey: .showCornerSeverityColors) ?? true
        showTraffic = try c.decodeIfPresent(Bool.self, forKey: .showTraffic) ?? true
        showHeartRateWidget = try c.decodeIfPresent(Bool.self, forKey: .showHeartRateWidget) ?? true
        showHeartRateZoneBar = try c.decodeIfPresent(Bool.self, forKey: .showHeartRateZoneBar) ?? true
        showCornerSequenceStrip = try c.decodeIfPresent(Bool.self, forKey: .showCornerSequenceStrip) ?? true
        showOBDWidget = try c.decodeIfPresent(Bool.self, forKey: .showOBDWidget) ?? true
        showNearbyRallyStagesOnMap = try c.decodeIfPresent(Bool.self, forKey: .showNearbyRallyStagesOnMap) ?? true
        windshieldMirrorMode = try c.decodeIfPresent(WindshieldMirrorMode.self, forKey: .windshieldMirrorMode) ?? .verticalMirror
        windshieldPalette = try c.decodeIfPresent(WindshieldHUDPalette.self, forKey: .windshieldPalette) ?? .nightAmber
    }

    // Presets
    public static let wazeClassic = HUDCustomizationConfig(
        mapTemplate: .standard3D,
        accentTheme: .rallyCyan,
        callDensity: .balanced,
        isPureOLEDMode: false,
        speedometerSize: .standard,
        cardOpacity: .balanced,
        showWeatherPill: true,
        showSpeedLimitSign: true,
        showTargetCornerSpeed: true,
        showRadarAlerts: true,
        showTurnByTurnStrip: true,
        showEnsuiteStrip: true,
        showTelemetryStrip: true,
        showGForceWidget: false,
        showCompassPill: false,
        showProgressBar: true,
        showChronoStrip: true,
        showCornerSeverityColors: true,
        showTraffic: true,
        showHeartRateWidget: true,
        showHeartRateZoneBar: true,
        showCornerSequenceStrip: true,
        showOBDWidget: true,
        showNearbyRallyStagesOnMap: true
    )

    public static let rallyPro = HUDCustomizationConfig(
        mapTemplate: .standardDetailed,
        accentTheme: .porscheAmber,
        callDensity: .detailed,
        isPureOLEDMode: false,
        speedometerSize: .large,
        cardOpacity: .solid,
        showWeatherPill: true,
        showSpeedLimitSign: true,
        showTargetCornerSpeed: true,
        showRadarAlerts: true,
        showTurnByTurnStrip: true,
        showEnsuiteStrip: true,
        showTelemetryStrip: true,
        showGForceWidget: true,
        showCompassPill: true,
        showProgressBar: true,
        showChronoStrip: true,
        showCornerSeverityColors: true,
        showTraffic: false,
        showHeartRateWidget: true,
        showHeartRateZoneBar: true,
        showCornerSequenceStrip: true,
        showOBDWidget: true,
        showNearbyRallyStagesOnMap: true
    )

    public static let minimalOLED = HUDCustomizationConfig(
        mapTemplate: .standardFlat,
        accentTheme: .pureWhite,
        callDensity: .essential,
        isPureOLEDMode: true,
        speedometerSize: .large,
        cardOpacity: .solid,
        showWeatherPill: true,
        showSpeedLimitSign: true,
        showTargetCornerSpeed: true,
        showRadarAlerts: true,
        showTurnByTurnStrip: false,
        showEnsuiteStrip: false,
        showTelemetryStrip: false,
        showGForceWidget: false,
        showCompassPill: false,
        showProgressBar: false,
        showChronoStrip: true,
        showCornerSeverityColors: true,
        showTraffic: false,
        showHeartRateWidget: false,
        showHeartRateZoneBar: false,
        showCornerSequenceStrip: false,
        showOBDWidget: false,
        showNearbyRallyStagesOnMap: false
    )

    public static func load() -> HUDCustomizationConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(HUDCustomizationConfig.self, from: data) else {
            return .wazeClassic
        }
        return decoded
    }

    public func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}
