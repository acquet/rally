import CoreGeo
import Foundation

// MARK: - Notation System

/// Configurable co-driver callout scale.
public enum NotationSystem: String, Codable, Hashable, Sendable, CaseIterable {
    /// Standard French/WRC McRae scale: 6 (fastest) -> 1 (tightest) + Épingle.
    case sixToOne
    /// Inverted scale: 1 (fastest) -> 6 (tightest) + Épingle.
    case oneToSixInverted
    /// Suggested gearbox gear (1re..6e) derived from target apex speed & vehicle ratios.
    case suggestedGear
    /// Target apex speed rounded to nearest 5 km/h.
    case targetSpeedKmh
    /// Deflection angle rounded to nearest 10°.
    case deflectionDegrees
}

// MARK: - Corner Radius Thresholds

/// Configurable dry-asphalt baseline corner radius boundaries (meters).
public struct CornerRadiusThresholds: Codable, Hashable, Sendable {
    public var hairpinMaxRadius: Double
    public var hairpinMinAngleDegrees: Double
    public var grade1MaxRadius: Double
    public var grade2MaxRadius: Double
    public var grade3MaxRadius: Double
    public var grade4MaxRadius: Double
    public var grade5MaxRadius: Double

    public init(
        hairpinMaxRadius: Double = 18.0,
        hairpinMinAngleDegrees: Double = 135.0,
        grade1MaxRadius: Double = 20.0,
        grade2MaxRadius: Double = 35.0,
        grade3MaxRadius: Double = 55.0,
        grade4MaxRadius: Double = 90.0,
        grade5MaxRadius: Double = 145.0
    ) {
        self.hairpinMaxRadius = hairpinMaxRadius
        self.hairpinMinAngleDegrees = hairpinMinAngleDegrees
        self.grade1MaxRadius = grade1MaxRadius
        self.grade2MaxRadius = grade2MaxRadius
        self.grade3MaxRadius = grade3MaxRadius
        self.grade4MaxRadius = grade4MaxRadius
        self.grade5MaxRadius = grade5MaxRadius
    }

    public static let `default` = CornerRadiusThresholds()

    /// Maps an effective radius (m) and total deflection angle (degrees) to a canonical `CornerSeverity`.
    public func classify(radius: Double, totalAngleDegrees: Double) -> CornerSeverity {
        if radius <= hairpinMaxRadius && totalAngleDegrees >= hairpinMinAngleDegrees {
            return .hairpin
        }
        if radius <= grade1MaxRadius { return .grade1 }
        if radius <= grade2MaxRadius { return .grade2 }
        if radius <= grade3MaxRadius { return .grade3 }
        if radius <= grade4MaxRadius { return .grade4 }
        if radius <= grade5MaxRadius { return .grade5 }
        return .grade6
    }
}

// MARK: - Segmentation Configuration

public struct SegmentationConfig: Codable, Hashable, Sendable {
    /// Curvature magnitude |kappa| to initiate a corner (m⁻¹; default 0.0045 ≈ R 222 m).
    public var enterCurvatureThreshold: Double
    /// Curvature magnitude |kappa| to end a corner (hysteresis exit; default 0.0028 ≈ R 357 m).
    public var exitCurvatureThreshold: Double
    /// Maximum straight gap (m) between two same-sign curvature intervals to merge micro-oscillations.
    public var sameDirectionMergeGapMeters: Double
    /// Minimum curvilinear length (m) to retain a detected corner.
    public var minArcLengthMeters: Double
    /// Minimum total deflection angle (degrees) to retain a detected corner.
    public var minTotalAngleDegrees: Double
    /// If true, gentle straight-line kinks with small deflection AND large effective radius are suppressed.
    public var suppressGentleKinks: Bool
    /// Deflection angle threshold (degrees) below which a high-radius bend is considered a kink.
    public var kinkMaxAngleDegrees: Double
    /// Usable lateral lane half-margin (m) used to compensate effective radius on shallow kinks.
    /// Set to `0.0` for pure centerline radius without lane-line adjustment.
    public var laneMarginMeters: Double
    /// Straight gap threshold (m) below which connector is `.into` ("sur").
    public var connectorIntoMaxMeters: Double
    /// Straight gap threshold (m) below which connector is `.and` ("et").
    public var connectorAndMaxMeters: Double
    /// Arc length (m) for `.long` modifier.
    public var longCornerArcMeters: Double
    /// Arc length (m) for `.veryLong` modifier.
    public var veryLongCornerArcMeters: Double
    /// Curvature ratio (lastThird / firstThird) to detect tightens / opens.
    public var tightensRatioThreshold: Double
    /// Apex position fraction in [0, 1] above which `.lateApex` is flagged (on grades <= 4).
    public var lateApexFractionThreshold: Double
    /// Maximum gap (m) between opposite-sign corners of similar radius to flag `.chicane`.
    public var chicaneMaxGapMeters: Double

