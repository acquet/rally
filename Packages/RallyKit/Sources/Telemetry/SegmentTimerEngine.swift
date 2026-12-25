import CoreGeo
import Foundation

// MARK: - Timing Modes, Statistics & Live Distance-Reindexed Delta

public enum SegmentStartMode: String, Codable, Hashable, Sendable {
    /// Flying start: timer starts cleanly at exact interpolated crossing of Start Gate.
    case flyingStart
    /// Standing start: car stops inside start zone, timer starts on first detected launch impulse/motion.
    case standingStart
}

public struct SegmentStatsSummary: Codable, Hashable, Sendable {
    public var totalRuns: Int
    public var personalBestRunId: UUID?
    public var personalBestTimeSeconds: Double?
    /// Best Theoretical Time = sum of best individual sector split durations across all recorded runs.
    public var bestTheoreticalTimeSeconds: Double?
    public var bestSectorDurationsSeconds: [Double]

    public init(
        totalRuns: Int,
        personalBestRunId: UUID?,
        personalBestTimeSeconds: Double?,
        bestTheoreticalTimeSeconds: Double?,
        bestSectorDurationsSeconds: [Double]
    ) {
        self.totalRuns = totalRuns
        self.personalBestRunId = personalBestRunId
        self.personalBestTimeSeconds = personalBestTimeSeconds
        self.bestTheoreticalTimeSeconds = bestTheoreticalTimeSeconds
        self.bestSectorDurationsSeconds = bestSectorDurationsSeconds
    }
}

public struct RunComparisonSample: Hashable, Sendable {
    public var s: Double
    public var speedRunAMPS: Double
    public var speedRunBMPS: Double
    /// Delta time `t_A(s) - t_B(s)` in seconds (negative = Run A is faster than Run B!).
    public var deltaTimeSeconds: Double

    public init(s: Double, speedRunAMPS: Double, speedRunBMPS: Double, deltaTimeSeconds: Double) {
        self.s = s
        self.speedRunAMPS = speedRunAMPS
        self.speedRunBMPS = speedRunBMPS
        self.deltaTimeSeconds = deltaTimeSeconds
    }
}

public enum SegmentTimingState: Hashable, Sendable {
    case idle
    case armedStandingStart
    case running(elapsedSeconds: Double, currentDistanceMeters: Double, liveDeltaToPBSeconds: Double?)
    case finished(run: SegmentRun)
}

public struct GhostPose: Hashable, Sendable {
    public var coordinate: GeoCoordinate
    public var headingDegrees: Double
    public var distanceMeters: Double
    public var speedMPS: Double

    public init(coordinate: GeoCoordinate, headingDegrees: Double, distanceMeters: Double, speedMPS: Double) {
        self.coordinate = coordinate
        self.headingDegrees = headingDegrees
        self.distanceMeters = distanceMeters
        self.speedMPS = speedMPS
    }
}

public enum SectorSplitState: Hashable, Sendable {
    case pending
    case active
    case completed(durationSeconds: Double, deltaToPBSeconds: Double?, isBestEver: Bool)
}

public struct SectorSplitSummary: Identifiable, Hashable, Sendable {
    public var id: Int
    public var label: String
    public var state: SectorSplitState

    public init(id: Int, label: String, state: SectorSplitState) {
        self.id = id
        self.label = label
        self.state = state
    }
}

// MARK: - Live Segment Timer & Telemetry Manager

/// Tracks live geodesic Start/Split/Finish crossings, computes distance-reindexed live delta
/// `Δt(s) = t_current(s) - t_PB(s)`, records full telemetry samples, calculates PB & Best Theoretical,
/// and provides side-by-side run comparison and CSV / GPX / VBO exporters.
public struct SegmentTimerEngine: Sendable {
    public let segment: Segment
    public let vehicleProfileId: UUID
    public let gripProfileId: UUID
    public let startMode: SegmentStartMode
    public let referencePBRun: SegmentRun?

