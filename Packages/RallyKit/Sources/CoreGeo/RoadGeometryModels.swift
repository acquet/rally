import Foundation

// MARK: - Surface & Provenance Models

public enum SurfaceType: String, Codable, Hashable, Sendable, CaseIterable {
    case asphalt
    case concrete
    case cobblestone
    case gravel
    case dirt
    case sand
    case snow
    case ice
    case unknown

    /// Relative tire-road grip multiplier compared to clean dry asphalt (1.0).
    public var gripMultiplier: Double {
        switch self {
        case .asphalt: return 1.00
        case .concrete: return 0.95
        case .cobblestone: return 0.72
        case .gravel: return 0.62
        case .dirt: return 0.58
        case .sand: return 0.45
        case .snow: return 0.35
        case .ice: return 0.18
        case .unknown: return 0.92
        }
    }
}

public enum DataSourceKind: String, Codable, Hashable, Sendable {
    case osm
    case ignLidarHD
    case ignRgeAlti
    case copernicusDEM
    case srtm
    case gpxInput
    case panoramax
    case mapillary
    case openMeteo
    case solarModel
    case recceIMU
    case userManual
    case telemetryHistory
}

public struct Provenance: Codable, Hashable, Sendable {
    public var source: DataSourceKind
    public var capturedAt: Date?
    public var resolutionMeters: Double?
    /// Confidence score in [0, 1].
    public var confidence: Double
    public var attribution: String?

    public init(
        source: DataSourceKind,
        capturedAt: Date? = nil,
        resolutionMeters: Double? = nil,
        confidence: Double,
        attribution: String? = nil
    ) {
        self.source = source
        self.capturedAt = capturedAt
        self.resolutionMeters = resolutionMeters
        self.confidence = min(1.0, max(0.0, confidence))
        self.attribution = attribution
    }
}

public enum SourceCompletenessState: String, Codable, Hashable, Sendable {
    case ok
    case partial
    case fallback
    case unavailable
}

public struct SourceStatus: Codable, Hashable, Sendable {
    public var layer: String
    public var primarySource: DataSourceKind
    public var activeSource: DataSourceKind?
    public var state: SourceCompletenessState
    /// Ratio of route length covered by this source in [0, 1].
    public var coverageRatio: Double
    public var detail: String?
    public var updatedAt: Date

    public init(
        layer: String,
        primarySource: DataSourceKind,
        activeSource: DataSourceKind? = nil,
        state: SourceCompletenessState,
        coverageRatio: Double,
        detail: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.layer = layer
        self.primarySource = primarySource
        self.activeSource = activeSource
        self.state = state
        self.coverageRatio = min(1.0, max(0.0, coverageRatio))
        self.detail = detail
        self.updatedAt = updatedAt
    }
}

/// Resolution tier of the elevation dataset driving multi-scale crest/bump detection.
public enum ElevationSourceQuality: String, Codable, Hashable, Sendable {
    /// High-density LiDAR HD / RGE ALTI (~0.5–1.5 m): enables both macro crest/dip & micro bump detection.
    case highResLidar
    /// Medium DEM (~2–10 m): reliable macro crests/dips/slopes, no micro speed-bump detection.
    case mediumDEM
    /// Coarse DEM (SRTM / Copernicus 30 m): macro grades and major crests only.
    case coarseDEM
    /// Synthetic / ground-truth test profile: enables full multi-scale detection.
    case synthetic
    /// No elevation data available.
    case none

    /// Whether micro-scale vertical anomaly detection (speed bumps / sharp humps) is safe to enable.
    public var supportsMicroBumpDetection: Bool {
        self == .highResLidar || self == .synthetic
    }
}

// MARK: - Road Geometry Sample

