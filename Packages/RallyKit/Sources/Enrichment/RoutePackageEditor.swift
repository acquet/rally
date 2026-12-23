import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Pre-Flight Note Patch & Reconciliation

/// Selective patch applied by the user during Pre-Flight Briefing & Editing.
public struct PaceNoteEditPatch: Hashable, Sendable {
    public var severity: CornerSeverity?
    public var direction: TurnDirection?
    public var addModifiers: [CornerModifier]
    public var removeModifiers: [CornerModifier]
    public var brakingLevel: BrakingLevel?
    public var distanceStart: Double?
    public var distanceApex: Double?
    public var distanceEnd: Double?
    /// Optional explicit spoken-text override (nil = regenerate idiomatic text from edited fields).
    public var customSpokenText: String?

    public init(
        severity: CornerSeverity? = nil,
        direction: TurnDirection? = nil,
        addModifiers: [CornerModifier] = [],
        removeModifiers: [CornerModifier] = [],
        brakingLevel: BrakingLevel? = nil,
        distanceStart: Double? = nil,
        distanceApex: Double? = nil,
        distanceEnd: Double? = nil,
        customSpokenText: String? = nil
    ) {
        self.severity = severity
        self.direction = direction
        self.addModifiers = addModifiers
        self.removeModifiers = removeModifiers
        self.brakingLevel = brakingLevel
        self.distanceStart = distanceStart
        self.distanceApex = distanceApex
        self.distanceEnd = distanceEnd
        self.customSpokenText = customSpokenText
    }
}

public struct ManualEditReconciliationResult: Hashable, Sendable {
    public var package: EnrichedRoutePackage
    public var preservedManualNotesCount: Int
    public var preservedManualHazardsCount: Int
    public var preservedCustomWaypointsCount: Int

    public init(
        package: EnrichedRoutePackage,
        preservedManualNotesCount: Int,
        preservedManualHazardsCount: Int,
        preservedCustomWaypointsCount: Int
    ) {
        self.package = package
        self.preservedManualNotesCount = preservedManualNotesCount
        self.preservedManualHazardsCount = preservedManualHazardsCount
        self.preservedCustomWaypointsCount = preservedCustomWaypointsCount
    }
}

// MARK: - Immutable Pre-Flight Route Package Editor

/// Pure value-semantic editing service for the Briefing & Édition screen.
/// Automatically locks `isManuallyEdited = true`, manages user hazards and custom geo-triggered
/// waypoint calls, recomputes the SHA-256 package checksum, and prevents recompilations from
/// overwriting user corrections.
public enum RoutePackageEditor {
    /// Applies a manual edit patch to a `PaceNote`, locks `isManuallyEdited = true`, and updates checksum.
    public static func editPaceNote(
        id: UUID,
        in package: EnrichedRoutePackage,
        patch: PaceNoteEditPatch,
        notationSystem: NotationSystem = .sixToOne,
        vehicle: VehicleProfile = .sportRoadCar,
        languageCode: String = "fr"
    ) -> EnrichedRoutePackage {
        var updated = package
        guard let idx = updated.paceNotes.firstIndex(where: { $0.id == id }) else { return package }

        var note = updated.paceNotes[idx]
        if let sev = patch.severity { note.severity = sev }
        if let dir = patch.direction { note.direction = dir }
        if let brake = patch.brakingLevel { note.brakingLevel = brake }
        if let s0 = patch.distanceStart { note.distanceStart = s0 }
        if let sa = patch.distanceApex { note.distanceApex = sa }
        if let s1 = patch.distanceEnd { note.distanceEnd = s1 }

        for rem in patch.removeModifiers {
            note.modifiers.removeAll { $0 == rem }
        }
        for add in patch.addModifiers where !note.modifiers.contains(add) {
            note.modifiers.append(add)
        }

        note.notationValue = CornerSegmenter.formatNotationValue(
            severity: note.severity,
            targetSpeedMPS: note.targetSpeedMPS,
            totalAngleDegrees: note.totalAngleDegrees,
            system: notationSystem,
            vehicle: vehicle
        )

        if let customText = patch.customSpokenText?.trimmingCharacters(in: .whitespacesAndNewlines), !customText.isEmpty {
            note.spokenText = customText
        } else {
            let formatter = PaceNoteFormatterFactory.make(languageCode: languageCode)
            note.spokenText = formatter.format(note: note, system: notationSystem)
        }

        note.isManuallyEdited = true
        if !note.provenance.contains(where: { $0.source == .userManual }) {
            note.provenance.append(Provenance(source: .userManual, capturedAt: Date(), confidence: 1.0))
        }

        updated.paceNotes[idx] = note
        updated.updatedAt = Date()
        updated.checksum = updated.computeChecksum()
        return updated
    }

