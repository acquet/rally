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
/// smooth punctuation normalization, Bluetooth A2DP ducking, interruption recovery,
/// automatic un-ducking between calls, and background/lock-screen reliability.
@MainActor
public final class IOSAudioOutput: NSObject, CoDriverSpeechOutput, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var isCategoryConfigured = false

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

    public override init() {
        self.selectedVoiceIdentifier = UserDefaults.standard.string(forKey: "rally.voiceIdentifier")
        let savedRate = UserDefaults.standard.float(forKey: "rally.speechRate")
        if savedRate >= 0.40 && savedRate <= 0.65 {
            self.baseSpeechRate = savedRate
        }
        super.init()
        synthesizer.delegate = self
        observeAudioSessionNotifications()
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
        let session = AVAudioSession.sharedInstance()
        do {
            if !isCategoryConfigured {
                try session.setCategory(
                    .playback,
                    mode: .voicePrompt,
                    options: [.duckOthers, .allowBluetoothA2DP, .mixWithOthers]
                )
                isCategoryConfigured = true
            }
            try session.setActive(true)
        } catch {
            // Reset flag so the next call retries category configuration cleanly after interruptions/lock-screen
            isCategoryConfigured = false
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
        deactivateDuckingIfIdle()
    }

    // MARK: - AVSpeechSynthesizerDelegate (Swift 6 nonisolated -> MainActor)

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.deactivateDuckingIfIdle()
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.deactivateDuckingIfIdle()
        }
    }

    private func deactivateDuckingIfIdle() {
        guard !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Interruption & Media Reset Recovery

    private func observeAudioSessionNotifications() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            let optionsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                if typeRaw == AVAudioSession.InterruptionType.ended.rawValue,
                   AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume) {
                    self.configureAudioSession()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isCategoryConfigured = false
                self?.configureAudioSession()
            }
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