public struct RoadSample: Codable, Hashable, Sendable {
    /// Curvilinear distance along the route in meters.
    public var s: Double
    public var latitude: Double
    public var longitude: Double
    /// Local ENU East coordinate (m) relative to route origin.
    public var east: Double
    /// Local ENU North coordinate (m) relative to route origin.
    public var north: Double
    /// Smoothed elevation (m).
    public var elevation: Double
    /// Unsmoothed resampled elevation (m), preserved for high-res micro-anomaly detection.
    public var rawElevation: Double
    /// Longitudinal slope dz/ds (dimensionless; 0.10 = +10% uphill, -0.10 = -10% downhill).
    public var slope: Double
    /// Vertical curvature d²z/ds² (m⁻¹; negative = convex crest, positive = concave dip).
    public var verticalCurvature: Double
    /// Transversal cross-slope / camber in radians (positive = slopes down toward left side of road;
    /// favorable banking sign is resolved relative to turn direction). Nil when unavailable.
    public var crossSlope: Double?
    /// Signed horizontal curvature kappa(s) in m⁻¹ (+ = Left turn / CCW, - = Right turn / CW).
    public var curvature: Double
    /// Rate of change of curvature d(kappa)/ds in m⁻².
    public var curvatureRate: Double
    /// Compass heading in degrees [0, 360), 0° = North, 90° = East.
    public var headingDegrees: Double
    public var surface: SurfaceType
    public var widthMeters: Double?
    public var sightDistanceMeters: Double?
    /// Estimated shade factor in [0, 1] (0 = full sun, 1 = deep shade/forest).
    public var shadeFactor: Double?

    public init(
        s: Double,
        latitude: Double,
        longitude: Double,
        east: Double,
        north: Double,
        elevation: Double,
        rawElevation: Double? = nil,
        slope: Double = 0.0,
        verticalCurvature: Double = 0.0,
        crossSlope: Double? = nil,
        curvature: Double = 0.0,
        curvatureRate: Double = 0.0,
        headingDegrees: Double = 0.0,
        surface: SurfaceType = .asphalt,
        widthMeters: Double? = nil,
        sightDistanceMeters: Double? = nil,
        shadeFactor: Double? = nil
    ) {
        self.s = s
        self.latitude = latitude
        self.longitude = longitude
        self.east = east
        self.north = north
        self.elevation = elevation
        self.rawElevation = rawElevation ?? elevation
        self.slope = slope
        self.verticalCurvature = verticalCurvature
        self.crossSlope = crossSlope
        self.curvature = curvature
        self.curvatureRate = curvatureRate
        self.headingDegrees = headingDegrees
        self.surface = surface
        self.widthMeters = widthMeters
        self.sightDistanceMeters = sightDistanceMeters
        self.shadeFactor = shadeFactor
    }
}

// MARK: - Pace Notes & Hazards

public enum TurnDirection: String, Codable, Hashable, Sendable {
    case left
    case right
}

/// Canonical severity scale ordered from tightest (0 = hairpin) to fastest (6 = flat-out sweeper).
public enum CornerSeverity: Int, Codable, Hashable, Sendable, Comparable, CaseIterable {
    case hairpin = 0
    case grade1 = 1
    case grade2 = 2
    case grade3 = 3
    case grade4 = 4
    case grade5 = 5
    case grade6 = 6

