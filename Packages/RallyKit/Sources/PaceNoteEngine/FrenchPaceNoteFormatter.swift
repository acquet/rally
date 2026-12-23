import CoreGeo
import Foundation

// MARK: - i18n-Ready Pace Note Formatter Protocol

public protocol PaceNoteFormatting: Sendable {
    var languageCode: String { get }
    func format(note: PaceNote, system: NotationSystem) -> String
    func formatStandaloneHazard(_ hazard: Hazard) -> String
}

public enum PaceNoteFormatterFactory {
    public static func make(languageCode: String) -> any PaceNoteFormatting {
        let normalized = languageCode.lowercased()
        if normalized.hasPrefix("en") {
            return EnglishPaceNoteFormatter()
        }
        return FrenchPaceNoteFormatter()
    }
}

// MARK: - Idiomatic French Rally Formatter

public struct FrenchPaceNoteFormatter: PaceNoteFormatting, Sendable {
    public let languageCode: String = "fr"

    public init() {}

    public func format(note: PaceNote, system: NotationSystem) -> String {
        var parts: [String] = []

        // 1. Core corner call (e.g. "Épingle droite", "Droite 4", "Léger gauche 6")
        let dirWord = note.direction == .left ? "gauche" : "droite"
        if note.severity == .hairpin {
            parts.append("Épingle \(dirWord)")
        } else if note.modifiers.contains(.kink) {
            parts.append("Léger \(dirWord) \(note.notationValue)")
        } else {
            let corePrefix = dirWord.prefix(1).uppercased() + dirWord.dropFirst()
            parts.append("\(corePrefix) \(note.notationValue)")
        }

        // 2. Priority geometric modifiers phrased naturally (fewer artificial TTS pauses)
        var coreClause = parts.joined(separator: " ")
        var modifierWords: [String] = []
        var secondaryClauses: [String] = []

        for mod in note.modifiers {
            switch mod {
            case .tightens(let target):
                if let target {
                    let targetStr = severityLabel(target, system: system)
                    modifierWords.append("qui referme \(targetStr)")
                } else {
                    modifierWords.append("qui referme")
                }
            case .opens(let target):
                if let target {
                    let targetStr = severityLabel(target, system: system)
                    modifierWords.append("qui ouvre \(targetStr)")
                } else {
                    modifierWords.append("qui ouvre")
                }
            case .doubleApex:
                modifierWords.append("double")
            case .lateApex:
                modifierWords.append("tard")
            case .veryLong:
                modifierWords.append("très long")
            case .long:
                modifierWords.append("long")
            case .overCrest:
                modifierWords.append("sur crête")
            case .intoDip:
                modifierWords.append("en compression")
            case .plunge:
                modifierWords.append("qui plonge")
            case .offCamber:
                secondaryClauses.append("dévers extérieur")
            case .banked:
                modifierWords.append("relevé")
            case .dontCut:
                secondaryClauses.append("ne pas couper")
            case .chicane:
                modifierWords.append("en chicane")
            case .kink:
                break
            }
        }

        if !modifierWords.isEmpty {
            coreClause += " " + modifierWords.joined(separator: " ")
        }
        var clauses: [String] = [coreClause] + secondaryClauses

        // 3. Braking callout for significant deceleration
        switch note.brakingLevel {
        case .hardBrake:
            clauses.append("gros frein")
        case .brake:
            clauses.append("frein")
        case .lift:
            if note.severity <= .grade4 {
                clauses.append("soulage")
            }
        case .none:
            break
        }

        // 4. Critical attached hazards (excluding crest/dip/steepDrop already expressed as modifiers)
        let extraHazards = note.hazards.filter {
            $0.type != .crest && $0.type != .dip && $0.type != .steepDrop
        }
        if let topHazard = extraHazards.max(by: { $0.severity < $1.severity }) {
            clauses.append(formatStandaloneHazard(topHazard))
        }

        // 5. Connector to next corner
        if let connector = note.connector {
            switch connector {
            case .into:
                clauses.append("sur")
            case .and:
                clauses.append("et")
            case .distance(let meters):
                clauses.append("\(meters) mètres")
            }
        }

        return clauses.joined(separator: ", ")
    }

