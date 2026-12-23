import CoreGeo
import Foundation

/// Segments a continuous curvature profile `kappa(s)` into rally `PaceNote` corners,
/// detecting apex, double-apex, tightens/opens, late apex, long/very-long, chicanes,
/// connectors (`sur` / `et` / rounded distance), cross-linked elevation modifiers, and braking levels.
public enum CornerSegmenter {
    private struct RawCornerInterval {
        var startIndex: Int
        var endIndex: Int
        /// +1 for left (CCW), -1 for right (CW).
        var sign: Double
    }

    public static func segment(
        samples: [RoadSample],
        speedProfile: [SpeedProfilePoint],
        hazards: [Hazard],
        config: PaceNoteEngineConfig,
        vehicle: VehicleProfile,
        formatter: any PaceNoteFormatting,
        provenance: [Provenance] = []
    ) -> [PaceNote] {
        let n = samples.count
        guard n >= 3 else { return [] }

        let segCfg = config.segmentation
        let thresholds = config.radiusThresholds

        // 1. Hysteresis segmentation on signed curvature
        var rawIntervals: [RawCornerInterval] = []
        var i = 0
        while i < n {
            let k = samples[i].curvature
            if abs(k) >= segCfg.enterCurvatureThreshold {
                let sign: Double = k > 0.0 ? 1.0 : -1.0
                var start = i
                while start > 0 && (samples[start - 1].curvature * sign) >= segCfg.exitCurvatureThreshold {
                    start -= 1
                }
                var end = i
                while end + 1 < n && (samples[end + 1].curvature * sign) >= segCfg.exitCurvatureThreshold {
                    end += 1
                }
                rawIntervals.append(RawCornerInterval(startIndex: start, endIndex: end, sign: sign))
                i = end + 1
            } else {
                i += 1
            }
        }

        // 2. Merge same-direction intervals separated by tiny micro-oscillation gaps
        var merged: [RawCornerInterval] = []
        for interval in rawIntervals {
            if let last = merged.last,
               last.sign == interval.sign,
               (samples[interval.startIndex].s - samples[last.endIndex].s) < segCfg.sameDirectionMergeGapMeters {
                merged[merged.count - 1].endIndex = max(last.endIndex, interval.endIndex)
            } else {
                merged.append(interval)
            }
        }

        // 3. Extract geometry, severity, and intrinsic modifiers for each corner
        var notes: [PaceNote] = []

        for interval in merged {
            let startIdx = interval.startIndex
            let endIdx = interval.endIndex
            let arcLength = samples[endIdx].s - samples[startIdx].s
            guard arcLength >= segCfg.minArcLengthMeters else { continue }

            // Integrate total turning deflection angle Δθ = ∫ |κ(s)| ds
            var totalAngleRad = 0.0
            for j in startIdx..<endIdx {
                let ds = samples[j + 1].s - samples[j].s
                totalAngleRad += 0.5 * (abs(samples[j].curvature) + abs(samples[j + 1].curvature)) * ds
            }
            let totalAngleDeg = totalAngleRad * 180.0 / .pi
            guard totalAngleDeg >= segCfg.minTotalAngleDegrees else { continue }

            // Curvature samples across the corner
            let ks = (startIdx...endIdx).map { abs(samples[$0].curvature) }
            guard let maxK = ks.max(), maxK > 1e-6 else { continue }

            var peakLocalOffset = 0
            for idx in 0..<ks.count where ks[idx] == maxK {
                peakLocalOffset = idx
                break
            }
            let apexIdx = startIdx + peakLocalOffset

            let sortedKs = ks.sorted()
            let k90 = sortedKs[min(sortedKs.count - 1, Int(Double(sortedKs.count - 1) * 0.90))]
            let rMin = 1.0 / maxK
            let rRep = 1.0 / max(k90, 1e-6)

            // Lane-margin effective radius adjustment for shallow deflection angles (< 45°)
            let rEffective: Double
            if segCfg.laneMarginMeters > 0.0 && totalAngleDeg < 45.0 {
                let halfAngle = min(totalAngleRad * 0.5, .pi * 0.5)
                let denom = max(1.0 - cos(halfAngle), 1e-4)
                let laneBonus = min(80.0, segCfg.laneMarginMeters / denom)
                rEffective = rRep + laneBonus
            } else {
                rEffective = rRep
            }

            if segCfg.suppressGentleKinks && totalAngleDeg < segCfg.kinkMaxAngleDegrees && rEffective > thresholds.grade5MaxRadius {
                continue
            }

            var severity = thresholds.classify(radius: rEffective, totalAngleDegrees: totalAngleDeg)
            var modifiers: [CornerModifier] = []

            // Gentle kink tag
            if totalAngleDeg < segCfg.kinkMaxAngleDegrees && severity == .grade6 {
                modifiers.append(.kink)
            }

            // Tightens / Opens detection: compare symmetric mean curvature of first third vs last third
            // so symmetric bell/arc corners always yield a ratio ~1.0 (zero false tightens/opens).
            let count = ks.count
            let third = max(1, count / 3)
            let firstSlice = ks[0..<third]
            let lastSlice = ks[(count - third)..<count]
            let kFirst = firstSlice.reduce(0.0, +) / Double(firstSlice.count)
            let kLast = lastSlice.reduce(0.0, +) / Double(lastSlice.count)
            let rFirst = 1.0 / max(kFirst, 1e-6)
            let rLast = 1.0 / max(kLast, 1e-6)
            let entryGrade = thresholds.classify(radius: rFirst, totalAngleDegrees: max(totalAngleDeg, 45.0))
            let exitGrade = thresholds.classify(radius: rLast, totalAngleDegrees: max(totalAngleDeg, 45.0))

            if kLast >= kFirst * segCfg.tightensRatioThreshold && exitGrade < entryGrade {
                // Rally convention: announce entry severity and tightening target (e.g. "Droite 4 referme 2")
                if entryGrade > severity {
                    severity = entryGrade
                }
                let finalGrade = min(exitGrade, thresholds.classify(radius: rMin, totalAngleDegrees: totalAngleDeg))
                modifiers.append(.tightens(to: finalGrade < severity ? finalGrade : nil))
            } else if kFirst >= kLast * segCfg.tightensRatioThreshold && exitGrade > entryGrade {
                modifiers.append(.opens(to: exitGrade > severity ? exitGrade : nil))
            }

            // Double-apex detection: two distinct curvature peaks >= 60% maxK separated by >= 25 m
            // with a valley dropping to <= 68% of the lower peak.
            let isDoubleApex = detectDoubleApex(
                ks: ks,
                maxK: maxK,
                startIndex: startIdx,
                samples: samples
            )
            if isDoubleApex {
                modifiers.append(.doubleApex)
            }

            // Late apex: peak in final 35% of arc length AND genuinely sharper than entry half
            // (prevents flat constant-radius plateaus from triggering false lateApex due to 1e-5 noise).
            let apexFraction = (samples[apexIdx].s - samples[startIdx].s) / max(arcLength, 1e-6)
            let halfCount = max(1, count / 2)
            let kFirstHalfMean = ks[0..<halfCount].reduce(0.0, +) / Double(halfCount)
            if apexFraction >= segCfg.lateApexFractionThreshold
                && maxK >= kFirstHalfMean * 1.25
                && severity <= .grade4
                && !isDoubleApex {
                modifiers.append(.lateApex)
            }

            // Length modifiers (skip on tight hairpins which are inherently short high-angle turns)
            if severity != .hairpin {
                if arcLength >= segCfg.veryLongCornerArcMeters || (totalAngleDeg >= 115.0 && severity >= .grade2) {
                    modifiers.append(.veryLong)
                } else if arcLength >= segCfg.longCornerArcMeters || (totalAngleDeg >= 75.0 && severity >= .grade3) {
                    modifiers.append(.long)
                }
            }

            // Cross-link nearby hazards & vertical / camber attributes
            let sStart = samples[startIdx].s
            let sApex = samples[apexIdx].s
            let sEnd = samples[endIdx].s
            let localHazards = hazards.filter { $0.s >= sStart - 15.0 && $0.s <= sEnd + 15.0 }

            if localHazards.contains(where: { $0.type == .crest || $0.type == .jump }) {
                modifiers.append(.overCrest)
            }
            if localHazards.contains(where: { $0.type == .dip }) {
                modifiers.append(.intoDip)
            }
            if localHazards.contains(where: { $0.type == .steepDrop }) {
                modifiers.append(.plunge)
            }

            // Cross-slope / banking modifier if crossSlope metadata is present
            let crossValues = (startIdx...endIdx).compactMap { samples[$0].crossSlope }
            if !crossValues.isEmpty {
                let avgCross = crossValues.reduce(0.0, +) / Double(crossValues.count)
                let favorableBank = interval.sign * avgCross
                if favorableBank <= -0.045 { // > ~2.6° adverse camber
                    modifiers.append(.offCamber)
                } else if favorableBank >= 0.055 { // > ~3.2° favorable banking
                    modifiers.append(.banked)
                }
            }

            // Braking analysis from physics speed profile
            let braking = SpeedProfileSolver.analyzeCornerBraking(
                startIndex: startIdx,
                apexIndex: apexIdx,
                endIndex: endIdx,
                speedProfile: speedProfile
            )

            let direction: TurnDirection = interval.sign > 0.0 ? .left : .right
            let notationVal = formatNotationValue(
                severity: severity,
                targetSpeedMPS: braking.apexTargetSpeedMPS,
                totalAngleDegrees: totalAngleDeg,
                system: config.notationSystem,
                vehicle: vehicle
            )

            let note = PaceNote(
                distanceStart: sStart,
                distanceApex: sApex,
                distanceEnd: sEnd,
                direction: direction,
                severity: severity,
                notationValue: notationVal,
                modifiers: modifiers,
                distanceToNext: nil,
                connector: nil,
                minRadius: rMin,
                effectiveRadius: rEffective,
                totalAngleDegrees: totalAngleDeg,
                arcLength: arcLength,
                targetSpeedMPS: braking.apexTargetSpeedMPS,
                entrySpeedMPS: braking.entrySpeedMPS,
                brakingLevel: braking.brakingLevel,
                brakingDistanceMeters: braking.brakingDistanceMeters,
                blindFlags: [],
                hazards: localHazards,
                spokenText: "",
                provenance: provenance
            )
            notes.append(note)
        }

        // 4. Link consecutive corners (connectors + chicane / S-bend detection)
        if notes.count >= 2 {
            for idx in 0..<(notes.count - 1) {
                let gap = max(0.0, notes[idx + 1].distanceStart - notes[idx].distanceEnd)
                notes[idx].distanceToNext = gap
                notes[idx].connector = classifyConnector(gapMeters: gap, config: segCfg)

                // Chicane / rapid S-bend: opposite directions, short gap, comparable radii
                if notes[idx].direction != notes[idx + 1].direction && gap <= segCfg.chicaneMaxGapMeters {
                    let r1 = notes[idx].effectiveRadius
                    let r2 = notes[idx + 1].effectiveRadius
                    let ratio = max(r1, r2) / max(1.0, min(r1, r2))
                    if ratio <= 1.75 && min(notes[idx].severity, notes[idx + 1].severity) <= .grade4 {
                        if !notes[idx].modifiers.contains(.chicane) {
                            notes[idx].modifiers.append(.chicane)
                        }
                    }
                }
            }
        }

        // 5. Generate idiomatic spoken text via injected locale formatter
        for idx in 0..<notes.count {
            notes[idx].spokenText = formatter.format(note: notes[idx], system: config.notationSystem)
        }

        return notes
    }

