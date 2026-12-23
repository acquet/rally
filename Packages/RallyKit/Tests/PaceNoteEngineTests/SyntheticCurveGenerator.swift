import CoreGeo
import Foundation

/// Deterministic synthetic track generator using 4th-order Runge-Kutta (RK4)
/// integration of analytical curvature `kappa(s)` and elevation `z(s)` functions.
enum SyntheticCurveGenerator {
    static func integrate(
        totalLength: Double,
        step: Double = 2.0,
        surface: SurfaceType = .asphalt,
        crossSlope: Double? = nil,
        kappa: (Double) -> Double,
        elevation: (Double) -> Double = { _ in 100.0 }
    ) -> [ENUTrackSample] {
        var pts: [ENUTrackSample] = []
        var east = 0.0
        var north = 0.0
        var theta = Double.pi / 2.0 // Initial heading: North (+N)
        var s = 0.0

        while s <= totalLength + 1e-6 {
            let z = elevation(s)
            pts.append(ENUTrackSample(
                s: s,
                east: east,
                north: north,
                up: z,
                rawUp: z,
                surface: surface,
                crossSlope: crossSlope
            ))

            let k1 = kappa(s)
            let k2 = kappa(s + 0.5 * step)
            let k3 = kappa(s + 0.5 * step)
            let k4 = kappa(s + step)

            let tMid1 = theta + 0.5 * step * k1
            let tMid2 = theta + 0.5 * step * k2
            let tEnd = theta + step * k3

            east += (step / 6.0) * (cos(theta) + 2.0 * cos(tMid1) + 2.0 * cos(tMid2) + cos(tEnd))
            north += (step / 6.0) * (sin(theta) + 2.0 * sin(tMid1) + 2.0 * sin(tMid2) + sin(tEnd))
            theta += (step / 6.0) * (k1 + 2.0 * k2 + 2.0 * k3 + k4)
            s += step
        }
        return pts
    }

    /// Pure circular arc of radius `radius`, turning `angleDegrees` left or right,
    /// flanked by straight lead-in and lead-out segments.
    static func pureArc(
        radius: Double,
        angleDegrees: Double,
        left: Bool,
        leadIn: Double = 80.0,
        leadOut: Double = 80.0,
        step: Double = 2.0,
        surface: SurfaceType = .asphalt,
        crossSlope: Double? = nil,
        elevation: (Double) -> Double = { _ in 100.0 }
    ) -> [ENUTrackSample] {
        let sign = left ? 1.0 : -1.0
        let arcLen = radius * (angleDegrees * .pi / 180.0)
        let total = leadIn + arcLen + leadOut
        return integrate(
            totalLength: total,
            step: step,
            surface: surface,
            crossSlope: crossSlope,
            kappa: { s in
                if s >= leadIn && s <= leadIn + arcLen {
                    return sign / radius
                }
                return 0.0
            },
            elevation: elevation
        )
    }

    /// Clothoid tightening corner: curvature ramps linearly from `1/startRadius` to `1/endRadius`.
    static func clothoidTightening(
        startRadius: Double = 85.0,
        endRadius: Double = 22.0,
        left: Bool = false
    ) -> [ENUTrackSample] {
        let sign = left ? 1.0 : -1.0
        return integrate(totalLength: 260.0, step: 2.0) { s in
            guard s >= 60.0 && s <= 190.0 else { return 0.0 }
            let kStart = 1.0 / startRadius
            let kEnd = 1.0 / endRadius
            if s < 75.0 {
                return sign * ((s - 60.0) / 15.0) * kStart
            }
            if s < 175.0 {
                let u = (s - 75.0) / 100.0
                return sign * (kStart + u * (kEnd - kStart))
            }
            return sign * ((190.0 - s) / 15.0) * kEnd
        }
    }

    /// Clothoid opening corner: tight entry `startRadius` progressively opening to `endRadius`.
    static func clothoidOpening(
        startRadius: Double = 22.0,
        endRadius: Double = 85.0,
        left: Bool = true
    ) -> [ENUTrackSample] {
        let sign = left ? 1.0 : -1.0
        return integrate(totalLength: 260.0, step: 2.0) { s in
            guard s >= 60.0 && s <= 190.0 else { return 0.0 }
            let kStart = 1.0 / startRadius
            let kEnd = 1.0 / endRadius
            if s < 75.0 {
                return sign * ((s - 60.0) / 15.0) * kStart
            }
            if s < 175.0 {
                let u = (s - 75.0) / 100.0
                return sign * (kStart + u * (kEnd - kStart))
            }
            return sign * ((190.0 - s) / 15.0) * kEnd
        }
    }

