import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Dry-Run Configuration & Event Models

public struct DryRunConfig: Codable, Hashable, Sendable {
    /// Driver reaction lead time (seconds, typically 2.0–4.5 s).
    public var reactionTimeSeconds: Double
    /// Compensated audio/Bluetooth output latency (seconds, e.g. 0.05 internal speaker, 0.25–0.35 BT A2DP).
    public var audioOutputLatencySeconds: Double
    /// Nominal braking deceleration used in dynamic call-distance anticipation formula (m/s²).
    public var anticipationBrakeDecelMPS2: Double
    /// Virtual playback speed multiplier (e.g. 1.0 = real time, 2.0 = 2x, 4.0 = 4x).
    public var playbackSpeedMultiplier: Double
    public var includeStandaloneHazards: Bool
    public var includeCustomWaypoints: Bool

    public init(
        reactionTimeSeconds: Double = 2.6,
        audioOutputLatencySeconds: Double = 0.25,
        anticipationBrakeDecelMPS2: Double = 6.5,
        playbackSpeedMultiplier: Double = 1.0,
        includeStandaloneHazards: Bool = true,
        includeCustomWaypoints: Bool = true
    ) {
        self.reactionTimeSeconds = max(0.5, reactionTimeSeconds)
        self.audioOutputLatencySeconds = max(0.0, audioOutputLatencySeconds)
        self.anticipationBrakeDecelMPS2 = max(2.0, anticipationBrakeDecelMPS2)
        self.playbackSpeedMultiplier = max(0.25, min(16.0, playbackSpeedMultiplier))
        self.includeStandaloneHazards = includeStandaloneHazards
        self.includeCustomWaypoints = includeCustomWaypoints
    }

    public static let `default` = DryRunConfig()
}

public enum DryRunEventKind: String, Codable, Hashable, Sendable {
    case paceNote
    case standaloneHazard
    case customWaypointCall
}

public struct DryRunEvent: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var kind: DryRunEventKind
    /// Simulated elapsed time (seconds) when audio begins speaking.
    public var triggerTimeSeconds: Double
    /// Route curvilinear distance `s` (m) of the car when audio begins speaking.
    public var triggerDistanceS: Double
    /// Target feature curvilinear distance `s` (m) (corner entry, hazard, or waypoint).
    public var featureDistanceS: Double
    /// Vehicle speed at trigger moment (m/s).
    public var vehicleSpeedMPS: Double
    public var spokenText: String
    public var estimatedSpeechDurationSeconds: Double
    /// Priority rank (higher = more urgent: 3 = P0 critical, 2 = P1 high, 1 = P2 normal).
    public var priorityRank: Int

    public var speechEndTimeSeconds: Double {
        triggerTimeSeconds + estimatedSpeechDurationSeconds
    }

    public init(
        id: UUID = UUID(),
        kind: DryRunEventKind,
        triggerTimeSeconds: Double,
        triggerDistanceS: Double,
        featureDistanceS: Double,
        vehicleSpeedMPS: Double,
        spokenText: String,
        estimatedSpeechDurationSeconds: Double,
        priorityRank: Int
    ) {
        self.id = id
        self.kind = kind
        self.triggerTimeSeconds = triggerTimeSeconds
        self.triggerDistanceS = triggerDistanceS
        self.featureDistanceS = featureDistanceS
        self.vehicleSpeedMPS = vehicleSpeedMPS
        self.spokenText = spokenText
        self.estimatedSpeechDurationSeconds = estimatedSpeechDurationSeconds
        self.priorityRank = priorityRank
    }
}

public struct DryRunOverlapWarning: Codable, Hashable, Sendable {
    public var firstEventId: UUID
    public var secondEventId: UUID
    public var overlapSeconds: Double
    public var distanceS: Double

    public init(firstEventId: UUID, secondEventId: UUID, overlapSeconds: Double, distanceS: Double) {
        self.firstEventId = firstEventId
        self.secondEventId = secondEventId
        self.overlapSeconds = overlapSeconds
        self.distanceS = distanceS
    }
}

