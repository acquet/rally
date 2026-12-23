import CoreGeo
import Foundation
import PaceNoteEngine
import XCTest

final class CustomCallWaypointTests: XCTestCase {
    func testSpeedAdaptiveAnticipationAndCooldownInFreeRide() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        // Place waypoint 150 m due North
        let pinCoord = proj.toGeodetic(ENUCoordinate(east: 0.0, north: 150.0, up: 0.0))

        let waypoint = CustomCallWaypoint(
            title: "Pont glissant",
            coordinate: pinCoord,
            spokenText: "Attention gravier sortie pont, ne pas couper",
            category: .danger,
            priority: .critical,
            headingConstraint: .directional(headingDegrees: 0.0, toleranceDegrees: 45.0),
            triggerMode: .dynamicAnticipation(leadTimeSeconds: 2.5, minDistanceMeters: 25.0, maxDistanceMeters: 250.0),
            cooldownSeconds: 60.0
        )

        var engine = CustomCallTriggerEngine(audioOutputLatencySeconds: 0.25)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // Car moving North at 25 m/s (90 km/h): speech ~3.0s + 2.5s lead + 0.25s BT => ~144 m trigger distance!
        // At s = 0 m (150 m away) -> too early
        let poseFar = VehiclePoseSnapshot(coordinate: origin, headingDegrees: 0.0, speedMPS: 25.0, timestamp: t0)
        XCTAssertTrue(engine.evaluate(pose: poseFar, waypoints: [waypoint]).isEmpty)

        // At s = 20 m (130 m away) -> SHOULD TRIGGER!
        let pos130 = proj.toGeodetic(ENUCoordinate(east: 0.0, north: 20.0, up: 0.0))
        let poseTrigger = VehiclePoseSnapshot(coordinate: pos130, headingDegrees: 2.0, speedMPS: 25.0, timestamp: t0.addingTimeInterval(1.0))
        let fired = engine.evaluate(pose: poseTrigger, waypoints: [waypoint])
        XCTAssertEqual(fired.count, 1)
        XCTAssertEqual(fired.first?.call.spokenText, "Attention gravier sortie pont, ne pas couper")
        XCTAssertEqual(fired.first?.call.priority, .critical)

        // 5 seconds later closer to pin -> suppressed by 60 s cooldown
        let pos50 = proj.toGeodetic(ENUCoordinate(east: 0.0, north: 100.0, up: 0.0))
        let poseCooldown = VehiclePoseSnapshot(coordinate: pos50, headingDegrees: 0.0, speedMPS: 25.0, timestamp: t0.addingTimeInterval(5.0))
        XCTAssertTrue(engine.evaluate(pose: poseCooldown, waypoints: [waypoint]).isEmpty)
    }

    func testDirectionalGateRejectsOppositeTravelDirection() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        // Pin 40 m South of origin, directional ONLY for heading North (0°)
        let pinSouth = proj.toGeodetic(ENUCoordinate(east: 0.0, north: -40.0, up: 0.0))
        let waypoint = CustomCallWaypoint(
            coordinate: pinSouth,
            spokenText: "Frein au panneau blanc",
            headingConstraint: .directional(headingDegrees: 0.0, toleranceDegrees: 45.0),
            triggerMode: .fixedDistanceAhead(meters: 80.0)
        )

        var engine = CustomCallTriggerEngine()
        // Driving South (heading 180°) directly toward the pin -> MUST NOT trigger!
        let poseSouth = VehiclePoseSnapshot(coordinate: origin, headingDegrees: 180.0, speedMPS: 20.0)
        XCTAssertTrue(engine.evaluate(pose: poseSouth, waypoints: [waypoint]).isEmpty)
    }

    func testParallelRoadCorridorRejection() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        // Pin on a parallel road 55 m to the East, 40 m ahead
        let parallelPin = proj.toGeodetic(ENUCoordinate(east: 55.0, north: 40.0, up: 0.0))
        let waypoint = CustomCallWaypoint(
            coordinate: parallelPin,
            spokenText: "Ralentisseur rue parallèle",
            corridorHalfWidthMeters: 25.0
        )

        var engine = CustomCallTriggerEngine()
        let pose = VehiclePoseSnapshot(coordinate: origin, headingDegrees: 0.0, speedMPS: 15.0)
        XCTAssertTrue(engine.evaluate(pose: pose, waypoints: [waypoint]).isEmpty)
    }

    func testMultipleCallsPerWaypointAndSwitchbackSafeCurvilinearMode() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let earlyCall = CustomCallEntry(
            spokenText: "Gros frein 100 mètres",
            category: .brakingPoint,
            priority: .high,
            triggerMode: .fixedDistanceAhead(meters: 110.0)
        )
        let apexCall = CustomCallEntry(
            spokenText: "Attention trou à la corde",
            category: .danger,
            priority: .critical,
            triggerMode: .fixedDistanceAhead(meters: 40.0)
        )
        // Waypoint snapped at s = 500 m along a Mode 2 route
        let wp = CustomCallWaypoint(
            title: "Épingle du chalet",
            coordinate: origin,
            scope: .route(routeId: UUID()),
            snappedRouteDistanceS: 500.0,
            calls: [earlyCall, apexCall]
        )

        var engine = CustomCallTriggerEngine()
        let t0 = Date(timeIntervalSince1970: 2_000_000)

        // At s = 400 m (100 m before pin) -> ONLY earlyCall triggers!
        let pose400 = VehiclePoseSnapshot(coordinate: origin, headingDegrees: 90, speedMPS: 22, matchedRouteDistanceS: 400.0, timestamp: t0)
        let fired1 = engine.evaluate(pose: pose400, waypoints: [wp])
        XCTAssertEqual(fired1.count, 1)
        XCTAssertEqual(fired1.first?.call.id, earlyCall.id)

        // At s = 465 m (35 m before pin) -> apexCall triggers!
        let pose465 = VehiclePoseSnapshot(coordinate: origin, headingDegrees: 90, speedMPS: 16, matchedRouteDistanceS: 465.0, timestamp: t0.addingTimeInterval(3.0))
        let fired2 = engine.evaluate(pose: pose465, waypoints: [wp])
        XCTAssertEqual(fired2.count, 1)
        XCTAssertEqual(fired2.first?.call.id, apexCall.id)
    }

    func testRouteSnappingAndPackageChecksumIncludesCustomWaypoints() {
        let pipeline = PaceNotePipeline()
        let pts = SyntheticCurveGenerator.pureArc(radius: 45.0, angleDegrees: 80.0, left: true)
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        // Pin ~5 m off centerline near s = 60 m
        let pinCoord = proj.toGeodetic(ENUCoordinate(east: 5.0, north: 60.0, up: 0.0))
        let customWp = CustomCallWaypoint(
            coordinate: pinCoord,
            spokenText: "Attention plaque d'égout"
        )

        let pkgWithout = pipeline.compileENU(name: "Test", origin: origin, enuPoints: pts)
        let pkgWith = pipeline.compileENU(name: "Test", origin: origin, enuPoints: pts, customWaypoints: [customWp])

        XCTAssertEqual(pkgWith.customWaypoints.count, 1)
        XCTAssertNotNil(pkgWith.customWaypoints.first?.snappedRouteDistanceS)
        XCTAssertEqual(pkgWith.customWaypoints.first?.snappedRouteDistanceS ?? -1, 60.0, accuracy: 5.0)
        XCTAssertNotEqual(pkgWithout.checksum, pkgWith.checksum)
    }
}
