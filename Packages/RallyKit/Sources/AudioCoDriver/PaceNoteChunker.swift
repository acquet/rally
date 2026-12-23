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
    public var estimatedDurationSeconds: Double

    public init(
        noteIds: [UUID],
        featureStartS: Double,
        targetSpeedMPS: Double,
        priority: AudioPriority,
        fullText: String,
        urgentShortText: String,
        clipTokens: [String],
        estimatedDurationSeconds: Double
    ) {
        self.noteIds = noteIds
        self.featureStartS = featureStartS
        self.targetSpeedMPS = targetSpeedMPS
        self.priority = priority
        self.fullText = fullText
        self.urgentShortText = urgentShortText
        self.clipTokens = clipTokens
        self.estimatedDurationSeconds = estimatedDurationSeconds
    }
}

/// Groups consecutive tight rally corners (`sur` / `et`) into natural co-driver phrases,
/// applies verbosity filtering (`essential` / `rally` / `complete`), generates emergency
/// short callouts for the *Too Late Guard*, and maps standard terms to audio clip tokens.
public enum PaceNoteChunker {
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

            // Group tightly chained corners ("sur" / "et") up to 2–3 corners max while spoken time fits!
            while group.count < 3 && idx + 1 < notes.count {
                let current = notes[idx]
                guard let conn = current.connector else { break }
                let shouldChain: Bool = switch conn {
                case .into, .and: true
                case .distance: false
                }
                guard shouldChain else { break }
                idx += 1
                group.append(notes[idx])
            }

            let text = renderGroup(group, verbosity: config.verbosity, notationSystem: notationSystem, languageCode: config.languageCode)
            let urgent = renderUrgentShort(group[0], languageCode: config.languageCode)
            let tokens = tokenizeFrenchClips(for: group)
            let estDuration = estimateDuration(for: text, cadence: config.speechCadenceMultiplier)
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

            if verbosity != .essential {
                for mod in note.modifiers {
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
                    case .offCamber where verbosity == .complete:
                        parts.append(isFrench ? "dévers extérieur" : "off-camber")
                    case .chicane:
                        parts.append("chicane")
                    default:
                        break
                    }
                }
            }

            // Natural fluid prosody: join base corner + modifiers with spaces (no robotic comma pauses),
            // reserving commas only for braking/hazard/connector rhythm breaks.
            let corePhrase = parts.prefix(1).joined()
            let tailMods = parts.dropFirst().joined(separator: " ")
            var clause = tailMods.isEmpty ? corePhrase : "\(corePhrase) \(tailMods)"

            if note.brakingLevel == .hardBrake {
                clause += isFrench ? ", gros frein" : ", hard brake"
            } else if note.brakingLevel == .brake && verbosity != .essential {
                clause += isFrench ? ", frein" : ", brake"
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
                case .distance(let m): clause += isFrench ? ", \(m) mètres" : ", \(m)"
                }
            } else if isLastInGroup && verbosity != .essential, let conn = note.connector {
                if case .distance(let m) = conn, m <= 250 {
                    clause += isFrench ? ", \(m) mètres" : ", \(m)"
                }
            }
            segments.append(clause)
        }

        return segments.joined(separator: " ")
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

    private static func tokenizeFrenchClips(for group: [PaceNote]) -> [String] {
        var tokens: [String] = []
        for note in group {
            if note.isManuallyEdited { return [] } // fall back to TTS for free-form manual edits
            let dir = note.direction == .left ? "gauche" : "droite"
            if note.severity == .hairpin {
                tokens.append("epingle_\(dir)")
            } else {
                tokens.append("\(dir)_\(note.severity.rawValue)")
            }
            if note.brakingLevel == .hardBrake {
                tokens.append("gros_frein")
            }
            if let conn = note.connector {
                switch conn {
                case .into: tokens.append("sur")
                case .and: tokens.append("et")
                case .distance(let m): tokens.append("dist_\(m)")
                }
            }
        }
        return tokens
    }
}
