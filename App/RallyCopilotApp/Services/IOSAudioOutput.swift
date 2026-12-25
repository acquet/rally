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
/// - Primary engine: crash-proof `AVAudioPlayer(data:)` playing a single in-memory 24 kHz mono
///   WAV stitched from 54 bundled French neural studio clips (`fr-FR-HenriNeural`) with silence
///   trimming, 6 ms smooth fades, natural French rally cadence, and optional intercom chime before P0 calls.
///   Uses `nonisolated AVAudioPlayerDelegate` callbacks (zero Swift 6 CoreAudio queue-assertion crashes
///   and zero `AVAudioEngine` graph exceptions on Bluetooth / CarPlay route switches).
/// - Fallback engine (free-form user waypoints / Studio toggle OFF): `.spokenAudio` session with
///   debounced 1.8 s un-ducking, novelty-voice filtering, crisp `0.48` diction rate, `1.0` pitch,
///   and bare rally digit expansion ("Gauche 4" -> "Gauche quatre").
@MainActor
public final class IOSAudioOutput: NSObject, CoDriverSpeechOutput, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var isCategoryConfigured = false

    // Crash-proof in-memory WAV stitcher (single native 24 kHz mono format matching edge-tts MP3s)
    private var studioPlayer: AVAudioPlayer?
    private var studioPlayerID: ObjectIdentifier?
    private var clipSamplesCache: [String: [Float]] = [:]
    private var chimeSamplesCache: [Float]?
    private var isPlayingStudioClips: Bool = false
    private var studioPlaybackGeneration: Int = 0
    private var unduckWorkItem: DispatchWorkItem?
    private let studioSampleRate: Double = 24_000.0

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
            isPlayingStudioClips || (studioPlayer?.isPlaying ?? false) || synthesizer.isSpeaking
        }
    }

    // MARK: - Persisted User Preferences

    /// Uses bundled Studio Neural French clips for zero-latency human-quality rally calls (default true).
    public var isNeuralStudioVoiceEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isNeuralStudioVoiceEnabled, forKey: "rally.neuralStudioVoiceEnabled")
        }
    }

    /// Plays a subtle dual-tone intercom chime before P0 critical calls (persisted, default false).
    public var isIntercomChimeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isIntercomChimeEnabled, forKey: "rally.intercomChimeEnabled.v2")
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
        if UserDefaults.standard.object(forKey: "rally.intercomChimeEnabled.v2") != nil {
            self.isIntercomChimeEnabled = UserDefaults.standard.bool(forKey: "rally.intercomChimeEnabled.v2")
        } else {
            self.isIntercomChimeEnabled = false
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

    // MARK: - Audio Session (.playback + .spokenAudio, Valid on All iOS 17+ / A2DP / CarPlay)

    public func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            if !isCategoryConfigured {
                try session.setCategory(
                    .playback,
                    mode: .spokenAudio,
                    options: [.duckOthers]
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

        let includeChime = isIntercomChimeEnabled && announcement.priority == .p0Critical

        // 1. Primary path: crash-proof in-memory WAV stitcher with bundled Studio Neural clips
        if isNeuralStudioVoiceEnabled
            && !languageCode.lowercased().hasPrefix("en")
            && !announcement.clipTokens.isEmpty {
            if playStitchedStudioClips(tokens: announcement.clipTokens, includeChime: includeChime) {
                return
            }
        }

        // 2. Fallback path: upgraded AVSpeechSynthesizer (free-form custom calls or Studio OFF)
        if includeChime {
            let chimeSamples = chimeSamples()
            let wav = encodeWAVData(samples: chimeSamples, sampleRate: Int(studioSampleRate))
            _ = playWAVData(wav)
        }
        let smoothText = normalizeNaturalFrenchProsody(announcement.text)
        let utterance = AVSpeechUtterance(string: smoothText)
        utterance.voice = resolvedVoice(for: languageCode)

        let urgentBoost: Float = (announcement.wasCompressedForUrgency || announcement.priority == .p0Critical) ? 0.02 : 0.0
        utterance.rate = min(0.56, max(0.40, baseSpeechRate + urgentBoost))
        utterance.pitchMultiplier = 1.0
        utterance.preUtteranceDelay = includeChime ? 0.14 : 0.0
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

        let includeChime = isIntercomChimeEnabled && priority == .p0Critical
        if isNeuralStudioVoiceEnabled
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
        if isNeuralStudioVoiceEnabled {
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
        studioPlayer?.stop()
        studioPlayer = nil
        studioPlayerID = nil
        isPlayingStudioClips = false
    }

    // MARK: - Crash-Proof In-Memory WAV Stitcher (`AVAudioPlayer(data:)`)

    private func playStitchedStudioClips(tokens: [String], includeChime: Bool) -> Bool {
        var stitched: [Float] = []
        stitched.reserveCapacity(tokens.count * Int(studioSampleRate * 0.55))

        if includeChime {
            stitched.append(contentsOf: chimeSamples())
        }

        var loadedAny = false
        for token in tokens {
            guard let clip = loadNormalizedClipSamples(token: token) else {
                // Missing token -> abort stitcher cleanly and fall back to full TTS sentence
                return false
            }
            if !stitched.isEmpty {
                let gapMs: Double
                if includeChime && !loadedAny {
                    gapMs = 80.0
                } else if Self.rhythmPauseBeforeTokens.contains(token) || token.hasPrefix("dist_") {
                    gapMs = 110.0
                } else {
                    gapMs = 55.0
                }
                let gapFrames = Int(studioSampleRate * gapMs / 1000.0)
                if gapFrames > 0 {
                    stitched.append(contentsOf: repeatElement(Float(0.0), count: gapFrames))
                }
            }
            stitched.append(contentsOf: clip)
            loadedAny = true
        }
        guard loadedAny, !stitched.isEmpty else { return false }

        let wavData = encodeWAVData(samples: stitched, sampleRate: Int(studioSampleRate))
        return playWAVData(wavData)
    }

    @discardableResult
    private func playWAVData(_ wavData: Data) -> Bool {
        do {
            let player = try AVAudioPlayer(data: wavData, fileTypeHint: AVFileType.wav.rawValue)
            player.delegate = self
            player.volume = 1.0
            player.prepareToPlay()

            studioPlayer?.stop()
            studioPlaybackGeneration &+= 1
            studioPlayer = player
            studioPlayerID = ObjectIdentifier(player)
            isPlayingStudioClips = true

            if player.play() {
                return true
            } else {
                studioPlayer = nil
                studioPlayerID = nil
                isPlayingStudioClips = false
                return false
            }
        } catch {
            studioPlayer = nil
            studioPlayerID = nil
            isPlayingStudioClips = false
            return false
        }
    }

    private func loadNormalizedClipSamples(token: String) -> [Float]? {
        if let cached = clipSamplesCache[token] { return cached }
        let name = "clip_\(token)"
        let url = Bundle.main.url(forResource: name, withExtension: "mp3", subdirectory: "CoDriverClips")
            ?? Bundle.main.url(forResource: name, withExtension: "mp3")
        guard let url,
              let file = try? AVAudioFile(forReading: url) else {
            return nil
        }

        let srcFormat = file.processingFormat
        let srcRate = srcFormat.sampleRate
        guard srcRate > 0 else { return nil }

        // Read bounded chunks in pure Float32 without fragile AVAudioConverter graphs
        let chunkSize: AVAudioFrameCount = 8192
        let maxFrames = 240_000 // ~10 s safety cap per single word clip
        var rawSamples: [Float] = []
        rawSamples.reserveCapacity(16_384)

        guard let chunkBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunkSize) else {
            return nil
        }
        while rawSamples.count < maxFrames {
            chunkBuffer.frameLength = 0
            do {
                try file.read(into: chunkBuffer, frameCount: chunkSize)
            } catch {
                break
            }
            let framesRead = Int(chunkBuffer.frameLength)
            if framesRead == 0 { break }

            if let ch0 = chunkBuffer.floatChannelData?[0] {
                for i in 0..<framesRead {
                    rawSamples.append(ch0[i])
                }
            } else {
                break
            }
        }
        guard !rawSamples.isEmpty else { return nil }

        // Pure Swift linear resampling only if sample rate differs from 24 kHz
        let resampled: [Float]
        if abs(srcRate - studioSampleRate) > 1.0 {
            let ratio = srcRate / studioSampleRate
            let outCount = max(1, Int(Double(rawSamples.count) / ratio))
            var out = [Float](repeating: 0.0, count: outCount)
            for i in 0..<outCount {
                let srcPos = Double(i) * ratio
                let idx0 = min(rawSamples.count - 1, Int(srcPos))
                let idx1 = min(rawSamples.count - 1, idx0 + 1)
                let frac = Float(srcPos - Double(idx0))
                out[i] = rawSamples[idx0] * (1.0 - frac) + rawSamples[idx1] * frac
            }
            resampled = out
        } else {
            resampled = rawSamples
        }

        let trimmed = trimSilenceAndFade(resampled)
        guard !trimmed.isEmpty else { return nil }
        clipSamplesCache[token] = trimmed
        return trimmed
    }

    /// Strips leading/trailing dead air below threshold and applies a 6 ms cosine fade in/out.
    private func trimSilenceAndFade(_ samples: [Float]) -> [Float] {
        let n = samples.count
        guard n > 0 else { return [] }

        let threshold: Float = 0.012
        var start = 0
        while start < n && abs(samples[start]) < threshold { start += 1 }
        var end = n - 1
        while end > start && abs(samples[end]) < threshold { end -= 1 }

        let pad = Int(studioSampleRate * 0.010) // 10 ms safety pad
        start = max(0, start - pad)
        end = min(n - 1, end + pad)
        var out = Array(samples[start...end])

        let length = out.count
        let fadeFrames = min(length / 2, Int(studioSampleRate * 0.006))
        if fadeFrames > 1 {
            for i in 0..<fadeFrames {
                let g = Float(0.5 * (1.0 - cos(.pi * Double(i) / Double(fadeFrames - 1))))
                out[i] *= g
                out[length - 1 - i] *= g
            }
        }
        return out
    }

    private func chimeSamples() -> [Float] {
        if let existing = chimeSamplesCache { return existing }
        let sr = studioSampleRate
        let tone1Frames = Int(sr * 0.055)
        let gapFrames = Int(sr * 0.015)
        let tone2Frames = Int(sr * 0.070)
        let totalFrames = tone1Frames + gapFrames + tone2Frames
        var out = [Float](repeating: 0.0, count: totalFrames)
        let peak: Double = 0.22

        for i in 0..<totalFrames {
            if i < tone1Frames {
                let u = Double(i) / Double(max(1, tone1Frames - 1))
                let env = 0.5 * (1.0 - cos(2.0 * .pi * u))
                out[i] = Float(peak * env * sin(2.0 * .pi * 880.0 * Double(i) / sr))
            } else if i >= tone1Frames + gapFrames {
                let j = i - tone1Frames - gapFrames
                let u = Double(j) / Double(max(1, tone2Frames - 1))
                let env = 0.5 * (1.0 - cos(2.0 * .pi * u))
                out[i] = Float(peak * env * sin(2.0 * .pi * 1175.0 * Double(j) / sr))
            }
        }
        chimeSamplesCache = out
        return out
    }

    /// Encodes mono Float32 samples [-1, 1] into a standard 44-byte RIFF WAV (16-bit PCM little-endian).
    private func encodeWAVData(samples: [Float], sampleRate: Int) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))

        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        // RIFF header
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendU32(36 + dataSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        // fmt chunk
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendU32(16)
        appendU16(1) // PCM
        appendU16(numChannels)
        appendU32(UInt32(sampleRate))
        appendU32(byteRate)
        appendU16(blockAlign)
        appendU16(bitsPerSample)

        // data chunk
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendU32(dataSize)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var pcm = Int16((clamped * 32_767.0).rounded()).littleEndian
            withUnsafeBytes(of: &pcm) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: - AVAudioPlayerDelegate (Swift 6 nonisolated -> MainActor)

    public nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.studioPlayerID == finishedID else { return }
            self.studioPlayer = nil
            self.studioPlayerID = nil
            self.isPlayingStudioClips = false
            self.scheduleDebouncedUnduck()
        }
    }

    public nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.studioPlayerID == finishedID else { return }
            self.studioPlayer = nil
            self.studioPlayerID = nil
            self.isPlayingStudioClips = false
            self.scheduleDebouncedUnduck()
        }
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
        guard !isPlayingStudioClips && !(studioPlayer?.isPlaying ?? false) && !synthesizer.isSpeaking else { return }
        unduckWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isPlayingStudioClips && !(self.studioPlayer?.isPlaying ?? false) && !self.synthesizer.isSpeaking {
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
                self?.studioPlayer?.stop()
                self?.studioPlayer = nil
                self?.studioPlayerID = nil
                self?.clipSamplesCache.removeAll()
                self?.chimeSamplesCache = nil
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
