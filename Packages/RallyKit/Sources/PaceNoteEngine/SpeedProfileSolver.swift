import CoreGeo
import Foundation

// MARK: - Braking Analysis Summary

public struct CornerBrakingSummary: Hashable, Sendable {
    public var entrySpeedMPS: Double
    public var apexTargetSpeedMPS: Double
    public var brakingLevel: BrakingLevel
    public var brakingDistanceMeters: Double

    public init(
        entrySpeedMPS: Double,
        apexTargetSpeedMPS: Double,
        brakingLevel: BrakingLevel,
        brakingDistanceMeters: Double
    ) {
        self.entrySpeedMPS = entrySpeedMPS
        self.apexTargetSpeedMPS = apexTargetSpeedMPS
        self.brakingLevel = brakingLevel
        self.brakingDistanceMeters = brakingDistanceMeters
    }
}

// MARK: - Forward-Backward Speed Profile Solver

/// Computes a dynamically feasible target speed profile along a route using:
/// 1. Closed-form vertical-coupled lateral limit (crest unloading + capped dip compression + banking + surface grip).
/// 2. Backward braking integration with Kamm friction ellipse & exact slope gravity (`+ g sin(alpha)`).
/// 3. Forward acceleration integration with engine power curve, traction limit, Kamm ellipse & aero drag.
public enum SpeedProfileSolver {
    public static let gravity: Double = 9.80665
    private static let maxNormalLoadMultiplier: Double = 1.30
    private static let minNormalLoadMultiplier: Double = 0.20

