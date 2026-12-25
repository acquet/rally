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

/// iOS Studio Neural Clip-Stitcher + upgraded `AVSpeechSynthesizer` fallback co-driver output.
/// - Primary engine: zero-latency gapless playback of 54 bundled French neural studio clips
///   (`fr-FR-HenriNeural`) stitched into ONE contiguous PCM buffer with silence trimming,
///   6 ms smooth fades, natural French rally cadence, and optional intercom chime before P0 calls.
/// - Fallback engine (free-form user waypoints / Studio toggle OFF): `.spokenAudio` session with
///   debounced 1.8 s un-ducking, novelty-voice filtering, crisp `0.48` diction rate, `1.0` pitch,
///   and bare rally digit expansion ("Gauche 4" -> "Gauche quatre").
@MainActor
public final class IOSAudioOutput: NSObject, CoDriverSpeechOutput, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var isCategoryConfigured = false

    // Gapless Studio Audio Engine (single engine for both clips and intercom chime!)
    private var audioEngine: AVAudioEngine?
    private var audioPlayer: AVAudioPlayerNode?
    private var clipCache: [String: AVAudioPCMBuffer] = [:]
    private var chimeBuffer: AVAudioPCMBuffer?
    private var isPlayingStudioClips: Bool = false
    private var studioPlaybackGeneration: Int = 0
    private var unduckWorkItem: DispatchWorkItem?
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100.0, channels: 1)!
    private let isUITestMode = ProcessInfo.processInfo.arguments.contains("-UITestMode")

    private static let excludedNoveltyNames: Set<String> = [
        "eddy", "flo", "grandma", "grandpa", "jacques", "reed", "rocko", "sandy",
        "shelley", "superstar", "trinoids", "wobble", "zarvox", "albert", "bad news",
        "bahh", "bells", "boing", "bubbles", "cellos", "good news", "jester", "organ",
    ]

    private static let rhythmPauseBeforeTokens: Set<String> = [
        "gros_frein", "frein", "soulage", "sur", "et", "attention",
    ]

    // MARK: - CoDriverSpeechOutput State Reporting

    public nonisolated var reportsPlaybackState: Bool { true }

    public var isSpeaking: Bool {
        get async {
            isPlayingStudioClips || synthesizer.isSpeaking
        }
    }

    // MARK: - Persisted User Preferences

    /// Uses bundled Studio Neural French clips for zero-latency human-quality rally calls (default true).
    public var isNeuralStudioVoiceEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isNeuralStudioVoiceEnabled, forKey: "rally.neuralStudioVoiceEnabled")
        }
    }

    /// Plays a subtle dual-tone intercom chime before P0 critical calls (persisted, default true).
    public var isIntercomChimeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isIntercomChimeEnabled, forKey: "rally.intercomChimeEnabled")
        }
    }

    /// User-selected fallback TTS voice identifier (persisted). Nil = auto-select best French neural voice.
    public var selectedVoiceIdentifier: String? {
        didSet {
            UserDefaults.standard.set(selectedVoiceIdentifier, forKey: "rally.voiceIdentifier")
        }
    }

    /// Crisp, natural speaking rate for fallback TTS (0.48 prevents syllable slurring).
    public var baseSpeechRate: Float = 0.48 {
        didSet {
            UserDefaults.standard.set(baseSpeechRate, forKey: "rally.speechRate")
        }
    }

    /// Mutes/unmutes live co-driver voice output (persisted).
    public var isMuted: Bool = UserDefaults.standard.bool(forKey: "rally.audioMuted") {
        didSet {
            UserDefaults.standard.set(isMuted, forKey: "rally.audioMuted")
            if isMuted {
                stopPlaybackImmediately()
            }
        }
    }

    public var languageCode: String = "fr-FR"

    public override init() {
        self.selectedVoiceIdentifier = UserDefaults.standard.string(forKey: "rally.voiceIdentifier")
        if UserDefaults.standard.object(forKey: "rally.neuralStudioVoiceEnabled") != nil {
            self.isNeuralStudioVoiceEnabled = UserDefaults.standard.bool(forKey: "rally.neuralStudioVoiceEnabled")
        } else {
            self.isNeuralStudioVoiceEnabled = true
        }
        if UserDefaults.standard.object(forKey: "rally.intercomChimeEnabled") != nil {
            self.isIntercomChimeEnabled = UserDefaults.standard.bool(forKey: "rally.intercomChimeEnabled")
        } else {
            self.isIntercomChimeEnabled = true
        }
        let savedRate = UserDefaults.standard.float(forKey: "rally.speechRate")
        if savedRate >= 0.40 && savedRate <= 0.62 {
            self.baseSpeechRate = savedRate
        }
        super.init()
        synthesizer.delegate = self
        observeAudioSessionNotifications()
    }

    // MARK: - Installed Fallback Voice Discovery (Filtering Robotic/Novelty Voices)

    public func availableFrenchVoices() -> [InstalledVoiceOption] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { v in
                guard v.language.lowercased().hasPrefix("fr") else { return false }
                let lowName = v.name.lowercased()
                return !Self.excludedNoveltyNames.contains { lowName.contains($0) }
            }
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
        if isNeuralStudioVoiceEnabled && !languageCode.lowercased().hasPrefix("en") {
            return "Henri • Studio Neuronal"
        }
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

    // MARK: - Audio Session (.spokenAudio + A2DP, Zero HFP Muffle)

    public func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            if !isCategoryConfigured {
                try session.setCategory(
                    .playback,
                    mode: .spokenAudio,
                    options: [.duckOthers, .allowBluetoothA2DP]
                )
                isCategoryConfigured = true
            }
            try session.setActive(true)
        } catch {
            isCategoryConfigured = false
        }
    }

    // MARK: - Primary Co-Driver Speak Entry Point

    public func speak(_ announcement: SpokenAnnouncement, interruptCurrent: Bool) async {
        guard !isMuted else { return }
        cancelPendingUnduck()
        configureAudioSession()

        if interruptCurrent {
            stopPlaybackImmediately()
        }

        let includeChime = isIntercomChimeEnabled && !isUITestMode && announcement.priority == .p0Critical

        // 1. Primary path: gapless bundled Studio Neural clip stitcher
        if isNeuralStudioVoiceEnabled
            && !isUITestMode
            && !languageCode.lowercased().hasPrefix("en")
            && !announcement.clipTokens.isEmpty {
            if playStitchedStudioClips(tokens: announcement.clipTokens, includeChime: includeChime) {
                return
            }
        }

        // 2. Fallback path: upgraded AVSpeechSynthesizer (free-form custom calls or Studio OFF)
        var chimePlayed = false
        if includeChime && !isUITestMode {
            chimePlayed = playSingleBuffer(chimePCMBuffer())
        }
        let smoothText = normalizeNaturalFrenchProsody(announcement.text)
        let utterance = AVSpeechUtterance(string: smoothText)
        utterance.voice = resolvedVoice(for: languageCode)

        let urgentBoost: Float = (announcement.wasCompressedForUrgency || announcement.priority == .p0Critical) ? 0.02 : 0.0
        utterance.rate = min(0.56, max(0.40, baseSpeechRate + urgentBoost))
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = chimePlayed ? 0.14 : 0.0
        utterance.postUtteranceDelay = 0.06
        synthesizer.speak(utterance)
    }

    /// Plays bundled Studio Neural clips for system alerts (radar, police, arrival, top chrono, PB).
    public func speakStudioTokens(
        _ tokens: [String],
        fallbackText: String,
        priority: AudioPriority = .p1TightCorner
    ) {
        guard !isMuted else { return }
        cancelPendingUnduck()
        configureAudioSession()

        let includeChime = isIntercomChimeEnabled && !isUITestMode && priority == .p0Critical
        if isNeuralStudioVoiceEnabled
            && !isUITestMode
            && !languageCode.lowercased().hasPrefix("en")
            && !tokens.isEmpty {
            if playStitchedStudioClips(tokens: tokens, includeChime: includeChime) {
                return
            }
        }
        previewText(fallbackText)
    }

    /// Plays a real stitched Studio rally sequence preview for Settings.
    public func previewStudioRallySample() {
        guard !isMuted else { return }
        cancelPendingUnduck()
        configureAudioSession()
        stopPlaybackImmediately()
        if isNeuralStudioVoiceEnabled && !isUITestMode {
            let demoTokens = ["droite_4", "long", "sur", "gauche_2", "referme", "gros_frein"]
            if playStitchedStudioClips(tokens: demoTokens, includeChime: isIntercomChimeEnabled) {
                return
            }
        }
        previewText("Droite 4 long sur gauche 2 referme, gros frein.")
    }

    /// Immediate voice preview helper for Waypoint Editor and custom free-form notes.
    public func previewText(_ text: String, language: String? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isMuted else { return }
        cancelPendingUnduck()
        configureAudioSession()
        stopPlaybackImmediately()

        let utterance = AVSpeechUtterance(string: normalizeNaturalFrenchProsody(trimmed))
        utterance.voice = resolvedVoice(for: language ?? languageCode)
        utterance.rate = min(0.56, max(0.40, baseSpeechRate))
        utterance.pitchMultiplier = 1.0
        synthesizer.speak(utterance)
    }

    public func stopAll() async {
        stopPlaybackImmediately()
        deactivateDuckingNow()
    }

    private func stopPlaybackImmediately() {
        studioPlaybackGeneration &+= 1
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if let player = audioPlayer, player.isPlaying {
            player.stop()
        }
        isPlayingStudioClips = false
    }

    // MARK: - Gapless Studio Clip Stitcher (Silence-Trimmed Single PCM Buffer)

    private func playStitchedStudioClips(tokens: [String], includeChime: Bool) -> Bool {
        var segments: [(buffer: AVAudioPCMBuffer, gapBeforeFrames: Int)] = []
        let sr = playbackFormat.sampleRate

        if includeChime, let chime = chimePCMBuffer() {
            segments.append((chime, 0))
        }

        var loadedAny = false
        for token in tokens {
            guard let buf = loadNormalizedClip(token: token) else {
                // Missing token -> abort stitcher cleanly and fall back to full TTS sentence
                return false
            }
            let gapMs: Double
            if segments.isEmpty {
                gapMs = 0.0
            } else if includeChime && segments.count == 1 {
                gapMs = 80.0
            } else if Self.rhythmPauseBeforeTokens.contains(token) || token.hasPrefix("dist_") {
                gapMs = 110.0
            } else {
                gapMs = 55.0
            }
            segments.append((buf, Int(sr * gapMs / 1000.0)))
            loadedAny = true
        }
        guard loadedAny else { return false }

        var totalFrames = 0
        for seg in segments {
            totalFrames += seg.gapBeforeFrames + Int(seg.buffer.frameLength)
        }
        guard totalFrames > 0,
              let stitched = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(totalFrames)),
              let dst = stitched.floatChannelData?[0] else {
            return false
        }
        stitched.frameLength = AVAudioFrameCount(totalFrames)
        memset(dst, 0, totalFrames * MemoryLayout<Float>.size)

        var cursor = 0
        for seg in segments {
            cursor += seg.gapBeforeFrames
            let len = Int(seg.buffer.frameLength)
            if let src = seg.buffer.floatChannelData?[0], len > 0 {
                memcpy(dst.advanced(by: cursor), src, len * MemoryLayout<Float>.size)
            }
            cursor += len
        }

        return playSingleBuffer(stitched)
    }

    @discardableResult
    private func playSingleBuffer(_ buffer: AVAudioPCMBuffer?) -> Bool {
        guard let buffer else { return false }
        if audioEngine == nil || audioPlayer == nil {
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            audioEngine = engine
            audioPlayer = player
        }
        guard let engine = audioEngine, let player = audioPlayer else { return false }
        do {
            if !engine.isRunning {
                try engine.start()
            }
            if player.isPlaying {
                player.stop()
            }
            studioPlaybackGeneration &+= 1
            let gen = studioPlaybackGeneration
            isPlayingStudioClips = true
            player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.studioPlaybackGeneration == gen else { return }
                    self.isPlayingStudioClips = false
                    self.scheduleDebouncedUnduck()
                }
            }
            player.play()
            return true
        } catch {
            audioEngine = nil
            audioPlayer = nil
            isPlayingStudioClips = false
            return false
        }
    }

    private func loadNormalizedClip(token: String) -> AVAudioPCMBuffer? {
        if let cached = clipCache[token] { return cached }
        let name = "clip_\(token)"
        let url = Bundle.main.url(forResource: name, withExtension: "mp3", subdirectory: "CoDriverClips")
            ?? Bundle.main.url(forResource: name, withExtension: "mp3")
        guard let url,
              let file = try? AVAudioFile(forReading: url) else {
            return nil
        }

        let srcFormat = file.processingFormat
        let srcFrames = AVAudioFrameCount(file.length)
        guard srcFrames > 0,
              let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: srcFrames) else {
            return nil
        }
        do {
            try file.read(into: srcBuffer)
        } catch {
            return nil
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: playbackFormat) else { return nil }
        let ratio = playbackFormat.sampleRate / max(1.0, srcFormat.sampleRate)
        let estFrames = AVAudioFrameCount(ceil(Double(srcBuffer.frameLength) * ratio)) + 1024
        guard let converted = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: estFrames) else { return nil }

        var supplied = false
        var convError: NSError?
        converter.convert(to: converted, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return srcBuffer
        }
        guard convError == nil, converted.frameLength > 0, let trimmed = trimSilenceAndFade(converted) else {
            return nil
        }
        clipCache[token] = trimmed
        return trimmed
    }

    /// Strips leading/trailing dead air below threshold and applies a 6 ms cosine fade in/out
    /// so stitched clips never click or leave awkward TTS gaps.
    private func trimSilenceAndFade(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let data = buffer.floatChannelData?[0] else { return nil }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return nil }

        let threshold: Float = 0.012
        var start = 0
        while start < n && abs(data[start]) < threshold { start += 1 }
        var end = n - 1
        while end > start && abs(data[end]) < threshold { end -= 1 }

        let pad = Int(playbackFormat.sampleRate * 0.010) // 10 ms safety pad
        start = max(0, start - pad)
        end = min(n - 1, end + pad)
        let length = end - start + 1
        guard length > 0,
              let out = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(length)),
              let dst = out.floatChannelData?[0] else {
            return nil
        }
        out.frameLength = AVAudioFrameCount(length)
        memcpy(dst, data.advanced(by: start), length * MemoryLayout<Float>.size)

        let fadeFrames = min(length / 2, Int(playbackFormat.sampleRate * 0.006))
        if fadeFrames > 1 {
            for i in 0..<fadeFrames {
                let g = Float(0.5 * (1.0 - cos(.pi * Double(i) / Double(fadeFrames - 1))))
                dst[i] *= g
                dst[length - 1 - i] *= g
            }
        }
        return out
    }

    private func chimePCMBuffer() -> AVAudioPCMBuffer? {
        if let existing = chimeBuffer { return existing }
        let sampleRate = playbackFormat.sampleRate
        let tone1Frames = Int(sampleRate * 0.055)
        let gapFrames = Int(sampleRate * 0.015)
        let tone2Frames = Int(sampleRate * 0.070)
        let totalFrames = tone1Frames + gapFrames + tone2Frames
        guard let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(totalFrames)),
              let channel = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(totalFrames)

        let peak: Double = 0.22
        for i in 0..<totalFrames {
            let sample: Double
            if i < tone1Frames {
                let u = Double(i) / Double(max(1, tone1Frames - 1))
                let env = 0.5 * (1.0 - cos(2.0 * .pi * u))
                sample = peak * env * sin(2.0 * .pi * 880.0 * Double(i) / sampleRate)
            } else if i < tone1Frames + gapFrames {
                sample = 0.0
            } else {
                let j = i - tone1Frames - gapFrames
                let u = Double(j) / Double(max(1, tone2Frames - 1))
                let env = 0.5 * (1.0 - cos(2.0 * .pi * u))
                sample = peak * env * sin(2.0 * .pi * 1175.0 * Double(j) / sampleRate)
            }
            channel[i] = Float(sample)
        }
        chimeBuffer = buffer
        return buffer
    }

    // MARK: - AVSpeechSynthesizerDelegate (Swift 6 nonisolated -> MainActor)

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.scheduleDebouncedUnduck()
        }
    }

    public nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.scheduleDebouncedUnduck()
        }
    }

    // MARK: - Debounced Un-Ducking (1.8 s prevents Bluetooth clipping between calls)

    private func cancelPendingUnduck() {
        unduckWorkItem?.cancel()
        unduckWorkItem = nil
    }

    private func scheduleDebouncedUnduck() {
        guard !isPlayingStudioClips && !synthesizer.isSpeaking else { return }
        unduckWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isPlayingStudioClips && !self.synthesizer.isSpeaking {
                    self.deactivateDuckingNow()
                }
            }
        }
        unduckWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    private func deactivateDuckingNow() {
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
                self?.audioEngine = nil
                self?.audioPlayer = nil
                self?.clipCache.removeAll()
                self?.isPlayingStudioClips = false
                self?.configureAudioSession()
            }
        }
    }

    // MARK: - Fallback Voice Selection & Natural French Prosody

    private func resolvedVoice(for bcp47: String) -> AVSpeechSynthesisVoice? {
        if let customId = selectedVoiceIdentifier,
           let customVoice = AVSpeechSynthesisVoice(identifier: customId) {
            return customVoice
        }

        let voices = AVSpeechSynthesisVoice.speechVoices().filter { v in
            guard v.language.lowercased().hasPrefix(bcp47.lowercased().prefix(2)) else { return false }
            let lowName = v.name.lowercased()
            return !Self.excludedNoveltyNames.contains { lowName.contains($0) }
        }
        let frFR = voices.filter { $0.language.lowercased() == "fr-fr" }
        let pool = frFR.isEmpty ? voices : frFR

        if let premium = pool.first(where: { $0.quality == .premium }) { return premium }
        if let enhanced = pool.first(where: { $0.quality == .enhanced }) { return enhanced }
        for preferred in ["audrey", "aurélie", "amélie", "thomas"] {
            if let match = pool.first(where: { $0.name.lowercased().contains(preferred) }) {
                return match
            }
        }
        return pool.first ?? AVSpeechSynthesisVoice(language: bcp47) ?? AVSpeechSynthesisVoice(language: "fr-FR")
    }

    private func normalizeNaturalFrenchProsody(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: " ,", with: ",")
            .replacingOccurrences(of: ",,", with: ",")
            .replacingOccurrences(of: " m,", with: " mètres,")
            .replacingOccurrences(of: " km/h", with: " kilomètres heure")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Expand bare rally grade digits into clear French words so TTS pronounces them cleanly
        let digitWords: [(String, String)] = [
            (" 1", " un"), (" 2", " deux"), (" 3", " trois"),
            (" 4", " quatre"), (" 5", " cinq"), (" 6", " six"),
        ]
        for (digit, word) in digitWords {
            for sep in ["", ",", ".", "!", " "] {
                if sep.isEmpty {
                    if s.hasSuffix(digit) {
                        s = String(s.dropLast(digit.count)) + word
                    }
                } else {
                    s = s.replacingOccurrences(of: digit + sep, with: word + sep)
                }
            }
        }

        if !s.hasSuffix(".") && !s.hasSuffix("!") && !s.hasSuffix("?") {
            s += "."
        }
        return s
    }
}