public struct DryRunTimeline: Codable, Hashable, Sendable {
    public var routeId: UUID
    public var routeName: String
    public var totalDistanceMeters: Double
    public var estimatedDriveDurationSeconds: Double
    public var events: [DryRunEvent]
    /// Detected speech timing collisions so the driver can tune verbosity or reaction lead time before departure.
    public var overlapWarnings: [DryRunOverlapWarning]

    public init(
        routeId: UUID,
        routeName: String,
        totalDistanceMeters: Double,
        estimatedDriveDurationSeconds: Double,
        events: [DryRunEvent],
        overlapWarnings: [DryRunOverlapWarning]
    ) {
        self.routeId = routeId
        self.routeName = routeName
        self.totalDistanceMeters = totalDistanceMeters
        self.estimatedDriveDurationSeconds = estimatedDriveDurationSeconds
        self.events = events
        self.overlapWarnings = overlapWarnings
    }
}

public struct DryRunPlaybackFrame: Hashable, Sendable {
    public var elapsedSimSeconds: Double
    public var s: Double
    public var coordinate: GeoCoordinate
    public var headingDegrees: Double
    public var speedMPS: Double
    public var newlyTriggeredEvents: [DryRunEvent]

    public init(
        elapsedSimSeconds: Double,
        s: Double,
        coordinate: GeoCoordinate,
        headingDegrees: Double,
        speedMPS: Double,
        newlyTriggeredEvents: [DryRunEvent]
    ) {
        self.elapsedSimSeconds = elapsedSimSeconds
        self.s = s
        self.coordinate = coordinate
        self.headingDegrees = headingDegrees
        self.speedMPS = speedMPS
        self.newlyTriggeredEvents = newlyTriggeredEvents
    }
}

// MARK: - Virtual Dry-Run Simulator

