import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Audio Configuration, Verbosity & Driving Mode

public enum VerbosityLevel: String, Codable, Hashable, Sendable, CaseIterable {
    /// Direction + grade + critical hazards only.
    case essential
    /// Standard rally cadence: distances, modifiers, sur/et, crests/bumps/speed bumps.
    case rally
    /// Full context: adds surface, braking advice, visibility, wet/ice/glare alerts.
    case complete
}

public enum DrivingDisplayMode: String, Codable, Hashable, Sendable, CaseIterable {
    /// Public open road: defensive road-reading priority, live lap-delta hidden by default.
    case openRoad
    /// Closed stage / circuit session: full telemetry & split deltas available.
    case closedSession
}

public enum AudioPriority: Int, Codable, Hashable, Sendable, Comparable, CaseIterable {
    /// Secondary info, telemetry context, gentle notices.
    case p3Info = 1
    /// Fast corners (4–6), moderate bumps, standard info.
    case p2Standard = 2
    /// Tight corners (1–3), hard braking, high-priority custom calls.
    case p1TightCorner = 3
    /// Immediate critical danger, sudden hairpin, off-route alert, critical custom waypoint.
    case p0Critical = 4

    public static func < (lhs: AudioPriority, rhs: AudioPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct CoDriverAudioConfig: Codable, Hashable, Sendable {
    /// Driver reaction lead margin (seconds, typically 2.0–4.5 s).
    public var reactionTimeSeconds: Double
    /// Compensated Bluetooth A2DP / speaker output latency (seconds, 0.0–0.50 s).
    public var bluetoothLatencySeconds: Double
    /// Nominal braking deceleration used in dynamic call anticipation formula (m/s²).
    public var anticipationBrakeDecelMPS2: Double
    public var verbosity: VerbosityLevel
    public var drivingMode: DrivingDisplayMode
    public var languageCode: String
    /// Speech rate multiplier (1.0 = normal rally pace ~2.6 words/s).
    public var speechCadenceMultiplier: Double
    /// When false (default), silences GPS turn-by-turn street names so only pure rally calls speak.
    public var speakTurnByTurnInstructions: Bool

    public init(
        reactionTimeSeconds: Double = 1.6,
        bluetoothLatencySeconds: Double = 0.25,
        anticipationBrakeDecelMPS2: Double = 6.5,
        verbosity: VerbosityLevel = .rally,
        drivingMode: DrivingDisplayMode = .openRoad,
        languageCode: String = "fr",
        speechCadenceMultiplier: Double = 1.0,
        speakTurnByTurnInstructions: Bool = false
    ) {
        self.reactionTimeSeconds = min(6.0, max(0.8, reactionTimeSeconds))
        self.bluetoothLatencySeconds = min(0.6, max(0.0, bluetoothLatencySeconds))
        self.anticipationBrakeDecelMPS2 = max(2.5, anticipationBrakeDecelMPS2)
        self.verbosity = verbosity
        self.drivingMode = drivingMode
        self.languageCode = languageCode
        self.speechCadenceMultiplier = min(1.5, max(0.7, speechCadenceMultiplier))
        self.speakTurnByTurnInstructions = speakTurnByTurnInstructions
    }

    public static let `default` = CoDriverAudioConfig()

    /// Dynamic anticipation distance formula (Section 6.1):
    ///   `d_call = max(0, v^2 - v_c^2) / (2 * a_brake) + v * (T_react + t_speech + tau_BT + extraLead)`
    public func callDistanceMeters(
        currentSpeedMPS v: Double,
        targetSpeedMPS vc: Double,
        speechDurationSeconds tSpeech: Double,
        extraLeadSeconds: Double = 0.0
    ) -> Double {
        let brakingDist = max(0.0, v * v - vc * vc) / (2.0 * anticipationBrakeDecelMPS2)
        let leadDist = v * (reactionTimeSeconds + tSpeech + bluetoothLatencySeconds + max(0.0, extraLeadSeconds))
        return min(280.0, max(22.0, brakingDist + leadDist))
    }
}

// MARK: - Speech Output Abstraction (ClipStitcher + AVSpeechSynthesizer Bridge)

public struct SpokenAnnouncement: Hashable, Sendable, Identifiable {
    public var id: UUID
    public var priority: AudioPriority
    /// Full natural rally phrase (or user-written custom waypoint call).
    public var text: String
    /// Short emergency form emitted by the Too Late Guard if driver accelerates late.
    public var urgentShortText: String
    /// Pre-tokenized voice clip keys for zero-latency `AVAudioEngine` clip stitching (empty for free-form custom calls).
    public var clipTokens: [String]
    /// Estimated spoken duration in seconds.
    public var estimatedDurationSeconds: Double
    /// Whether this announcement was compressed by the Too Late Guard.
    public var wasCompressedForUrgency: Bool
    public var isCustomWaypointCall: Bool
    public var featureDistanceS: Double

    public init(
        id: UUID = UUID(),
        priority: AudioPriority,
        text: String,
        urgentShortText: String,
        clipTokens: [String] = [],
        estimatedDurationSeconds: Double,
        wasCompressedForUrgency: Bool = false,
        isCustomWaypointCall: Bool = false,
        featureDistanceS: Double
    ) {
        self.id = id
        self.priority = priority
        self.text = text
        self.urgentShortText = urgentShortText
        self.clipTokens = clipTokens
        self.estimatedDurationSeconds = estimatedDurationSeconds
        self.wasCompressedForUrgency = wasCompressedForUrgency
        self.isCustomWaypointCall = isCustomWaypointCall
        self.featureDistanceS = featureDistanceS
    }
}

/// Platform-agnostic audio speaker sink implemented on iOS via `AVAudioEngine` + `AVSpeechSynthesizer`.
public protocol CoDriverSpeechOutput: Sendable {
    var reportsPlaybackState: Bool { get }
    var isSpeaking: Bool { get async }
    func speak(_ announcement: SpokenAnnouncement, interruptCurrent: Bool) async
    func stopAll() async
}

public extension CoDriverSpeechOutput {
    var reportsPlaybackState: Bool { false }
    var isSpeaking: Bool {
        get async { false }
    }
}
