import CoreGeo
import Foundation
import Telemetry
import XCTest

final class TelemetryTests: XCTestCase {
    func testGeodesicGateSubSecondInterpolationAndDirectionality() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)

        // Start gate at 50 m North facing North (0°), width 16 m
        let gateCenter = proj.toGeodetic(ENUCoordinate(east: 0.0, north: 50.0, up: 0.0))
        let gate = GeodesicGateDetector.makePerpendicularGate(
            label: "Départ",
            center: gateCenter,
            headingDegrees: 0.0,
            widthMeters: 16.0,
            directionMode: .oneWay
        )

        let t0 = Date(timeIntervalSince1970: 1_000_000.0)
        // Car moves from 45 m North (t=0.0) to 65 m North (t=1.0) at 20 m/s -> exact crossing at u = 5/20 = 0.25 s!
        let pPrev = TimedTrackSample(
            timestamp: t0,
            coordinate: proj.toGeodetic(ENUCoordinate(east: 0.0, north: 45.0, up: 0.0)),
            speedMPS: 20.0,
            headingDegrees: 0.0
        )
        let pCurr = TimedTrackSample(
            timestamp: t0.addingTimeInterval(1.0),
            coordinate: proj.toGeodetic(ENUCoordinate(east: 0.0, north: 65.0, up: 0.0)),
            speedMPS: 20.0,
            headingDegrees: 0.0
        )

        let crossing = GeodesicGateDetector.detectCrossing(from: pPrev, to: pCurr, gate: gate)
        XCTAssertNotNil(crossing)
        XCTAssertEqual(crossing?.interpolationFraction ?? -1, 0.25, accuracy: 0.01)
        XCTAssertEqual(crossing?.crossingTimestamp.timeIntervalSince(t0) ?? -1, 0.25, accuracy: 0.01)

        // Driving South (reverse) across the oneWay gate MUST be rejected!
        let reverseCross = GeodesicGateDetector.detectCrossing(from: pCurr, to: pPrev, gate: gate)
        XCTAssertNil(reverseCross)

        // Driving parallel 25 m East outside the 16 m gate width MUST be rejected!
        let parallelA = TimedTrackSample(timestamp: t0, coordinate: proj.toGeodetic(ENUCoordinate(east: 25.0, north: 45.0, up: 0.0)), speedMPS: 20.0, headingDegrees: 0.0)
        let parallelB = TimedTrackSample(timestamp: t0.addingTimeInterval(1.0), coordinate: proj.toGeodetic(ENUCoordinate(east: 25.0, north: 65.0, up: 0.0)), speedMPS: 20.0, headingDegrees: 0.0)
        XCTAssertNil(GeodesicGateDetector.detectCrossing(from: parallelA, to: parallelB, gate: gate))
    }

    func testSegmentRunTimingBestTheoreticalDeltaAndExports() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        func pt(_ n: Double) -> GeoCoordinate { proj.toGeodetic(ENUCoordinate(east: 0.0, north: n, up: 0.0)) }

        let segment = Segment(
            name: "Montée Test",
            startGate: GeodesicGateDetector.makePerpendicularGate(label: "Départ", center: pt(10.0), headingDegrees: 0.0),
            splitGates: [GeodesicGateDetector.makePerpendicularGate(label: "Inter 1", center: pt(110.0), headingDegrees: 0.0)],
            finishGate: GeodesicGateDetector.makePerpendicularGate(label: "Arrivée", center: pt(210.0), headingDegrees: 0.0),
            nominalLengthMeters: 200.0
        )

        func simulateRun(vFirstHalf: Double, vSecondHalf: Double) -> SegmentRun? {
            var timer = SegmentTimerEngine(segment: segment)
            var t = Date(timeIntervalSince1970: 2_000_000.0)
            var pos = 0.0
            for _ in 0..<40 {
                let v = pos < 110.0 ? vFirstHalf : vSecondHalf
                let state = timer.ingest(TimedTrackSample(timestamp: t, coordinate: pt(pos), speedMPS: v, headingDegrees: 0.0, aLatMPS2: 4.9))
                if case .finished(let run) = state {
                    return run
                }
                pos += v * 0.5
                t = t.addingTimeInterval(0.5)
            }
            return nil
        }

        // Run 1: fast sector 1 (25 m/s -> 4.0s), slow sector 2 (20 m/s -> 5.0s) => 9.0 s
        // Run 2: slow sector 1 (20 m/s -> 5.0s), fast sector 2 (25 m/s -> 4.0s) => 9.0 s
        // Best Theoretical = 4.0 + 4.0 = 8.0 s (< PB 9.0 s)!
        guard let run1 = simulateRun(vFirstHalf: 25.0, vSecondHalf: 20.0),
              let run2 = simulateRun(vFirstHalf: 20.0, vSecondHalf: 25.0) else {
            return XCTFail("Simulated runs failed to finish")
        }

        XCTAssertEqual(run1.totalTimeSeconds, 9.0, accuracy: 0.25)
        XCTAssertEqual(run1.splitTimesSeconds.count, 1)

        let summary = SegmentTimerEngine.summarize(runs: [run1, run2], splitCount: 1)
        XCTAssertEqual(summary.totalRuns, 2)
        XCTAssertLessThan(summary.bestTheoreticalTimeSeconds ?? 99.0, (summary.personalBestTimeSeconds ?? 0.0) - 0.5)

        // Compare Run 1 vs Run 2 at s = 100 m (Run 1 was faster on sector 1 -> negative delta!)
        let comp = SegmentTimerEngine.compare(runA: run1, runB: run2, stepMeters: 10.0)
        let midDelta = comp.first(where: { abs($0.s - 100.0) < 1.0 })?.deltaTimeSeconds ?? 0.0
        XCTAssertLessThan(midDelta, -0.5)

        // Verify CSV, GPX, and VBO exports
        let csv = TelemetryExporter.exportCSV(run: run1)
        XCTAssertTrue(csv.hasPrefix("time_s,distance_m,latitude"))
        let gpx = TelemetryExporter.exportGPX(run: run1, segmentName: segment.name)
        XCTAssertTrue(gpx.contains("<trkpt"))
        let vbo = TelemetryExporter.exportVBO(run: run1, segmentName: segment.name)
        XCTAssertTrue(vbo.contains("[header]") && vbo.contains("[data]"))
    }

    func testGhostPoseInterpolationManualStartStopAndSectorSummaries() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        func pt(_ n: Double) -> GeoCoordinate { proj.toGeodetic(ENUCoordinate(east: 0.0, north: n, up: 0.0)) }

        let segment = Segment(
            name: "Secteurs Test",
            startGate: GeodesicGateDetector.makePerpendicularGate(label: "Départ", center: pt(0.0), headingDegrees: 0.0),
            splitGates: [
                GeodesicGateDetector.makePerpendicularGate(label: "S1", center: pt(100.0), headingDegrees: 0.0),
                GeodesicGateDetector.makePerpendicularGate(label: "S2", center: pt(200.0), headingDegrees: 0.0),
            ],
            finishGate: GeodesicGateDetector.makePerpendicularGate(label: "Arrivée", center: pt(300.0), headingDegrees: 0.0),
            nominalLengthMeters: 300.0
        )

        let t0 = Date(timeIntervalSince1970: 3_000_000.0)
        var timer = SegmentTimerEngine(segment: segment)
        _ = timer.manualStart(at: TimedTrackSample(timestamp: t0, coordinate: pt(10.0), speedMPS: 20.0, headingDegrees: 0.0))
        XCTAssertTrue(timer.isRunning)

        // Advance across S1 gate (100 m)
        _ = timer.ingest(TimedTrackSample(timestamp: t0.addingTimeInterval(5.0), coordinate: pt(110.0), speedMPS: 20.0, headingDegrees: 0.0))
        let sectors = timer.sectorSummaries()
        XCTAssertEqual(sectors.count, 3)
        if case .completed(let dur, _, _) = sectors[0].state {
            XCTAssertGreaterThan(dur, 3.0)
        } else {
            XCTFail("Expected S1 completed, got \(sectors[0].state)")
        }
        XCTAssertEqual(sectors[1].state, .active)
        XCTAssertEqual(sectors[2].state, .pending)

        // Manual stop before Finish gate
        let finished = timer.manualFinish(at: TimedTrackSample(timestamp: t0.addingTimeInterval(8.0), coordinate: pt(170.0), speedMPS: 20.0, headingDegrees: 0.0))
        guard case .finished(let run) = finished else {
            return XCTFail("Expected manualFinish to return .finished")
        }
        XCTAssertEqual(run.totalTimeSeconds, 8.0, accuracy: 0.01)

        // Ghost pose interpolation at mid-run
        let ghost = SegmentTimerEngine.interpolateGhostPose(atElapsedSeconds: 4.0, in: run.samples)
        XCTAssertNotNil(ghost)
        XCTAssertEqual(ghost?.distanceMeters ?? -1.0, 80.0, accuracy: 15.0)
        let ghostHeading = ghost?.headingDegrees ?? -1.0
        let northError = min(abs(ghostHeading), abs(360.0 - ghostHeading))
        XCTAssertLessThan(northError, 5.0)
    }
}
