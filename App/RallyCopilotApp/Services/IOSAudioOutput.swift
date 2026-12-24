import AudioCoDriver
import AVFoundation
import Foundation

public struct InstalledVoiceOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let language: String
    public let qualityRank: Int
    public let qualityBadge: String
}

/// iOS `AVAudioSession` + `AVSpeechSynthesizer` co-driver voice output tuned for
/// natural, fluid French cadence with neural Premium/Enhanced voice auto-selection,
/// smooth punctuation normalization, Bluetooth A2DP ducking, and P0 priority preemption.
@MainActor
public final class IOSAudioOutput: CoDriverSpeechOutput {
    private let synthesizer = AVSpeechSynthesizer()
    private var isSessionConfigured = false

    /// User-selected voice identifier (persisted). Nil = auto-select best French neural voice.
    public var selectedVoiceIdentifier: String? {
        didSet {
            UserDefaults.standard.set(selectedVoiceIdentifier, forKey: "rally.voiceIdentifier")
        }
    }
    /// Natural fluid speaking rate (0.50–0.57 on AVSpeechUtterance scale sounds crisp and human).
    public var baseSpeechRate: Float = 0.525 {
        didSet {
            UserDefaults.standard.set(baseSpeechRate, forKey: "rally.speechRate")
        }
    }
    /// Mutes/unmutes live co-driver voice output (persisted).
    public var isMuted: Bool = UserDefaults.standard.bool(forKey: "rally.audioMuted") {
        didSet {
            UserDefaults.standard.set(isMuted, forKey: "rally.audioMuted")
            if isMuted && synthesizer.isSpeaking {
                synthesizer.stopSpeaking(at: .immediate)
            }
        }
    }
    public var languageCode: String = "fr-FR"

    public init() {
        self.selectedVoiceIdentifier = UserDefaults.standard.string(forKey: "rally.voiceIdentifier")
        let savedRate = UserDefaults.standard.float(forKey: "rally.speechRate")
        if savedRate >= 0.40 && savedRate <= 0.65 {
            self.baseSpeechRate = savedRate
        }
    }

    /// Lists installed French voices sorted from highest neural quality (Premium -> Enhanced -> Standard).
    public func availableFrenchVoices() -> [InstalledVoiceOption] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix("fr") }
            .map { v in
                let (rank, badge): (Int, String) = switch v.quality {
                case .premium: (3, "★ Premium Neuronal")
                case .enhanced: (2, "★ Améliorée")
                default: (1, "Standard")
                }
                return InstalledVoiceOption(
                    id: v.identifier,
                    name: "\(v.name) (\(v.language))",
                    language: v.language,
                    qualityRank: rank,
                    qualityBadge: badge
                )
            }
            .sorted { lhs, rhs in
                if lhs.qualityRank != rhs.qualityRank { return lhs.qualityRank > rhs.qualityRank }
                return lhs.name < rhs.name
            }
    }

    public var activeVoiceDisplayName: String {
        let v = resolvedVoice(for: languageCode)
        guard let v else { return "Français (Système)" }
        let suffix: String = switch v.quality {
        case .premium: " • Premium"
        case .enhanced: " • Améliorée"
        default: " • Standard"
        }
        return "\(v.name)\(suffix)"
    }

    public var hasHighQualityFrenchVoiceInstalled: Bool {
        availableFrenchVoices().contains { $0.qualityRank >= 2 }
    }

    public func configureAudioSession() {
        guard !isSessionConfigured else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playback,
                mode: .voicePrompt,
                options: [.duckOthers, .allowBluetoothA2DP, .mixWithOthers]
            )
            try session.setActive(true)
            isSessionConfigured = true
        } catch {
            // Non-fatal; AVSpeechSynthesizer still speaks on default audio route.
        }
    }

    public func speak(_ announcement: SpokenAnnouncement, interruptCurrent: Bool) async {
        guard !isMuted else { return }
        configureAudioSession()
        if interruptCurrent && synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let smoothText = normalizeNaturalFrenchProsody(announcement.text)
        let utterance = AVSpeechUtterance(string: smoothText)
        utterance.voice = resolvedVoice(for: languageCode)

        let urgentBoost: Float = (announcement.wasCompressedForUrgency || announcement.priority == .p0Critical) ? 0.025 : 0.0
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(0.42, baseSpeechRate + urgentBoost))
        // Slightly calmer/warmer human vocal pitch (0.98) for normal calls, crisp (1.03) for P0 urgent alerts
        utterance.pitchMultiplier = announcement.priority == .p0Critical ? 1.03 : 0.98
        utterance.preUtteranceDelay = 0.0
        utterance.postUtteranceDelay = 0.08
        synthesizer.speak(utterance)
    }

    /// Immediate voice preview helper for Waypoint Editor and Settings.
    public func previewText(_ text: String, language: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        configureAudioSession()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: normalizeNaturalFrenchProsody(trimmed))
        utterance.voice = resolvedVoice(for: language ?? languageCode)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(0.42, baseSpeechRate))
        utterance.pitchMultiplier = 0.98
        synthesizer.speak(utterance)
    }

    public func stopAll() async {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Voice Selection & Natural French Prosody Cleanup

    private func resolvedVoice(for bcp47: String) -> AVSpeechSynthesisVoice? {
        if let customId = selectedVoiceIdentifier,
           let customVoice = AVSpeechSynthesisVoice(identifier: customId) {
            return customVoice
        }

        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(bcp47.lowercased().prefix(2))
        }
        // Prefer fr-FR Premium / Enhanced natural voices (Audrey / Thomas / Aurélie) over compact voices
        let frFR = voices.filter { $0.language.lowercased() == "fr-fr" }
        let pool = frFR.isEmpty ? voices : frFR

        if let premium = pool.first(where: { $0.quality == .premium }) { return premium }
        if let enhanced = pool.first(where: { $0.quality == .enhanced }) { return enhanced }
        return AVSpeechSynthesisVoice(language: bcp47) ?? AVSpeechSynthesisVoice(language: "fr-FR")
    }

    private func normalizeNaturalFrenchProsody(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: ",,", with: ",")
            .replacingOccurrences(of: " m,", with: " mètres,")
            .replacingOccurrences(of: " km/h", with: " kilomètres heure")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Ensure smooth natural sentence cadence without abrupt TTS cutoff
        if !s.hasSuffix(".") && !s.hasSuffix("!") && !s.hasSuffix("?") {
            s += "."
        }
        return s
    }
}