    private var previousSample: TimedTrackSample?
    private var startTime: Date?
    private var nextSplitIndex: Int = 0
    private var splitTimes: [Double] = []
    private var cumulativeDistance: Double = 0.0
    private var recordedSamples: [RunTelemetrySample] = []
    private var maxSpeedMPS: Double = 0.0
    private var peakLatG: Double = 0.0
    private var peakBrakeG: Double = 0.0
    private var peakAccelG: Double = 0.0
    private var isStandingArmed: Bool = false
    public private(set) var isRunning: Bool = false
    public var completedSplitTimesSeconds: [Double] { splitTimes }
    public var currentSectorIndex: Int { nextSplitIndex }

    public init(
        segment: Segment,
        vehicleProfileId: UUID = VehicleProfile.sportRoadCar.id,
        gripProfileId: UUID = GripProfile.dryAsphalt.id,
        startMode: SegmentStartMode = .flyingStart,
        referencePBRun: SegmentRun? = nil
    ) {
        self.segment = segment
        self.vehicleProfileId = vehicleProfileId
        self.gripProfileId = gripProfileId
        self.startMode = startMode
        self.referencePBRun = referencePBRun
    }

    public mutating func reset() {
        previousSample = nil
        startTime = nil
        nextSplitIndex = 0
        splitTimes.removeAll()
        cumulativeDistance = 0.0
        recordedSamples.removeAll()
        maxSpeedMPS = 0.0
        peakLatG = 0.0
        peakBrakeG = 0.0
        peakAccelG = 0.0
        isStandingArmed = false
        isRunning = false
    }

