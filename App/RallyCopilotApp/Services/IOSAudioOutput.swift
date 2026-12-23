import AudioCoDriver
import AVFoundation
import Foundation

/// iOS `AVAudioSession` + `AVSpeechSynthesizer` co-driver voice output supporting
/// background audio, Bluetooth A2DP / car stereo ducking, and P0 priority preemption.
@MainActor
public final class IOSAudioOutput: CoDriverSpeechOutput {
    private let synthesizer = AVSpeechSynthesizer()
    private var isSessionConfigured = false
    public var speechRateMultiplier: Float = 1.06
    public var languageCode: String = "fr-FR"

    public init() {}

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
            // Best-effort configuration; AVSpeechSynthesizer still functions with default session.
        }
    }

    public func speak(_ announcement: SpokenAnnouncement, interruptCurrent: Bool) async {
        configureAudioSession()
        if interruptCurrent && synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: announcement.text)
        utterance.voice = preferredVoice(for: languageCode)
        let baseRate = AVSpeechUtteranceDefaultSpeechRate * speechRateMultiplier
        let urgentBoost: Float = announcement.wasCompressedForUrgency || announcement.priority == .p0Critical ? 1.08 : 1.0
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, baseRate * urgentBoost)
        utterance.pitchMultiplier = announcement.priority == .p0Critical ? 1.08 : 1.0
        utterance.preUtteranceDelay = 0.0
        utterance.postUtteranceDelay = 0.05
        synthesizer.speak(utterance)
    }

    /// Immediate voice preview helper for the Custom Waypoint editor and Settings screen.
    public func previewText(_ text: String, language: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        configureAudioSession()
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = preferredVoice(for: language ?? languageCode)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * speechRateMultiplier)
        synthesizer.speak(utterance)
    }

    public func stopAll() async {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    private func preferredVoice(for bcp47: String) -> AVSpeechSynthesisVoice? {
        let normalized = bcp47.lowercased()
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().hasPrefix(normalized.prefix(2))
        }
        // Prefer enhanced / premium neural Apple voices installed on iPhone
        if let premium = voices.first(where: { $0.quality == .premium }) {
            return premium
        }
        if let enhanced = voices.first(where: { $0.quality == .enhanced }) {
            return enhanced
        }
        return AVSpeechSynthesisVoice(language: bcp47) ?? AVSpeechSynthesisVoice(language: "fr-FR")
    }
}
