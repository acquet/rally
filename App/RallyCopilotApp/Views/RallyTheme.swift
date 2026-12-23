import CoreGeo
import SwiftUI

enum RallyTheme {
    static func color(for severity: CornerSeverity) -> Color {
        switch severity {
        case .hairpin: return Color(red: 1.0, green: 0.14, blue: 0.24)
        case .grade1: return Color(red: 1.0, green: 0.28, blue: 0.18)
        case .grade2: return Color(red: 1.0, green: 0.48, blue: 0.08)
        case .grade3: return Color(red: 1.0, green: 0.72, blue: 0.05)
        case .grade4: return Color(red: 0.96, green: 0.90, blue: 0.12)
        case .grade5: return Color(red: 0.45, green: 0.88, blue: 0.25)
        case .grade6: return Color(red: 0.12, green: 0.82, blue: 0.55)
        }
    }

    static func color(for category: CustomCallCategory) -> Color {
        switch category {
        case .paceNote: return .cyan
        case .danger: return .red
        case .brakingPoint: return .orange
        case .reminder: return .yellow
        case .landmark: return .purple
        }
    }

    static func iconName(for category: CustomCallCategory) -> String {
        switch category {
        case .paceNote: return "megaphone.fill"
        case .danger: return "exclamationmark.triangle.fill"
        case .brakingPoint: return "octagon.fill"
        case .reminder: return "bell.badge.fill"
        case .landmark: return "mappin.circle.fill"
        }
    }

    static func arrowSystemName(direction: TurnDirection, severity: CornerSeverity) -> String {
        if severity == .hairpin {
            return direction == .left ? "arrow.uturn.left" : "arrow.uturn.right"
        }
        return direction == .left ? "arrow.turn.up.left" : "arrow.turn.up.right"
    }

    static func modifierLabelFR(_ modifier: CornerModifier) -> String {
        switch modifier {
        case .tightens(let to):
            if let to { return "REFERME \(to == .hairpin ? "ÉP." : "\(to.rawValue)")" }
            return "REFERME"
        case .opens: return "OUVRE"
        case .long: return "LONG"
        case .veryLong: return "TRÈS LONG"
        case .doubleApex: return "DOUBLE"
        case .lateApex: return "TARD"
        case .chicane: return "CHICANE"
        case .kink: return "LÉGER"
        case .overCrest: return "CRÊTE"
        case .intoDip: return "COMPRESSION"
        case .plunge: return "PLONGE"
        case .dontCut: return "NE PAS COUPER"
        case .offCamber: return "DÉVERS EXT."
        case .banked: return "RELEVÉ"
        }
    }

    static func categoryLabelFR(_ category: CustomCallCategory) -> String {
        switch category {
        case .paceNote: return "Note rallye"
        case .danger: return "Danger"
        case .brakingPoint: return "Repère frein"
        case .reminder: return "Rappel"
        case .landmark: return "Repère visuel"
        }
    }

    static func priorityLabelFR(_ priority: CustomCallPriority) -> String {
        switch priority {
        case .normal: return "Normale (P2)"
        case .high: return "Haute (P1)"
        case .critical: return "Critique (P0 — prioritaire)"
        }
    }

    static func navigationIconName(for maneuver: NavigationManeuverType) -> String {
        switch maneuver {
        case .depart: return "location.north.fill"
        case .straight: return "arrow.up"
        case .slightLeft, .keepLeft: return "arrow.up.left"
        case .slightRight, .keepRight: return "arrow.up.right"
        case .turnLeft, .sharpLeft: return "arrow.turn.up.left"
        case .turnRight, .sharpRight: return "arrow.turn.up.right"
        case .uTurn: return "arrow.uturn.left"
        case .roundabout: return "arrow.triangle.2.circlepath"
        case .arrive: return "flag.checkered"
        }
    }
}