    /// Processes a new timestamped vehicle pose and returns the current timing state.
    public mutating func ingest(_ sample: TimedTrackSample) -> SegmentTimingState {
        defer { previousSample = sample }
        let g = 9.80665

        guard let prev = previousSample else {
            if startMode == .standingStart && sample.speedMPS < 0.5 {
                let dStart = GeoMath.haversineDistance(from: sample.coordinate, to: segment.startGate.p1)
                if dStart <= 25.0 {
                    isStandingArmed = true
                    return .armedStandingStart
                }
            }
            return .idle
        }

        // 1. Not yet running: detect Flying Start gate crossing OR Standing Start launch
        if !isRunning {
            if startMode == .standingStart {
                let dStart = GeoMath.haversineDistance(from: sample.coordinate, to: segment.startGate.p1)
                if !isStandingArmed && sample.speedMPS < 0.5 && dStart <= 25.0 {
                    isStandingArmed = true
                    return .armedStandingStart
                }
                if isStandingArmed && (sample.speedMPS >= 1.2 || sample.aLongMPS2 >= 1.8) {
                    beginRun(at: sample.timestamp, firstSample: sample, distanceOffset: 0.0)
                    return .running(elapsedSeconds: 0.0, currentDistanceMeters: 0.0, liveDeltaToPBSeconds: 0.0)
                }
                return isStandingArmed ? .armedStandingStart : .idle
            } else {
                if let cross = GeodesicGateDetector.detectCrossing(from: prev, to: curr(sample), gate: segment.startGate) {
                    let postCrossDist = GeoMath.haversineDistance(from: prev.coordinate, to: sample.coordinate) * (1.0 - cross.interpolationFraction)
                    beginRun(at: cross.crossingTimestamp, firstSample: sample, distanceOffset: postCrossDist)
                    let elapsed = max(0.0, sample.timestamp.timeIntervalSince(cross.crossingTimestamp))
                    let delta = Self.distanceReindexedDelta(currentS: cumulativeDistance, currentElapsed: elapsed, referenceRun: referencePBRun)
                    return .running(elapsedSeconds: elapsed, currentDistanceMeters: cumulativeDistance, liveDeltaToPBSeconds: delta)
                }
                return .idle
            }
        }

        // 2. Currently running: update distance, peaks, split gates, and finish gate
        guard let tStart = startTime else { return .idle }
        let stepDist = GeoMath.haversineDistance(from: prev.coordinate, to: sample.coordinate)

        // Check intermediate split gates in sequence
        if nextSplitIndex < segment.splitGates.count {
            let splitGate = segment.splitGates[nextSplitIndex]
            if let splitCross = GeodesicGateDetector.detectCrossing(from: prev, to: sample, gate: splitGate) {
                let splitTime = max(0.0, splitCross.crossingTimestamp.timeIntervalSince(tStart))
                splitTimes.append(splitTime)
                nextSplitIndex += 1
            }
        }

        // Check Finish Gate (must have progressed at least 40% of nominal length or past last split)
        if cumulativeDistance + stepDist >= max(20.0, segment.nominalLengthMeters * 0.4),
           let finishCross = GeodesicGateDetector.detectCrossing(from: prev, to: sample, gate: segment.finishGate) {
            let partialDist = stepDist * finishCross.interpolationFraction
            let finalDist = cumulativeDistance + partialDist
            let totalTime = max(0.001, finishCross.crossingTimestamp.timeIntervalSince(tStart))

            recordedSamples.append(RunTelemetrySample(
                timestampOffsetSeconds: totalTime,
                s: finalDist,
                latitude: sample.coordinate.latitude,
                longitude: sample.coordinate.longitude,
                altitude: sample.coordinate.altitude,
                speedMPS: finishCross.crossingSpeedMPS,
                aLongMPS2: sample.aLongMPS2,
                aLatMPS2: sample.aLatMPS2,
                aVertMPS2: sample.aVertMPS2
            ))
            maxSpeedMPS = max(maxSpeedMPS, finishCross.crossingSpeedMPS)

            let run = SegmentRun(
                segmentId: segment.id,
                startedAt: tStart,
                vehicleProfileId: vehicleProfileId,
                gripProfileId: gripProfileId,
                totalTimeSeconds: totalTime,
                splitTimesSeconds: splitTimes,
                distanceMeters: finalDist,
                averageSpeedMPS: finalDist / totalTime,
                maxSpeedMPS: maxSpeedMPS,
                peakLateralG: peakLatG,
                peakBrakingG: peakBrakeG,
                peakAccelG: peakAccelG,
                samples: recordedSamples
            )
            isRunning = false
            return .finished(run: run)
        }

        // Regular in-run telemetry sample
        cumulativeDistance += stepDist
        let elapsed = max(0.0, sample.timestamp.timeIntervalSince(tStart))
        maxSpeedMPS = max(maxSpeedMPS, sample.speedMPS)
        peakLatG = max(peakLatG, abs(sample.aLatMPS2) / g)
        if sample.aLongMPS2 < 0 { peakBrakeG = max(peakBrakeG, -sample.aLongMPS2 / g) }
        if sample.aLongMPS2 > 0 { peakAccelG = max(peakAccelG, sample.aLongMPS2 / g) }

        recordedSamples.append(RunTelemetrySample(
            timestampOffsetSeconds: elapsed,
            s: cumulativeDistance,
            latitude: sample.coordinate.latitude,
            longitude: sample.coordinate.longitude,
            altitude: sample.coordinate.altitude,
            speedMPS: sample.speedMPS,
            aLongMPS2: sample.aLongMPS2,
            aLatMPS2: sample.aLatMPS2,
            aVertMPS2: sample.aVertMPS2
        ))

        let liveDelta = Self.distanceReindexedDelta(
            currentS: cumulativeDistance,
            currentElapsed: elapsed,
            referenceRun: referencePBRun
        )
        return .running(elapsedSeconds: elapsed, currentDistanceMeters: cumulativeDistance, liveDeltaToPBSeconds: liveDelta)
    }

    private func curr(_ s: TimedTrackSample) -> TimedTrackSample { s }