    public init(
        enterCurvatureThreshold: Double = 0.0045,
        exitCurvatureThreshold: Double = 0.0028,
        sameDirectionMergeGapMeters: Double = 12.0,
        minArcLengthMeters: Double = 10.0,
        minTotalAngleDegrees: Double = 12.0,
        suppressGentleKinks: Bool = false,
        kinkMaxAngleDegrees: Double = 16.0,
        laneMarginMeters: Double = 0.6,
        connectorIntoMaxMeters: Double = 18.0,
        connectorAndMaxMeters: Double = 40.0,
        longCornerArcMeters: Double = 75.0,
        veryLongCornerArcMeters: Double = 130.0,
        tightensRatioThreshold: Double = 1.42,
        lateApexFractionThreshold: Double = 0.65,
        chicaneMaxGapMeters: Double = 22.0
    ) {
        self.enterCurvatureThreshold = enterCurvatureThreshold
        self.exitCurvatureThreshold = exitCurvatureThreshold
        self.sameDirectionMergeGapMeters = sameDirectionMergeGapMeters
        self.minArcLengthMeters = minArcLengthMeters
        self.minTotalAngleDegrees = minTotalAngleDegrees
        self.suppressGentleKinks = suppressGentleKinks
        self.kinkMaxAngleDegrees = kinkMaxAngleDegrees
        self.laneMarginMeters = max(0.0, laneMarginMeters)
        self.connectorIntoMaxMeters = connectorIntoMaxMeters
        self.connectorAndMaxMeters = connectorAndMaxMeters
        self.longCornerArcMeters = longCornerArcMeters
        self.veryLongCornerArcMeters = veryLongCornerArcMeters
        self.tightensRatioThreshold = tightensRatioThreshold
        self.lateApexFractionThreshold = lateApexFractionThreshold
        self.chicaneMaxGapMeters = chicaneMaxGapMeters
    }

    public static let `default` = SegmentationConfig()
}

// MARK: - Elevation & Vertical Hazard Thresholds

public struct ElevationThresholds: Codable, Hashable, Sendable {
    /// Downward vertical acceleration threshold |v² z''| (m/s²) for a crest / unloading warning.
    public var crestUnloadingAccelMPS2: Double
    /// Downward vertical acceleration threshold |v² z''| (m/s²) for a jump warning.
    public var jumpUnloadingAccelMPS2: Double
    /// Upward vertical acceleration threshold v² z'' (m/s²) for a compression / dip warning.
    public var dipCompressionAccelMPS2: Double
    /// Slope change (dimensionless) over a 25 m span to flag a steep drop / "plonge".
    public var steepDropSlopeDelta: Double
    /// Minimum downhill slope (negative, e.g. -0.07 = -7%) required to trigger a steep drop.
    public var minDownhillSlopeForDrop: Double
    /// Micro-scale speed bump minimum height (m) above local linear+quadratic baseline.
    public var speedBumpMinHeightMeters: Double
    /// Micro-scale speed bump maximum height (m) (above this is likely a terrain/bridge artifact).
    public var speedBumpMaxHeightMeters: Double
    /// Micro-scale speed bump minimum half-height width (m).
    public var speedBumpMinWidthMeters: Double
    /// Micro-scale speed bump maximum half-height width (m).
    public var speedBumpMaxWidthMeters: Double
    /// Minimum longitudinal spacing (m) between distinct elevation hazards of the same type.
    public var minHazardSeparationMeters: Double