/// Replays an `EnrichedRoutePackage` virtually using its physics-solved `speedProfile`,
/// computing exact speed-adaptive audio trigger points for every `PaceNote`, standalone `Hazard`,
/// and user `CustomCallWaypoint`, and flagging any audio timing collisions before departure.
public enum RouteDryRunSimulator {
    /// Builds a deterministic dry-run schedule (`DryRunTimeline`) over the entire route.
    public static func buildTimeline(
        for package: EnrichedRoutePackage,
        config: DryRunConfig = .default,
        languageCode: String = "fr"
    ) -> DryRunTimeline {
        let samples = package.samples
        let speedProf = package.speedProfile
        guard samples.count >= 2, samples.count == speedProf.count else {
            return DryRunTimeline(
                routeId: package.id,
                routeName: package.name,
                totalDistanceMeters: package.totalLengthMeters,
                estimatedDriveDurationSeconds: 0.0,
                events: [],
                overlapWarnings: []
            )
        }

        // 1. Integrate simulated travel time t(s) along the physics speed profile
        var simTimes = [Double](repeating: 0.0, count: samples.count)
        for i in 1..<samples.count {
            let ds = max(0.0, samples[i].s - samples[i - 1].s)
            let vAvg = max(3.0, 0.5 * (speedProf[i - 1].vTargetMPS + speedProf[i].vTargetMPS))
            simTimes[i] = simTimes[i - 1] + ds / vAvg
        }
        let totalTime = simTimes.last ?? 0.0

        var events: [DryRunEvent] = []

        // 2. Schedule PaceNote calls using Section 6.1 dynamic anticipation formula:
        //    d_call = max(0, v^2 - v_c^2) / (2 * a_brake) + v * (T_react + t_speech + tau_BT)
        for note in package.paceNotes {
            let speechDur = estimateSpeechDuration(note.spokenText)
            let vc = note.targetSpeedMPS
            // Walk backward from feature start to find exact sample where (featureS - sample.s) >= d_call(sample)
            let triggerIdx = findDynamicTriggerIndex(
                featureS: note.distanceStart,
                targetSpeedMPS: vc,
                speechDurationSeconds: speechDur,
                samples: samples,
                speedProfile: speedProf,
                config: config
            )
            let priority = note.severity <= .grade1 ? 3 : (note.severity <= .grade3 ? 2 : 1)
            events.append(DryRunEvent(
                kind: .paceNote,
                triggerTimeSeconds: simTimes[triggerIdx],
                triggerDistanceS: samples[triggerIdx].s,
                featureDistanceS: note.distanceStart,
                vehicleSpeedMPS: speedProf[triggerIdx].vTargetMPS,
                spokenText: note.spokenText,
                estimatedSpeechDurationSeconds: speechDur,
                priorityRank: priority
            ))
        }

        // 3. Schedule standalone hazards not already embedded inside any PaceNote
        if config.includeStandaloneHazards {
            let attachedIds = Set(package.paceNotes.flatMap { $0.hazards.map(\.id) })
            let formatter = PaceNoteFormatterFactory.make(languageCode: languageCode)
            for hz in package.hazards where !attachedIds.contains(hz.id) {
                let spoken = formatter.formatStandaloneHazard(hz)
                let speechDur = estimateSpeechDuration(spoken)
                let triggerIdx = findDynamicTriggerIndex(
                    featureS: hz.s,
                    targetSpeedMPS: hz.type == .speedBump ? 10.0 : 25.0,
                    speechDurationSeconds: speechDur,
                    samples: samples,
                    speedProfile: speedProf,
                    config: config
                )
                let priority = hz.severity >= .high ? 3 : (hz.severity == .medium ? 2 : 1)
                events.append(DryRunEvent(
                    kind: .standaloneHazard,
                    triggerTimeSeconds: simTimes[triggerIdx],
                    triggerDistanceS: samples[triggerIdx].s,
                    featureDistanceS: hz.s,
                    vehicleSpeedMPS: speedProf[triggerIdx].vTargetMPS,
                    spokenText: spoken,
                    estimatedSpeechDurationSeconds: speechDur,
                    priorityRank: priority
                ))
            }
        }

        // 4. Evaluate user-authored Custom Waypoint Calls along simulated trajectory
        if config.includeCustomWaypoints && !package.customWaypoints.isEmpty {
            var wpEngine = CustomCallTriggerEngine(audioOutputLatencySeconds: config.audioOutputLatencySeconds)
            let baseDate = Date(timeIntervalSince1970: 0)

            for i in 0..<samples.count {
                let sample = samples[i]
                let pose = VehiclePoseSnapshot(
                    coordinate: GeoCoordinate(latitude: sample.latitude, longitude: sample.longitude, altitude: sample.elevation),
                    headingDegrees: sample.headingDegrees,
                    speedMPS: speedProf[i].vTargetMPS,
                    matchedRouteDistanceS: sample.s,
                    timestamp: baseDate.addingTimeInterval(simTimes[i])
                )
                let triggered = wpEngine.evaluate(pose: pose, waypoints: package.customWaypoints)
                for item in triggered {
                    events.append(DryRunEvent(
                        kind: .customWaypointCall,
                        triggerTimeSeconds: simTimes[i],
                        triggerDistanceS: sample.s,
                        featureDistanceS: sample.s + item.distanceAheadMeters,
                        vehicleSpeedMPS: speedProf[i].vTargetMPS,
                        spokenText: item.call.spokenText,
                        estimatedSpeechDurationSeconds: item.call.estimatedSpeechDurationSeconds,
                        priorityRank: item.call.priority.rawValue
                    ))
                }
            }
        }

        // 5. Sort chronologically & detect audio speech overlaps
        events.sort { lhs, rhs in
            if abs(lhs.triggerTimeSeconds - rhs.triggerTimeSeconds) > 1e-6 {
                return lhs.triggerTimeSeconds < rhs.triggerTimeSeconds
            }
            return lhs.priorityRank > rhs.priorityRank
        }

        var overlaps: [DryRunOverlapWarning] = []
        if events.count >= 2 {
            for i in 0..<(events.count - 1) {
                let gap = events[i + 1].triggerTimeSeconds - events[i].speechEndTimeSeconds
                if gap < -0.15 {
                    overlaps.append(DryRunOverlapWarning(
                        firstEventId: events[i].id,
                        secondEventId: events[i + 1].id,
                        overlapSeconds: -gap,
                        distanceS: events[i + 1].triggerDistanceS
                    ))
                }
            }
        }

        return DryRunTimeline(
            routeId: package.id,
            routeName: package.name,
            totalDistanceMeters: package.totalLengthMeters,
            estimatedDriveDurationSeconds: totalTime,
            events: events,
            overlapWarnings: overlaps
        )
    }

