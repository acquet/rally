import CoreGeo
import Foundation

/// Multi-scale vertical geometry analyzer:
/// - Macro scale (smoothed z'(s), z''(s) + vehicle speed profile): detects crests, jumps,
///   compressions (dips), and steep downhill plunges ("plonge").
/// - Micro scale (Taylor-detrended raw elevation residual, gated by `ElevationSourceQuality`):
///   detects localized speed bumps / humps without leaking slopes or macro crests.
public enum ElevationAnalyzer {
    public static func detectHazards(
        samples: [RoadSample],
        speedProfile: [SpeedProfilePoint],
        thresholds: ElevationThresholds = .default,
        quality: ElevationSourceQuality = .mediumDEM,
        provenance: [Provenance] = []
    ) -> [Hazard] {
        guard samples.count >= 5, quality != .none else { return [] }

        var hazards: [Hazard] = []
        hazards.append(contentsOf: detectMacroCrestsAndDips(
            samples: samples,
            speedProfile: speedProfile,
            thresholds: thresholds,
            provenance: provenance
        ))
        hazards.append(contentsOf: detectSteepDrops(
            samples: samples,
            thresholds: thresholds,
            provenance: provenance
        ))

        if quality.supportsMicroBumpDetection {
            hazards.append(contentsOf: detectMicroSpeedBumps(
                samples: samples,
                thresholds: thresholds,
                provenance: provenance
            ))
        }

        return hazards.sorted { $0.s < $1.s }
    }

    // MARK: - Macro Scale: Crests, Jumps & Dips

    private static func detectMacroCrestsAndDips(
        samples: [RoadSample],
        speedProfile: [SpeedProfilePoint],
        thresholds: ElevationThresholds,
        provenance: [Provenance]
    ) -> [Hazard] {
        let n = samples.count
        var az = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            // Use realistic target speed (floored at 18 m/s for crests near low-speed start/ends if desired,
            // but primarily anchored to speedProfile so hazards reflect actual dynamic speed).
            let v = i < speedProfile.count ? speedProfile[i].vTargetMPS : 25.0
            az[i] = v * v * samples[i].verticalCurvature
        }

        var results: [Hazard] = []

        // 1. Convex crests / jumps (az <= -crestUnloadingAccelMPS2)
        var i = 0
        while i < n {
            if az[i] <= -thresholds.crestUnloadingAccelMPS2 {
                let start = i
                var peakIdx = i
                var minAz = az[i]
                while i + 1 < n && az[i + 1] <= -thresholds.crestUnloadingAccelMPS2 * 0.65 {
                    i += 1
                    if az[i] < minAz {
                        minAz = az[i]
                        peakIdx = i
                    }
                }
                let end = i
                let unloading = -minAz
                let isJump = unloading >= thresholds.jumpUnloadingAccelMPS2
                let type: HazardType = isJump ? .jump : .crest
                let sev: HazardSeverity = isJump ? .high : (unloading >= 3.8 ? .medium : .low)
                let pt = samples[peakIdx]
                let span = max(4.0, samples[end].s - samples[start].s)

                if let last = results.last, (last.type == .crest || last.type == .jump),
                   (pt.s - last.s) < thresholds.minHazardSeparationMeters {
                    if sev > last.severity {
                        results[results.count - 1] = Hazard(
                            type: type,
                            severity: sev,
                            s: pt.s,
                            length: span,
                            latitude: pt.latitude,
                            longitude: pt.longitude,
                            sources: provenance,
                            confidence: 0.85
                        )
                    }
                } else {
                    results.append(Hazard(
                        type: type,
                        severity: sev,
                        s: pt.s,
                        length: span,
                        latitude: pt.latitude,
                        longitude: pt.longitude,
                        sources: provenance,
                        confidence: 0.85
                    ))
                }
            }
            i += 1
        }

        // 2. Concave dips / compressions (az >= +dipCompressionAccelMPS2)
        i = 0
        var dips: [Hazard] = []
        while i < n {
            if az[i] >= thresholds.dipCompressionAccelMPS2 {
                let start = i
                var peakIdx = i
                var maxAz = az[i]
                while i + 1 < n && az[i + 1] >= thresholds.dipCompressionAccelMPS2 * 0.65 {
                    i += 1
                    if az[i] > maxAz {
                        maxAz = az[i]
                        peakIdx = i
                    }
                }
                let end = i
                let sev: HazardSeverity = maxAz >= 5.0 ? .high : (maxAz >= 3.5 ? .medium : .low)
                let pt = samples[peakIdx]
                let span = max(4.0, samples[end].s - samples[start].s)
                if dips.last.map({ pt.s - $0.s >= thresholds.minHazardSeparationMeters }) ?? true {
                    dips.append(Hazard(
                        type: .dip,
                        severity: sev,
                        s: pt.s,
                        length: span,
                        latitude: pt.latitude,
                        longitude: pt.longitude,
                        sources: provenance,
                        confidence: 0.82
                    ))
                }
            }
            i += 1
        }

