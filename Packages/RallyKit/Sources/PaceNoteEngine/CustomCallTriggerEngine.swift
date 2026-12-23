import CoreGeo
import Foundation

// MARK: - Vehicle Kinematic Snapshot & Trigger Event

/// Minimal kinematic input required to evaluate geo-triggered custom waypoint calls
/// in both Mode 1 (Free Ride, 2D geodetic corridor) and Mode 2 (Enriched Route, exact curvilinear `s`).
public struct VehiclePoseSnapshot: Hashable, Sendable {
    public var coordinate: GeoCoordinate
    /// Vehicle compass heading in degrees [0, 360), 0° = North, 90° = East.
    public var headingDegrees: Double
    /// Vehicle speed in m/s.
    public var speedMPS: Double
    /// Optional matched curvilinear distance along the active Mode 2 route (m).
    public var matchedRouteDistanceS: Double?
    public var timestamp: Date

    public init(
        coordinate: GeoCoordinate,
        headingDegrees: Double,
        speedMPS: Double,
        matchedRouteDistanceS: Double? = nil,
        timestamp: Date = Date()
    ) {
        self.coordinate = coordinate
        self.headingDegrees = headingDegrees
        self.speedMPS = max(0.0, speedMPS)
        self.matchedRouteDistanceS = matchedRouteDistanceS
        self.timestamp = timestamp
    }
}

/// Output event emitted when a custom waypoint call should be spoken by the audio co-driver.
public struct TriggeredCustomCall: Hashable, Sendable {
    public var waypointId: UUID
    public var call: CustomCallEntry
    /// Distance remaining from vehicle to waypoint at trigger instant (meters).
    public var distanceAheadMeters: Double
    /// Estimated time until reaching waypoint (seconds, nil when vehicle is stationary).
    public var timeToReachSeconds: Double?
    public var triggeredAt: Date

    public init(
        waypointId: UUID,
        call: CustomCallEntry,
        distanceAheadMeters: Double,
        timeToReachSeconds: Double?,
        triggeredAt: Date
    ) {
        self.waypointId = waypointId
        self.call = call
        self.distanceAheadMeters = distanceAheadMeters
        self.timeToReachSeconds = timeToReachSeconds
        self.triggeredAt = triggeredAt
    }
}

// MARK: - Route Snapping Helper

public struct WaypointRouteProjection: Hashable, Sendable {
    public var snappedDistanceS: Double
    public var routeHeadingDegrees: Double
    public var lateralOffsetMeters: Double
    public var snappedCoordinate: GeoCoordinate

    public init(
        snappedDistanceS: Double,
        routeHeadingDegrees: Double,
        lateralOffsetMeters: Double,
        snappedCoordinate: GeoCoordinate
    ) {
        self.snappedDistanceS = snappedDistanceS
        self.routeHeadingDegrees = routeHeadingDegrees
        self.lateralOffsetMeters = lateralOffsetMeters
        self.snappedCoordinate = snappedCoordinate
    }
}

// MARK: - Custom Call Trigger Engine

/// Evaluates user-authored `CustomCallWaypoint` pins against the live vehicle pose,
/// handling speed-adaptive anticipation, Bluetooth audio latency compensation, directional gating,
/// parallel-road corridor rejection, switchback-safe curvilinear route matching, and cooldown anti-spam.
public struct CustomCallTriggerEngine: Sendable {
    /// Compensated Bluetooth / audio-output latency in seconds (default 0.25 s).
    public var audioOutputLatencySeconds: Double
    /// Cooldown memory mapping `CustomCallEntry.id` -> last trigger timestamp.
    private var lastTriggerByCallId: [UUID: Date] = [:]

    public init(audioOutputLatencySeconds: Double = 0.25) {
        self.audioOutputLatencySeconds = max(0.0, audioOutputLatencySeconds)
    }

    /// Resets cooldown history (e.g. when starting a new run or dry-run simulation).
    public mutating func resetCooldowns() {
        lastTriggerByCallId.removeAll()
    }