    /// Adds a verified manual hazard (e.g. "ne pas couper", "gravier corde") at a route distance `s`.
    public static func addManualHazard(
        type: HazardType,
        severity: HazardSeverity = .high,
        atDistanceS s: Double,
        note: String? = nil,
        in package: EnrichedRoutePackage
    ) -> EnrichedRoutePackage {
        var updated = package
        let sample = nearestSample(toS: s, in: package.samples)
        let hazard = Hazard(
            type: type,
            severity: severity,
            s: s,
            latitude: sample?.latitude ?? package.origin.latitude,
            longitude: sample?.longitude ?? package.origin.longitude,
            sources: [Provenance(source: .userManual, capturedAt: Date(), confidence: 1.0)],
            confidence: 1.0,
            verified: true,
            userNote: note
        )
        updated.hazards.append(hazard)
        updated.hazards.sort { $0.s < $1.s }
        updated.updatedAt = Date()
        updated.checksum = updated.computeChecksum()
        return updated
    }

    /// Removes a false-positive hazard from both the package and any linked PaceNotes.
    public static func removeHazard(id: UUID, from package: EnrichedRoutePackage) -> EnrichedRoutePackage {
        var updated = package
        updated.hazards.removeAll { $0.id == id }
        for i in 0..<updated.paceNotes.count {
            updated.paceNotes[i].hazards.removeAll { $0.id == id }
        }
        updated.updatedAt = Date()
        updated.checksum = updated.computeChecksum()
        return updated
    }

    /// Drops a new custom geo-triggered voice waypoint on the route map.
    /// Automatically snaps it to the route centerline (for switchback-safe Mode 2 triggering)
    /// and optionally infers the default directional heading from the route.
    public static func addCustomWaypoint(
        _ waypoint: CustomCallWaypoint,
        to package: EnrichedRoutePackage,
        autoSnapToRoute: Bool = true,
        inferRouteHeadingIfAnyDirection: Bool = false
    ) -> EnrichedRoutePackage {
        var updated = package
        var wp = waypoint
        wp.scope = .route(routeId: package.id)

        if autoSnapToRoute,
           let snapped = CustomCallTriggerEngine.snapToRoute(
               coordinate: wp.coordinate,
               origin: package.origin,
               samples: package.samples
           ),
           snapped.lateralOffsetMeters <= 80.0 {
            wp.snappedRouteDistanceS = snapped.snappedDistanceS
            if inferRouteHeadingIfAnyDirection, case .anyDirection = wp.headingConstraint {
                wp.headingConstraint = .directional(headingDegrees: snapped.routeHeadingDegrees, toleranceDegrees: 55.0)
            }
        }

        updated.customWaypoints.append(wp)
        updated.updatedAt = Date()
        updated.checksum = updated.computeChecksum()
        return updated
    }

