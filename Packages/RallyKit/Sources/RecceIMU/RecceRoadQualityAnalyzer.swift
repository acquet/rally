import CoreGeo
import Foundation

// MARK: - Calibrated Vehicle-Frame IMU Sample & Recce Configuration

public struct RecceIMUSample: Hashable, Sendable {
    public var timestamp: Date
    public var coordinate: GeoCoordinate
    public var speedMPS: Double
    /// Calibrated vehicle-frame accelerations (m/s²).
    public var aLongMPS2: Double
    public var aLatMPS2: Double
    public var aVertMPS2: Double

    public init(
        timestamp: Date,
        coordinate: GeoCoordinate,
        speedMPS: Double,
        aLongMPS2: Double = 0.0,
        aLatMPS2: Double = 0.0,
        aVertMPS2: Double = 0.0
    ) {
        self.timestamp = timestamp
        self.coordinate = coordinate
        self.speedMPS = max(0.0, speedMPS)
        self.aLongMPS2 = aLongMPS2
        self.aLatMPS2 = aLatMPS2
        self.aVertMPS2 = aVertMPS2
    }
}

public struct RecceDetectorConfig: Codable, Hashable, Sendable {
    /// Minimum vehicle speed (m/s) for bump detection (rejects door slams / parking bumps).
    public var minSpeedMPS: Double
    /// Speed-normalized bandpass shock threshold (m/s²) for punctual bump / pothole detection.
    public var bumpShockThresholdMPS2: Double
    /// Vertical jerk threshold (m/s³) confirming a crisp road impact rather than gradual body roll.
    public var minBumpJerkMPS3: Double
    /// Low-frequency (< 0.7 Hz) vertical acceleration threshold (m/s²) for crest unloading.
    public var crestAccelThresholdMPS2: Double
    /// Low-frequency (< 0.7 Hz) vertical acceleration threshold (m/s²) for compression dip.
    public var dipAccelThresholdMPS2: Double
    /// Rolling IRI-proxy roughness threshold (m/km proxy) to flag extended `.roughRoad` zones.
    public var roughRoadIRIProxyThreshold: Double
    /// Minimum longitudinal spacing (m) between consecutive detected events of the same type.
    public var cooldownDistanceMeters: Double

    public init(
        minSpeedMPS: Double = 4.0,
        bumpShockThresholdMPS2: Double = 4.2,
        minBumpJerkMPS3: Double = 35.0,
        crestAccelThresholdMPS2: Double = 2.4,
        dipAccelThresholdMPS2: Double = 2.6,
        roughRoadIRIProxyThreshold: Double = 14.0,
        cooldownDistanceMeters: Double = 12.0
    ) {
        self.minSpeedMPS = minSpeedMPS
        self.bumpShockThresholdMPS2 = bumpShockThresholdMPS2
        self.minBumpJerkMPS3 = minBumpJerkMPS3
        self.crestAccelThresholdMPS2 = crestAccelThresholdMPS2
        self.dipAccelThresholdMPS2 = dipAccelThresholdMPS2
        self.roughRoadIRIProxyThreshold = roughRoadIRIProxyThreshold
        self.cooldownDistanceMeters = cooldownDistanceMeters
    }

    public static let `default` = RecceDetectorConfig()
}

public struct RecceObservation: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var type: HazardType
    public var severity: HazardSeverity
    public var coordinate: GeoCoordinate
    public var peakAccelMPS2: Double
    public var speedAtImpactMPS: Double
    public var lengthMeters: Double?
    public var timestamp: Date
    public var isUserQuickTag: Bool
    public var userNote: String?

    public init(
        id: UUID = UUID(),
        type: HazardType,
        severity: HazardSeverity,
        coordinate: GeoCoordinate,
        peakAccelMPS2: Double,
        speedAtImpactMPS: Double,
        lengthMeters: Double? = nil,
        timestamp: Date = Date(),
        isUserQuickTag: Bool = false,
        userNote: String? = nil
    ) {
        self.id = id
        self.type = type
        self.severity = severity
        self.coordinate = coordinate
        self.peakAccelMPS2 = peakAccelMPS2
        self.speedAtImpactMPS = speedAtImpactMPS
        self.lengthMeters = lengthMeters
        self.timestamp = timestamp
        self.isUserQuickTag = isUserQuickTag
        self.userNote = userNote
    }
}

