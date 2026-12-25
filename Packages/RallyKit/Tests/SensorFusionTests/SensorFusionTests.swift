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

    func testParseHeartRateMeasurement8BitAnd16BitWithRRIntervals() {
        // 8-bit BPM = 142, sensor contact supported & detected (0x06), RR present (0x10)
        // Two RR intervals: 420 -> 410.16 ms, 430 -> 419.92 ms (diff ~9.77 ms)
        let rr1 = UInt16(420)
        let rr2 = UInt16(430)
        let pkt8 = Data([
            0x16, 142,
            UInt8(rr1 & 0xFF), UInt8(rr1 >> 8),
            UInt8(rr2 & 0xFF), UInt8(rr2 >> 8),
        ])
        let parsed8 = ExternalSensorParsers.parseHeartRateMeasurement(pkt8)
        XCTAssertEqual(parsed8?.bpm, 142)
        XCTAssertEqual(parsed8?.sensorContactDetected, true)
        XCTAssertEqual(parsed8?.rrIntervalsMs.count, 2)
        XCTAssertEqual(parsed8?.hrvRMSSDms ?? 0.0, 9.765, accuracy: 0.1)

        // 16-bit BPM = 168 (flags = 0x01)
        let pkt16 = Data([0x01, 168, 0])
        let parsed16 = ExternalSensorParsers.parseHeartRateMeasurement(pkt16)
        XCTAssertEqual(parsed16?.bpm, 168)
    }

    func testParseRaceBoxLivePacketExtractsGPSFixAndGForce() {
        var bytes = [UInt8](repeating: 0, count: 88)
        bytes[0] = 0xB5
        bytes[1] = 0x62
        bytes[2] = 0xFF
        bytes[3] = 0x01
        bytes[4] = 80
        bytes[5] = 0

        let p = 6
        bytes[p + 20] = 3 // 3D fix

        func writeInt32LE(_ val: Int32, at idx: Int) {
            let u = UInt32(bitPattern: val)
            bytes[idx] = UInt8(u & 0xFF)
            bytes[idx + 1] = UInt8((u >> 8) & 0xFF)
            bytes[idx + 2] = UInt8((u >> 16) & 0xFF)
            bytes[idx + 3] = UInt8((u >> 24) & 0xFF)
        }
        func writeInt16LE(_ val: Int16, at idx: Int) {
            let u = UInt16(bitPattern: val)
            bytes[idx] = UInt8(u & 0xFF)
            bytes[idx + 1] = UInt8((u >> 8) & 0xFF)
        }

        writeInt32LE(Int32(7.3917 * 1e7), at: p + 24)   // lon
        writeInt32LE(Int32(43.9775 * 1e7), at: p + 28)  // lat
        writeInt32LE(1_605_000, at: p + 32)             // alt = 1605 m
        writeInt32LE(1_200, at: p + 40)                 // hAcc = 1.2 m
        writeInt32LE(25_000, at: p + 48)                // speed = 25 m/s
        writeInt32LE(Int32(180.0 * 1e5), at: p + 52)    // heading = 180°
        writeInt16LE(-450, at: p + 68)                  // gX = -0.45 G (braking)
        writeInt16LE(820, at: p + 70)                   // gY = +0.82 G (lateral)
        writeInt16LE(1000, at: p + 72)                  // gZ = +1.00 G

        let parsed = ExternalSensorParsers.parseRaceBoxLivePacket(Data(bytes))
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.fix.coordinate.latitude ?? 0.0, 43.9775, accuracy: 1e-5)
        XCTAssertEqual(parsed?.fix.coordinate.longitude ?? 0.0, 7.3917, accuracy: 1e-5)
        XCTAssertEqual(parsed?.fix.speedMPS ?? 0.0, 25.0, accuracy: 0.05)
        XCTAssertEqual(parsed?.fix.courseDegrees ?? 0.0, 180.0, accuracy: 0.1)
        XCTAssertEqual(parsed?.fix.source, .externalBLE_UBX)
        XCTAssertEqual(parsed?.gForce.x ?? 0.0, -0.45, accuracy: 0.01)
        XCTAssertEqual(parsed?.gForce.y ?? 0.0, 0.82, accuracy: 0.01)
    }

    func testVehicleEKFLatencyCompensatedStateCurvesAlongYawRate() {
        var ekf = VehicleEKF()
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let t0 = Date(timeIntervalSince1970: 5_000_000)

        // Heading North (0°, math pi/2) at 20 m/s
        ekf.update(gps: GPSFix(
            coordinate: origin,
            horizontalAccuracyMeters: 3.0,
            speedMPS: 20.0,
            courseDegrees: 0.0,
            timestamp: t0
        ))
        // Record a crisp left yaw rate (+0.4 rad/s CCW -> bends West / negative East)
        ekf.predict(vehicleAccelMPS2: .zero, vehicleYawRateRadS: 0.4, timestamp: t0)

        let comp = ekf.latencyCompensatedState(at: t0.addingTimeInterval(0.30), maxLeadSeconds: 0.30)
        XCTAssertNotNil(comp)
        if let st = comp {
            // Expected midpoint heading: pi/2 + 0.5 * 0.4 * 0.30 = pi/2 + 0.06 rad
            // -> east = 6.0 * cos(pi/2 + 0.06) ~= -0.36 m (clearly curving West instead of straight 0.0 m!)
            XCTAssertLessThan(st.east, -0.25)
            XCTAssertEqual(st.north, 6.0, accuracy: 0.25)
            XCTAssertLessThan(st.headingDegrees, 355.0)
            XCTAssertGreaterThan(st.headingDegrees, 350.0)
        }
    }

    func testFreeRideSnapToRoadOrthogonalProjectionAndHorizonSamples() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        func pt(_ e: Double, _ n: Double) -> GeoCoordinate {
            proj.toGeodetic(ENUCoordinate(east: e, north: n, up: 0.0))
        }

        // Main secondary road running North with a sharp curve ahead (so horizon produces samples & pace notes)
        let edge1 = RoadGraphEdge(
            id: "main_1",
            startNodeId: "n0",
            endNodeId: "n1",
            coordinates: [pt(0, 0), pt(0, 120)],
            roadClass: .secondary,
            refCode: "D2566",
            name: "Route de Turini",
            maxSpeedKmh: 70
        )
        let edge2 = RoadGraphEdge(
            id: "main_2",
            startNodeId: "n1",
            endNodeId: "n2",
            coordinates: [pt(0, 120), pt(10, 145), pt(35, 165), pt(75, 175), pt(130, 175)],
            roadClass: .secondary,
            refCode: "D2566",
            name: "Route de Turini",
            maxSpeedKmh: 70
        )
        // Nearby parallel service driveway that should lose to the secondary road
        let driveway = RoadGraphEdge(
            id: "svc_1",
            startNodeId: "s0",
            endNodeId: "s1",
            coordinates: [pt(24, 0), pt(24, 120)],
            roadClass: .serviceOrParking,
            name: "Parking"
        )

        let graph = LocalRoadGraph(edges: [edge1, edge2, driveway])
        var engine = FreeRideEngine(horizonMeters: 600.0)

        // Vehicle sits at segment midpoint (east: +11 m, north: 60 m) heading North
        let pose = FusedVehicleState(
            coordinate: pt(11.0, 60.0),
            east: 11.0,
            north: 60.0,
            speedMPS: 18.0,
            headingDegrees: 0.0,
            positionStdDevMeters: 4.0
        )

        let snap = engine.snapToRoad(pose: pose, graph: graph)
        XCTAssertNotNil(snap)
        XCTAssertEqual(snap?.edgeId, "main_1", "Should prefer main secondary road over parallel service road")
        XCTAssertEqual(snap?.lateralOffsetMeters ?? 99.0, 11.0, accuracy: 0.5)
        XCTAssertEqual(snap?.roadRef, "D2566")
        XCTAssertEqual(snap?.maxSpeedKmh, 70)
        // Verify orthogonal projection hit midpoint (north ~60 m), NOT endpoint vertex (0 or 120 m)
        if let sc = snap?.snappedCoordinate {
            let sEnu = proj.toENU(sc)
            XCTAssertEqual(sEnu.east, 0.0, accuracy: 0.4)
            XCTAssertEqual(sEnu.north, 60.0, accuracy: 0.6)
        }

        let horizon = engine.update(pose: pose, graph: graph)
        XCTAssertEqual(horizon.currentRoadRef, "D2566")
        XCTAssertNotNil(horizon.snappedCoordinate)
        XCTAssertFalse(horizon.horizonSamples.isEmpty, "FreeRideHorizon must expose compiled horizonSamples for map rendering")
        XCTAssertFalse(horizon.paceNotes.isEmpty, "Right curve on main_2 must produce live Free Ride pace note")
    }

    func testRouteMapMatcherWindowedSearchMatchesContinuousTrack() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        // 3 km North track sampled every 2 m (1501 samples)
        let samples: [RoadSample] = stride(from: 0.0, through: 3000.0, by: 2.0).map { s in
            let geo = proj.toGeodetic(ENUCoordinate(east: 0.0, north: s, up: 0.0))
            return RoadSample(
                s: s, latitude: geo.latitude, longitude: geo.longitude,
                east: 0.0, north: s, elevation: 1600.0, headingDegrees: 0.0
            )
        }

        var matcher = RouteMapMatcher()
        let t0 = Date(timeIntervalSince1970: 7_000_000)
        for step in 0...60 {
            let trueS = Double(step) * 45.0
            let pose = FusedVehicleState(
                coordinate: proj.toGeodetic(ENUCoordinate(east: 2.1, north: trueS, up: 0.0)),
                east: 2.1, north: trueS, speedMPS: 20.0, headingDegrees: 0.0,
                timestamp: t0.addingTimeInterval(Double(step) * 2.25)
            )
            let m = matcher.match(pose: pose, origin: origin, samples: samples)
            XCTAssertNotNil(m)
            XCTAssertEqual(m?.matchedS ?? -1.0, trueS, accuracy: 0.5)
            XCTAssertEqual(m?.lateralOffsetMeters ?? -1.0, 2.1, accuracy: 0.3)
            XCTAssertEqual(m?.isOffRoute, false)
        }
    }

    func testOBDResponseParserExtractsPIDsAndRejectsErrors() {
        XCTAssertNil(ExternalSensorParsers.parseOBDResponse("NO DATA\r>"))
        XCTAssertNil(ExternalSensorParsers.parseOBDResponse("SEARCHING...\r>"))
        XCTAssertNil(ExternalSensorParsers.parseOBDResponse("?"))

        let rpm = ExternalSensorParsers.parseOBDResponse("41 0C 1A F8 \r>")
        XCTAssertEqual(rpm?.rpm, 1726) // (0x1A*256 + 0xF8)/4 = 6904/4 = 1726

        let speed = ExternalSensorParsers.parseOBDResponse("41 0D 5A \r>")
        XCTAssertEqual(speed?.speedKmh, 90)

        let multi = ExternalSensorParsers.parseOBDResponse("41 0D 46 41 05 82 41 11 80 41 5C 8C")
        XCTAssertEqual(multi?.speedKmh, 70)
        XCTAssertEqual(multi?.coolantTempC, 90) // 0x82 (130) - 40 = 90 °C
        XCTAssertEqual(multi?.oilTempC, 100) // 0x8C (140) - 40 = 100 °C
        XCTAssertEqual(multi?.throttlePercent ?? -1.0, 50.19, accuracy: 0.2)
    }

    func testVehicleEKFOBDSpeedUpdateAndZUPT() {
        var ekf = VehicleEKF()
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let t0 = Date(timeIntervalSince1970: 8_000_000)

        ekf.update(gps: GPSFix(
            coordinate: origin,
            horizontalAccuracyMeters: 8.0,
            speedMPS: 18.0,
            courseDegrees: 0.0,
            timestamp: t0
        ))
        ekf.updateOBDSpeed(speedMPS: 22.0, timestamp: t0.addingTimeInterval(0.2))
        let st1 = ekf.currentState(at: t0.addingTimeInterval(0.2))
        XCTAssertGreaterThan(st1?.speedMPS ?? 0.0, 20.5)

        ekf.updateOBDSpeed(speedMPS: 0.0, timestamp: t0.addingTimeInterval(0.5))
        let st2 = ekf.currentState(at: t0.addingTimeInterval(0.5))
        XCTAssertEqual(st2?.speedMPS ?? -1.0, 0.0, accuracy: 0.05)
    }
}