    /// Updates an existing custom waypoint (e.g. adding/editing written calls or moving its map pin).
    public static func updateCustomWaypoint(
        _ waypoint: CustomCallWaypoint,
        in package: EnrichedRoutePackage,
        reSnapToRoute: Bool = true
    ) -> EnrichedRoutePackage {
        var updated = package
        guard let idx = updated.customWaypoints.firstIndex(where: { $0.id == waypoint.id }) else {
            return addCustomWaypoint(waypoint, to: package, autoSnapToRoute: reSnapToRoute)
        }
        var wp = waypoint
        wp.updatedAt = Date()
        if reSnapToRoute,
           let snapped = CustomCallTriggerEngine.snapToRoute(
               coordinate: wp.coordinate,
               origin: package.origin,
               samples: package.samples
           ),
           snapped.lateralOffsetMeters <= 80.0 {
            wp.snappedRouteDistanceS = snapped.snappedDistanceS
        }
        updated.customWaypoints[idx] = wp
        updated.updatedAt = Date()
        updated.checksum = updated.computeChecksum()
        return updated
    }

    /// Removes a custom waypoint by ID.
    public static func removeCustomWaypoint(id: UUID, from package: EnrichedRoutePackage) -> EnrichedRoutePackage {
        var updated = package
        updated.customWaypoints.removeAll { $0.id == id }
        updated.updatedAt = Date()
        updated.checksum = updated.computeChecksum()
        return updated
    }

    /// Preserves all locked `isManuallyEdited` PaceNotes, manual hazards, and custom waypoints
    /// when a route is recompiled (e.g. after updating weather, vehicle profile, or DEM data).
    public static func reconcileManualEdits(
        recompiled: EnrichedRoutePackage,
        previous: EnrichedRoutePackage,
        apexMatchToleranceMeters: Double = 35.0
    ) -> ManualEditReconciliationResult {
        var merged = recompiled
        var preservedNotes = 0

        let manualNotes = previous.paceNotes.filter(\.isManuallyEdited)
        for manual in manualNotes {
            // Find closest note in recompiled package with matching direction inside tolerance
            var bestIdx: Int?
            var bestDelta = apexMatchToleranceMeters
            for (idx, candidate) in merged.paceNotes.enumerated() where candidate.direction == manual.direction {
                let delta = abs(candidate.distanceApex - manual.distanceApex)
                if delta <= bestDelta {
                    bestDelta = delta
                    bestIdx = idx
                }
            }
            if let idx = bestIdx {
                // Keep newly computed physical speeds while locking the user's edited call & modifiers
                var locked = manual
                locked.targetSpeedMPS = merged.paceNotes[idx].targetSpeedMPS
                locked.entrySpeedMPS = merged.paceNotes[idx].entrySpeedMPS
                merged.paceNotes[idx] = locked
                preservedNotes += 1
            } else {
                // User note had no automatic counterpart -> retain it in distance order
                merged.paceNotes.append(manual)
                preservedNotes += 1
            }
        }
        merged.paceNotes.sort { $0.distanceStart < $1.distanceStart }

        // Preserve user-authored manual hazards
        let manualHazards = previous.hazards.filter { hz in
            hz.sources.contains(where: { $0.source == .userManual })
        }
        var preservedHazards = 0
        for mh in manualHazards {
            if !merged.hazards.contains(where: { $0.id == mh.id }) {
                merged.hazards.append(mh)
                preservedHazards += 1
            }
        }
        merged.hazards.sort { $0.s < $1.s }

        // Preserve custom waypoints from previous package that aren't already present
        var preservedWps = 0
        for wp in previous.customWaypoints {
            if !merged.customWaypoints.contains(where: { $0.id == wp.id }) {
                merged.customWaypoints.append(wp)
                preservedWps += 1
            }
        }

        // Preserve turn-by-turn navigation steps from previous package if recompiled didn't replace them
        if merged.navigationSteps.isEmpty && !previous.navigationSteps.isEmpty {
            merged.navigationSteps = previous.navigationSteps
        }

        merged.updatedAt = Date()
        merged.checksum = merged.computeChecksum()
        return ManualEditReconciliationResult(
            package: merged,
            preservedManualNotesCount: preservedNotes,
            preservedManualHazardsCount: preservedHazards,
            preservedCustomWaypointsCount: preservedWps
        )
    }

    private static func nearestSample(toS s: Double, in samples: [RoadSample]) -> RoadSample? {
        samples.min { abs($0.s - s) < abs($1.s - s) }
    }
}