    public static func < (lhs: CornerSeverity, rhs: CornerSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum CornerModifier: Codable, Hashable, Sendable {
    case tightens(to: CornerSeverity?)
    case opens(to: CornerSeverity?)
    case long
    case veryLong
    case doubleApex
    case lateApex
    case chicane
    case kink
    case overCrest
    case intoDip
    case plunge
    case dontCut
    case offCamber
    case banked
}

public enum CornerConnector: Codable, Hashable, Sendable {
    /// Immediate transition (< ~18 m): "sur"
    case into
    /// Short link (~18–40 m): "et"
    case and
    /// Explicit straight distance rounded to 10 m: "50", "80", "120"...
    case distance(meters: Int)
}

public enum BrakingLevel: String, Codable, Hashable, Sendable, Comparable {
    case none
    case lift
    case brake
    case hardBrake

    private var rank: Int {
        switch self {
        case .none: return 0
        case .lift: return 1
        case .brake: return 2
        case .hardBrake: return 3
        }
    }

    public static func < (lhs: BrakingLevel, rhs: BrakingLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public enum BlindFlag: String, Codable, Hashable, Sendable {
    case blindEntry
    case blindApex
    case blindExit
    case blindCrest
}

public enum HazardType: String, Codable, Hashable, Sendable {
    case bump
    case pothole
    case crest
    case jump
    case dip
    case speedBump
    case roughRoad
    case bridge
    case narrow
    case gravel
    case wetRisk
    case iceRisk
    case sunGlare
    case blindHazard
    case exposedExit
    case dontCut
    case levelCrossing
    case steepDrop
}

public enum HazardSeverity: Int, Codable, Hashable, Sendable, Comparable {
    case low = 1
    case medium = 2
    case high = 3
    case critical = 4

    public static func < (lhs: HazardSeverity, rhs: HazardSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct Hazard: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var type: HazardType
    public var severity: HazardSeverity
    public var s: Double
    public var length: Double?
    public var latitude: Double
    public var longitude: Double
    public var sources: [Provenance]
    public var confidence: Double
    public var verified: Bool
    public var userNote: String?

    public init(
        id: UUID = UUID(),
        type: HazardType,
        severity: HazardSeverity,
        s: Double,
        length: Double? = nil,
        latitude: Double,
        longitude: Double,
        sources: [Provenance] = [],
        confidence: Double = 0.8,
        verified: Bool = false,
        userNote: String? = nil
    ) {
        self.id = id
        self.type = type
        self.severity = severity
        self.s = s
        self.length = length
        self.latitude = latitude
        self.longitude = longitude
        self.sources = sources
        self.confidence = min(1.0, max(0.0, confidence))
        self.verified = verified
        self.userNote = userNote
    }
}

public struct PaceNote: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var distanceStart: Double
    public var distanceApex: Double
    public var distanceEnd: Double
    public var direction: TurnDirection
    public var severity: CornerSeverity
    /// Formatted notation value according to active `NotationSystem` (e.g. "4", "Épingle", "3e", "75 km/h").
    public var notationValue: String
    public var modifiers: [CornerModifier]
    public var distanceToNext: Double?
    public var connector: CornerConnector?
    /// Minimum instantaneous radius of curvature inside the corner (m).
    public var minRadius: Double
    /// Effective corner radius (90th-percentile peak curvature with optional lane-margin adjustment, m).
    public var effectiveRadius: Double
    /// Integrated deflection angle across the corner in degrees.
    public var totalAngleDegrees: Double
    /// Curvilinear length of the corner in meters.
    public var arcLength: Double
    /// Target apex speed from the forward-backward vehicle physics solver (m/s).
    public var targetSpeedMPS: Double
    /// Expected approach speed before braking zone (m/s).
    public var entrySpeedMPS: Double
    public var brakingLevel: BrakingLevel
    public var brakingDistanceMeters: Double
    public var blindFlags: [BlindFlag]
    public var hazards: [Hazard]
    public var spokenText: String
    public var prebakedAudioRef: String?
    public var provenance: [Provenance]
    public var isManuallyEdited: Bool

    public init(
        id: UUID = UUID(),
        distanceStart: Double,
        distanceApex: Double,
        distanceEnd: Double,
        direction: TurnDirection,
        severity: CornerSeverity,
        notationValue: String,
        modifiers: [CornerModifier] = [],
        distanceToNext: Double? = nil,
        connector: CornerConnector? = nil,
        minRadius: Double,
        effectiveRadius: Double,
        totalAngleDegrees: Double,
        arcLength: Double,
        targetSpeedMPS: Double,
        entrySpeedMPS: Double,
        brakingLevel: BrakingLevel = .none,
        brakingDistanceMeters: Double = 0.0,
        blindFlags: [BlindFlag] = [],
        hazards: [Hazard] = [],
        spokenText: String = "",
        prebakedAudioRef: String? = nil,
        provenance: [Provenance] = [],
        isManuallyEdited: Bool = false
    ) {
        self.id = id
        self.distanceStart = distanceStart
        self.distanceApex = distanceApex
        self.distanceEnd = distanceEnd
        self.direction = direction
        self.severity = severity
        self.notationValue = notationValue
        self.modifiers = modifiers
        self.distanceToNext = distanceToNext
        self.connector = connector
        self.minRadius = minRadius
        self.effectiveRadius = effectiveRadius
        self.totalAngleDegrees = totalAngleDegrees
        self.arcLength = arcLength
        self.targetSpeedMPS = targetSpeedMPS
        self.entrySpeedMPS = entrySpeedMPS
        self.brakingLevel = brakingLevel
        self.brakingDistanceMeters = brakingDistanceMeters
        self.blindFlags = blindFlags
        self.hazards = hazards
        self.spokenText = spokenText
        self.prebakedAudioRef = prebakedAudioRef
        self.provenance = provenance
        self.isManuallyEdited = isManuallyEdited
    }
}

// MARK: - Speed Profile & Vehicle / Grip Models

public struct SpeedProfilePoint: Codable, Hashable, Sendable {
    public var s: Double
    /// Steady-state lateral/crest speed limit at this point (m/s).
    public var vLatLimitMPS: Double
    /// Dynamically feasible target speed after forward-backward integration (m/s).
    public var vTargetMPS: Double
    /// Recommended longitudinal acceleration at this point (m/s², negative = braking).
    public var axRecommendedMPS2: Double
    /// Expected lateral acceleration vTarget² * |kappa| (m/s²).
    public var ayExpectedMPS2: Double
    /// Optional suggested gear (1..6+) when vehicle gear ratios are configured.
    public var suggestedGear: Int?

    public init(
        s: Double,
        vLatLimitMPS: Double,
        vTargetMPS: Double,
        axRecommendedMPS2: Double,
        ayExpectedMPS2: Double,
        suggestedGear: Int? = nil
    ) {
        self.s = s
        self.vLatLimitMPS = vLatLimitMPS
        self.vTargetMPS = vTargetMPS
        self.axRecommendedMPS2 = axRecommendedMPS2
        self.ayExpectedMPS2 = ayExpectedMPS2
        self.suggestedGear = suggestedGear
    }
}

public struct VehicleProfile: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    /// Curb + driver mass in kg.
    public var massKg: Double
    /// Effective wheel power in Watts (e.g. 140_000 W ≈ 190 ch at wheels).
    public var wheelPowerWatts: Double
    /// Maximum tire/chassis braking deceleration on high-grip dry tarmac (m/s²).
    public var maxBrakeDecelMPS2: Double
    /// Maximum low-speed traction-limited acceleration (m/s²).
    public var maxDriveAccelMPS2: Double
    /// Top operational speed cap for profile solver (m/s).
    public var maxSpeedMPS: Double
    /// Aerodynamic drag factor 0.5 * rho * Cd * A / mass (m⁻¹).
    public var aeroDragFactor: Double
    /// Optional driver lateral comfort ceiling (in g) learned from telemetry or set manually.
    public var lateralComfortG: Double?
    /// Upper speed thresholds (m/s) for gears 1, 2, 3, 4, 5, 6 (used for optional gear callouts).
    public var gearSpeedUpperBoundsMPS: [Double]

    public init(
        id: UUID = UUID(),
        name: String,
        massKg: Double,
        wheelPowerWatts: Double,
        maxBrakeDecelMPS2: Double,
        maxDriveAccelMPS2: Double,
        maxSpeedMPS: Double,
        aeroDragFactor: Double = 0.00035,
        lateralComfortG: Double? = nil,
        gearSpeedUpperBoundsMPS: [Double] = [14.0, 24.0, 35.0, 47.0, 60.0, 75.0]
    ) {
        self.id = id
        self.name = name
        self.massKg = max(400.0, massKg)
        self.wheelPowerWatts = max(20_000.0, wheelPowerWatts)
        self.maxBrakeDecelMPS2 = max(2.0, maxBrakeDecelMPS2)
        self.maxDriveAccelMPS2 = max(1.0, maxDriveAccelMPS2)
        self.maxSpeedMPS = max(10.0, maxSpeedMPS)
        self.aeroDragFactor = max(0.0, aeroDragFactor)
        self.lateralComfortG = lateralComfortG
        self.gearSpeedUpperBoundsMPS = gearSpeedUpperBoundsMPS
    }

    /// Balanced sporty road car preset (e.g. Alpine A110 / GR Yaris / Mégane RS on road tires).
    public static let sportRoadCar = VehicleProfile(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111101") ?? UUID(),
        name: "Sportive Route",
        massKg: 1320.0,
        wheelPowerWatts: 165_000.0,
        maxBrakeDecelMPS2: 8.8,
        maxDriveAccelMPS2: 5.0,
        maxSpeedMPS: 38.9, // 140 km/h cap
        aeroDragFactor: 0.00034,
        lateralComfortG: 0.85,
        gearSpeedUpperBoundsMPS: [15.0, 25.0, 36.0, 48.0, 60.0, 72.0]
    )

    /// Touring / daily driver preset (conservative open-road pace).
    public static let touring = VehicleProfile(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111102") ?? UUID(),
        name: "Tourisme / GT",
        massKg: 1480.0,
        wheelPowerWatts: 105_000.0,
        maxBrakeDecelMPS2: 7.2,
        maxDriveAccelMPS2: 3.4,
        maxSpeedMPS: 30.6, // 110 km/h cap
        aeroDragFactor: 0.00036,
        lateralComfortG: 0.65,
        gearSpeedUpperBoundsMPS: [13.0, 22.0, 32.0, 44.0, 56.0, 68.0]
    )

    /// Closed-stage tarmac rally preset (semi-slicks / full attack).
    public static let rallyTarmac = VehicleProfile(
        id: UUID(uuidString: "11111111-1111-1111-1111-111111111103") ?? UUID(),
        name: "Rallye Asphalte (Session)",
        massKg: 1200.0,
        wheelPowerWatts: 210_000.0,
        maxBrakeDecelMPS2: 11.2,
        maxDriveAccelMPS2: 6.8,
        maxSpeedMPS: 50.0, // 180 km/h cap
        aeroDragFactor: 0.00038,
        lateralComfortG: nil,
        gearSpeedUpperBoundsMPS: [14.0, 23.0, 32.0, 41.0, 51.0, 62.0]
    )
}

public struct GripProfile: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    /// Peak lateral friction coefficient mu_y on dry reference surface.
    public var baseMuLateral: Double
    /// Peak longitudinal friction coefficient mu_x on dry reference surface.
    public var baseMuLongitudinal: Double
    /// Safety margin multiplier applied to available grip (e.g. 0.85 open road, 0.98 closed stage).
    public var safetyMarginFactor: Double
    /// Minimum vertical normal load in g enforced over crests (e.g. 0.35 g on road, 0.15 g rally).
    public var minNormalLoadG: Double

    public init(
        id: UUID = UUID(),
        name: String,
        baseMuLateral: Double,
        baseMuLongitudinal: Double,
        safetyMarginFactor: Double = 0.88,
        minNormalLoadG: Double = 0.35
    ) {
        self.id = id
        self.name = name
        self.baseMuLateral = max(0.15, baseMuLateral)
        self.baseMuLongitudinal = max(0.15, baseMuLongitudinal)
        self.safetyMarginFactor = min(1.0, max(0.3, safetyMarginFactor))
        self.minNormalLoadG = min(0.85, max(0.05, minNormalLoadG))
    }

    public static let dryAsphalt = GripProfile(
        id: UUID(uuidString: "22222222-2222-2222-2222-222222222201") ?? UUID(),
        name: "Asphalte Sec",
        baseMuLateral: 0.96,
        baseMuLongitudinal: 1.00,
        safetyMarginFactor: 0.88,
        minNormalLoadG: 0.35
    )

    public static let dampAsphalt = GripProfile(
        id: UUID(uuidString: "22222222-2222-2222-2222-222222222202") ?? UUID(),
        name: "Asphalte Humide",
        baseMuLateral: 0.72,
        baseMuLongitudinal: 0.76,
        safetyMarginFactor: 0.84,
        minNormalLoadG: 0.45
    )

    public static let wetColdAsphalt = GripProfile(
        id: UUID(uuidString: "22222222-2222-2222-2222-222222222203") ?? UUID(),
        name: "Pluie / Froid",
        baseMuLateral: 0.56,
        baseMuLongitudinal: 0.60,
        safetyMarginFactor: 0.80,
        minNormalLoadG: 0.50
    )

    public static let gravel = GripProfile(
        id: UUID(uuidString: "22222222-2222-2222-2222-222222222204") ?? UUID(),
        name: "Terre / Gravier",
        baseMuLateral: 0.62,
        baseMuLongitudinal: 0.65,
        safetyMarginFactor: 0.85,
        minNormalLoadG: 0.30
    )
}

// MARK: - Versioned Enriched Route Package

public struct EnrichedRoutePackage: Codable, Hashable, Sendable, Identifiable {
    public static let currentSchemaVersion: Int = 1

    public var id: UUID
    public var schemaVersion: Int
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    public var origin: GeoCoordinate
    public var totalLengthMeters: Double
    public var vehicleProfileId: UUID
    public var gripProfileId: UUID
    public var samples: [RoadSample]
    public var paceNotes: [PaceNote]
    public var hazards: [Hazard]
    public var customWaypoints: [CustomCallWaypoint]
    public var navigationSteps: [NavigationStep]
    public var speedProfile: [SpeedProfilePoint]
    public var sourceStatuses: [SourceStatus]
    public var mapRegionRef: String?
    public var audioPackRef: String?
    /// SHA-256 hex digest computed over canonical geometric/note payload for integrity verification.
    public var checksum: String

    public init(
        id: UUID = UUID(),
        schemaVersion: Int = EnrichedRoutePackage.currentSchemaVersion,
        name: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        origin: GeoCoordinate,
        totalLengthMeters: Double,
        vehicleProfileId: UUID,
        gripProfileId: UUID,
        samples: [RoadSample],
        paceNotes: [PaceNote],
        hazards: [Hazard],
        customWaypoints: [CustomCallWaypoint] = [],
        navigationSteps: [NavigationStep] = [],
        speedProfile: [SpeedProfilePoint],
        sourceStatuses: [SourceStatus],
        mapRegionRef: String? = nil,
        audioPackRef: String? = nil,
        checksum: String = ""
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.name = name
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.origin = origin
        self.totalLengthMeters = totalLengthMeters
        self.vehicleProfileId = vehicleProfileId
        self.gripProfileId = gripProfileId
        self.samples = samples
        self.paceNotes = paceNotes
        self.hazards = hazards
        self.customWaypoints = customWaypoints
        self.navigationSteps = navigationSteps
        self.speedProfile = speedProfile
        self.sourceStatuses = sourceStatuses
        self.mapRegionRef = mapRegionRef
        self.audioPackRef = audioPackRef
        self.checksum = checksum
    }

    /// Computes a deterministic SHA-256 checksum over the package's core content.
    public func computeChecksum() -> String {
        var canonical = "v\(schemaVersion)|\(name)|\(Int(totalLengthMeters.rounded()))|\(samples.count)|\(paceNotes.count)|\(hazards.count)|\(customWaypoints.count)"
        for note in paceNotes {
            canonical += "|\(Int(note.distanceStart.rounded())):\(note.direction.rawValue):\(note.severity.rawValue):\(note.spokenText)"
        }
        for hz in hazards {
            canonical += "|\(hz.type.rawValue):\(Int(hz.s.rounded())):\(hz.severity.rawValue)"
        }
        for wp in customWaypoints {
            let texts = wp.calls.map(\.spokenText).joined(separator: ";")
            canonical += "|wp:\(Int((wp.coordinate.latitude * 1e5).rounded())):\(Int((wp.coordinate.longitude * 1e5).rounded())):\(texts)"
        }
        return PureSHA256.hexDigest(of: Data(canonical.utf8))
    }
}

// MARK: - Telemetry & Segment Models (Shared Schema for Phase 5)

public enum GateDirectionMode: String, Codable, Hashable, Sendable {
    case oneWay
    case bidirectional
}

public struct SegmentGate: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var label: String
    public var p1: GeoCoordinate
    public var p2: GeoCoordinate
    /// Expected travel heading in degrees [0, 360) perpendicular to gate line.
    public var expectedHeadingDegrees: Double
    /// Half-cone angular tolerance in degrees (typically 45–60°).
    public var headingToleranceDegrees: Double
    public var directionMode: GateDirectionMode

    public init(
        id: UUID = UUID(),
        label: String,
        p1: GeoCoordinate,
        p2: GeoCoordinate,
        expectedHeadingDegrees: Double,
        headingToleranceDegrees: Double = 55.0,
        directionMode: GateDirectionMode = .oneWay
    ) {
        self.id = id
        self.label = label
        self.p1 = p1
        self.p2 = p2
        self.expectedHeadingDegrees = expectedHeadingDegrees
        self.headingToleranceDegrees = headingToleranceDegrees
        self.directionMode = directionMode
    }
}

public struct Segment: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var schemaVersion: Int
    public var name: String
    public var startGate: SegmentGate
    public var splitGates: [SegmentGate]
    public var finishGate: SegmentGate
    public var nominalLengthMeters: Double
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        schemaVersion: Int = EnrichedRoutePackage.currentSchemaVersion,
        name: String,
        startGate: SegmentGate,
        splitGates: [SegmentGate] = [],
        finishGate: SegmentGate,
        nominalLengthMeters: Double,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.name = name
        self.startGate = startGate
        self.splitGates = splitGates
        self.finishGate = finishGate
        self.nominalLengthMeters = nominalLengthMeters
        self.createdAt = createdAt
    }
}