    public static func solve(
        samples: [RoadSample],
        vehicle: VehicleProfile = .sportRoadCar,
        grip: GripProfile = .dryAsphalt,
        initialSpeedMPS: Double? = nil
    ) -> [SpeedProfilePoint] {
        let n = samples.count
        guard n > 0 else { return [] }

        // 1. Steady-state lateral + crest speed ceiling v_lat(s)
        var vLat = [Double](repeating: vehicle.maxSpeedMPS, count: n)
        var muLatEffArray = [Double](repeating: grip.baseMuLateral, count: n)
        var muLongEffArray = [Double](repeating: grip.baseMuLongitudinal, count: n)

        for i in 0..<n {
            let sample = samples[i]
            let surfaceFactor = sample.surface.gripMultiplier
            var muLat = grip.baseMuLateral * surfaceFactor * grip.safetyMarginFactor
            let muLong = grip.baseMuLongitudinal * surfaceFactor * grip.safetyMarginFactor

            // Apply driver lateral comfort ceiling if configured (learned or manual)
            if let comfortG = vehicle.lateralComfortG {
                muLat = min(muLat, max(0.25, comfortG))
            }

            // Apply cross-slope banking if available and curving
            let bankedMuLat = effectiveBankedFriction(
                mu: muLat,
                curvature: sample.curvature,
                crossSlopeRadians: sample.crossSlope
            )
            muLatEffArray[i] = bankedMuLat
            muLongEffArray[i] = muLong

            let slope = sample.slope
            let cosAlpha = 1.0 / sqrt(1.0 + slope * slope)
            let absKappa = abs(sample.curvature)
            let zpp = sample.verticalCurvature

            // Closed-form solution for: v^2 * |kappa| <= mu_eff * (g cos(alpha) + v^2 * z'')
            // Cap positive z'' (dip boost) so tire load sensitivity / suspension bottoming never yields infinite grip.
            let zppForCorner = min(zpp, 0.0025)
            let denom = absKappa - bankedMuLat * zppForCorner
            var vCorner = vehicle.maxSpeedMPS
            if denom > 1e-6 {
                vCorner = sqrt((bankedMuLat * gravity * cosAlpha) / denom)
            }

            // Crest unloading cap (even on a straight road): keep normal load >= minNormalLoadG * g
            var vCrest = vehicle.maxSpeedMPS
            if zpp < -1e-6 {
                let allowedUnloading = max(0.0, gravity * (cosAlpha - grip.minNormalLoadG))
                vCrest = sqrt(allowedUnloading / (-zpp))
            }

            vLat[i] = max(2.0, min(vehicle.maxSpeedMPS, vCorner, vCrest))
        }

        // 2. Backward pass (braking constraints from upcoming slower sections)
        var vBack = vLat
        if n >= 2 {
            for i in stride(from: n - 2, through: 0, by: -1) {
                let ds = max(0.0, samples[i + 1].s - samples[i].s)
                if ds <= 1e-6 {
                    vBack[i] = min(vBack[i], vBack[i + 1])
                    continue
                }

                let vNext = vBack[i + 1]
                let midSlope = 0.5 * (samples[i].slope + samples[i + 1].slope)
                let midZpp = 0.5 * (samples[i].verticalCurvature + samples[i + 1].verticalCurvature)
                let midAbsK = 0.5 * (abs(samples[i].curvature) + abs(samples[i + 1].curvature))
                let muLat = 0.5 * (muLatEffArray[i] + muLatEffArray[i + 1])
                let muLong = 0.5 * (muLongEffArray[i] + muLongEffArray[i + 1])

                let hyp = sqrt(1.0 + midSlope * midSlope)
                let sinAlpha = midSlope / hyp
                let cosAlpha = 1.0 / hyp

                let gEff = clampedEffectiveGravity(cosAlpha: cosAlpha, speedMPS: vNext, zpp: midZpp)
                let ayMax = max(0.1, muLat * gEff)
                let ayUsed = vNext * vNext * midAbsK
                let rhoY = min(1.0, ayUsed / ayMax)
                let kammLongFraction = sqrt(max(0.0, 1.0 - rhoY * rhoY))

                let aBrakeTire = min(vehicle.maxBrakeDecelMPS2, muLong * gEff) * kammLongFraction
                let aDrag = vehicle.aeroDragFactor * vNext * vNext

                // Physics sign check: uphill (sinAlpha > 0) ASSISTS braking (+ g sinAlpha);
                // downhill (sinAlpha < 0) REDUCES net braking capability.
                let aDecelAvailable = max(0.0, aBrakeTire + gravity * sinAlpha + aDrag)
                let vCandidate = sqrt(vNext * vNext + 2.0 * aDecelAvailable * ds)
                vBack[i] = min(vLat[i], vCandidate)
            }
        }

        // 3. Forward pass (acceleration constraints)
        var vTarget = vBack
        if let startV = initialSpeedMPS {
            vTarget[0] = min(vBack[0], max(0.0, startV))
        }
        if n >= 2 {
            for i in 0..<(n - 1) {
                let ds = max(0.0, samples[i + 1].s - samples[i].s)
                if ds <= 1e-6 {
                    vTarget[i + 1] = min(vBack[i + 1], vTarget[i])
                    continue
                }

                let vCur = vTarget[i]
                let midSlope = 0.5 * (samples[i].slope + samples[i + 1].slope)
                let midZpp = 0.5 * (samples[i].verticalCurvature + samples[i + 1].verticalCurvature)
                let midAbsK = 0.5 * (abs(samples[i].curvature) + abs(samples[i + 1].curvature))
                let muLat = 0.5 * (muLatEffArray[i] + muLatEffArray[i + 1])
                let muLong = 0.5 * (muLongEffArray[i] + muLongEffArray[i + 1])

                let hyp = sqrt(1.0 + midSlope * midSlope)
                let sinAlpha = midSlope / hyp
                let cosAlpha = 1.0 / hyp

                let gEff = clampedEffectiveGravity(cosAlpha: cosAlpha, speedMPS: vCur, zpp: midZpp)
                let ayMax = max(0.1, muLat * gEff)
                let ayUsed = vCur * vCur * midAbsK
                let rhoY = min(1.0, ayUsed / ayMax)
                let kammLongFraction = sqrt(max(0.0, 1.0 - rhoY * rhoY))

                let aTraction = min(vehicle.maxDriveAccelMPS2, muLong * gEff) * kammLongFraction
                let aPower = vehicle.wheelPowerWatts / (vehicle.massKg * max(vCur, 7.0))
                let aDrive = min(aTraction, aPower)
                let aDrag = vehicle.aeroDragFactor * vCur * vCur

                // Uphill (sinAlpha > 0) opposes acceleration (- g sinAlpha); downhill helps.
                let aNet = aDrive - gravity * sinAlpha - aDrag
                let vSquared = max(1.0, vCur * vCur + 2.0 * aNet * ds)
                vTarget[i + 1] = min(vBack[i + 1], sqrt(vSquared))
            }
        }

        // 4. Assemble SpeedProfilePoint array with recommended longitudinal/lateral accels and suggested gear
        var result: [SpeedProfilePoint] = []
        result.reserveCapacity(n)
        for i in 0..<n {
            let v = vTarget[i]
            let ax: Double
            if i + 1 < n {
                let ds = max(1e-6, samples[i + 1].s - samples[i].s)
                ax = (vTarget[i + 1] * vTarget[i + 1] - v * v) / (2.0 * ds)
            } else if i > 0 {
                let ds = max(1e-6, samples[i].s - samples[i - 1].s)
                ax = (v * v - vTarget[i - 1] * vTarget[i - 1]) / (2.0 * ds)
            } else {
                ax = 0.0
            }
            let ay = v * v * abs(samples[i].curvature)
            let gear = suggestedGear(forSpeedMPS: v, vehicle: vehicle)

            result.append(SpeedProfilePoint(
                s: samples[i].s,
                vLatLimitMPS: vLat[i],
                vTargetMPS: v,
                axRecommendedMPS2: ax,
                ayExpectedMPS2: ay,
                suggestedGear: gear
            ))
        }
        return result
    }

