import CoreGeo
import Foundation
import PaceNoteEngine
import SensorFusion
import XCTest

final class SensorFusionTests: XCTestCase {
    func testPhoneToVehicleCalibratorRecoversRotatedMountAndDetectsDisturbance() {
        var calibrator = PhoneToVehicleCalibrator()
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // Phone mounted portrait upright: phone +Y points Vehicle Up (+Z),
        // phone -Z points Vehicle Forward (+X), phone -X points Vehicle Left (+Y).
        // Therefore gravity in phone coords is (0, -1, 0) g!
        for i in 0..<40 {
            calibrator.ingest(
                imu: IMUSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.02),
                    gravityG: Vector3D(x: 0.0, y: -1.0, z: 0.0)
                ),
                isVehicleStationary: true
            )
        }
        XCTAssertEqual(calibrator.status.state, .gravityOnly)

        // Simulate 8 crisp acceleration steps (+3 m/s² along vehicle forward = phone -Z)
        for step in 0...8 {
            let t = t0.addingTimeInterval(2.0 + Double(step) * 0.5)
            let speed = 5.0 + Double(step) * 1.5 // +3.0 m/s²
            calibrator.ingestLongitudinalObservation(
                gpsSpeedMPS: speed,
                timestamp: t,
                imuUserAccelMPS2: Vector3D(x: 0.0, y: 0.0, z: -3.0)
            )
        }

        XCTAssertEqual(calibrator.status.state, .calibrated)
        XCTAssertGreaterThan(calibrator.status.qualityScore, 0.5)

        // Verify mapping: phone -Z (0, 0, -4) -> vehicle Forward (+4, 0, 0)
        let mapped = calibrator.toVehicleFrame(Vector3D(x: 0.0, y: 0.0, z: -4.0))
        XCTAssertEqual(mapped.x, 4.0, accuracy: 0.05)
        XCTAssertEqual(mapped.y, 0.0, accuracy: 0.05)
        XCTAssertEqual(mapped.z, 0.0, accuracy: 0.05)

        // Simulate phone falling off mount (gravity flips 90° to phone +X) for 0.6 s
        for i in 0..<30 {
            calibrator.ingest(
                imu: IMUSample(
                    timestamp: t0.addingTimeInterval(10.0 + Double(i) * 0.02),
                    gravityG: Vector3D(x: 1.0, y: 0.0, z: 0.0)
                ),
                isVehicleStationary: false
            )
        }
        XCTAssertEqual(calibrator.status.state, .mountDisturbed)
    }

    func testVehicleEKFPredictsAt50HzAndCoastsThroughTunnelDeadReckoning() {
        var ekf = VehicleEKF()
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        let t0 = Date(timeIntervalSince1970: 2_000_000)

        // Initial GPS fix heading North (0°) at 20 m/s
        ekf.update(gps: GPSFix(
            coordinate: origin,
            horizontalAccuracyMeters: 4.0,
            speedMPS: 20.0,
            courseDegrees: 0.0,
            timestamp: t0
        ))

        // 5 seconds of 50 Hz IMU only (tunnel blackout!) at constant 20 m/s heading North -> 100 m North
        for step in 1...250 {
            let t = t0.addingTimeInterval(Double(step) * 0.02)
            ekf.predict(vehicleAccelMPS2: .zero, vehicleYawRateRadS: 0.0, timestamp: t)
        }

        let tunnelState = ekf.currentState(at: t0.addingTimeInterval(5.0))
        XCTAssertNotNil(tunnelState)
        if let st = tunnelState {
            XCTAssertEqual(st.north, 100.0, accuracy: 1.0)
            XCTAssertEqual(st.east, 0.0, accuracy: 1.0)
            if case .deadReckoning(let secs) = st.health {
                XCTAssertGreaterThan(secs, 4.5)
            } else {
                XCTFail("Expected deadReckoning health state in tunnel, got \(st.health)")
            }
        }

        // GPS returns at 101 m North -> health returns to nominal
        let exitCoord = proj.toGeodetic(ENUCoordinate(east: 0.0, north: 101.0, up: 0.0))
        ekf.update(gps: GPSFix(
            coordinate: exitCoord,
            horizontalAccuracyMeters: 3.5,
            speedMPS: 20.0,
            courseDegrees: 0.0,
            timestamp: t0.addingTimeInterval(5.02)
        ))
        let recovered = ekf.currentState(at: t0.addingTimeInterval(5.02))
        XCTAssertEqual(recovered?.health, .nominal)
    }

    func testNMEA0183ParserValidatesChecksumAndExtractsFix() {
        var parser = NMEA0183Parser()
        // Valid GGA + RMC pair (Col de Turini area)
        let ggaBody = "GNGGA,123519.00,4358.6500,N,00723.5020,E,1,12,0.8,1607.5,M,46.9,M,,"
        let rmcBody = "GNRMC,123519.00,A,4358.6500,N,00723.5020,E,40.0,045.0,231226,,,A"

        func nmea(_ body: String) -> String {
            var xor: UInt8 = 0
            for b in body.utf8 { xor ^= b }
            return "$\(body)*" + String(format: "%02X", xor)
        }

        XCTAssertNil(parser.parseLine(nmea(ggaBody)))
        let fix = parser.parseLine(nmea(rmcBody))
        XCTAssertNotNil(fix)
        XCTAssertEqual(fix?.coordinate.latitude ?? 0, 43.0 + 58.65 / 60.0, accuracy: 1e-4)
        XCTAssertEqual(fix?.coordinate.altitude ?? 0, 1607.5, accuracy: 0.1)
        XCTAssertEqual(fix?.speedMPS ?? 0, 40.0 * 0.514444, accuracy: 0.1)
        XCTAssertEqual(fix?.courseDegrees ?? 0, 45.0, accuracy: 0.1)
        XCTAssertEqual(fix?.source, .externalBLE_NMEA)

        // Corrupt checksum MUST be rejected
        XCTAssertNil(parser.parseLine("$\(rmcBody)*00"))
    }

    func testFreeRideMPPPredictsMainRoadContinuityAndStopsAtRoundabout() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        func pt(_ e: Double, _ n: Double) -> GeoCoordinate {
            proj.toGeodetic(ENUCoordinate(east: e, north: n, up: 0.0))
        }

        // Main D70 road going North (0 -> 150 m), then curves gently East-North (D70 continues) vs minor residential side branch West
        let edge1 = RoadGraphEdge(
            id: "d70_1",
            startNodeId: "n0",
            endNodeId: "n1",
            coordinates: stride(from: 0.0, through: 150.0, by: 15.0).map { pt(0, $0) },
            roadClass: .secondary,
            refCode: "D70",
            name: "Route de Turini"
        )
        let edgeMain = RoadGraphEdge(
            id: "d70_2",
            startNodeId: "n1",
            endNodeId: "n2",
            coordinates: stride(from: 150.0, through: 360.0, by: 15.0).map { pt(0, $0) },
            roadClass: .secondary,
            refCode: "D70",
            name: "Route de Turini"
        )
        let edgeSide = RoadGraphEdge(
            id: "side_1",
            startNodeId: "n1",
            endNodeId: "n_side",
            coordinates: [pt(0, 150), pt(-40, 150), pt(-80, 150)],
            roadClass: .residential,
            name: "Impasse"
        )
        let roundabout = RoadGraphEdge(
            id: "rb_1",
            startNodeId: "n2",
            endNodeId: "n3",
            coordinates: [pt(0, 360), pt(15, 375)],
            roadClass: .secondary,
            isRoundabout: true
        )

        let graph = LocalRoadGraph(edges: [edge1, edgeMain, edgeSide, roundabout])
        var engine = FreeRideEngine(horizonMeters: 600.0)
        let pose = FusedVehicleState(
            coordinate: pt(0, 10),
            east: 0,
            north: 10,
            speedMPS: 22.0,
            headingDegrees: 0.0
        )

        let horizon = engine.update(pose: pose, graph: graph)
        XCTAssertEqual(horizon.predictedEdgeIds, ["d70_1", "d70_2"])
        XCTAssertFalse(horizon.isPausedOnParkingOrOffRoad)
        XCTAssertNotNil(horizon.upcomingRoundaboutDistanceMeters)
    }

    func testRouteMapMatcherInterpolatesSubMeterContinuousPosition() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        // Straight North road sampled every 20 m
        let samples: [RoadSample] = stride(from: 0.0, through: 100.0, by: 20.0).map { s in
            let geo = proj.toGeodetic(ENUCoordinate(east: 0.0, north: s, up: 0.0))
            return RoadSample(
                s: s,
                latitude: geo.latitude,
                longitude: geo.longitude,
                east: 0.0,
                north: s,
                elevation: 1600.0,
                headingDegrees: 0.0
            )
        }

        // Vehicle positioned at (east: +3.2 m, north: 47.4 m) between s=40 and s=60
        let vehicleGeo = proj.toGeodetic(ENUCoordinate(east: 3.2, north: 47.4, up: 0.0))
        let pose = FusedVehicleState(
            coordinate: vehicleGeo,
            east: 3.2,
            north: 47.4,
            speedMPS: 15.0,
            headingDegrees: 0.0
        )

        var matcher = RouteMapMatcher()
        let result = matcher.match(pose: pose, origin: origin, samples: samples)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.matchedS ?? -1.0, 47.4, accuracy: 0.25)
        XCTAssertEqual(result?.lateralOffsetMeters ?? -1.0, 3.2, accuracy: 0.25)
        XCTAssertNotNil(result?.snappedCoordinate)
        XCTAssertEqual(result?.isOffRoute, false)
    }

    func testVehicleEKFStationaryZUPTAndCoarseToPreciseSnap() {
        var ekf = VehicleEKF()
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        let t0 = Date(timeIntervalSince1970: 3_000_000)

        // Cold-start coarse cell-tower fix (40 m accuracy) at origin
        ekf.update(gps: GPSFix(
            coordinate: origin,
            horizontalAccuracyMeters: 40.0,
            speedMPS: 0.0,
            courseDegrees: -1.0,
            timestamp: t0
        ))

        // Sharp 4 m GNSS fix arrives 30 m North -> must snap immediately
        let sharpCoord = proj.toGeodetic(ENUCoordinate(east: 0.0, north: 30.0, up: 0.0))
        ekf.update(gps: GPSFix(
            coordinate: sharpCoord,
            horizontalAccuracyMeters: 4.0,
            speedMPS: 0.0,
            courseDegrees: -1.0,
            timestamp: t0.addingTimeInterval(1.0)
        ))
        let snapped = ekf.currentState(at: t0.addingTimeInterval(1.0))
        XCTAssertEqual(snapped?.north ?? 0.0, 30.0, accuracy: 0.5)

        // Stationary bounce (+4 m East noise at 0.1 m/s) should stay tightly damped by ZUPT
        let noisyCoord = proj.toGeodetic(ENUCoordinate(east: 4.0, north: 30.0, up: 0.0))
        ekf.update(gps: GPSFix(
            coordinate: noisyCoord,
            horizontalAccuracyMeters: 6.0,
            speedMPS: 0.1,
            courseDegrees: -1.0,
            timestamp: t0.addingTimeInterval(2.0)
        ))
        let stationary = ekf.currentState(at: t0.addingTimeInterval(2.0))
        XCTAssertLessThan(abs(stationary?.east ?? 99.0), 1.0)
        XCTAssertEqual(stationary?.speedMPS ?? 99.0, 0.0, accuracy: 0.01)
    }

    func testVehicleEKFLatencyCompensatedStateProjectsForward() {
        var ekf = VehicleEKF()
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let t0 = Date(timeIntervalSince1970: 4_000_000)

        // Heading North (0°) at 25 m/s
        ekf.update(gps: GPSFix(
            coordinate: origin,
            horizontalAccuracyMeters: 3.5,
            speedMPS: 25.0,
            courseDegrees: 0.0,
            timestamp: t0
        ))

        // 0.30 s later -> expect ~7.5 m forward projection North
        let comp = ekf.latencyCompensatedState(at: t0.addingTimeInterval(0.30))
        XCTAssertNotNil(comp)
        XCTAssertEqual(comp?.north ?? 0.0, 7.5, accuracy: 0.5)
        XCTAssertEqual(comp?.east ?? 99.0, 0.0, accuracy: 0.5)
    }
}
