import CoreGeo
import Foundation

// MARK: - Spatial Deduplication & Multi-Source Hazard Fusion

public struct HazardFusionConfig: Codable, Hashable, Sendable {
    /// Merge radius (m) for punctual hazards (bumps, potholes, speed bumps, level crossings).
    public var punctualMergeToleranceMeters: Double
    /// Merge radius (m) for medium-span hazards (crests, dips, bridges, narrow, blind).
    public var structuralMergeToleranceMeters: Double
    /// Merge radius (m) for broad environmental zones (wetRisk, iceRisk, sunGlare, roughRoad).
    public var zoneMergeToleranceMeters: Double
    /// Minimum fused confidence to retain a hazard (filters low-confidence noise).
    public var minRetainedConfidence: Double

    public init(
        punctualMergeToleranceMeters: Double = 12.0,
        structuralMergeToleranceMeters: Double = 22.0,
        zoneMergeToleranceMeters: Double = 45.0,
        minRetainedConfidence: Double = 0.25
    ) {
        self.punctualMergeToleranceMeters = punctualMergeToleranceMeters
        self.structuralMergeToleranceMeters = structuralMergeToleranceMeters
        self.zoneMergeToleranceMeters = zoneMergeToleranceMeters
        self.minRetainedConfidence = minRetainedConfidence
    }

    public static let `default` = HazardFusionConfig()

    public func mergeTolerance(for type: HazardType) -> Double {
        switch type {
        case .bump, .pothole, .speedBump, .levelCrossing, .dontCut:
            return punctualMergeToleranceMeters
        case .crest, .jump, .dip, .bridge, .narrow, .blindHazard, .exposedExit, .steepDrop, .gravel:
            return structuralMergeToleranceMeters
        case .wetRisk, .iceRisk, .sunGlare, .roughRoad:
            return zoneMergeToleranceMeters
        }
    }
}

/// Deduplicates hazards spatially across multiple independent sources (Recce IMU, LiDAR HD,
/// OSM, Street-Level Vision, Weather/Solar, Manual edits) and fuses confidence using
/// source-weighted Noisy-OR probability combination.
public enum HazardFusionEngine {
    /// Prior trust hierarchy per data source (Recce / Manual > LiDAR HD > OSM > Vision > Coarse DEM).
    public static func sourceTrustWeight(_ source: DataSourceKind) -> Double {
        switch source {
        case .userManual: return 1.00
        case .recceIMU: return 0.95
        case .ignLidarHD: return 0.92
        case .ignRgeAlti: return 0.87
        case .osm: return 0.84
        case .solarModel: return 0.84
        case .telemetryHistory: return 0.82
        case .panoramax, .mapillary: return 0.78
        case .openMeteo: return 0.76
        case .copernicusDEM: return 0.70
        case .gpxInput: return 0.65
        case .srtm: return 0.60
        }
    }

    /// Merges all raw hazards into spatially deduplicated, confidence-scored hazards sorted by `s`.
    public static func fuse(
        _ hazards: [Hazard],
        config: HazardFusionConfig = .default
    ) -> [Hazard] {
        guard !hazards.isEmpty else { return [] }

        // Group by compatible hazard bucket (note: crest & jump fuse together; bump & pothole remain distinct)
        let sorted = hazards.sorted { $0.s < $1.s }
        var clusters: [[Hazard]] = []

        for hz in sorted {
            let tol = config.mergeTolerance(for: hz.type)
            var matchedIndex: Int?

            for idx in stride(from: clusters.count - 1, through: 0, by: -1) {
                guard let rep = clusters[idx].last else { continue }
                if abs(hz.s - rep.s) > max(tol, 50.0) { continue }
                if areCompatible(rep.type, hz.type) && abs(hz.s - rep.s) <= tol {
                    matchedIndex = idx
                    break
                }
            }

            if let idx = matchedIndex {
                clusters[idx].append(hz)
            } else {
                clusters.append([hz])
            }
        }

        var fused: [Hazard] = []
        fused.reserveCapacity(clusters.count)

        for cluster in clusters {
            let merged = mergeCluster(cluster)
            if merged.confidence >= config.minRetainedConfidence || merged.verified {
                fused.append(merged)
            }
        }

        return fused.sorted { $0.s < $1.s }
    }

    // MARK: - Private Fusion Math