public struct RunTelemetrySample: Codable, Hashable, Sendable {
    public var timestampOffsetSeconds: Double
    public var s: Double
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double?
    public var speedMPS: Double
    public var aLongMPS2: Double
    public var aLatMPS2: Double
    public var aVertMPS2: Double

    public init(
        timestampOffsetSeconds: Double,
        s: Double,
        latitude: Double,
        longitude: Double,
        altitude: Double? = nil,
        speedMPS: Double,
        aLongMPS2: Double = 0.0,
        aLatMPS2: Double = 0.0,
        aVertMPS2: Double = 0.0
    ) {
        self.timestampOffsetSeconds = timestampOffsetSeconds
        self.s = s
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.speedMPS = speedMPS
        self.aLongMPS2 = aLongMPS2
        self.aLatMPS2 = aLatMPS2
        self.aVertMPS2 = aVertMPS2
    }
}

public struct SegmentRun: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var segmentId: UUID
    public var startedAt: Date
    public var vehicleProfileId: UUID
    public var gripProfileId: UUID
    public var totalTimeSeconds: Double
    public var splitTimesSeconds: [Double]
    public var distanceMeters: Double
    public var averageSpeedMPS: Double
    public var maxSpeedMPS: Double
    public var peakLateralG: Double
    public var peakBrakingG: Double
    public var peakAccelG: Double
    public var samples: [RunTelemetrySample]

    public init(
        id: UUID = UUID(),
        segmentId: UUID,
        startedAt: Date = Date(),
        vehicleProfileId: UUID,
        gripProfileId: UUID,
        totalTimeSeconds: Double,
        splitTimesSeconds: [Double],
        distanceMeters: Double,
        averageSpeedMPS: Double,
        maxSpeedMPS: Double,
        peakLateralG: Double,
        peakBrakingG: Double,
        peakAccelG: Double,
        samples: [RunTelemetrySample]
    ) {
        self.id = id
        self.segmentId = segmentId
        self.startedAt = startedAt
        self.vehicleProfileId = vehicleProfileId
        self.gripProfileId = gripProfileId
        self.totalTimeSeconds = totalTimeSeconds
        self.splitTimesSeconds = splitTimesSeconds
        self.distanceMeters = distanceMeters
        self.averageSpeedMPS = averageSpeedMPS
        self.maxSpeedMPS = maxSpeedMPS
        self.peakLateralG = peakLateralG
        self.peakBrakingG = peakBrakingG
        self.peakAccelG = peakAccelG
        self.samples = samples
    }
}

// MARK: - Portable Pure-Swift SHA-256 (Zero Platform Dependencies)

public enum PureSHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public static func hexDigest(of data: Data) -> String {
        var bytes = [UInt8](data)
        let bitLen = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while (bytes.count % 64) != 56 {
            bytes.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLen >> shift) & 0xff))
        }

        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]

        @inline(__always)
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let b = chunkStart + i * 4
                w[i] = (UInt32(bytes[b]) << 24)
                    | (UInt32(bytes[b + 1]) << 16)
                    | (UInt32(bytes[b + 2]) << 8)
                    | UInt32(bytes[b + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]

            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                hh = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }

            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
            h[5] = h[5] &+ f
            h[6] = h[6] &+ g
            h[7] = h[7] &+ hh
        }

        let hexChars = Array("0123456789abcdef")
        var result = ""
        result.reserveCapacity(64)
        for word in h {
            for shift in stride(from: 28, through: 0, by: -4) {
                result.append(hexChars[Int((word >> shift) & 0xf)])
            }
        }
        return result
    }
}