// MARK: - Dual-Band Real-Time Recce Road Quality & Shock Detector

/// Processes 50–100 Hz vehicle-frame IMU streams with real-time frequency separation:
/// - Low-frequency band (< 0.7 Hz): smooth crests (unloading) and dips (compressions).
/// - Mid/high-frequency band (~1.0–18 Hz): sharp bumps, potholes, bridge joints, and rolling IRI roughness proxy.
/// Rejects non-road false positives (door slams, phone handling, severe emergency braking spikes).
public struct RecceRoadAnalyzer: Sendable {
    public var config: RecceDetectorConfig

    // Real-time IIR filter states
    private var lowPassState: Double = 0.0    // < 0.7 Hz (crests/dips)
    private var highCutState: Double = 0.0    // < 18 Hz (anti-aliasing / mount buzz rejection)
    private var prevBandPass: Double = 0.0
    private var prevTimestamp: Date?
    private var prevCoordinate: GeoCoordinate?
    private var cumulativeDistance: Double = 0.0

    // Rolling window for IRI roughness proxy (~50 m travel)
    private var windowBandPassSq: [(dist: Double, valSq: Double, speed: Double)] = []
    private var inRoughRoad: Bool = false
    private var roughRoadStartDist: Double = 0.0
    private var roughRoadStartCoord: GeoCoordinate?

    // Per-type cooldown distance tracker
    private var lastEventDistanceByType: [HazardType: Double] = [:]

    public private(set) var currentIRIProxy: Double = 0.0

    public init(config: RecceDetectorConfig = .default) {
        self.config = config
    }

    public mutating func reset() {
        lowPassState = 0.0
        highCutState = 0.0
        prevBandPass = 0.0
        prevTimestamp = nil
        prevCoordinate = nil
        cumulativeDistance = 0.0
        windowBandPassSq.removeAll()
        inRoughRoad = false
        roughRoadStartDist = 0.0
        roughRoadStartCoord = nil
        lastEventDistanceByType.removeAll()
        currentIRIProxy = 0.0
    }