    private static func areCompatible(_ a: HazardType, _ b: HazardType) -> Bool {
        if a == b { return true }
        // Promote crest + jump at the same hilltop into a single jump hazard
        if (a == .crest && b == .jump) || (a == .jump && b == .crest) { return true }
        return false
    }

    private static func mergeCluster(_ cluster: [Hazard]) -> Hazard {
        precondition(!cluster.isEmpty)
        if cluster.count == 1 {
            var single = cluster[0]
            single.confidence = computeFusedConfidence(for: [single])
            return single
        }

        // Choose canonical type (prefer .jump over .crest)
        let canonicalType: HazardType = cluster.contains(where: { $0.type == .jump })
            ? .jump
            : cluster[0].type

        // Highest severity wins
        let maxSeverity = cluster.map(\.severity).max() ?? cluster[0].severity

        // Verified if any contributing hazard is user/recce verified
        let isVerified = cluster.contains(where: \.verified)

        // Weighted spatial centroid (weights = trust * confidence)
        var weightSum = 0.0
        var sAcc = 0.0
        var latAcc = 0.0
        var lonAcc = 0.0
        var maxLength: Double?
        var combinedSources: [Provenance] = []
        var notes: [String] = []

        for hz in cluster {
            let trust = maxSourceTrust(for: hz)
            let w = max(0.05, trust * hz.confidence)
            weightSum += w
            sAcc += hz.s * w
            latAcc += hz.latitude * w
            lonAcc += hz.longitude * w
            if let len = hz.length {
                maxLength = max(maxLength ?? len, len)
            }
            for prov in hz.sources {
                if !combinedSources.contains(where: { $0.source == prov.source && $0.capturedAt == prov.capturedAt }) {
                    combinedSources.append(prov)
                }
            }
            if let note = hz.userNote, !note.isEmpty, !notes.contains(note) {
                notes.append(note)
            }
        }

        let fusedConf = computeFusedConfidence(for: cluster)
        // Prefer deterministic ID from highest-priority source (e.g. userManual or verified recce)
        let primary = cluster.max { lhs, rhs in
            maxSourceTrust(for: lhs) * lhs.confidence < maxSourceTrust(for: rhs) * rhs.confidence
        } ?? cluster[0]

        return Hazard(
            id: primary.id,
            type: canonicalType,
            severity: maxSeverity,
            s: sAcc / weightSum,
            length: maxLength,
            latitude: latAcc / weightSum,
            longitude: lonAcc / weightSum,
            sources: combinedSources,
            confidence: fusedConf,
            verified: isVerified,
            userNote: notes.isEmpty ? nil : notes.joined(separator: " | ")
        )
    }

    /// Noisy-OR fusion across independent evidence items:
    ///   P(true) = 1 - prod_i (1 - clamp(confidence_i * trust_i))
    /// Verified user manual detections immediately lock confidence at 1.0.
    private static func computeFusedConfidence(for cluster: [Hazard]) -> Double {
        if cluster.contains(where: { $0.sources.contains(where: { $0.source == .userManual }) }) {
            return 1.0
        }

        // Deduplicate by DataSourceKind (keep strongest confidence per distinct source so repeated
        // duplicates from the same provider don't artificially inflate Noisy-OR).
        var bestBySource: [DataSourceKind: Double] = [:]
        var fallbackOnlyScore = 0.0

        for hz in cluster {
            if hz.sources.isEmpty {
                fallbackOnlyScore = max(fallbackOnlyScore, hz.confidence * 0.75)
            } else {
                for prov in hz.sources {
                    let effective = min(0.98, max(0.0, hz.confidence * sourceTrustWeight(prov.source)))
                    bestBySource[prov.source] = max(bestBySource[prov.source] ?? 0.0, effective)
                }
            }
        }

        if bestBySource.isEmpty {
            return min(1.0, max(0.0, fallbackOnlyScore))
        }

        var probFalse = 1.0
        for (_, pTrue) in bestBySource {
            probFalse *= (1.0 - pTrue)
        }
        return min(0.99, max(0.0, 1.0 - probFalse))
    }

    private static func maxSourceTrust(for hazard: Hazard) -> Double {
        guard !hazard.sources.isEmpty else { return 0.70 }
        return hazard.sources.map { sourceTrustWeight($0.source) }.max() ?? 0.70
    }
}