    /// Streams virtual playback frames at `config.playbackSpeedMultiplier` for live map/HUD dry-run review.
    public static func playbackStream(
        package: EnrichedRoutePackage,
        timeline: DryRunTimeline,
        config: DryRunConfig = .default,
        frameIntervalSimSeconds: Double = 0.5
    ) -> AsyncStream<DryRunPlaybackFrame> {
        AsyncStream { continuation in
            let task = Task {
                let samples = package.samples
                let speeds = package.speedProfile
                guard samples.count >= 2, samples.count == speeds.count else {
                    continuation.finish()
                    return
                }

                var simTimes = [Double](repeating: 0.0, count: samples.count)
                for i in 1..<samples.count {
                    let ds = max(0.0, samples[i].s - samples[i - 1].s)
                    let vAvg = max(3.0, 0.5 * (speeds[i - 1].vTargetMPS + speeds[i].vTargetMPS))
                    simTimes[i] = simTimes[i - 1] + ds / vAvg
                }

                let stepSim = max(0.1, frameIntervalSimSeconds)
                let sleepNanos = UInt64((stepSim / config.playbackSpeedMultiplier) * 1_000_000_000.0)
                var nextEventIdx = 0
                var t = 0.0
                let tMax = simTimes.last ?? 0.0

                while t <= tMax && !Task.isCancelled {
                    // Find sample at simulated time t
                    let idx = sampleIndex(atTime: t, simTimes: simTimes)
                    let sPt = samples[idx]

                    var firedNow: [DryRunEvent] = []
                    while nextEventIdx < timeline.events.count && timeline.events[nextEventIdx].triggerTimeSeconds <= t {
                        firedNow.append(timeline.events[nextEventIdx])
                        nextEventIdx += 1
                    }

                    continuation.yield(DryRunPlaybackFrame(
                        elapsedSimSeconds: t,
                        s: sPt.s,
                        coordinate: GeoCoordinate(latitude: sPt.latitude, longitude: sPt.longitude, altitude: sPt.elevation),
                        headingDegrees: sPt.headingDegrees,
                        speedMPS: speeds[idx].vTargetMPS,
                        newlyTriggeredEvents: firedNow
                    ))

                    t += stepSim
                    if sleepNanos > 0 && t <= tMax {
                        try? await Task.sleep(nanoseconds: sleepNanos)
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Private Anticipation Helpers

    private static func findDynamicTriggerIndex(
        featureS: Double,
        targetSpeedMPS vc: Double,
        speechDurationSeconds tSpeech: Double,
        samples: [RoadSample],
        speedProfile: [SpeedProfilePoint],
        config: DryRunConfig
    ) -> Int {
        // Locate feature index first
        var featIdx = samples.count - 1
        for i in 0..<samples.count where samples[i].s >= featureS {
            featIdx = i
            break
        }

        // Walk backward to locate the exact earliest index where remaining distance >= d_call
        var bestIdx = featIdx
        var i = featIdx
        while i >= 0 {
            let v = speedProfile[i].vTargetMPS
            let brakingDist = max(0.0, v * v - vc * vc) / (2.0 * config.anticipationBrakeDecelMPS2)
            let reactionDist = v * (config.reactionTimeSeconds + tSpeech + config.audioOutputLatencySeconds)
            let requiredDist = min(320.0, max(20.0, brakingDist + reactionDist))

            let remaining = featureS - samples[i].s
            bestIdx = i
            if remaining >= requiredDist {
                break
            }
            i -= 1
        }
        return bestIdx
    }

    private static func estimateSpeechDuration(_ text: String) -> Double {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).count
        guard words > 0 else { return 0.6 }
        return max(0.7, Double(words) / 2.6 + 0.35)
    }

    private static func sampleIndex(atTime t: Double, simTimes: [Double]) -> Int {
        var lo = 0
        var hi = simTimes.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if simTimes[mid] < t {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }
}
