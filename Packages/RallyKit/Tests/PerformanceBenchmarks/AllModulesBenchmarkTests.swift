import AudioCoDriver
import CoreGeo
import Enrichment
import Foundation
import PaceNoteEngine
import RecceIMU
import SensorFusion
import Telemetry
import XCTest

private actor SilentSpeechOutput: CoDriverSpeechOutput {
    let reportsPlaybackState: Bool = false
    var isSpeaking: Bool { false }
    private(set) var spokenCount: Int = 0

    func speak(_ announcement: SpokenAnnouncement, interruptCurrent: Bool) async {
        spokenCount += 1
    }

    func stopAll() async {}
}

final class AllModulesBenchmarkTests: XCTestCase {
    private static func ms(from duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000.0 + Double(c.attoseconds) / 1e15
    }

    private static func percentiles(_ samplesMs: [Double]) -> (avg: Double, p95: Double, max: Double) {
        guard !samplesMs.isEmpty else { return (0, 0, 0) }
        let sorted = samplesMs.sorted()
        let avg = samplesMs.reduce(0, +) / Double(samplesMs.count)
        let p95Idx = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))
        return (avg, sorted[p95Idx], sorted[sorted.count - 1])
    }

    private static func makeWindingRoad(pointCount: Int, spacingMeters: Double = 5.0) -> [RawTrackPoint] {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1590.0)
        let proj = LocalENUProjection(origin: origin)
        var pts: [RawTrackPoint] = []
        pts.reserveCapacity(pointCount)
        var e = 0.0
        var n = 0.0
        var heading = 0.25
        for i in 0..<pointCount {
            let s = Double(i) * spacingMeters
            let kappa = 0.025 * sin(s / 110.0) + 0.045 * pow(max(0.0, sin(s / 270.0)), 3.0)
            heading += kappa * spacingMeters
            e += sin(heading) * spacingMeters
            n += cos(heading) * spacingMeters
            let ele = 1590.0 + 45.0 * sin(s / 600.0) + 4.0 * sin(s / 90.0)
            pts.append(RawTrackPoint(coordinate: proj.toGeodetic(ENUCoordinate(east: e, north: n, up: ele - 1590.0))))
        }
        return pts
    }

    private static func makeDenseOSMGraph(edgeCount: Int = 600, verticesPerEdge: Int = 10) -> (LocalRoadGraph, FusedVehicleState) {
        let origin = GeoCoordinate(latitude: 43.9194, longitude: 5.0514, altitude: 65.0)
        let proj = LocalENUProjection(origin: origin)
        var edges: [RoadGraphEdge] = []
        edges.reserveCapacity(edgeCount)

        // Create a grid-like 2 km city + winding mountain tile
        let cols = 25
        for i in 0..<edgeCount {
            let row = i / cols
            let col = i % cols
            let baseE = Double(col - cols / 2) * 140.0
            let baseN = Double(row - 12) * 140.0
            var coords: [GeoCoordinate] = []
            coords.reserveCapacity(verticesPerEdge)
            let horizontal = (i % 2 == 0)
            for v in 0..<verticesPerEdge {
                let frac = Double(v) / Double(verticesPerEdge - 1)
                let e = baseE + (horizontal ? frac * 140.0 : sin(frac * .pi) * 14.0)
                let n = baseN + (horizontal ? sin(frac * .pi) * 14.0 : frac * 140.0)
                coords.append(proj.toGeodetic(ENUCoordinate(east: e, north: n, up: 0.0)))
            }
            edges.append(RoadGraphEdge(
                id: "edge_\(i)",
                startNodeId: "n_\(row)_\(col)",
                endNodeId: horizontal ? "n_\(row)_\(col + 1)" : "n_\(row + 1)_\(col)",
                coordinates: coords,
                roadClass: (i % 5 == 0) ? .secondary : (i % 3 == 0 ? .tertiary : .residential),
                refCode: (i % 5 == 0) ? "D25" : nil,
                name: "Route \(i)",
                isOneWay: false,
                surface: .asphalt,
                maxSpeedKmh: (i % 5 == 0) ? 80 : 50
            ))
        }

        let pose = FusedVehicleState(
            coordinate: origin,
            east: 0.0,
            north: 0.0,
            speedMPS: 18.0,
            headingDegrees: 88.0,
            positionStdDevMeters: 4.0,
            health: .nominal,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000)
        )
        return (LocalRoadGraph(edges: edges), pose)
    }

    func testAllSevenRallyKitModulesBenchmarks() async throws {
        let clock = ContinuousClock()
        var report: [String] = []
        report.append("=== RALLYKIT PERFORMANCE BENCHMARKS ===")

        // Shared Fixtures
        let road15km = Self.makeWindingRoad(pointCount: 3_000, spacingMeters: 5.0)
        let road800m = Array(road15km.prefix(160))
        let origin = road15km[0].coordinate
        let proj = LocalENUProjection(origin: origin)
        let (denseGraph, snapPose) = Self.makeDenseOSMGraph(edgeCount: 600, verticesPerEdge: 10)

        // 1. CoreGeo
        var d = clock.measure {
            for pt in road15km {
                let enu = proj.toENU(pt.coordinate)
                _ = proj.toGeodetic(enu)
            }
        }
        let projMs = Self.ms(from: d)
        report.append(String(format: "[CoreGeo]        LocalENU roundtrip (3000 pts):           %7.2f ms", projMs))

        var resampled15km: [ENUTrackSample] = []
        d = clock.measure {
            resampled15km = PolylineResampler.projectAndResample(road15km, stepMeters: 4.0).samples
        }
        report.append(String(format: "[CoreGeo]        PolylineResampler (15 km):               %7.2f ms (%d samples)", Self.ms(from: d), resampled15km.count))

        let resampled800m = PolylineResampler.projectAndResample(road800m, stepMeters: 4.0).samples
        var fastSmooth: [Double] = []
        for _ in 0..<25 {
            let t = clock.measure { _ = CurveSmoother.analyze(resampled: resampled800m, mode: .fast) }
            fastSmooth.append(Self.ms(from: t))
        }
        let fastS = Self.percentiles(fastSmooth)
        report.append(String(format: "[CoreGeo]        CurveSmoother.fast (800 m):              avg %5.2f ms | p95 %5.2f ms | max %5.2f ms", fastS.avg, fastS.p95, fastS.max))

        d = clock.measure {
            _ = CurveSmoother.analyze(resampled: resampled15km, mode: .highPrecision)
        }
        report.append(String(format: "[CoreGeo]        CurveSmoother.highPrecision (15 km):     %7.2f ms", Self.ms(from: d)))

        // 2. PaceNoteEngine
        let pipeline = PaceNotePipeline()
        var freeRideCompileTimes: [Double] = []
        for _ in 0..<15 {
            let t = clock.measure {
                _ = pipeline.compile(name: "FreeRide800", points: road800m, vehicle: .sportRoadCar, grip: .dryAsphalt, config: .freeRide)
            }
            freeRideCompileTimes.append(Self.ms(from: t))
        }
        let frC = Self.percentiles(freeRideCompileTimes)
        report.append(String(format: "[PaceNoteEngine] Pipeline.compile(.freeRide, 800 m):      avg %5.2f ms | p95 %5.2f ms | max %5.2f ms", frC.avg, frC.p95, frC.max))

        var pkg15km: EnrichedRoutePackage!
        d = clock.measure {
            pkg15km = pipeline.compile(name: "Turini15", points: road15km, vehicle: .sportRoadCar, grip: .dryAsphalt, config: .enrichedRoute)
        }
        report.append(String(format: "[PaceNoteEngine] Pipeline.compile(.enrichedRoute, 15 km): %7.2f ms (%d notes)", Self.ms(from: d), pkg15km.paceNotes.count))

        let formatter = FrenchPaceNoteFormatter()
        d = clock.measure {
            for note in pkg15km.paceNotes {
                _ = formatter.format(note: note, system: .sixToOne)
            }
        }
        report.append(String(format: "[PaceNoteEngine] FrenchPaceNoteFormatter (%d notes):      %7.2f ms", pkg15km.paceNotes.count, Self.ms(from: d)))

        let waypoints: [CustomCallWaypoint] = (0..<40).map { i in
            let s = pkg15km.samples[min(pkg15km.samples.count - 1, i * 60)]
            return CustomCallWaypoint(
                coordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude),
                snappedRouteDistanceS: s.s,
                calls: [CustomCallEntry(spokenText: "Attention bosse")]
            )
        }
        var triggerEngine = CustomCallTriggerEngine()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        d = clock.measure {
            for i in 0..<500 {
                let s = pkg15km.samples[min(pkg15km.samples.count - 1, i * 5)]
                let snap = VehiclePoseSnapshot(
                    coordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude),
                    headingDegrees: s.headingDegrees,
                    speedMPS: 20.0,
                    matchedRouteDistanceS: s.s,
                    timestamp: baseDate.addingTimeInterval(Double(i) * 0.2)
                )
                _ = triggerEngine.evaluate(pose: snap, waypoints: waypoints)
            }
        }
        report.append(String(format: "[PaceNoteEngine] CustomCallTriggerEngine (500x40 wps):    %7.2f ms", Self.ms(from: d)))

        // 3. SensorFusion
        var ekf = VehicleEKF()
        d = clock.measure {
            for i in 0..<1_000 {
                let ts = baseDate.addingTimeInterval(Double(i) * 0.02)
                ekf.predict(vehicleAccelMPS2: Vector3D(x: 0.4, y: 0.8, z: 0.0), vehicleYawRateRadS: 0.05, timestamp: ts)
                if i % 50 == 0 {
                    let s = pkg15km.samples[min(pkg15km.samples.count - 1, i)]
                    ekf.update(gps: GPSFix(
                        coordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude),
                        horizontalAccuracyMeters: 4.0,
                        speedMPS: 18.0,
                        speedAccuracyMPS: 0.5,
                        courseDegrees: s.headingDegrees,
                        courseAccuracyDegrees: 5.0,
                        timestamp: ts
                    ))
                }
            }
        }
        let ekfMs = Self.ms(from: d)
        report.append(String(format: "[SensorFusion]   VehicleEKF (1000 IMU + 20 GPS):          %7.2f ms", ekfMs))

        var calibrator = PhoneToVehicleCalibrator()
        d = clock.measure {
            for i in 0..<1_000 {
                calibrator.ingest(imu: IMUSample(
                    timestamp: baseDate.addingTimeInterval(Double(i) * 0.02),
                    gravityG: Vector3D(x: 0.0, y: 0.0, z: -1.0),
                    userAccelerationMPS2: Vector3D(x: 0.2, y: 0.1, z: 0.0),
                    rotationRateRadS: Vector3D(x: 0.0, y: 0.0, z: 0.03)
                ), isVehicleStationary: i < 100)
            }
        }
        report.append(String(format: "[SensorFusion]   PhoneToVehicleCalibrator (1000 IMU):     %7.2f ms", Self.ms(from: d)))

        var matcher = RouteMapMatcher()
        var matchTimes: [Double] = []
        matchTimes.reserveCapacity(500)
        for i in 0..<500 {
            let s = pkg15km.samples[min(pkg15km.samples.count - 1, i * 4)]
            let pose = FusedVehicleState(
                coordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude),
                east: s.east,
                north: s.north,
                speedMPS: 20.0,
                headingDegrees: s.headingDegrees,
                positionStdDevMeters: 4.0,
                health: .nominal,
                timestamp: baseDate.addingTimeInterval(Double(i) * 0.1)
            )
            let t = clock.measure { _ = matcher.match(pose: pose, origin: pkg15km.origin, samples: pkg15km.samples) }
            matchTimes.append(Self.ms(from: t))
        }
        let matchS = Self.percentiles(matchTimes)
        report.append(String(format: "[SensorFusion]   RouteMapMatcher (500 ticks, %d pts):    avg %5.2f ms | p95 %5.2f ms | max %5.2f ms", pkg15km.samples.count, matchS.avg, matchS.p95, matchS.max))

        var freeRideEngine = FreeRideEngine(horizonMeters: 750.0)
        var snapTimes: [Double] = []
        snapTimes.reserveCapacity(200)
        for _ in 0..<200 {
            let t = clock.measure {
                _ = freeRideEngine.snapToRoad(pose: snapPose, graph: denseGraph, preferredEdgeId: "edge_300")
            }
            snapTimes.append(Self.ms(from: t))
        }
        let snapS = Self.percentiles(snapTimes)
        report.append(String(format: "[SensorFusion]   FreeRide.snapToRoad (600 edges):         avg %5.2f ms | p95 %5.2f ms | max %5.2f ms", snapS.avg, snapS.p95, snapS.max))

        var frUpdateTimes: [Double] = []
        frUpdateTimes.reserveCapacity(20)
        for _ in 0..<20 {
            let t = clock.measure {
                _ = freeRideEngine.update(pose: snapPose, graph: denseGraph)
            }
            frUpdateTimes.append(Self.ms(from: t))
        }
        let frUpdS = Self.percentiles(frUpdateTimes)
        report.append(String(format: "[SensorFusion]   FreeRide.update MPP (600 edges):         avg %5.2f ms | p95 %5.2f ms | max %5.2f ms", frUpdS.avg, frUpdS.p95, frUpdS.max))

        // 4. AudioCoDriver
        let silentOut = SilentSpeechOutput()
        let scheduler = CoDriverScheduler(config: .default, output: silentOut)
        d = clock.measure {
            _ = PaceNoteChunker.buildChunks(from: pkg15km.paceNotes, config: .default, notationSystem: .sixToOne)
        }
        let chunkMs = Self.ms(from: d)
        await scheduler.loadRoute(pkg15km, notationSystem: .sixToOne)
        var schedTimes: [Double] = []
        schedTimes.reserveCapacity(300)
        for i in 0..<300 {
            let s = pkg15km.samples[min(pkg15km.samples.count - 1, i * 6)]
            let snap = VehiclePoseSnapshot(
                coordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude),
                headingDegrees: s.headingDegrees,
                speedMPS: 22.0,
                matchedRouteDistanceS: s.s,
                timestamp: baseDate.addingTimeInterval(Double(i) * 0.2)
            )
            let t = await clock.measure { _ = await scheduler.tick(pose: snap, globalWaypoints: []) }
            schedTimes.append(Self.ms(from: t))
        }
        let schS = Self.percentiles(schedTimes)
        report.append(String(format: "[AudioCoDriver]  PaceNoteChunker (%d notes):              %7.2f ms", pkg15km.paceNotes.count, chunkMs))
        report.append(String(format: "[AudioCoDriver]  CoDriverScheduler.tick (300 ticks):      avg %5.2f ms | p95 %5.2f ms | max %5.2f ms", schS.avg, schS.p95, schS.max))

        // 5. Telemetry
        let pStart = pkg15km.samples[10]
        let pS1 = pkg15km.samples[250]
        let pS2 = pkg15km.samples[500]
        let pEnd = pkg15km.samples[750]
        let seg = Segment(
            name: "BenchStage",
            startGate: GeodesicGateDetector.makePerpendicularGate(
                label: "Start",
                center: GeoCoordinate(latitude: pStart.latitude, longitude: pStart.longitude),
                headingDegrees: pStart.headingDegrees,
                widthMeters: 30.0
            ),
            splitGates: [
                GeodesicGateDetector.makePerpendicularGate(
                    label: "S1",
                    center: GeoCoordinate(latitude: pS1.latitude, longitude: pS1.longitude),
                    headingDegrees: pS1.headingDegrees,
                    widthMeters: 30.0
                ),
                GeodesicGateDetector.makePerpendicularGate(
                    label: "S2",
                    center: GeoCoordinate(latitude: pS2.latitude, longitude: pS2.longitude),
                    headingDegrees: pS2.headingDegrees,
                    widthMeters: 30.0
                ),
            ],
            finishGate: GeodesicGateDetector.makePerpendicularGate(
                label: "Finish",
                center: GeoCoordinate(latitude: pEnd.latitude, longitude: pEnd.longitude),
                headingDegrees: pEnd.headingDegrees,
                widthMeters: 30.0
            ),
            nominalLengthMeters: pEnd.s - pStart.s
        )
        let pbSamples = (10...750).map { i in
            let sp = pkg15km.samples[i]
            return RunTelemetrySample(
                timestampOffsetSeconds: Double(i - 10) * 0.25,
                s: sp.s - pStart.s,
                latitude: sp.latitude,
                longitude: sp.longitude,
                altitude: sp.elevation,
                speedMPS: 20.0
            )
        }
        let pbRun = SegmentRun(
            segmentId: seg.id,
            startedAt: baseDate,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            totalTimeSeconds: Double(pbSamples.count) * 0.25,
            splitTimesSeconds: [60.0, 122.5],
            distanceMeters: pEnd.s - pStart.s,
            averageSpeedMPS: 20.0,
            maxSpeedMPS: 28.0,
            peakLateralG: 0.9,
            peakBrakingG: 0.8,
            peakAccelG: 0.6,
            samples: pbSamples
        )
        var timerEngine = SegmentTimerEngine(
            segment: seg,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            startMode: .flyingStart,
            referencePBRun: pbRun
        )
        d = clock.measure {
            for i in 0..<1_000 {
                let s = pkg15km.samples[min(pkg15km.samples.count - 1, i)]
                _ = timerEngine.ingest(TimedTrackSample(
                    timestamp: baseDate.addingTimeInterval(Double(i) * 0.2),
                    coordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude),
                    speedMPS: 22.0,
                    headingDegrees: s.headingDegrees,
                    aLongMPS2: 0.5,
                    aLatMPS2: 3.2
                ))
            }
        }
        let segMs = Self.ms(from: d)
        d = clock.measure {
            for i in 0..<1_000 {
                _ = SegmentTimerEngine.interpolateGhostPose(atElapsedSeconds: Double(i) * 0.15, in: pbSamples)
            }
        }
        report.append(String(format: "[Telemetry]      SegmentTimerEngine (1000 ticks):         %7.2f ms", segMs))
        report.append(String(format: "[Telemetry]      interpolateGhostPose (1000 lookups):     %7.2f ms", Self.ms(from: d)))

        // 6. Enrichment
        d = clock.measure {
            _ = RouteDryRunSimulator.buildTimeline(for: pkg15km, config: DryRunConfig())
        }
        report.append(String(format: "[Enrichment]     DryRunSimulator.buildTimeline (15 km):   %7.2f ms", Self.ms(from: d)))

        let rawHazards: [Hazard] = (0..<80).map { i in
            let s = pkg15km.samples[min(pkg15km.samples.count - 1, i * 30)]
            return Hazard(
                type: (i % 3 == 0) ? .bump : ((i % 3 == 1) ? .crest : .roughRoad),
                severity: .medium,
                s: s.s,
                latitude: s.latitude,
                longitude: s.longitude,
                sources: [Provenance(source: i % 2 == 0 ? .osm : .ignLidarHD, confidence: 0.75)],
                confidence: 0.75
            )
        }
        d = clock.measure {
            _ = HazardFusionEngine.fuse(rawHazards)
        }
        report.append(String(format: "[Enrichment]     HazardFusionEngine.fuse (80 hazards):    %7.2f ms", Self.ms(from: d)))

        // 7. RecceIMU
        var recce = RecceRoadAnalyzer()
        d = clock.measure {
            for i in 0..<2_000 {
                let s = pkg15km.samples[min(pkg15km.samples.count - 1, i / 2)]
                _ = recce.ingest(RecceIMUSample(
                    timestamp: baseDate.addingTimeInterval(Double(i) * 0.02),
                    coordinate: GeoCoordinate(latitude: s.latitude, longitude: s.longitude),
                    speedMPS: 18.0,
                    aLongMPS2: 0.2,
                    aLatMPS2: 2.0,
                    aVertMPS2: sin(Double(i) * 0.35) * 1.4
                ))
            }
        }
        report.append(String(format: "[RecceIMU]       RecceRoadAnalyzer (2000 @ 50Hz IMU):     %7.2f ms", Self.ms(from: d)))
        report.append("========================================")

        print("\n" + report.joined(separator: "\n") + "\n")

        // Real-time budget assertions (generous for Debug CI runners, catch regressions!)
        XCTAssertLessThan(snapS.avg, 3.0, "FreeRide.snapToRoad on 600-edge OSM graph must average < 3 ms")
        XCTAssertLessThan(matchS.avg, 3.0, "RouteMapMatcher.match on 15 km route must average < 3 ms")
        XCTAssertLessThan(ekfMs, 150.0, "VehicleEKF 1,000 IMU + 20 GPS updates must run in < 150 ms")
        XCTAssertLessThan(segMs, 250.0, "SegmentTimerEngine 1,000 ticks must run in < 250 ms")
    }
}
