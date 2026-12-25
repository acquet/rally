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

    private enum MarkAction {
        case chunk([UUID])
        case hazard(UUID)
        case navPreWarn(UUID)
        case navAction(UUID)
        case none
    }

    private struct CandidateEntry {
        let announcement: SpokenAnnouncement
        let markAction: MarkAction
    }

    private var activeAnnouncementPriority: AudioPriority?
    private var activeSpeechStartTime: Date = .distantPast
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
        let filteredNotes = config.speakTurnByTurnInstructions
            ? Self.suppressNotesCollidingWithIntersections(
                notes: package.paceNotes,
                steps: package.navigationSteps
            )
            : package.paceNotes
        self.chunks = PaceNoteChunker.buildChunks(
            from: filteredNotes,
            config: config,
            notationSystem: notationSystem
        )
        let attachedHazardIds = Set(package.paceNotes.flatMap { $0.hazards.map(\.id) })
        let unattached = package.hazards
            .filter { !attachedHazardIds.contains($0.id) }
            .sorted { $0.s < $1.s }
        var dedupedHazards: [Hazard] = []
        dedupedHazards.reserveCapacity(unattached.count)
        for hz in unattached {
            if let prev = dedupedHazards.last(where: { $0.type == hz.type }), abs(hz.s - prev.s) < 45.0 {
                continue
            }
            dedupedHazards.append(hz)
        }
        self.standaloneHazards = dedupedHazards
        self.routeCustomWaypoints = package.customWaypoints
        self.navigationSteps = package.navigationSteps
        self.spokenChunkNoteIds.removeAll()
        self.spokenHazardIds.removeAll()
        self.spokenNavPreWarnIds.removeAll()
        self.spokenNavActionIds.removeAll()
        self.waypointEngine.resetCooldowns()
        self.activeAnnouncementPriority = nil
        self.activeSpeechStartTime = .distantPast
        self.activeSpeechEndTime = .distantPast
        self.lastSpokenAnnouncement = nil
    }

    /// Speaks an announcement directly (used by Mode 1 Free Ride), sharing priority preemption
    /// and the active speech timer so calls never talk over each other.
    @discardableResult
    public func speakDirect(_ announcement: SpokenAnnouncement, now: Date = Date()) async -> SpokenAnnouncement? {
        let isCurrentlySpeaking = await evaluateIsCurrentlySpeaking(now: now)
        if !isCurrentlySpeaking {
            activeAnnouncementPriority = nil
        }

        if isCurrentlySpeaking, let activePrio = activeAnnouncementPriority {
            if announcement.priority <= activePrio {
                return nil
            }
            activeAnnouncementPriority = announcement.priority
            activeSpeechStartTime = now
            activeSpeechEndTime = now.addingTimeInterval(announcement.estimatedDurationSeconds)
            lastSpokenAnnouncement = announcement
            await output.speak(announcement, interruptCurrent: true)
            return announcement
        }

        activeAnnouncementPriority = announcement.priority
        activeSpeechStartTime = now
        activeSpeechEndTime = now.addingTimeInterval(announcement.estimatedDurationSeconds)
        lastSpokenAnnouncement = announcement
        await output.speak(announcement, interruptCurrent: false)
        return announcement
    }

    private func evaluateIsCurrentlySpeaking(now: Date) async -> Bool {
        if output.reportsPlaybackState {
            let outputBusy = await output.isSpeaking
            return (now < activeSpeechEndTime) && (outputBusy || now.timeIntervalSince(activeSpeechStartTime) < 0.35)
        }
        return now < activeSpeechEndTime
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
        activeSpeechStartTime = .distantPast
        activeSpeechEndTime = .distantPast
        lastSpokenAnnouncement = nil
        await output.stopAll()
    }

    /// Evaluates the live vehicle pose, triggers any due pace notes, hazards, or custom waypoints,
    /// applies the Too Late Guard & priority preemption, and returns the spoken announcement if fired.
    /// Candidates are NEVER marked spoken until actually dispatched so no call is silently dropped.
    @discardableResult
    public func tick(
        pose: VehiclePoseSnapshot,
        globalWaypoints: [CustomCallWaypoint] = []
    ) async -> SpokenAnnouncement? {
        let now = pose.timestamp
        let isCurrentlySpeaking = await evaluateIsCurrentlySpeaking(now: now)
        if !isCurrentlySpeaking {
            activeAnnouncementPriority = nil
        }

        var candidates: [CandidateEntry] = []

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
                candidates.append(CandidateEntry(
                    announcement: SpokenAnnouncement(
                        priority: prio,
                        text: item.call.spokenText,
                        urgentShortText: item.call.spokenText,
                        clipTokens: [],
                        estimatedDurationSeconds: dur,
                        wasCompressedForUrgency: false,
                        isCustomWaypointCall: true,
                        featureDistanceS: (pose.matchedRouteDistanceS ?? 0.0) + item.distanceAheadMeters
                    ),
                    markAction: .none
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
                    speechDurationSeconds: chunk.estimatedDurationSeconds,
                    extraLeadSeconds: chunk.priority == .p0Critical ? 0.45 : 0.0
                )

                if distAhead <= requiredDist {
                    let timeRemaining = pose.speedMPS > 1.0 ? (distAhead / pose.speedMPS) : 99.0
                    let needCompression = pose.speedMPS > 8.0
                        && timeRemaining < (chunk.estimatedDurationSeconds + 0.65)
                        && chunk.urgentShortText.count < chunk.fullText.count

                    let chosenText = needCompression ? chunk.urgentShortText : chunk.fullText
                    let chosenTokens = needCompression ? chunk.urgentClipTokens : chunk.clipTokens
                    let chosenDur = needCompression
                        ? (!chosenTokens.isEmpty ? 0.65 : PaceNoteChunker.estimateDuration(for: chunk.urgentShortText, cadence: config.speechCadenceMultiplier * 1.15))
                        : chunk.estimatedDurationSeconds

                    candidates.append(CandidateEntry(
                        announcement: SpokenAnnouncement(
                            priority: needCompression ? max(chunk.priority, .p1TightCorner) : chunk.priority,
                            text: chosenText,
                            urgentShortText: chunk.urgentShortText,
                            clipTokens: chosenTokens,
                            estimatedDurationSeconds: chosenDur,
                            wasCompressedForUrgency: needCompression,
                            isCustomWaypointCall: false,
                            featureDistanceS: chunk.featureStartS
                        ),
                        markAction: .chunk(chunk.noteIds)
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
                    let prio: AudioPriority = hz.severity >= .high ? .p0Critical : (hz.severity == .medium ? .p1TightCorner : .p2Standard)
                    let hzTokens: [String] = switch hz.type {
                    case .bump, .pothole, .roughRoad: ["attention", "bosse"]
                    case .speedBump: ["attention", "dos_dane"]
                    case .gravel: ["attention", "gravier"]
                    case .crest: ["sur_crete"]
                    case .dip: ["compression"]
                    case .steepDrop: ["plonge"]
                    case .dontCut: ["ne_pas_couper"]
                    default: []
                    }
                    candidates.append(CandidateEntry(
                        announcement: SpokenAnnouncement(
                            priority: prio,
                            text: text,
                            urgentShortText: text,
                            clipTokens: hzTokens,
                            estimatedDurationSeconds: dur,
                            isCustomWaypointCall: false,
                            featureDistanceS: hz.s
                        ),
                        markAction: .hazard(hz.id)
                    ))
                }
            }

            // 4. Evaluate Turn-by-Turn GPS Navigation instructions ONLY when explicitly enabled
            if config.speakTurnByTurnInstructions {
                for step in navigationSteps {
                    switch step.maneuver {
                    case .depart, .straight, .keepLeft, .keepRight:
                        continue
                    default:
                        break
                    }
                    let distAhead = step.distanceS - currentS
                    if distAhead < -15.0 {
                        spokenNavPreWarnIds.insert(step.id)
                        spokenNavActionIds.insert(step.id)
                        continue
                    }

                    let actionDist = max(45.0, min(95.0, pose.speedMPS * 3.5))
                    let preWarnDist = max(180.0, min(320.0, pose.speedMPS * 10.0))

                    if !spokenNavActionIds.contains(step.id) && distAhead <= actionDist {
                        let text = step.instructionText
                        let dur = PaceNoteChunker.estimateDuration(for: text, cadence: config.speechCadenceMultiplier)
                        candidates.append(CandidateEntry(
                            announcement: SpokenAnnouncement(
                                priority: .p1TightCorner,
                                text: text,
                                urgentShortText: text,
                                estimatedDurationSeconds: dur,
                                isCustomWaypointCall: false,
                                featureDistanceS: step.distanceS
                            ),
                            markAction: .navAction(step.id)
                        ))
                    } else if !spokenNavPreWarnIds.contains(step.id) && distAhead <= preWarnDist && distAhead > actionDist + 60.0 {
                        let rounded = max(100, Int((distAhead / 50.0).rounded()) * 50)
                        let text = "Dans \(rounded) mètres, \(step.instructionText.prefix(1).lowercased() + step.instructionText.dropFirst())"
                        let dur = PaceNoteChunker.estimateDuration(for: text, cadence: config.speechCadenceMultiplier)
                        candidates.append(CandidateEntry(
                            announcement: SpokenAnnouncement(
                                priority: .p2Standard,
                                text: text,
                                urgentShortText: step.instructionText,
                                estimatedDurationSeconds: dur,
                                isCustomWaypointCall: false,
                                featureDistanceS: step.distanceS
                            ),
                            markAction: .navPreWarn(step.id)
                        ))
                    }
                }
            }
        }

        guard !candidates.isEmpty else { return nil }

        // Select highest-priority candidate (tie-break by closest upcoming feature)
        candidates.sort { lhs, rhs in
            if lhs.announcement.priority != rhs.announcement.priority {
                return lhs.announcement.priority > rhs.announcement.priority
            }
            return lhs.announcement.featureDistanceS < rhs.announcement.featureDistanceS
        }
        let chosen = candidates[0]

        // Preemption logic: if currently speaking, only interrupt if incoming priority is strictly higher.
        // Do NOT mark `chosen` as spoken when deferred so it fires cleanly once the current call finishes!
        if isCurrentlySpeaking, let activePrio = activeAnnouncementPriority {
            if chosen.announcement.priority <= activePrio {
                return nil
            }
            applyMarkAction(chosen.markAction)
            activeAnnouncementPriority = chosen.announcement.priority
            activeSpeechStartTime = now
            activeSpeechEndTime = now.addingTimeInterval(chosen.announcement.estimatedDurationSeconds)
            lastSpokenAnnouncement = chosen.announcement
            await output.speak(chosen.announcement, interruptCurrent: true)
            return chosen.announcement
        }

        applyMarkAction(chosen.markAction)
        activeAnnouncementPriority = chosen.announcement.priority
        activeSpeechStartTime = now
        activeSpeechEndTime = now.addingTimeInterval(chosen.announcement.estimatedDurationSeconds)
        lastSpokenAnnouncement = chosen.announcement
        await output.speak(chosen.announcement, interruptCurrent: false)
        return chosen.announcement
    }

    private func applyMarkAction(_ action: MarkAction) {
        switch action {
        case .chunk(let ids):
            ids.forEach { spokenChunkNoteIds.insert($0) }
        case .hazard(let id):
            spokenHazardIds.insert(id)
        case .navPreWarn(let id):
            spokenNavPreWarnIds.insert(id)
        case .navAction(let id):
            spokenNavActionIds.insert(id)
            spokenNavPreWarnIds.insert(id)
        case .none:
            break
        }
    }
}
