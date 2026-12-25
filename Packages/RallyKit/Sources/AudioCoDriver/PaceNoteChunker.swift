import CoreGeo
import Foundation
import PaceNoteEngine

// MARK: - Natural Rally Chunker & Clip Token Resolver

public struct ChunkedPaceCall: Hashable, Sendable {
    public var noteIds: [UUID]
    public var featureStartS: Double
    public var targetSpeedMPS: Double
    public var priority: AudioPriority
    public var fullText: String
    public var urgentShortText: String
    public var clipTokens: [String]
    public var urgentClipTokens: [String]
    public var estimatedDurationSeconds: Double

    public init(
        noteIds: [UUID],
        featureStartS: Double,
        targetSpeedMPS: Double,
        priority: AudioPriority,
        fullText: String,
        urgentShortText: String,
        clipTokens: [String],
        urgentClipTokens: [String] = [],
        estimatedDurationSeconds: Double
    ) {
        self.noteIds = noteIds
        self.featureStartS = featureStartS
        self.targetSpeedMPS = targetSpeedMPS
        self.priority = priority
        self.fullText = fullText
        self.urgentShortText = urgentShortText
        self.clipTokens = clipTokens
        self.urgentClipTokens = urgentClipTokens
        self.estimatedDurationSeconds = estimatedDurationSeconds
    }
}

/// Groups consecutive tight rally corners (`sur` / `et`) into natural co-driver phrases,
/// applies verbosity filtering (`essential` / `rally` / `complete`), generates emergency
/// short callouts for the *Too Late Guard*, and maps standard terms to studio audio clip tokens.
public enum PaceNoteChunker {
    private static let supportedDistanceTokens: [Int] = [40, 50, 60, 70, 80, 100, 120, 150, 200]

    public static func buildChunks(
        from notes: [PaceNote],
        config: CoDriverAudioConfig,
        notationSystem: NotationSystem = .sixToOne
    ) -> [ChunkedPaceCall] {
        guard !notes.isEmpty else { return [] }

        var chunks: [ChunkedPaceCall] = []
        var idx = 0

        while idx < notes.count {
            var group: [PaceNote] = [notes[idx]]

            // Group tightly chained corners ("sur" / "et"): cap at 2 if spoken duration exceeds 3.2 s
            // (allow a 3rd corner only for short linked chicanes).
            while group.count < 3 && idx + 1 < notes.count {
                let current = notes[idx]
                guard let conn = current.connector else { break }
                let shouldChain: Bool = switch conn {
                case .into, .and: true
                case .distance: false
                }
                guard shouldChain else { break }
                let candidateGroup = group + [notes[idx + 1]]
                if group.count >= 2 && !current.modifiers.contains(.chicane) {
                    let candidateText = renderGroup(candidateGroup, verbosity: config.verbosity, notationSystem: notationSystem, languageCode: config.languageCode)
                    if estimateDuration(for: candidateText, cadence: config.speechCadenceMultiplier) > 3.2 {
                        break
                    }
                }
                idx += 1
                group.append(notes[idx])
            }

            let text = renderGroup(group, verbosity: config.verbosity, notationSystem: notationSystem, languageCode: config.languageCode)
            let urgent = renderUrgentShort(group[0], languageCode: config.languageCode)
            let tokens = tokenizeFrenchClips(
                for: group,
                verbosity: config.verbosity,
                notationSystem: notationSystem,
                languageCode: config.languageCode
            )
            let urgentTokens = urgentClipTokens(
                for: group[0],
                notationSystem: notationSystem,
                languageCode: config.languageCode
            )
            let estDuration = !tokens.isEmpty
                ? max(0.55, Double(tokens.count) * 0.48 + 0.15)
                : estimateDuration(for: text, cadence: config.speechCadenceMultiplier)
            let tightestSeverity = group.map(\.severity).min() ?? group[0].severity
            let priority = priorityFor(severity: tightestSeverity, braking: group[0].brakingLevel, blindFlags: group[0].blindFlags)

            chunks.append(ChunkedPaceCall(
                noteIds: group.map(\.id),
                featureStartS: group[0].distanceStart,
                targetSpeedMPS: group.map(\.targetSpeedMPS).min() ?? group[0].targetSpeedMPS,
                priority: priority,
                fullText: text,
                urgentShortText: urgent,
                clipTokens: tokens,
                urgentClipTokens: urgentTokens,
                estimatedDurationSeconds: estDuration
            ))

            idx += 1
        }
        return chunks
    }

