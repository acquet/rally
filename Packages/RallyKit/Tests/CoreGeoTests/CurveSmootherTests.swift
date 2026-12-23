import CoreGeo
import Foundation
import XCTest

final class CurveSmootherTests: XCTestCase {
    private func makeCircularArcTrack(
        radius: Double,
        angleDegrees: Double,
        left: Bool = true,
        leadIn: Double = 80.0,
        leadOut: Double = 80.0,
        step: Double = 2.0,
        noiseAmplitude: Double = 0.0
    ) -> [ENUTrackSample] {
        var pts: [ENUTrackSample] = []
        var y = 0.0
        while y < leadIn {
            pts.append(ENUTrackSample(s: 0, east: 0, north: y, up: 100.0))
            y += step
        }

        let angRad = angleDegrees * .pi / 180.0
        let sign = left ? 1.0 : -1.0
        let cx = -sign * radius
        let cy = leadIn
        let arcLen = radius * angRad
        let nArc = max(4, Int((arcLen / step).rounded()))

        for i in 0...nArc {
            let theta = (Double(i) / Double(nArc)) * angRad
            let px = cx + (left ? radius * cos(theta) : -radius * cos(theta))
            let py = cy + radius * sin(theta)
            pts.append(ENUTrackSample(s: 0, east: px, north: py, up: 100.0))
        }

        let last = pts[pts.count - 1]
        let tx = -sign * sin(angRad)
        let ty = cos(angRad)
        var d = step
        while d <= leadOut {
            pts.append(ENUTrackSample(s: 0, east: last.east + tx * d, north: last.north + ty * d, up: 100.0))
            d += step
        }

        if noiseAmplitude > 0.0 {
            // Deterministic LCG jitter (reproducible across all platforms)
            var state: UInt64 = 42_1337
            func nextUnit() -> Double {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let frac = Double((state >> 33) & 0x7FFF_FFFF) / Double(0x7FFF_FFFF)
                return (frac * 2.0) - 1.0
            }
            for i in 1..<(pts.count - 1) {
                pts[i].east += nextUnit() * noiseAmplitude
                pts[i].north += nextUnit() * noiseAmplitude
            }
        }
        return pts
    }

    func testPureCircularArcRadiusRecoveryBothModes() {
        let cases: [(radius: Double, angle: Double)] = [
            (10.0, 180.0),
            (25.0, 90.0),
            (45.0, 75.0),
            (110.0, 45.0),
        ]

        for testCase in cases {
            let raw = makeCircularArcTrack(radius: testCase.radius, angleDegrees: testCase.angle, left: true)
            let resampled = PolylineResampler.resampleENU(raw, stepMeters: 2.0)

            for mode in [SmoothingMode.fast, SmoothingMode.highPrecision] {
                let smoothed = CurveSmoother.analyze(resampled: resampled, mode: mode)
                let kPeak = smoothed.map(\.curvature).max() ?? 0.0
                let active = smoothed.map(\.curvature).filter { $0 > 0.65 * kPeak }.sorted()
                XCTAssertFalse(active.isEmpty, "Active curvature should be detected for R=\(testCase.radius)")
                let kMedian = active[active.count / 2]
                let estimatedRadius = 1.0 / kMedian
                let relativeError = abs(estimatedRadius - testCase.radius) / testCase.radius

                XCTAssertLessThan(
                    relativeError,
                    0.08,
                    "Mode \(mode) radius error too large for R=\(testCase.radius): got \(estimatedRadius)"
                )

                // Straight lead-in (first 45 m) must have near-zero curvature
                let straightMaxK = smoothed.filter { $0.s < 45.0 }.map { abs($0.curvature) }.max() ?? 0.0
                XCTAssertLessThan(straightMaxK, 0.0025, "False curvature on straight lead-in for mode \(mode)")
            }
        }
    }

    func testHighPrecisionSmootherRejectsOSMVertexNoise() {
        let noisyRaw = makeCircularArcTrack(
            radius: 45.0,
            angleDegrees: 75.0,
            left: true,
            step: 6.0,
            noiseAmplitude: 0.7
        )
        let resampled = PolylineResampler.resampleENU(noisyRaw, stepMeters: 2.0)
        let smoothed = CurveSmoother.analyze(resampled: resampled, mode: .highPrecision)

        // Straight section should stay below corner entry threshold (0.0045)
        let straightMaxK = smoothed.filter { $0.s < 45.0 }.map { abs($0.curvature) }.max() ?? 0.0
        XCTAssertLessThan(straightMaxK, 0.0042, "High-precision smoother must reject straight-line OSM jitter")

        // Corner radius should remain close to 45 m
        let kPeak = smoothed.map(\.curvature).max() ?? 0.0
        let active = smoothed.map(\.curvature).filter { $0 > 0.65 * kPeak }.sorted()
        let rEst = 1.0 / active[active.count / 2]
        XCTAssertEqual(rEst, 45.0, accuracy: 8.0)
    }

    func testNaturalCubicSplineExactQuadraticDerivatives() {
        let s = stride(from: 0.0, through: 20.0, by: 1.0).map { $0 }
        let y = s.map { 0.5 * $0 * $0 + 2.0 * $0 + 3.0 } // y' = s + 2, y'' = 1
        let (first, second) = CurveSmoother.naturalCubicSplineDerivatives(s: s, values: y)

        // Interior knots (away from natural M=0 boundary condition) match analytical derivatives closely
        for i in 5..<(s.count - 5) {
            XCTAssertEqual(first[i], s[i] + 2.0, accuracy: 0.05)
            XCTAssertEqual(second[i], 1.0, accuracy: 0.05)
        }
    }
}
