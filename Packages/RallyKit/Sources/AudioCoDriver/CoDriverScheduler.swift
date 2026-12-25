import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Live Co-Driver Audio Scheduler (Anticipation + Priority Preemption + Too Late Guard)

/// Real-time audio scheduler uniting Mode 2 `EnrichedRoutePackage` notes, Mode 1 Free Ride notes,
/// standalone hazards, and user-authored `CustomCallWaypoint`s into a single priority-managed
/// vocal stream with dynamic speed anticipation, Bluetooth latency compensation, preemption,
/// and the *Too Late Guard* urgency compressor.
public actor CoDriverScheduler {
    public private(set) var config: CoDriverAudioConfig
    private let output: any CoDriverSpeechOutput
    private var waypointEngine: CustomCallTriggerEngine

    private var chunks: [ChunkedPaceCall] = []
    private var standaloneHazards: [Hazard] = []
    private var routeCustomWaypoints: [CustomCallWaypoint] = []
    private var navigationSteps: [NavigationStep] = []

    private var spokenChunkNoteIds: Set<UUID> = []
    private var spokenHazardIds: Set<UUID> = []
    private var spokenNavPreWarnIds: Set<UUID> = []
    private var spokenNavActionIds: Set<UUID> = []

    private var activeAnnouncementPriority: AudioPriority?
    private var activeSpeechEndTime: Date = .distantPast
    public private(set) var lastSpokenAnnouncement: SpokenAnnouncement?

    public init(
        config: CoDriverAudioConfig = .default,
        output: any CoDriverSpeechOutput
    ) {
        self.config = config
        self.output = output
        self.waypointEngine = CustomCallTriggerEngine(audioOutputLatencySeconds: config.bluetoothLatencySeconds)
    }

    public func updateConfig(_ newConfig: CoDriverAudioConfig) {
        self.config = newConfig
        self.waypointEngine.audioOutputLatencySeconds = newConfig.bluetoothLatencySeconds
    }

    /// Loads a Mode 2 `EnrichedRoutePackage` and resets playback state.
    public func loadRoute(
        _ package: EnrichedRoutePackage,
        notationSystem: NotationSystem = .sixToOne
    ) {
        let filteredNotes = Self.suppressNotesCollidingWithIntersections(
            notes: package.paceNotes,
            steps: package.navigationSteps
        )
        self.chunks = PaceNoteChunker.buildChunks(
            from: filteredNotes,
            config: config,
            notationSystem: notationSystem
        )
        let attachedHazardIds = Set(package.paceNotes.flatMap { $0.hazards.map(\.id) })
        self.standaloneHazards = package.hazards.filter { !attachedHazardIds.contains($0.id) }
        self.routeCustomWaypoints = package.customWaypoints
        self.navigationSteps = package.navigationSteps
        self.spokenChunkNoteIds.removeAll()
        self.spokenHazardIds.removeAll()
        self.spokenNavPreWarnIds.removeAll()
        self.spokenNavActionIds.removeAll()
        self.waypointEngine.resetCooldowns()
        self.activeAnnouncementPriority = nil
        self.activeSpeechEndTime = .distantPast
        self.lastSpokenAnnouncement = nil
    }

    /// Speaks an announcement directly (used by Mode 1 Free Ride), sharing priority preemption
    /// and the active speech timer so calls never talk over each other.
    @discardableResult
    public func speakDirect(_ announcement: SpokenAnnouncement, now: Date = Date()) async -> SpokenAnnouncement? {
        let isCurrentlySpeaking = now < activeSpeechEndTime
        if !isCurrentlySpeaking {
            activeAnnouncementPriority = nil
        }

        if isCurrentlySpeaking, let activePrio = activeAnnouncementPriority {
            if announcement.priority <= activePrio {
                return nil
            }
            activeAnnouncementPriority = announcement.priority
            activeSpeechEndTime = now.addingTimeInterval(announcement.estimatedDurationSeconds)
            lastSpokenAnnouncement = announcement
            await output.speak(announcement, interruptCurrent: true)
            return announcement
        }

        activeAnnouncementPriority = announcement.priority
        activeSpeechEndTime = now.addingTimeInterval(announcement.estimatedDurationSeconds)
        lastSpokenAnnouncement = announcement
        await output.speak(announcement, interruptCurrent: false)
        return announcement
    }

    /// Filters out auto-generated pace notes whose span overlaps a major turn-by-turn intersection
    /// so rally calls never collide with "Tournez à gauche" / roundabout instructions.
    private static func suppressNotesCollidingWithIntersections(
        notes: [PaceNote],
        steps: [NavigationStep]
    ) -> [PaceNote] {
        let majorSteps = steps.filter { step in
            switch step.maneuver {
            case .turnLeft, .turnRight, .sharpLeft, .sharpRight, .uTurn, .roundabout:
                return true
            default:
                return false
            }
        }
        guard !majorSteps.isEmpty else { return notes }
        return notes.filter { note in
            if note.isManuallyEdited { return true }
            let lo = note.distanceStart - 22.0
            let hi = note.distanceEnd + 18.0
            return !majorSteps.contains { step in
                step.distanceS >= lo && step.distanceS <= hi
            }
        }
    }

    /// Loads dynamic Mode 1 Free Ride notes for the current sliding horizon.
    public func updateFreeRideNotes(_ notes: [PaceNote], notationSystem: NotationSystem = .sixToOne) {
        self.chunks = PaceNoteChunker.buildChunks(from: notes, config: config, notationSystem: notationSystem)
    }

    /// Resets spoken history (e.g. restarting a stage or Dry-Run).
    public func reset() async {
        spokenChunkNoteIds.removeAll()
        spokenHazardIds.removeAll()
        spokenNavPreWarnIds.removeAll()
        spokenNavActionIds.removeAll()
        waypointEngine.resetCooldowns()
        activeAnnouncementPriority = nil
        activeSpeechEndTime = .distantPast
        lastSpokenAnnouncement = nil
        await output.stopAll()
    }

    /// Evaluates the live vehicle pose, triggers any due pace notes, hazards, or custom waypoints,
    /// applies the Too Late Guard & priority preemption, and returns the spoken announcement if fired.
    @discardableResult
    public func tick(
        pose: VehiclePoseSnapshot,
        globalWaypoints: [CustomCallWaypoint] = []
    ) async -> SpokenAnnouncement? {
        let now = pose.timestamp
        let isCurrentlySpeaking = now < activeSpeechEndTime
        if !isCurrentlySpeaking {
            activeAnnouncementPriority = nil
        }

        var candidates: [SpokenAnnouncement] = []

        // 1. Evaluate Custom Geo-Triggered Waypoint Calls (route + global library)
        let allWaypoints = routeCustomWaypoints + globalWaypoints
        if !allWaypoints.isEmpty {
            let firedWaypoints = waypointEngine.evaluate(pose: pose, waypoints: allWaypoints)
            for item in firedWaypoints {
                let prio: AudioPriority = switch item.call.priority {
                case .critical: .p0Critical
                case .high: .p1TightCorner
                case .normal: .p2Standard
                }
                let dur = item.call.estimatedSpeechDurationSeconds
                candidates.append(SpokenAnnouncement(
                    priority: prio,
                    text: item.call.spokenText,
                    urgentShortText: item.call.spokenText,
                    clipTokens: [],
                    estimatedDurationSeconds: dur,
                    wasCompressedForUrgency: false,
                    isCustomWaypointCall: true,
                    featureDistanceS: (pose.matchedRouteDistanceS ?? 0.0) + item.distanceAheadMeters
                ))
            }
        }

        // 2. Evaluate Mode 2 / horizon PaceNote chunks (when curvilinear position `s` is known)
        if let currentS = pose.matchedRouteDistanceS {
            for chunk in chunks {
                guard let leadId = chunk.noteIds.first, !spokenChunkNoteIds.contains(leadId) else { continue }
                let distAhead = chunk.featureStartS - currentS
                if distAhead < -8.0 {
                    // Already passed -> mark skipped so it never fires late behind the car
                    chunk.noteIds.forEach { spokenChunkNoteIds.insert($0) }
                    continue
                }

                let requiredDist = config.callDistanceMeters(
                    currentSpeedMPS: pose.speedMPS,
                    targetSpeedMPS: chunk.targetSpeedMPS,
                    speechDurationSeconds: chunk.estimatedDurationSeconds
                )

                if distAhead <= requiredDist {
                    // Check Too Late Guard: if remaining time to feature < full speech duration + 0.65 s
                    // and car is moving briskly (> 8 m/s), compress immediately to short urgent call!
                    let timeRemaining = pose.speedMPS > 1.0 ? (distAhead / pose.speedMPS) : 99.0
                    let needCompression = pose.speedMPS > 8.0
                        && timeRemaining < (chunk.estimatedDurationSeconds + 0.65)
                        && chunk.urgentShortText.count < chunk.fullText.count

                    let chosenText = needCompression ? chunk.urgentShortText : chunk.fullText
                    let chosenDur = needCompression
                        ? PaceNoteChunker.estimateDuration(for: chunk.urgentShortText, cadence: config.speechCadenceMultiplier * 1.15)
                        : chunk.estimatedDurationSeconds

                    chunk.noteIds.forEach { spokenChunkNoteIds.insert($0) }
                    candidates.append(SpokenAnnouncement(
                        priority: needCompression ? max(chunk.priority, .p1TightCorner) : chunk.priority,
                        text: chosenText,
                        urgentShortText: chunk.urgentShortText,
                        clipTokens: needCompression ? [] : chunk.clipTokens,
                        estimatedDurationSeconds: chosenDur,
                        wasCompressedForUrgency: needCompression,
                        isCustomWaypointCall: false,
                        featureDistanceS: chunk.featureStartS
                    ))
                }
            }

            // 3. Evaluate standalone hazards
            let formatter = PaceNoteFormatterFactory.make(languageCode: config.languageCode)
            for hz in standaloneHazards where !spokenHazardIds.contains(hz.id) {
                let distAhead = hz.s - currentS
                if distAhead < -8.0 {
                    spokenHazardIds.insert(hz.id)
                    continue
                }
                let text = formatter.formatStandaloneHazard(hz)
                let dur = PaceNoteChunker.estimateDuration(for: text, cadence: config.speechCadenceMultiplier)
                let reqDist = config.callDistanceMeters(
                    currentSpeedMPS: pose.speedMPS,
                    targetSpeedMPS: hz.type == .speedBump ? 10.0 : max(10.0, pose.speedMPS - 5.0),
                    speechDurationSeconds: dur
                )
                if distAhead <= reqDist {
                    spokenHazardIds.insert(hz.id)
                    let prio: AudioPriority = hz.severity >= .high ? .p0Critical : (hz.severity == .medium ? .p1TightCorner : .p2Standard)
                    candidates.append(SpokenAnnouncement(
                        priority: prio,
                        text: text,
                        urgentShortText: text,
                        estimatedDurationSeconds: dur,
                        isCustomWaypointCall: false,
                        featureDistanceS: hz.s
                    ))
                }
            }
            // 4. Evaluate Turn-by-Turn GPS Navigation instructions (pre-warning ~220 m + action ~55 m)
            for step in navigationSteps where step.maneuver != .depart {
                let distAhead = step.distanceS - currentS
                if distAhead < -15.0 {
                    spokenNavPreWarnIds.insert(step.id)
                    spokenNavActionIds.insert(step.id)
                    continue
                }

                let actionDist = max(45.0, min(95.0, pose.speedMPS * 3.5))
                let preWarnDist = max(180.0, min(320.0, pose.speedMPS * 10.0))

                if !spokenNavActionIds.contains(step.id) && distAhead <= actionDist {
                    spokenNavActionIds.insert(step.id)
                    spokenNavPreWarnIds.insert(step.id)
                    let text = step.instructionText
                    let dur = PaceNoteChunker.estimateDuration(for: text, cadence: config.speechCadenceMultiplier)
                    candidates.append(SpokenAnnouncement(
                        priority: .p1TightCorner,
                        text: text,
                        urgentShortText: text,
                        estimatedDurationSeconds: dur,
                        isCustomWaypointCall: false,
                        featureDistanceS: step.distanceS
                    ))
                } else if !spokenNavPreWarnIds.contains(step.id) && distAhead <= preWarnDist && distAhead > actionDist + 60.0 {
                    spokenNavPreWarnIds.insert(step.id)
                    let rounded = max(100, Int((distAhead / 50.0).rounded()) * 50)
                    let text = "Dans \(rounded) mètres, \(step.instructionText.prefix(1).lowercased() + step.instructionText.dropFirst())"
                    let dur = PaceNoteChunker.estimateDuration(for: text, cadence: config.speechCadenceMultiplier)
                    candidates.append(SpokenAnnouncement(
                        priority: .p2Standard,
                        text: text,
                        urgentShortText: step.instructionText,
                        estimatedDurationSeconds: dur,
                        isCustomWaypointCall: false,
                        featureDistanceS: step.distanceS
                    ))
                }
            }
        }

        guard !candidates.isEmpty else { return nil }

        // Select highest-priority candidate (tie-break by closest upcoming feature)
        candidates.sort { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority > rhs.priority
            }
            return lhs.featureDistanceS < rhs.featureDistanceS
        }
        let chosen = candidates[0]

        // Preemption logic: if currently speaking, only interrupt if incoming priority is strictly higher
        if isCurrentlySpeaking, let activePrio = activeAnnouncementPriority {
            if chosen.priority <= activePrio {
                return nil
            }
            activeAnnouncementPriority = chosen.priority
            activeSpeechEndTime = now.addingTimeInterval(chosen.estimatedDurationSeconds)
            lastSpokenAnnouncement = chosen
            await output.speak(chosen, interruptCurrent: true)
            return chosen
        }

        activeAnnouncementPriority = chosen.priority
        activeSpeechEndTime = now.addingTimeInterval(chosen.estimatedDurationSeconds)
        lastSpokenAnnouncement = chosen
        await output.speak(chosen, interruptCurrent: false)
        return chosen
    }
}