        results.append(contentsOf: dips)
        return results
    }

    // MARK: - Macro Scale: Steep Downhill Plunge ("Plonge")

    private static func detectSteepDrops(
        samples: [RoadSample],
        thresholds: ElevationThresholds,
        provenance: [Provenance]
    ) -> [Hazard] {
        let n = samples.count
        guard n >= 8 else { return [] }
        let step = max(0.5, (samples[n - 1].s - samples[0].s) / Double(n - 1))
        let lookahead = max(2, Int((24.0 / step).rounded()))
        guard lookahead < n else { return [] }

        var drops: [Hazard] = []
        var i = 0
        while i + lookahead < n {
            let s0 = samples[i].slope
            let s1 = samples[i + lookahead].slope
            let delta = s1 - s0
            if delta <= thresholds.steepDropSlopeDelta && s1 <= thresholds.minDownhillSlopeForDrop {
                let mid = i + lookahead / 2
                let pt = samples[mid]
                let sev: HazardSeverity = s1 <= -0.11 ? .high : .medium
                if drops.last.map({ pt.s - $0.s >= max(40.0, thresholds.minHazardSeparationMeters) }) ?? true {
                    drops.append(Hazard(
                        type: .steepDrop,
                        severity: sev,
                        s: pt.s,
                        length: 25.0,
                        latitude: pt.latitude,
                        longitude: pt.longitude,
                        sources: provenance,
                        confidence: 0.80
                    ))
                }
                i += lookahead
            } else {
                i += 1
            }
        }
        return drops
    }

    // MARK: - Micro Scale: Speed Bumps & Sharp Vertical Humps

    /// Uses the Taylor-compensated shoulder residual:
    ///   deltaZ(s) = z_raw(s) - 0.5*(z_raw(s - d) + z_raw(s + d)) + 0.5 * d² * z''_macro(s)
    /// This vanishes identically on flat roads, constant slopes, AND smooth parabolic crests,
    /// isolating localized 3–14 m bumps/speed bumps cleanly.
    private static func detectMicroSpeedBumps(
        samples: [RoadSample],
        thresholds: ElevationThresholds,
        provenance: [Provenance]
    ) -> [Hazard] {
        let n = samples.count
        guard n >= 10 else { return [] }
        let step = max(0.25, (samples[n - 1].s - samples[0].s) / Double(n - 1))
        guard step <= 3.5 else { return [] }

        let shoulderMeters = 7.0
        let off = max(2, Int((shoulderMeters / step).rounded()))
        guard 2 * off + 1 < n else { return [] }
        let d = Double(off) * step

        var residual = [Double](repeating: 0.0, count: n)
        for i in off..<(n - off) {
            let linearBaseline = 0.5 * (samples[i - off].rawElevation + samples[i + off].rawElevation)
            let macroCurvatureCorrection = 0.5 * d * d * samples[i].verticalCurvature
            residual[i] = samples[i].rawElevation - linearBaseline + macroCurvatureCorrection
        }

        var bumps: [Hazard] = []
        var i = off
        while i < n - off {
            if residual[i] >= thresholds.speedBumpMinHeightMeters {
                var peakIdx = i
                var peakVal = residual[i]
                var j = i
                while j + 1 < n - off && residual[j + 1] >= thresholds.speedBumpMinHeightMeters * 0.4 {
                    j += 1
                    if residual[j] > peakVal {
                        peakVal = residual[j]
                        peakIdx = j
                    }
                }
                // Measure Full Width at Half Maximum (FWHM)
                let halfMax = peakVal * 0.5
                var leftIdx = peakIdx
                while leftIdx > off && residual[leftIdx] >= halfMax {
                    leftIdx -= 1
                }
                var rightIdx = peakIdx
                while rightIdx < n - off - 1 && residual[rightIdx] >= halfMax {
                    rightIdx += 1
                }
                let fwhm = samples[rightIdx].s - samples[leftIdx].s

                if peakVal <= thresholds.speedBumpMaxHeightMeters
                    && fwhm >= thresholds.speedBumpMinWidthMeters
                    && fwhm <= thresholds.speedBumpMaxWidthMeters {
                    let pt = samples[peakIdx]
                    let sev: HazardSeverity = peakVal >= 0.13 ? .high : (peakVal >= 0.08 ? .medium : .low)
                    if bumps.last.map({ pt.s - $0.s >= thresholds.minHazardSeparationMeters }) ?? true {
                        bumps.append(Hazard(
                            type: .speedBump,
                            severity: sev,
                            s: pt.s,
                            length: fwhm,
                            latitude: pt.latitude,
                            longitude: pt.longitude,
                            sources: provenance,
                            confidence: 0.78
                        ))
                    }
                }
                i = j + 1
            } else {
                i += 1
            }
        }
        return bumps
    }
}