    /// Double-apex corner: two curvature maxima separated by a brief partial easing.
    static func doubleApex(left: Bool = true) -> [ENUTrackSample] {
        let sign = left ? 1.0 : -1.0
        return integrate(totalLength: 280.0, step: 2.0) { s in
            let p1 = (1.0 / 32.0) * exp(-pow((s - 95.0) / 20.0, 2.0))
            let p2 = (1.0 / 32.0) * exp(-pow((s - 170.0) / 20.0, 2.0))
            let base = (1.0 / 95.0) * exp(-pow((s - 132.5) / 45.0, 2.0))
            return sign * (p1 + p2 + base)
        }
    }

    /// Tight S-bend / chicane: Left R=35 m immediately into Right R=35 m.
    static func tightSBend(radius: Double = 35.0, gap: Double = 8.0) -> [ENUTrackSample] {
        let firstStart = 60.0
        let firstEnd = 115.0
        let secondStart = firstEnd + gap
        let secondEnd = secondStart + 55.0
        return integrate(totalLength: secondEnd + 70.0, step: 2.0) { s in
            if s >= firstStart && s <= firstEnd {
                return (1.0 / radius) * sin(.pi * (s - firstStart) / (firstEnd - firstStart))
            }
            if s >= secondStart && s <= secondEnd {
                return -(1.0 / radius) * sin(.pi * (s - secondStart) / (secondEnd - secondStart))
            }
            return 0.0
        }
    }

    /// Straight road with a smooth parabolic/tanh crest (convex hilltop).
    static func parabolicCrest(
        totalLength: Double = 320.0,
        crestCenter: Double = 160.0,
        uphillSlope: Double = 0.08,
        downhillSlope: Double = -0.09,
        transitionHalfWidth: Double = 12.0
    ) -> [ENUTrackSample] {
        // Integrate smooth tanh slope transition: z''(crestCenter) = (downhill - uphill) / (2 * w)
        var pts: [ENUTrackSample] = []
        let step = 2.0
        var z = 100.0
        var s = 0.0
        while s <= totalLength + 1e-6 {
            pts.append(ENUTrackSample(s: s, east: 0, north: s, up: z, rawUp: z))
            let sl0 = uphillSlope + (downhillSlope - uphillSlope) * 0.5 * (1.0 + tanh((s - crestCenter) / transitionHalfWidth))
            let sl1 = uphillSlope + (downhillSlope - uphillSlope) * 0.5 * (1.0 + tanh((s + step - crestCenter) / transitionHalfWidth))
            z += 0.5 * (sl0 + sl1) * step
            s += step
        }
        return pts
    }

    /// Straight road with a concave compression dip (downhill into uphill).
    static func compressionDip(
        totalLength: Double = 320.0,
        dipCenter: Double = 160.0
    ) -> [ENUTrackSample] {
        parabolicCrest(
            totalLength: totalLength,
            crestCenter: dipCenter,
            uphillSlope: -0.07,
            downhillSlope: 0.08,
            transitionHalfWidth: 11.0
        )
    }

    /// Straight sloped road (+5%) with a localized cosine speed bump (height 0.12 m, total width 7 m).
    static func speedBumpOnSlope(
        bumpCenter: Double = 100.0,
        bumpHeight: Double = 0.12,
        bumpHalfWidth: Double = 3.5,
        roadSlope: Double = 0.05
    ) -> [ENUTrackSample] {
        var pts: [ENUTrackSample] = []
        for k in 0...100 {
            let s = Double(k) * 2.0
            var z = 100.0 + roadSlope * s
            let dist = abs(s - bumpCenter)
            if dist < bumpHalfWidth {
                z += bumpHeight * 0.5 * (1.0 + cos(.pi * dist / bumpHalfWidth))
            }
            pts.append(ENUTrackSample(s: s, east: 0, north: s, up: z, rawUp: z))
        }
        return pts
    }
}