    public static func estimateDuration(for text: String, cadence: Double = 1.0) -> Double {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }).count
        guard words > 0 else { return 0.5 }
        return max(0.6, (Double(words) / (2.6 * max(0.5, cadence))) + 0.30)
    }

    // MARK: - Verbosity Rendering

    private static func prioritizedModifiers(for note: PaceNote, verbosity: VerbosityLevel) -> [CornerModifier] {
        guard verbosity != .essential else { return [] }
        let filtered = note.modifiers.filter { mod in
            switch mod {
            case .kink, .banked: return false
            case .offCamber: return verbosity == .complete
            case .chicane, .opens: return note.severity != .hairpin
            default: return true
            }
        }
        return Array(filtered.sorted { modifierPriorityRank($0) < modifierPriorityRank($1) }.prefix(2))
    }

    private static func nearestSupportedDistance(_ meters: Int) -> Int {
        var best = supportedDistanceTokens[0]
        var bestDiff = abs(meters - best)
        for cand in supportedDistanceTokens.dropFirst() {
            let d = abs(meters - cand)
            if d < bestDiff {
                bestDiff = d
                best = cand
            }
        }
        return best
    }

    private static func renderGroup(
        _ group: [PaceNote],
        verbosity: VerbosityLevel,
        notationSystem: NotationSystem,
        languageCode: String
    ) -> String {
        let isFrench = !languageCode.lowercased().hasPrefix("en")
        var segments: [String] = []

        for (offset, note) in group.enumerated() {
            if note.isManuallyEdited && !note.spokenText.isEmpty {
                segments.append(note.spokenText)
                continue
            }

            let isLastInGroup = (offset == group.count - 1)
            let dirWord = isFrench
                ? (note.direction == .left ? "gauche" : "droite")
                : (note.direction == .left ? "left" : "right")

            var parts: [String] = []
            if note.severity == .hairpin {
                parts.append(isFrench ? "Épingle \(dirWord)" : "Hairpin \(dirWord)")
            } else {
                let capDir = dirWord.prefix(1).uppercased() + dirWord.dropFirst()
                parts.append("\(capDir) \(note.notationValue)")
            }

            if note.severity == .grade6
                && note.brakingLevel == .none
                && verbosity != .essential
                && !note.modifiers.contains(.dontCut)
                && note.hazards.isEmpty {
                parts.append(isFrench ? "à fond" : "flat")
            }

            for mod in prioritizedModifiers(for: note, verbosity: verbosity) {
                switch mod {
                case .tightens(let to):
                    if let to {
                        let lbl = to == .hairpin ? (isFrench ? "épingle" : "hairpin") : "\(to.rawValue)"
                        parts.append(isFrench ? "referme \(lbl)" : "tightens \(lbl)")
                    } else {
                        parts.append(isFrench ? "referme" : "tightens")
                    }
                case .opens:
                    parts.append(isFrench ? "ouvre" : "opens")
                case .doubleApex:
                    parts.append("double")
                case .lateApex:
                    parts.append(isFrench ? "tard" : "late")
                case .veryLong:
                    parts.append(isFrench ? "très long" : "very long")
                case .long:
                    parts.append("long")
                case .overCrest:
                    parts.append(isFrench ? "sur crête" : "over crest")
                case .intoDip:
                    parts.append(isFrench ? "compression" : "dip")
                case .plunge:
                    parts.append(isFrench ? "plonge" : "drops")
                case .dontCut:
                    parts.append(isFrench ? "ne pas couper" : "don't cut")
                case .offCamber:
                    parts.append(isFrench ? "dévers extérieur" : "off-camber")
                case .chicane:
                    parts.append("chicane")
                default:
                    break
                }
            }

            // Natural fluid prosody: join base corner + modifiers with spaces (no robotic comma pauses),
            // reserving commas only for braking/hazard/connector rhythm breaks.
            let corePhrase = parts.prefix(1).joined()
            let tailMods = parts.dropFirst().joined(separator: " ")
            var clause = tailMods.isEmpty ? corePhrase : "\(corePhrase) \(tailMods)"

            if note.brakingLevel == .hardBrake {
                clause += isFrench ? ", gros frein" : ", hard brake"
            } else if note.brakingLevel == .brake && note.severity <= .grade3 && verbosity != .essential {
                clause += isFrench ? ", frein" : ", brake"
            } else if note.brakingLevel == .lift && note.severity <= .grade5 && verbosity != .essential {
                clause += isFrench ? ", soulage" : ", lift"
            }

            if verbosity == .complete && !note.blindFlags.isEmpty {
                clause += isFrench ? ", virage aveugle" : ", blind corner"
            }

            if let topHazard = note.hazards.max(by: { $0.severity < $1.severity }) {
                let shouldSpeak = (verbosity == .complete)
                    || (verbosity == .rally && topHazard.severity >= .medium)
                    || (verbosity == .essential && topHazard.severity >= .high)
                if shouldSpeak && topHazard.type != .crest && topHazard.type != .dip && topHazard.type != .steepDrop {
                    let fmt = PaceNoteFormatterFactory.make(languageCode: languageCode)
                    clause += ", \(fmt.formatStandaloneHazard(topHazard))"
                }
            }

            if !isLastInGroup, let conn = note.connector {
                switch conn {
                case .into: clause += isFrench ? " sur" : " into"
                case .and: clause += isFrench ? " et" : " and"
                case .distance(let m):
                    let snapped = nearestSupportedDistance(m)
                    clause += isFrench ? ", \(snapped) mètres" : ", \(snapped)"
                }
            } else if isLastInGroup && verbosity != .essential, let conn = note.connector {
                if case .distance(let m) = conn, m >= 40 && m <= 150 {
                    let snapped = nearestSupportedDistance(m)
                    clause += isFrench ? ", \(snapped) mètres" : ", \(snapped)"
                }
            }
            segments.append(clause)
        }

        return segments.joined(separator: " ")
    }

    private static func modifierPriorityRank(_ mod: CornerModifier) -> Int {
        switch mod {
        case .tightens, .opens: return 0
        case .doubleApex, .lateApex: return 1
        case .overCrest, .intoDip, .plunge: return 2
        case .veryLong, .long: return 3
        case .dontCut: return 4
        case .chicane: return 5
        case .offCamber: return 6
        case .banked, .kink: return 7
        }
    }

    private static func renderUrgentShort(_ note: PaceNote, languageCode: String) -> String {
        let isFrench = !languageCode.lowercased().hasPrefix("en")
        let dir = isFrench
            ? (note.direction == .left ? "GAUCHE" : "DROITE")
            : (note.direction == .left ? "LEFT" : "RIGHT")
        if note.severity == .hairpin {
            return isFrench ? "ÉPINGLE \(dir) !" : "HAIRPIN \(dir) !"
        }
        return "\(dir) \(note.notationValue) !"
    }

    private static func urgentClipTokens(
        for note: PaceNote,
        notationSystem: NotationSystem,
        languageCode: String
    ) -> [String] {
        guard !languageCode.lowercased().hasPrefix("en"),
              notationSystem == .sixToOne,
              !note.isManuallyEdited else {
            return []
        }
        let dir = note.direction == .left ? "gauche" : "droite"
        if note.severity == .hairpin {
            return ["epingle_\(dir)"]
        }
        return ["\(dir)_\(note.severity.rawValue)"]
    }

    private static func priorityFor(
        severity: CornerSeverity,
        braking: BrakingLevel,
        blindFlags: [BlindFlag]
    ) -> AudioPriority {
        if severity == .hairpin || (severity == .grade1 && braking == .hardBrake) {
            return .p0Critical
        }
        if severity <= .grade3 || braking == .hardBrake || !blindFlags.isEmpty {
            return .p1TightCorner
        }
        return .p2Standard
    }

    private static func tokenizeFrenchClips(
        for group: [PaceNote],
        verbosity: VerbosityLevel,
        notationSystem: NotationSystem,
        languageCode: String
    ) -> [String] {
        guard !languageCode.lowercased().hasPrefix("en"),
              notationSystem == .sixToOne else {
            return []
        }

        var tokens: [String] = []
        for (offset, note) in group.enumerated() {
            if note.isManuallyEdited { return [] }
            let isLastInGroup = (offset == group.count - 1)
            let dir = note.direction == .left ? "gauche" : "droite"

            if note.severity == .hairpin {
                tokens.append("epingle_\(dir)")
            } else {
                tokens.append("\(dir)_\(note.severity.rawValue)")
            }

            if note.severity == .grade6
                && note.brakingLevel == .none
                && verbosity != .essential
                && !note.modifiers.contains(.dontCut)
                && note.hazards.isEmpty {
                tokens.append("a_fond")
            }

            for mod in prioritizedModifiers(for: note, verbosity: verbosity) {
                switch mod {
                case .tightens(let to):
                    if let to {
                        switch to {
                        case .hairpin: tokens.append("referme_epingle")
                        case .grade1: tokens.append("referme_1")
                        case .grade2: tokens.append("referme_2")
                        case .grade3: tokens.append("referme_3")
                        case .grade4: tokens.append("referme_4")
                        default: tokens.append("referme")
                        }
                    } else {
                        tokens.append("referme")
                    }
                case .opens: tokens.append("ouvre")
                case .doubleApex: tokens.append("double")
                case .lateApex: tokens.append("tard")
                case .veryLong: tokens.append("tres_long")
                case .long: tokens.append("long")
                case .overCrest: tokens.append("sur_crete")
                case .intoDip: tokens.append("compression")
                case .plunge: tokens.append("plonge")
                case .dontCut: tokens.append("ne_pas_couper")
                case .chicane: tokens.append("chicane")
                case .offCamber: return [] // fall back to TTS for rare modifier
                default: break
                }
            }

            if note.brakingLevel == .hardBrake {
                tokens.append("gros_frein")
            } else if note.brakingLevel == .brake && note.severity <= .grade3 && verbosity != .essential {
                tokens.append("frein")
            } else if note.brakingLevel == .lift && note.severity <= .grade5 && verbosity != .essential {
                tokens.append("soulage")
            }

            if verbosity == .complete && !note.blindFlags.isEmpty {
                return [] // fall back to TTS for blind corner verbose wording
            }

            if let topHazard = note.hazards.max(by: { $0.severity < $1.severity }) {
                let shouldSpeak = (verbosity == .complete)
                    || (verbosity == .rally && topHazard.severity >= .medium)
                    || (verbosity == .essential && topHazard.severity >= .high)
                if shouldSpeak && topHazard.type != .crest && topHazard.type != .dip && topHazard.type != .steepDrop {
                    switch topHazard.type {
                    case .bump: tokens.append(contentsOf: ["attention", "bosse"])
                    case .speedBump: tokens.append(contentsOf: ["attention", "dos_dane"])
                    case .gravel: tokens.append(contentsOf: ["attention", "gravier"])
                    default: return [] // unmapped hazard text -> fall back to TTS
                    }
                }
            }

            if !isLastInGroup, let conn = note.connector {
                switch conn {
                case .into: tokens.append("sur")
                case .and: tokens.append("et")
                case .distance(let m): tokens.append("dist_\(nearestSupportedDistance(m))")
                }
            } else if isLastInGroup && verbosity != .essential, let conn = note.connector {
                if case .distance(let m) = conn, m >= 40 && m <= 150 {
                    tokens.append("dist_\(nearestSupportedDistance(m))")
                }
            }
        }
        return tokens
    }
}