    public init(
        crestUnloadingAccelMPS2: Double = 2.2,
        jumpUnloadingAccelMPS2: Double = 5.5,
        dipCompressionAccelMPS2: Double = 2.5,
        steepDropSlopeDelta: Double = -0.055,
        minDownhillSlopeForDrop: Double = -0.07,
        speedBumpMinHeightMeters: Double = 0.06,
        speedBumpMaxHeightMeters: Double = 0.35,
        speedBumpMinWidthMeters: Double = 2.0,
        speedBumpMaxWidthMeters: Double = 14.0,
        minHazardSeparationMeters: Double = 15.0
    ) {
        self.crestUnloadingAccelMPS2 = crestUnloadingAccelMPS2
        self.jumpUnloadingAccelMPS2 = jumpUnloadingAccelMPS2
        self.dipCompressionAccelMPS2 = dipCompressionAccelMPS2
        self.steepDropSlopeDelta = steepDropSlopeDelta
        self.minDownhillSlopeForDrop = minDownhillSlopeForDrop
        self.speedBumpMinHeightMeters = speedBumpMinHeightMeters
        self.speedBumpMaxHeightMeters = speedBumpMaxHeightMeters
        self.speedBumpMinWidthMeters = speedBumpMinWidthMeters
        self.speedBumpMaxWidthMeters = speedBumpMaxWidthMeters
        self.minHazardSeparationMeters = minHazardSeparationMeters
    }

    public static let `default` = ElevationThresholds()
}

// MARK: - Top-Level Engine Configuration

public struct PaceNoteEngineConfig: Codable, Hashable, Sendable {
    public var smoothingMode: SmoothingMode
    public var resampleStepMeters: Double
    public var verticalCutoffMeters: Double
    public var notationSystem: NotationSystem
    public var radiusThresholds: CornerRadiusThresholds
    public var segmentation: SegmentationConfig
    public var elevationThresholds: ElevationThresholds
    public var elevationQuality: ElevationSourceQuality
    /// BCP-47 language code ("fr" default, "en" supported).
    public var languageCode: String

    public init(
        smoothingMode: SmoothingMode = .highPrecision,
        resampleStepMeters: Double = 2.0,
        verticalCutoffMeters: Double = 34.0,
        notationSystem: NotationSystem = .sixToOne,
        radiusThresholds: CornerRadiusThresholds = .default,
        segmentation: SegmentationConfig = .default,
        elevationThresholds: ElevationThresholds = .default,
        elevationQuality: ElevationSourceQuality = .mediumDEM,
        languageCode: String = "fr"
    ) {
        self.smoothingMode = smoothingMode
        self.resampleStepMeters = resampleStepMeters
        self.verticalCutoffMeters = verticalCutoffMeters
        self.notationSystem = notationSystem
        self.radiusThresholds = radiusThresholds
        self.segmentation = segmentation
        self.elevationThresholds = elevationThresholds
        self.elevationQuality = elevationQuality
        self.languageCode = languageCode
    }

    /// Low-latency preset for Mode 1 (Free Ride).
    public static let freeRide = PaceNoteEngineConfig(
        smoothingMode: .fast,
        resampleStepMeters: 2.5,
        verticalCutoffMeters: 40.0,
        elevationQuality: .coarseDEM
    )

    /// High-precision preset for Mode 2 (Enriched Route).
    public static let enrichedRoute = PaceNoteEngineConfig(
        smoothingMode: .highPrecision,
        resampleStepMeters: 2.0,
        verticalCutoffMeters: 34.0,
        elevationQuality: .highResLidar
    )
}