    // MARK: - Helpers

    private static func detectDoubleApex(
        ks: [Double],
        maxK: Double,
        startIndex: Int,
        samples: [RoadSample]
    ) -> Bool {
        let m = ks.count
        guard m >= 5 else { return false }

        var localPeaks: [Int] = []
        for idx in 1..<(m - 1) {
            if ks[idx] >= ks[idx - 1] && ks[idx] >= ks[idx + 1] && ks[idx] >= 0.60 * maxK {
                if let prev = localPeaks.last, (idx - prev) <= 2 {
                    if ks[idx] > ks[prev] {
                        localPeaks[localPeaks.count - 1] = idx
                    }
                } else {
                    localPeaks.append(idx)
                }
            }
        }
        guard localPeaks.count >= 2 else { return false }

        for a in 0..<localPeaks.count {
            for b in (a + 1)..<localPeaks.count {
                let ia = localPeaks[a]
                let ib = localPeaks[b]
                let dist = samples[startIndex + ib].s - samples[startIndex + ia].s
                guard dist >= 25.0 else { continue }
                let valley = ks[ia...ib].min() ?? maxK
                if valley <= 0.68 * min(ks[ia], ks[ib]) {
                    return true
                }
            }
        }
        return false
    }

    private static func classifyConnector(gapMeters: Double, config: SegmentationConfig) -> CornerConnector {
        if gapMeters < config.connectorIntoMaxMeters {
            return .into
        }
        if gapMeters < config.connectorAndMaxMeters {
            return .and
        }
        let rounded = max(40, Int((gapMeters / 10.0).rounded()) * 10)
        return .distance(meters: rounded)
    }

    public static func formatNotationValue(
        severity: CornerSeverity,
        targetSpeedMPS: Double,
        totalAngleDegrees: Double,
        system: NotationSystem,
        vehicle: VehicleProfile
    ) -> String {
        switch system {
        case .sixToOne:
            return severity == .hairpin ? "Épingle" : "\(severity.rawValue)"
        case .oneToSixInverted:
            if severity == .hairpin { return "Épingle" }
            let inverted = 7 - severity.rawValue
            return "\(inverted)"
        case .suggestedGear:
            let gear = SpeedProfileSolver.suggestedGear(forSpeedMPS: targetSpeedMPS, vehicle: vehicle) ?? 2
            return gear == 1 ? "1re" : "\(gear)e"
        case .targetSpeedKmh:
            let kmh = max(15, Int(((targetSpeedMPS * 3.6) / 5.0).rounded()) * 5)
            return "\(kmh) km/h"
        case .deflectionDegrees:
            let deg = max(10, Int((totalAngleDegrees / 10.0).rounded()) * 10)
            return "\(deg)°"
        }
    }
}
