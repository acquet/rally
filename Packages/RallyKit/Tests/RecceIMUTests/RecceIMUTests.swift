import CoreGeo
import Foundation
import RecceIMU
import XCTest

final class RecceIMUTests: XCTestCase {
    func testDetectsSharpBumpAndRejectsDoorSlamAtLowSpeed() {
        var analyzer = RecceRoadAnalyzer()
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // 1. Door slam at 0.5 m/s with huge vertical shock -> MUST be rejected!
        var doorSlamDetected = false
        for i in 0..<25 {
            let shock = (i == 10) ? 12.0 : 0.0
            let obs = analyzer.ingest(RecceIMUSample(
                timestamp: t0.addingTimeInterval(Double(i) * 0.02),
                coordinate: origin,
                speedMPS: 0.5,
                aVertMPS2: shock
            ))
            if obs != nil { doorSlamDetected = true }
        }
        XCTAssertFalse(doorSlamDetected, "Door slam while stationary must be rejected")

        // 2. Crisp road bump at 18 m/s -> MUST be detected!
        analyzer.reset()
        var detected: [RecceObservation] = []
        for i in 0..<100 {
            let dt = Double(i) * 0.02
            let pos = proj.toGeodetic(ENUCoordinate(east: 0, north: 18.0 * dt, up: 0))
            // Short 4-sample upward impact (~80 ms) at i = 50..53
            let aVert: Double = (50...53).contains(i) ? 9.5 : 0.0
            if let obs = analyzer.ingest(RecceIMUSample(
                timestamp: t0.addingTimeInterval(dt),
                coordinate: pos,
                speedMPS: 18.0,
                aVertMPS2: aVert
            )) {
                detected.append(obs)
            }
        }
        XCTAssertTrue(detected.contains(where: { $0.type == .bump }), "Expected .bump detection on crisp impact at 18 m/s")
    }

    func testRollingIRIRoughnessProxyFlagsExtendedRoughRoad() {
        var analyzer = RecceRoadAnalyzer()
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        let t0 = Date(timeIntervalSince1970: 2_000_000)

        var roughFound = false
        // 6 seconds at 20 m/s (= 120 m): washboard oscillation for first 4 s (80 m), then smooth asphalt for 2 s
        for i in 0..<300 {
            let dt = Double(i) * 0.02
            let pos = proj.toGeodetic(ENUCoordinate(east: 0, north: 20.0 * dt, up: 0))
            // 5 Hz washboard vertical vibration (4.5 m/s² amplitude -> RMS ~3.2 m/s² -> IRI proxy ~16 > 14!)
            let aVert = dt < 4.0 ? 4.5 * sin(2.0 * .pi * 5.0 * dt) : 0.0
            if let obs = analyzer.ingest(RecceIMUSample(
                timestamp: t0.addingTimeInterval(dt),
                coordinate: pos,
                speedMPS: 20.0,
                aVertMPS2: aVert
            )), obs.type == .roughRoad {
                roughFound = true
            }
        }
        XCTAssertTrue(roughFound, "Extended washboard vibration should trigger .roughRoad hazard")
    }

    func testMultiPassDBSCANBoostsConfidenceAndMarksVerified() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)

        // Two passes observing the same bump 4 m apart + one isolated unverified bump 120 m away
        let pass1 = RecceObservation(
            type: .bump,
            severity: .medium,
            coordinate: proj.toGeodetic(ENUCoordinate(east: 0, north: 50.0, up: 0)),
            peakAccelMPS2: 7.2,
            speedAtImpactMPS: 18.0
        )
        let pass2 = RecceObservation(
            type: .bump,
            severity: .high,
            coordinate: proj.toGeodetic(ENUCoordinate(east: 1.0, north: 54.0, up: 0)),
            peakAccelMPS2: 8.6,
            speedAtImpactMPS: 21.0
        )
        let isolated = RecceObservation(
            type: .bump,
            severity: .low,
            coordinate: proj.toGeodetic(ENUCoordinate(east: 0, north: 180.0, up: 0)),
            peakAccelMPS2: 5.0,
            speedAtImpactMPS: 16.0
        )

        let clustered = RecceMultiPassClusterer.cluster(observations: [pass1, pass2, isolated], epsMeters: 8.0)
        XCTAssertEqual(clustered.count, 2)

        let verifiedBump = clustered.first(where: \.verified)
        let singleBump = clustered.first(where: { !$0.verified })
        XCTAssertNotNil(verifiedBump)
        XCTAssertNotNil(singleBump)
        XCTAssertGreaterThan(verifiedBump?.confidence ?? 0.0, 0.80)
        XCTAssertLessThan(singleBump?.confidence ?? 1.0, 0.70)
        XCTAssertEqual(verifiedBump?.severity, .high)
    }
}