    private mutating func beginRun(at timestamp: Date, firstSample: TimedTrackSample, distanceOffset: Double) {
        startTime = timestamp
        isRunning = true
        isStandingArmed = false
        nextSplitIndex = 0
        splitTimes = []
        cumulativeDistance = distanceOffset
        maxSpeedMPS = firstSample.speedMPS
        peakLatG = 0.0
        peakBrakeG = 0.0
        peakAccelG = 0.0
        recordedSamples = [
            RunTelemetrySample(
                timestampOffsetSeconds: 0.0,
                s: 0.0,
                latitude: firstSample.coordinate.latitude,
                longitude: firstSample.coordinate.longitude,
                altitude: firstSample.coordinate.altitude,
                speedMPS: firstSample.speedMPS,
                aLongMPS2: firstSample.aLongMPS2,
                aLatMPS2: firstSample.aLatMPS2,
                aVertMPS2: firstSample.aVertMPS2
            ),
        ]
    }

    /// Immediately starts timing manually at the supplied sample (bypassing Start gate crossing).
    public mutating func manualStart(at sample: TimedTrackSample) -> SegmentTimingState {
        if isRunning, let tStart = startTime {
            let elapsed = max(0.0, sample.timestamp.timeIntervalSince(tStart))
            let delta = Self.distanceReindexedDelta(currentS: cumulativeDistance, currentElapsed: elapsed, referenceRun: referencePBRun)
            return .running(elapsedSeconds: elapsed, currentDistanceMeters: cumulativeDistance, liveDeltaToPBSeconds: delta)
        }
        previousSample = sample
        beginRun(at: sample.timestamp, firstSample: sample, distanceOffset: 0.0)
        return .running(elapsedSeconds: 0.0, currentDistanceMeters: 0.0, liveDeltaToPBSeconds: 0.0)
    }

    /// Immediately finishes an active run manually at the supplied sample (bypassing Finish gate crossing).
    public mutating func manualFinish(at sample: TimedTrackSample) -> SegmentTimingState? {
        guard isRunning, let tStart = startTime else { return nil }
        let stepDist = previousSample.map { GeoMath.haversineDistance(from: $0.coordinate, to: sample.coordinate) } ?? 0.0
        let finalDist = max(cumulativeDistance + stepDist, 0.0)
        let totalTime = max(0.05, sample.timestamp.timeIntervalSince(tStart))

        recordedSamples.append(RunTelemetrySample(
            timestampOffsetSeconds: totalTime,
            s: finalDist,
            latitude: sample.coordinate.latitude,
            longitude: sample.coordinate.longitude,
            altitude: sample.coordinate.altitude,
            speedMPS: sample.speedMPS,
            aLongMPS2: sample.aLongMPS2,
            aLatMPS2: sample.aLatMPS2,
            aVertMPS2: sample.aVertMPS2
        ))
        maxSpeedMPS = max(maxSpeedMPS, sample.speedMPS)

        let run = SegmentRun(
            segmentId: segment.id,
            startedAt: tStart,
            vehicleProfileId: vehicleProfileId,
            gripProfileId: gripProfileId,
            totalTimeSeconds: totalTime,
            splitTimesSeconds: splitTimes,
            distanceMeters: finalDist,
            averageSpeedMPS: finalDist / totalTime,
            maxSpeedMPS: maxSpeedMPS,
            peakLateralG: peakLatG,
            peakBrakingG: peakBrakeG,
            peakAccelG: peakAccelG,
            samples: recordedSamples
        )
        isRunning = false
        previousSample = sample
        return .finished(run: run)
    }

    /// Live S1..SN sector split summaries comparing completed sectors against reference PB and best-ever sectors.
    public func sectorSummaries(bestSectorDurations: [Double] = []) -> [SectorSplitSummary] {
        let sectorCount = max(1, segment.splitGates.count + 1)
        let pbSplits = referencePBRun?.splitTimesSeconds ?? []
        var summaries: [SectorSplitSummary] = []
        summaries.reserveCapacity(sectorCount)

        for idx in 0..<sectorCount {
            let label = "S\(idx + 1)"
            if idx < splitTimes.count {
                let prevT = idx == 0 ? 0.0 : splitTimes[idx - 1]
                let dur = max(0.0, splitTimes[idx] - prevT)
                var delta: Double?
                if idx < pbSplits.count {
                    let prevPB = idx == 0 ? 0.0 : pbSplits[idx - 1]
                    delta = dur - max(0.0, pbSplits[idx] - prevPB)
                }
                let isBest = idx < bestSectorDurations.count ? (dur <= bestSectorDurations[idx] + 0.02) : false
                summaries.append(SectorSplitSummary(
                    id: idx + 1,
                    label: label,
                    state: .completed(durationSeconds: dur, deltaToPBSeconds: delta, isBestEver: isBest)
                ))
            } else if isRunning && idx == splitTimes.count {
                summaries.append(SectorSplitSummary(id: idx + 1, label: label, state: .active))
            } else {
                summaries.append(SectorSplitSummary(id: idx + 1, label: label, state: .pending))
            }
        }
        return summaries
    }