    /// Projects a map tap coordinate onto the closest point of an enriched route's `RoadSample` polyline.
    /// Useful in the map editor when dropping a pin onto a Mode 2 route to auto-populate `snappedRouteDistanceS`
    /// and infer the default approach heading.
    public static func snapToRoute(
        coordinate: GeoCoordinate,
        origin: GeoCoordinate,
        samples: [RoadSample]
    ) -> WaypointRouteProjection? {
        guard !samples.isEmpty else { return nil }
        let projection = LocalENUProjection(origin: origin)
        let target = projection.toENU(coordinate)

        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (idx, sample) in samples.enumerated() {
            let d = hypot(target.east - sample.east, target.north - sample.north)
            if d < bestDist {
                bestDist = d
                bestIdx = idx
            }
        }
        let s = samples[bestIdx]
        return WaypointRouteProjection(
            snappedDistanceS: s.s,
            routeHeadingDegrees: s.headingDegrees,
            lateralOffsetMeters: bestDist,
            snappedCoordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude, altitude: s.elevation)
        )
    }

    /// Computes the exact trigger distance ahead of a waypoint (meters) for a given call & speed.
    public func triggerDistanceMeters(for call: CustomCallEntry, speedMPS: Double) -> Double {
        switch call.triggerMode {
        case let .dynamicAnticipation(leadTime, minDist, maxDist):
            let totalLeadTime = leadTime + call.estimatedSpeechDurationSeconds + audioOutputLatencySeconds
            let dynamicDist = speedMPS * totalLeadTime
            return min(maxDist, max(minDist, dynamicDist))
        case let .fixedDistanceAhead(meters):
            return max(5.0, meters)
        case let .onZoneEntry(radiusMeters):
            return max(5.0, radiusMeters)
        }
    }

    /// Evaluates all enabled waypoints and returns every custom call ready to speak right now,
    /// sorted by highest priority first, then closest waypoint first.
    public mutating func evaluate(
        pose: VehiclePoseSnapshot,
        waypoints: [CustomCallWaypoint]
    ) -> [TriggeredCustomCall] {
        guard !waypoints.isEmpty else { return [] }

        let localProj = LocalENUProjection(origin: pose.coordinate)
        let headingRad = pose.headingDegrees * .pi / 180.0
        // Unit forward vector in ENU (East = sin(hdg), North = cos(hdg))
        let fwdEast = sin(headingRad)
        let fwdNorth = cos(headingRad)

        var fired: [TriggeredCustomCall] = []

        for wp in waypoints where wp.isEnabled {
            // 1. Directional heading gate
            guard wp.headingConstraint.matches(headingDegrees: pose.headingDegrees) else { continue }

            // 2. Determine longitudinal distance ahead & check corridor / switchback safety
            let distanceAhead: Double
            let isZoneEntryEligible: Bool

            if let vehicleS = pose.matchedRouteDistanceS, let wpS = wp.snappedRouteDistanceS {
                // Mode 2 curvilinear path distance: immune to hairpin switchbacks stacked vertically!
                let ds = wpS - vehicleS
                // Allow slight negative tolerance (-8 m) for .onZoneEntry right after passing pin
                guard ds >= -8.0 else { continue }
                distanceAhead = max(0.0, ds)
                isZoneEntryEligible = true
            } else {
                // Mode 1 Free Ride: local ENU projection onto vehicle heading ray + transverse corridor
                let rel = localProj.toENU(wp.coordinate)
                let dist2D = hypot(rel.east, rel.north)
                let longitudinal = rel.east * fwdEast + rel.north * fwdNorth
                let lateral = abs(-rel.east * fwdNorth + rel.north * fwdEast)

                // Reject pins on parallel roads outside lateral corridor
                guard lateral <= wp.corridorHalfWidthMeters else { continue }
                // Require pin to be ahead of vehicle (or inside immediate zone-entry circle)
                guard longitudinal >= -5.0 else { continue }

                distanceAhead = max(0.0, longitudinal)
                isZoneEntryEligible = dist2D <= max(wp.corridorHalfWidthMeters, 500.0)
            }

            guard isZoneEntryEligible else { continue }

            // 3. Evaluate each enabled call attached to this waypoint
            for call in wp.calls where call.isEnabled && !call.spokenText.isEmpty {
                // Cooldown check
                if let last = lastTriggerByCallId[call.id],
                   pose.timestamp.timeIntervalSince(last) < wp.cooldownSeconds {
                    continue
                }

                let threshold = triggerDistanceMeters(for: call, speedMPS: pose.speedMPS)
                if distanceAhead <= threshold {
                    lastTriggerByCallId[call.id] = pose.timestamp
                    let eta: Double? = pose.speedMPS > 0.5 ? distanceAhead / pose.speedMPS : nil
                    fired.append(TriggeredCustomCall(
                        waypointId: wp.id,
                        call: call,
                        distanceAheadMeters: distanceAhead,
                        timeToReachSeconds: eta,
                        triggeredAt: pose.timestamp
                    ))
                }
            }
        }

        // Order by descending priority, then closest distance ahead
        return fired.sorted { lhs, rhs in
            if lhs.call.priority != rhs.call.priority {
                return lhs.call.priority > rhs.call.priority
            }
            return lhs.distanceAheadMeters < rhs.distanceAheadMeters
        }
    }
}
