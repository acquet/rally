import Foundation

// MARK: - Named Rally Project (Route + Pre-Downloaded Calls + Custom Waypoints + Segments + Recce)

/// A named user workspace ("Projet") bundling:
/// - Optional pre-downloaded & offline-enriched Mode 2 route (`EnrichedRoutePackage`)
/// - Project-scoped custom geo-triggered voice waypoints (`CustomCallWaypoint`)
/// - Timed geodesic segments & recorded runs (Phase 5)
/// - Recce IMU hazards detected over drives on this project (Phase 6)
///
/// Loading a project activates ONLY this project's pre-downloaded pace notes and custom calls
/// (plus any explicitly marked global alerts). Projects can exist WITH a GPX/enriched route
/// OR purely as a named collection of custom map waypoints for open driving.
public struct RallyProject: Codable, Hashable, Sendable, Identifiable {
    public static let currentSchemaVersion: Int = 1

    public var id: UUID
    public var schemaVersion: Int
    public var name: String
    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date

    /// Pre-downloaded / compiled Mode 2 route package (nil for a waypoint-only project).
    public var enrichedRoute: EnrichedRoutePackage?
    /// Custom geo-triggered voice waypoints belonging specifically to this project.
    public var customWaypoints: [CustomCallWaypoint]
    /// Geodesic timed segments defined inside this project.
    public var segments: [Segment]
    /// Completed telemetry runs recorded on this project's segments.
    public var segmentRuns: [SegmentRun]
    /// Recce IMU bumps/rough-road hazards captured during drives on this project.
    public var recceHazards: [Hazard]

    /// Timestamp when Mode 2 multi-source pre-download (OSM/Elevation/Weather/LOS) last completed.
    public var lastPreDownloadedAt: Date?

    public init(
        id: UUID = UUID(),
        schemaVersion: Int = RallyProject.currentSchemaVersion,
        name: String,
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        enrichedRoute: EnrichedRoutePackage? = nil,
        customWaypoints: [CustomCallWaypoint] = [],
        segments: [Segment] = [],
        segmentRuns: [SegmentRun] = [],
        recceHazards: [Hazard] = [],
        lastPreDownloadedAt: Date? = nil
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.name = name
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.enrichedRoute = enrichedRoute
        self.customWaypoints = customWaypoints
        self.segments = segments
        self.segmentRuns = segmentRuns
        self.recceHazards = recceHazards
        self.lastPreDownloadedAt = lastPreDownloadedAt
    }

    /// True when the project has an offline-ready route package or custom calls ready to play without network.
    public var isReadyOffline: Bool {
        enrichedRoute != nil || !customWaypoints.isEmpty
    }

    public var totalCustomCallsCount: Int {
        customWaypoints.reduce(0) { $0 + $1.calls.count }
    }
}
