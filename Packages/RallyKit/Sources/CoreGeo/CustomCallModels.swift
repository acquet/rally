import Foundation

// MARK: - Custom Geo-Triggered Voice Calls (Waypoints)

/// Functional category of a user-authored waypoint call (drives map pin icon & HUD color).
public enum CustomCallCategory: String, Codable, Hashable, Sendable, CaseIterable {
    case paceNote
    case danger
    case brakingPoint
    case reminder
    case landmark
}

/// Priority mapped to CoDriverAudioEngine priority queues (P2 / P1 / P0).
public enum CustomCallPriority: Int, Codable, Hashable, Sendable, Comparable, CaseIterable {
    case normal = 1
    case high = 2
    case critical = 3

    public static func < (lhs: CustomCallPriority, rhs: CustomCallPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Directional gating for a custom waypoint call so two-way mountain roads don't misfire in reverse.
public enum HeadingConstraint: Codable, Hashable, Sendable {
    /// Fires regardless of vehicle approach heading (e.g. speed bump, gravel patch).
    case anyDirection
    /// Fires only when vehicle heading is within `toleranceDegrees` of `headingDegrees` [0, 360).
    case directional(headingDegrees: Double, toleranceDegrees: Double = 55.0)

    /// Returns whether a given compass heading (degrees) satisfies this constraint.
    public func matches(headingDegrees: Double) -> Bool {
        switch self {
        case .anyDirection:
            return true
        case let .directional(target, tolerance):
            var delta = (headingDegrees - target).truncatingRemainder(dividingBy: 360.0)
            if delta > 180.0 { delta -= 360.0 }
            if delta < -180.0 { delta += 360.0 }
            return abs(delta) <= abs(tolerance)
        }
    }
}

/// Strategy controlling when the voice begins reading a custom call ahead of its geographic pin.
public enum WaypointTriggerMode: Codable, Hashable, Sendable {
    /// Speed-adaptive anticipation: triggers at `v * (leadTimeSeconds + speechDuration + audioLatency)`
    /// clamped to `[minDistanceMeters, maxDistanceMeters]` so speech finishes before reaching the pin.
    case dynamicAnticipation(
        leadTimeSeconds: Double = 2.5,
        minDistanceMeters: Double = 25.0,
        maxDistanceMeters: Double = 260.0
    )
    /// Triggers at an exact fixed distance ahead of the waypoint (meters).
    case fixedDistanceAhead(meters: Double)
    /// Triggers immediately when entering a geographic radius around the waypoint (meters).
    case onZoneEntry(radiusMeters: Double = 30.0)
}

/// Visibility scope of a user waypoint.
public enum CustomCallScope: Codable, Hashable, Sendable {
    /// Stored globally in the user's library: active in Free Ride (Mode 1) and any passing Mode 2 route.
    case global
    /// Attached to a specific Mode 2 `EnrichedRoutePackage` (exported inside `.rallypack`).
    case route(routeId: UUID)
}

/// A single written voice call attached to a geographic waypoint.
/// A waypoint may contain one or several ordered calls (e.g. early braking warning + apex reminder).
public struct CustomCallEntry: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Free-form text typed by the user and read aloud by the co-driver voice (TTS / prebaked audio).
    public var spokenText: String
    public var category: CustomCallCategory
    public var priority: CustomCallPriority
    public var triggerMode: WaypointTriggerMode
    /// Optional BCP-47 language override (nil = inherit app/route language, e.g. "fr-FR").
    public var languageCode: String?
    /// Optional pre-synthesized audio asset reference (Mode 2 pre-baked TTS cache).
    public var prebakedAudioRef: String?
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        spokenText: String,
        category: CustomCallCategory = .paceNote,
        priority: CustomCallPriority = .high,
        triggerMode: WaypointTriggerMode = .dynamicAnticipation(),
        languageCode: String? = nil,
        prebakedAudioRef: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.spokenText = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = category
        self.priority = priority
        self.triggerMode = triggerMode
        self.languageCode = languageCode
        self.prebakedAudioRef = prebakedAudioRef
        self.isEnabled = isEnabled
    }

    /// Estimates spoken duration in seconds for French/English rally cadence (~2.6 words/sec + 0.35 s onset).
    public var estimatedSpeechDurationSeconds: Double {
        let words = spokenText.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }).count
        guard words > 0 else { return 0.0 }
        return max(0.7, Double(words) / 2.6 + 0.35)
    }
}

/// A user-placed geographic waypoint on the map containing one or more custom spoken calls.
public struct CustomCallWaypoint: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Optional display title on the map pin (falls back to first call text if nil).
    public var title: String?
    public var coordinate: GeoCoordinate
    public var headingConstraint: HeadingConstraint
    /// Maximum lateral perpendicular offset (m) from the vehicle path to avoid triggering on parallel roads.
    public var corridorHalfWidthMeters: Double
    /// Minimum cooldown between repeated triggers of the same call (seconds).
    public var cooldownSeconds: Double
    public var scope: CustomCallScope
    /// Optional projected curvilinear distance `s` (m) when snapped onto a Mode 2 route centerline.
    public var snappedRouteDistanceS: Double?
    /// Ordered custom calls associated with this geographic waypoint.
    public var calls: [CustomCallEntry]
    public var isEnabled: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String? = nil,
        coordinate: GeoCoordinate,
        headingConstraint: HeadingConstraint = .anyDirection,
        corridorHalfWidthMeters: Double = 25.0,
        cooldownSeconds: Double = 60.0,
        scope: CustomCallScope = .global,
        snappedRouteDistanceS: Double? = nil,
        calls: [CustomCallEntry],
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.coordinate = coordinate
        self.headingConstraint = headingConstraint
        self.corridorHalfWidthMeters = max(5.0, corridorHalfWidthMeters)
        self.cooldownSeconds = max(0.0, cooldownSeconds)
        self.scope = scope
        self.snappedRouteDistanceS = snappedRouteDistanceS
        self.calls = calls
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Convenience initializer for dropping a single custom call directly onto a map coordinate.
    public init(
        id: UUID = UUID(),
        title: String? = nil,
        coordinate: GeoCoordinate,
        spokenText: String,
        category: CustomCallCategory = .paceNote,
        priority: CustomCallPriority = .high,
        headingConstraint: HeadingConstraint = .anyDirection,
        triggerMode: WaypointTriggerMode = .dynamicAnticipation(),
        corridorHalfWidthMeters: Double = 25.0,
        cooldownSeconds: Double = 60.0,
        scope: CustomCallScope = .global,
        snappedRouteDistanceS: Double? = nil,
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.init(
            id: id,
            title: title,
            coordinate: coordinate,
            headingConstraint: headingConstraint,
            corridorHalfWidthMeters: corridorHalfWidthMeters,
            cooldownSeconds: cooldownSeconds,
            scope: scope,
            snappedRouteDistanceS: snappedRouteDistanceS,
            calls: [
                CustomCallEntry(
                    spokenText: spokenText,
                    category: category,
                    priority: priority,
                    triggerMode: triggerMode
                ),
            ],
            isEnabled: isEnabled,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}