    public func formatStandaloneHazard(_ hazard: Hazard) -> String {
        switch hazard.type {
        case .bump: return "attention bosse"
        case .pothole: return "attention trou"
        case .crest: return "crête"
        case .jump: return "attention saut possible"
        case .dip: return "compression"
        case .speedBump: return "attention dos-d'âne"
        case .roughRoad: return "chaussée dégradée"
        case .bridge: return "pont"
        case .narrow: return "rétrécissement"
        case .gravel: return "attention gravier"
        case .wetRisk: return "attention humide possible"
        case .iceRisk: return "attention verglas possible"
        case .sunGlare: return "éblouissement possible"
        case .blindHazard: return "virage aveugle"
        case .exposedExit: return "extérieur exposé"
        case .dontCut: return "ne pas couper"
        case .levelCrossing: return "passage à niveau"
        case .steepDrop: return "plonge"
        }
    }

    private func severityLabel(_ severity: CornerSeverity, system: NotationSystem) -> String {
        switch system {
        case .sixToOne:
            return severity == .hairpin ? "épingle" : "\(severity.rawValue)"
        case .oneToSixInverted:
            return severity == .hairpin ? "épingle" : "\(7 - severity.rawValue)"
        default:
            return severity == .hairpin ? "épingle" : "\(severity.rawValue)"
        }
    }
}

// MARK: - English Rally Formatter (i18n Support)

public struct EnglishPaceNoteFormatter: PaceNoteFormatting, Sendable {
    public let languageCode: String = "en"

    public init() {}

    public func format(note: PaceNote, system: NotationSystem) -> String {
        var parts: [String] = []
        let dirWord = note.direction == .left ? "Left" : "Right"

        if note.severity == .hairpin {
            parts.append("Hairpin \(dirWord.lowercased())")
        } else if note.modifiers.contains(.kink) {
            parts.append("Slight \(dirWord.lowercased()) \(note.notationValue)")
        } else {
            parts.append("\(dirWord) \(note.notationValue)")
        }

        for mod in note.modifiers {
            switch mod {
            case .tightens(let target):
                if let target {
                    parts.append("tightens \(target == .hairpin ? "hairpin" : "\(target.rawValue)")")
                } else {
                    parts.append("tightens")
                }
            case .opens: parts.append("opens")
            case .doubleApex: parts.append("double")
            case .lateApex: parts.append("late")
            case .veryLong: parts.append("very long")
            case .long: parts.append("long")
            case .overCrest: parts.append("over crest")
            case .intoDip: parts.append("into dip")
            case .plunge: parts.append("drops")
            case .offCamber: parts.append("off-camber")
            case .banked: parts.append("cambered")
            case .dontCut: parts.append("don't cut")
            case .chicane: parts.append("chicane")
            case .kink: break
            }
        }

        switch note.brakingLevel {
        case .hardBrake: parts.append("hard brake")
        case .brake: parts.append("brake")
        case .lift: if note.severity <= .grade4 { parts.append("lift") }
        case .none: break
        }

        if let connector = note.connector {
            switch connector {
            case .into: parts.append("into")
            case .and: parts.append("and")
            case .distance(let meters): parts.append("\(meters)")
            }
        }

        return parts.joined(separator: ", ")
    }

    public func formatStandaloneHazard(_ hazard: Hazard) -> String {
        switch hazard.type {
        case .bump: return "caution bump"
        case .pothole: return "caution pothole"
        case .crest: return "crest"
        case .jump: return "caution jump"
        case .dip: return "dip"
        case .speedBump: return "caution speed bump"
        case .roughRoad: return "rough road"
        case .bridge: return "bridge"
        case .narrow: return "narrows"
        case .gravel: return "caution gravel"
        case .wetRisk: return "possible wet"
        case .iceRisk: return "possible ice"
        case .sunGlare: return "sun glare"
        case .blindHazard: return "blind"
        case .exposedExit: return "exposed outside"
        case .dontCut: return "don't cut"
        case .levelCrossing: return "level crossing"
        case .steepDrop: return "steep drop"
        }
    }
}
