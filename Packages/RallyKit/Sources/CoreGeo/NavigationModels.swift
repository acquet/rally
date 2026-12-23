import Foundation

// MARK: - Turn-by-Turn GPS Navigation Models (Shared across CoreGeo, Enrichment, AudioCoDriver, App)

public enum NavigationManeuverType: String, Codable, Hashable, Sendable {
    case depart
    case straight
    case slightLeft
    case slightRight
    case turnLeft
    case turnRight
    case sharpLeft
    case sharpRight
    case uTurn
    case keepLeft
    case keepRight
    case roundabout
    case arrive
}

/// A single turn-by-turn GPS guidance instruction aligned along a route's curvilinear distance `s`.
public struct NavigationStep: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Curvilinear distance along route where this maneuver occurs (m).
    public var distanceS: Double
    public var maneuver: NavigationManeuverType
    /// Natural French (or localized) voice instruction (e.g. "Tournez à droite sur D70").
    public var instructionText: String
    public var streetName: String?
    public var exitNumber: Int?
    public var lengthMeters: Double
    public var durationSeconds: Double
    public var coordinate: GeoCoordinate

    public init(
        id: UUID = UUID(),
        distanceS: Double,
        maneuver: NavigationManeuverType,
        instructionText: String,
        streetName: String? = nil,
        exitNumber: Int? = nil,
        lengthMeters: Double = 0.0,
        durationSeconds: Double = 0.0,
        coordinate: GeoCoordinate
    ) {
        self.id = id
        self.distanceS = distanceS
        self.maneuver = maneuver
        self.instructionText = instructionText
        self.streetName = streetName
        self.exitNumber = exitNumber
        self.lengthMeters = lengthMeters
        self.durationSeconds = durationSeconds
        self.coordinate = coordinate
    }
}

/// User-defined start, intermediate detour, or destination stop for A -> B route planning.
public struct RoutePlanStop: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var label: String
    public var coordinate: GeoCoordinate

    public init(id: UUID = UUID(), label: String, coordinate: GeoCoordinate) {
        self.id = id
        self.label = label
        self.coordinate = coordinate
    }
}

/// Routing preferences including the scenic "Petites Routes" option with reasonable detour guard.
public struct RoutePlanOptions: Codable, Hashable, Sendable {
    /// When true, strongly favors paved small / winding backroads (departmental / scenic roads)
    /// while capping the detour reasonably vs the fastest direct route.
    public var preferSmallRoads: Bool
    /// Maximum acceptable duration ratio vs the fastest route when `preferSmallRoads` is active (default 1.30 = +30%).
    public var maxReasonableDetourRatio: Double
    public var avoidMotorways: Bool
    public var avoidTolls: Bool
    public var languageCode: String

    public init(
        preferSmallRoads: Bool = false,
        maxReasonableDetourRatio: Double = 1.30,
        avoidMotorways: Bool = false,
        avoidTolls: Bool = false,
        languageCode: String = "fr-FR"
    ) {
        self.preferSmallRoads = preferSmallRoads
        self.maxReasonableDetourRatio = max(1.05, min(2.0, maxReasonableDetourRatio))
        self.avoidMotorways = avoidMotorways
        self.avoidTolls = avoidTolls
        self.languageCode = languageCode
    }

    public static let standard = RoutePlanOptions(preferSmallRoads: false)
    public static let petitesRoutes = RoutePlanOptions(
        preferSmallRoads: true,
        maxReasonableDetourRatio: 1.30,
        avoidMotorways: true,
        avoidTolls: true
    )
}