    /// Evaluates braking intensity and braking zone length leading into a corner.
    public static func analyzeCornerBraking(
        startIndex: Int,
        apexIndex: Int,
        endIndex: Int,
        speedProfile: [SpeedProfilePoint]
    ) -> CornerBrakingSummary {
        guard !speedProfile.isEmpty else {
            return CornerBrakingSummary(
                entrySpeedMPS: 0,
                apexTargetSpeedMPS: 0,
                brakingLevel: .none,
                brakingDistanceMeters: 0
            )
        }
        let lo = max(0, min(startIndex, speedProfile.count - 1))
        let hi = max(lo, min(endIndex, speedProfile.count - 1))
        let apexIdx = max(lo, min(apexIndex, hi))

        // Minimum target speed across the corner
        var vApex = speedProfile[apexIdx].vTargetMPS
        for i in lo...hi {
            vApex = min(vApex, speedProfile[i].vTargetMPS)
        }

        // Scan backward up to 180 m before apex to find pre-braking approach speed and peak deceleration
        let sApex = speedProfile[apexIdx].s
        var peakDecel = 0.0
        var vEntry = vApex
        var brakingStartS = sApex
        var inBrakingZone = false

        var idx = apexIdx
        while idx >= 0 && (sApex - speedProfile[idx].s) <= 180.0 {
            let pt = speedProfile[idx]
            if pt.vTargetMPS > vEntry {
                vEntry = pt.vTargetMPS
            }
            if pt.axRecommendedMPS2 < -0.6 {
                inBrakingZone = true
                brakingStartS = pt.s
                peakDecel = max(peakDecel, -pt.axRecommendedMPS2)
            } else if inBrakingZone && pt.axRecommendedMPS2 > -0.2 {
                break
            }
            idx -= 1
        }

        let speedDrop = max(0.0, vEntry - vApex)
        let brakingDist = max(0.0, sApex - brakingStartS)

        let level: BrakingLevel
        if (speedDrop >= 11.0 && peakDecel >= 4.5) || (peakDecel >= 6.0 && speedDrop >= 7.0) {
            level = .hardBrake
        } else if (speedDrop >= 5.0 && peakDecel >= 2.6) || (peakDecel >= 3.5 && speedDrop >= 3.5) {
            level = .brake
        } else if speedDrop >= 2.0 || peakDecel >= 1.5 {
            level = .lift
        } else {
            level = .none
        }

        return CornerBrakingSummary(
            entrySpeedMPS: vEntry,
            apexTargetSpeedMPS: vApex,
            brakingLevel: level,
            brakingDistanceMeters: brakingDist
        )
    }

    /// Maps target speed to a gear index (1-based) using the vehicle's gear speed upper bounds.
    public static func suggestedGear(forSpeedMPS speed: Double, vehicle: VehicleProfile) -> Int? {
        guard !vehicle.gearSpeedUpperBoundsMPS.isEmpty else { return nil }
        for (idx, upper) in vehicle.gearSpeedUpperBoundsMPS.enumerated() {
            if speed <= upper {
                return idx + 1
            }
        }
        return vehicle.gearSpeedUpperBoundsMPS.count
    }

    // MARK: - Private Physics Helpers

    private static func clampedEffectiveGravity(cosAlpha: Double, speedMPS: Double, zpp: Double) -> Double {
        let raw = gravity * cosAlpha + speedMPS * speedMPS * zpp
        return min(maxNormalLoadMultiplier * gravity, max(minNormalLoadMultiplier * gravity, raw))
    }

    private static func effectiveBankedFriction(
        mu: Double,
        curvature: Double,
        crossSlopeRadians: Double?
    ) -> Double {
        guard let cross = crossSlopeRadians, abs(curvature) > 1e-5 else { return mu }
        // Convention: crossSlope > 0 tilts down toward left => favorable for left turn (curvature > 0),
        // off-camber for right turn (curvature < 0).
        let signedBank = (curvature >= 0.0 ? 1.0 : -1.0) * cross
        let clampedBank = min(0.26, max(-0.26, signedBank)) // clamp to +/- 15 deg
        let tanPhi = tan(clampedBank)
        let denom = max(0.25, 1.0 - mu * tanPhi)
        let effective = (mu + tanPhi) / denom
        return max(0.15, min(mu * 1.45, effective))
    }
}