    /// Interpolates the ghost vehicle pose along a reference PB run at the given elapsed time.
    public static func interpolateGhostPose(atElapsedSeconds t: Double, in samples: [RunTelemetrySample]) -> GhostPose? {
        guard samples.count >= 2 else { return nil }
        if t <= samples[0].timestampOffsetSeconds {
            let a = samples[0]
            let b = samples[1]
            let proj = LocalENUProjection(origin: GeoCoordinate(latitude: a.latitude, longitude: a.longitude))
            let enu = proj.toENU(GeoCoordinate(latitude: b.latitude, longitude: b.longitude))
            let hdg = GeoMath.compassHeadingDegrees(eastDelta: enu.east, northDelta: enu.north)
            return GhostPose(
                coordinate: GeoCoordinate(latitude: a.latitude, longitude: a.longitude, altitude: a.altitude),
                headingDegrees: hdg,
                distanceMeters: a.s,
                speedMPS: a.speedMPS
            )
        }
        if t >= samples[samples.count - 1].timestampOffsetSeconds {
            let a = samples[samples.count - 2]
            let b = samples[samples.count - 1]
            let proj = LocalENUProjection(origin: GeoCoordinate(latitude: a.latitude, longitude: a.longitude))
            let enu = proj.toENU(GeoCoordinate(latitude: b.latitude, longitude: b.longitude))
            let hdg = GeoMath.compassHeadingDegrees(eastDelta: enu.east, northDelta: enu.north)
            return GhostPose(
                coordinate: GeoCoordinate(latitude: b.latitude, longitude: b.longitude, altitude: b.altitude),
                headingDegrees: hdg,
                distanceMeters: b.s,
                speedMPS: b.speedMPS
            )
        }

        var lo = 0
        var hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].timestampOffsetSeconds <= t { lo = mid } else { hi = mid }
        }
        let a = samples[lo]
        let b = samples[hi]
        let dt = b.timestampOffsetSeconds - a.timestampOffsetSeconds
        let frac = dt > 1e-9 ? (t - a.timestampOffsetSeconds) / dt : 0.0
        let lat = a.latitude + frac * (b.latitude - a.latitude)
        let lon = a.longitude + frac * (b.longitude - a.longitude)
        let alt: Double? = {
            if let aAlt = a.altitude, let bAlt = b.altitude { return aAlt + frac * (bAlt - aAlt) }
            return a.altitude ?? b.altitude
        }()
        let dist = a.s + frac * (b.s - a.s)
        let spd = a.speedMPS + frac * (b.speedMPS - a.speedMPS)
        let proj = LocalENUProjection(origin: GeoCoordinate(latitude: a.latitude, longitude: a.longitude))
        let enu = proj.toENU(GeoCoordinate(latitude: b.latitude, longitude: b.longitude))
        let hdg = GeoMath.compassHeadingDegrees(eastDelta: enu.east, northDelta: enu.north)
        return GhostPose(
            coordinate: GeoCoordinate(latitude: lat, longitude: lon, altitude: alt),
            headingDegrees: hdg,
            distanceMeters: dist,
            speedMPS: spd
        )
    }

    // MARK: - Distance-Reindexed Delta, PB & Best Theoretical Analytics

    /// Computes `Δt(s) = t_current(s) - t_reference(s)` by interpolating reference time at exact distance `s`.
    public static func distanceReindexedDelta(
        currentS: Double,
        currentElapsed: Double,
        referenceRun: SegmentRun?
    ) -> Double? {
        guard let ref = referenceRun, let refTime = interpolateTime(atDistanceS: currentS, in: ref.samples) else {
            return nil
        }
        return currentElapsed - refTime
    }

    public static func interpolateTime(atDistanceS s: Double, in samples: [RunTelemetrySample]) -> Double? {
        guard samples.count >= 2 else { return nil }
        guard s >= samples[0].s && s <= samples[samples.count - 1].s else { return nil }
        var lo = 0
        var hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].s <= s { lo = mid } else { hi = mid }
        }
        let a = samples[lo]
        let b = samples[hi]
        let ds = b.s - a.s
        let frac = ds > 1e-9 ? (s - a.s) / ds : 0.0
        return a.timestampOffsetSeconds + frac * (b.timestampOffsetSeconds - a.timestampOffsetSeconds)
    }

    public static func interpolateSpeed(atDistanceS s: Double, in samples: [RunTelemetrySample]) -> Double? {
        guard samples.count >= 2 else { return nil }
        guard s >= samples[0].s && s <= samples[samples.count - 1].s else { return nil }
        var lo = 0
        var hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].s <= s { lo = mid } else { hi = mid }
        }
        let a = samples[lo]
        let b = samples[hi]
        let ds = b.s - a.s
        let frac = ds > 1e-9 ? (s - a.s) / ds : 0.0
        return a.speedMPS + frac * (b.speedMPS - a.speedMPS)
    }

    /// Computes Personal Best (PB) and Best Theoretical Time (sum of best sector durations across runs).
    public static func summarize(runs: [SegmentRun], splitCount: Int) -> SegmentStatsSummary {
        guard !runs.isEmpty else {
            return SegmentStatsSummary(
                totalRuns: 0,
                personalBestRunId: nil,
                personalBestTimeSeconds: nil,
                bestTheoreticalTimeSeconds: nil,
                bestSectorDurationsSeconds: []
            )
        }

        let pb = runs.min { $0.totalTimeSeconds < $1.totalTimeSeconds }
        let sectorCount = splitCount + 1
        var bestSectors = [Double](repeating: Double.greatestFiniteMagnitude, count: sectorCount)

        for run in runs where run.splitTimesSeconds.count == splitCount {
            var boundaries = run.splitTimesSeconds
            boundaries.append(run.totalTimeSeconds)
            var prevT = 0.0
            for idx in 0..<sectorCount {
                let sectorDur = max(0.0, boundaries[idx] - prevT)
                bestSectors[idx] = min(bestSectors[idx], sectorDur)
                prevT = boundaries[idx]
            }
        }

        let validSectors = bestSectors.allSatisfy { $0.isFinite && $0 < Double.greatestFiniteMagnitude * 0.5 }
        let theoretical = validSectors ? bestSectors.reduce(0.0, +) : pb?.totalTimeSeconds

        return SegmentStatsSummary(
            totalRuns: runs.count,
            personalBestRunId: pb?.id,
            personalBestTimeSeconds: pb?.totalTimeSeconds,
            bestTheoreticalTimeSeconds: theoretical,
            bestSectorDurationsSeconds: validSectors ? bestSectors : []
        )
    }

    /// Side-by-side comparison of two runs sampled uniformly by distance `s`.
    public static func compare(
        runA: SegmentRun,
        runB: SegmentRun,
        stepMeters: Double = 5.0
    ) -> [RunComparisonSample] {
        let maxS = min(runA.samples.last?.s ?? 0.0, runB.samples.last?.s ?? 0.0)
        guard maxS > stepMeters else { return [] }
        var out: [RunComparisonSample] = []
        var s = 0.0
        while s <= maxS {
            if let tA = interpolateTime(atDistanceS: s, in: runA.samples),
               let tB = interpolateTime(atDistanceS: s, in: runB.samples),
               let vA = interpolateSpeed(atDistanceS: s, in: runA.samples),
               let vB = interpolateSpeed(atDistanceS: s, in: runB.samples) {
                out.append(RunComparisonSample(s: s, speedRunAMPS: vA, speedRunBMPS: vB, deltaTimeSeconds: tA - tB))
            }
            s += max(1.0, stepMeters)
        }
        return out
    }
}