    /// Processes a single 50–100 Hz calibrated IMU sample and returns any newly detected road hazard observation.
    public mutating func ingest(_ sample: RecceIMUSample) -> RecceObservation? {
        let dt: Double
        if let prevT = prevTimestamp {
            dt = sample.timestamp.timeIntervalSince(prevT)
        } else {
            dt = 0.02
        }
        prevTimestamp = sample.timestamp

        if let prevC = prevCoordinate {
            cumulativeDistance += GeoMath.haversineDistance(from: prevC, to: sample.coordinate)
        }
        prevCoordinate = sample.coordinate

        guard dt > 1e-4 && dt <= 0.5 else { return nil }

        // 1. Dual-band 1st-order IIR frequency separation
        //    Low-pass cutoff fc_lo = 0.7 Hz -> alpha_lo = dt / (rc + dt)
        let rcLow = 1.0 / (2.0 * .pi * 0.7)
        let alphaLow = dt / (rcLow + dt)
        lowPassState += alphaLow * (sample.aVertMPS2 - lowPassState)

        //    Upper cutoff fc_hi = 18 Hz -> strips >18 Hz phone-mount buzz/rattles
        let rcHigh = 1.0 / (2.0 * .pi * 18.0)
        let alphaHigh = dt / (rcHigh + dt)
        highCutState += alphaHigh * (sample.aVertMPS2 - highCutState)

        //    Band-pass signal (~0.7–18 Hz): road bumps, potholes, speed bumps, washboard
        let bandPass = highCutState - lowPassState
        let vertJerk = abs(bandPass - prevBandPass) / dt
        prevBandPass = bandPass

        // Gate low speeds (reject door slams / parking bumps)
        guard sample.speedMPS >= config.minSpeedMPS else { return nil }

        // 2. False-positive rejection:
        //    - Emergency longitudinal braking (> 8.5 m/s²) with high chassis pitch
        //    - Phone handling (large horizontal shock exceeding vertical impact)
        let horizShock = hypot(sample.aLongMPS2, sample.aLatMPS2)
        if abs(sample.aLongMPS2) > 8.5 || (horizShock > 7.5 && horizShock > abs(bandPass) * 1.6) {
            return nil
        }

        // 3. Rolling IRI roughness proxy over trailing 50 m
        windowBandPassSq.append((cumulativeDistance, bandPass * bandPass, sample.speedMPS))
        while let first = windowBandPassSq.first, (cumulativeDistance - first.dist) > 50.0 {
            windowBandPassSq.removeFirst()
        }
        if windowBandPassSq.count >= 25 {
            let meanSq = windowBandPassSq.reduce(0.0) { $0 + $1.valSq } / Double(windowBandPassSq.count)
            let meanSpd = max(5.0, windowBandPassSq.reduce(0.0) { $0 + $1.speed } / Double(windowBandPassSq.count))
            // Proxy IRI (m/km equivalent): vertical RMS normalized by speed
            currentIRIProxy = (sqrt(meanSq) / meanSpd) * 100.0
        }

        // Check extended rough-road section
        if currentIRIProxy >= config.roughRoadIRIProxyThreshold && !inRoughRoad {
            inRoughRoad = true
            roughRoadStartDist = cumulativeDistance
            roughRoadStartCoord = sample.coordinate
        } else if inRoughRoad && currentIRIProxy < config.roughRoadIRIProxyThreshold * 0.72 {
            let span = cumulativeDistance - roughRoadStartDist
            inRoughRoad = false
            if span >= 35.0, let startCoord = roughRoadStartCoord {
                lastEventDistanceByType[.roughRoad] = cumulativeDistance
                return RecceObservation(
                    type: .roughRoad,
                    severity: span >= 120.0 ? .high : .medium,
                    coordinate: startCoord,
                    peakAccelMPS2: currentIRIProxy,
                    speedAtImpactMPS: sample.speedMPS,
                    lengthMeters: span,
                    timestamp: sample.timestamp,
                    userNote: "Chaussée dégradée (\(Int(span.rounded())) m)"
                )
            }
        }

        // 4. Speed-normalized punctual bump / pothole detection
        let speedNormFactor = sqrt(max(0.4, sample.speedMPS / 14.0))
        let normalizedImpact = abs(bandPass) / speedNormFactor

        if normalizedImpact >= config.bumpShockThresholdMPS2 && vertJerk >= config.minBumpJerkMPS3 {
            // Sharp downward drop first (bandPass < 0) indicates pothole; upward strike indicates bump
            let type: HazardType = bandPass < 0.0 ? .pothole : .bump
            if canEmit(type: type) {
                lastEventDistanceByType[type] = cumulativeDistance
                let sev: HazardSeverity = normalizedImpact >= 8.0 ? .high : (normalizedImpact >= 5.5 ? .medium : .low)
                return RecceObservation(
                    type: type,
                    severity: sev,
                    coordinate: sample.coordinate,
                    peakAccelMPS2: abs(bandPass),
                    speedAtImpactMPS: sample.speedMPS,
                    timestamp: sample.timestamp
                )
            }
        }

        // 5. Low-frequency crest unloading & dip compression
        if lowPassState <= -config.crestAccelThresholdMPS2 && canEmit(type: .crest) {
            lastEventDistanceByType[.crest] = cumulativeDistance
            let sev: HazardSeverity = lowPassState <= -4.5 ? .high : .medium
            return RecceObservation(
                type: .crest,
                severity: sev,
                coordinate: sample.coordinate,
                peakAccelMPS2: abs(lowPassState),
                speedAtImpactMPS: sample.speedMPS,
                timestamp: sample.timestamp
            )
        }
        if lowPassState >= config.dipAccelThresholdMPS2 && canEmit(type: .dip) {
            lastEventDistanceByType[.dip] = cumulativeDistance
            let sev: HazardSeverity = lowPassState >= 4.5 ? .high : .medium
            return RecceObservation(
                type: .dip,
                severity: sev,
                coordinate: sample.coordinate,
                peakAccelMPS2: lowPassState,
                speedAtImpactMPS: sample.speedMPS,
                timestamp: sample.timestamp
            )
        }

        return nil
    }