// MARK: - Telemetry Exporters (CSV, Enriched GPX, Motorsport VBO)

public enum TelemetryExporter {
    /// Exports a `SegmentRun` as RFC-4180 CSV suitable for Excel / RaceStudio / Python analysis.
    public static func exportCSV(run: SegmentRun) -> String {
        var lines: [String] = [
            "time_s,distance_m,latitude,longitude,altitude_m,speed_mps,speed_kmh,a_long_mps2,a_lat_mps2,a_vert_mps2",
        ]
        for s in run.samples {
            let alt = s.altitude.map { String(format: "%.2f", $0) } ?? ""
            lines.append(String(
                format: "%.3f,%.2f,%.7f,%.7f,%@,%.3f,%.2f,%.3f,%.3f,%.3f",
                s.timestampOffsetSeconds, s.s, s.latitude, s.longitude, alt,
                s.speedMPS, s.speedMPS * 3.6, s.aLongMPS2, s.aLatMPS2, s.aVertMPS2
            ))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports a `SegmentRun` as GPX 1.1 with speed/acceleration extensions.
    public static func exportGPX(run: SegmentRun, segmentName: String) -> String {
        let iso = ISO8601DateFormatter()
        var lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="RallyCopilot iOS" xmlns="http://www.topografix.com/GPX/1/1">"#,
            "  <trk>",
            "    <name>\(segmentName) (\(String(format: "%.2f", run.totalTimeSeconds))s)</name>",
            "    <trkseg>",
        ]
        for s in run.samples {
            let ts = iso.string(from: run.startedAt.addingTimeInterval(s.timestampOffsetSeconds))
            let ele = s.altitude.map { String(format: "<ele>%.2f</ele>", $0) } ?? ""
            lines.append(String(
                format: "      <trkpt lat=\"%.7f\" lon=\"%.7f\">%@<time>%@</time><extensions><speed>%.2f</speed><aLat>%.2f</aLat><aLong>%.2f</aLong></extensions></trkpt>",
                s.latitude, s.longitude, ele, ts, s.speedMPS, s.aLatMPS2, s.aLongMPS2
            ))
        }
        lines.append("    </trkseg>")
        lines.append("  </trk>")
        lines.append("</gpx>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports a `SegmentRun` in RaceLogic Circuit Tools `.vbo` telemetry format.
    /// Note: VBO convention stores latitude/longitude in arc-minutes (+N, +W — West positive!).
    public static func exportVBO(run: SegmentRun, segmentName: String) -> String {
        var lines: [String] = [
            "File created by RallyCopilot iOS — \(segmentName)",
            "",
            "[header]",
            "sats",
            "time",
            "lat",
            "long",
            "velocity kmh",
            "height",
            "longacc",
            "latacc",
            "",
            "[column names]",
            "sats time lat long velocity height longacc latacc",
            "",
            "[data]",
        ]
        let g = 9.80665
        for s in run.samples {
            let t = s.timestampOffsetSeconds
            let hrs = Int(t) / 3600
            let mins = (Int(t) % 3600) / 60
            let secs = t - Double(hrs * 3600 + mins * 60)
            let timeStr = String(format: "%02d%02d%05.2f", hrs, mins, secs)
            let latMin = s.latitude * 60.0
            let lonMinWestPositive = -s.longitude * 60.0
            let vKmh = s.speedMPS * 3.6
            let alt = s.altitude ?? 0.0
            lines.append(String(
                format: "012 %@ %+011.5f %+011.5f %06.2f %+07.2f %+06.3f %+06.3f",
                timeStr, latMin, lonMinWestPositive, vKmh, alt, s.aLongMPS2 / g, s.aLatMPS2 / g
            ))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