    /// Creates an instant manual passenger / quick-tap Recce tag at the current GPS position.
    public static func makeQuickTag(
        type: HazardType,
        coordinate: GeoCoordinate,
        speedMPS: Double,
        note: String? = nil,
        timestamp: Date = Date()
    ) -> RecceObservation {
        RecceObservation(
            type: type,
            severity: .high,
            coordinate: coordinate,
            peakAccelMPS2: 0.0,
            speedAtImpactMPS: speedMPS,
            timestamp: timestamp,
            isUserQuickTag: true,
            userNote: note
        )
    }

    private func canEmit(type: HazardType) -> Bool {
        guard let lastDist = lastEventDistanceByType[type] else { return true }
        return (cumulativeDistance - lastDist) >= config.cooldownDistanceMeters
    }
}

// MARK: - Multi-Pass Spatial DBSCAN Clustering Engine

/// Clusters Recce IMU observations collected across multiple passes over the same road
/// (DBSCAN spatial epsilon = 8 m by default). Hazards corroborated on 2+ passes receive
/// a strong confidence boost and are promoted to `verified = true`.
public enum RecceMultiPassClusterer {
    public static func cluster(
        observations: [RecceObservation],
        epsMeters: Double = 8.0
    ) -> [Hazard] {
        guard !observations.isEmpty else { return [] }

        let n = observations.count
        var visited = [Bool](repeating: false, count: n)
        var clusters: [[RecceObservation]] = []

        for i in 0..<n where !visited[i] {
            visited[i] = true
            var queue = [i]
            var clusterIndices = [i]

            var head = 0
            while head < queue.count {
                let curr = queue[head]
                head += 1
                let obsA = observations[curr]

                for j in 0..<n where !visited[j] {
                    let obsB = observations[j]
                    guard obsA.type == obsB.type else { continue }
                    let dist = GeoMath.haversineDistance(from: obsA.coordinate, to: obsB.coordinate)
                    if dist <= epsMeters {
                        visited[j] = true
                        queue.append(j)
                        clusterIndices.append(j)
                    }
                }
            }

            clusters.append(clusterIndices.map { observations[$0] })
        }

        return clusters.map { group in
            let count = group.count
            let hasQuickTag = group.contains(where: \.isUserQuickTag)
            let latMean = group.reduce(0.0) { $0 + $1.coordinate.latitude } / Double(count)
            let lonMean = group.reduce(0.0) { $0 + $1.coordinate.longitude } / Double(count)
            let maxSev = group.map(\.severity).max() ?? .medium
            let maxLen = group.compactMap(\.lengthMeters).max()

            // Multi-pass confidence progression: 1 pass = 0.62, 2 passes = 0.86, 3+ passes = 0.95, manual tag = 1.0
            let confidence: Double
            if hasQuickTag {
                confidence = 1.0
            } else if count >= 3 {
                confidence = 0.95
            } else if count == 2 {
                confidence = 0.86
            } else {
                confidence = 0.62
            }

            let notes = group.compactMap(\.userNote).filter { !$0.isEmpty }
            let mergedNote: String? = notes.isEmpty
                ? (count >= 2 ? "Confirmé sur \(count) passages Recce IMU" : nil)
                : notes.joined(separator: " | ")

            let prov = Provenance(
                source: hasQuickTag ? .userManual : .recceIMU,
                capturedAt: group.map(\.timestamp).max(),
                confidence: confidence
            )

            return Hazard(
                type: group[0].type,
                severity: maxSev,
                s: 0.0,
                length: maxLen,
                latitude: latMean,
                longitude: lonMean,
                sources: [prov],
                confidence: confidence,
                verified: hasQuickTag || count >= 2,
                userNote: mergedNote
            )
        }
    }
}
