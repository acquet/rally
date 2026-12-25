import CoreGeo
import PaceNoteEngine
import SwiftUI
import Telemetry
import UIKit

/// Pure-black OLED Windshield Projection HUD (Mirror Mode) for night rally driving.
/// Place the iPhone flat on the dashboard in Vertical Mirror mode (default) to reflect
/// corner arrow, pace note, braking urgency bar, speedometer, RPM & chrono on the windshield.
struct WindshieldHUDView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var appState: RallyAppState
    @State private var showControls: Bool = true

    private var mirrorMode: WindshieldMirrorMode {
        appState.hudConfig.windshieldMirrorMode
    }

    private var primaryColor: Color {
        appState.hudConfig.windshieldPalette.color
    }

    private var mirrorScaleX: CGFloat {
        mirrorMode == .horizontalMirror ? -1.0 : 1.0
    }

    private var mirrorScaleY: CGFloat {
        mirrorMode == .verticalMirror ? -1.0 : 1.0
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                // Mirrored OLED Telemetry Projection Canvas
                Group {
                    if isLandscape {
                        landscapeProjection
                    } else {
                        portraitProjection
                    }
                }
                .padding(.horizontal, isLandscape ? 26 : 18)
                .padding(.vertical, isLandscape ? 16 : 28)
                .scaleEffect(x: mirrorScaleX, y: mirrorScaleY)
                .animation(.easeInOut(duration: 0.2), value: mirrorMode)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showControls.toggle()
                    }
                }

                // Un-mirrored Floating Controls Overlay (tap anywhere to hide/show)
                if showControls {
                    VStack {
                        controlsBar
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                        Spacer()
                        Text("Touchez l'écran pour masquer / afficher les commandes • \(mirrorMode.descriptionFR)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 10)
                    }
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    // MARK: - Un-Mirrored Controls Overlay

    private var controlsBar: some View {
        HStack(spacing: 8) {
            Button {
                appState.showWindshieldHUD = false
                dismiss()
            } label: {
                Label("Fermer", systemImage: "xmark")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.16), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("closeWindshieldHUDButton")

            Button {
                let all = WindshieldMirrorMode.allCases
                if let idx = all.firstIndex(of: mirrorMode) {
                    appState.hudConfig.windshieldMirrorMode = all[(idx + 1) % all.count]
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "flip.vertical.fill")
                        .font(.caption2.bold())
                    Text(mirrorMode.label)
                        .font(.caption.bold())
                        .lineLimit(1)
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(primaryColor, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("windshieldMirrorToggleButton")

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                ForEach(WindshieldHUDPalette.allCases) { p in
                    Button {
                        appState.hudConfig.windshieldPalette = p
                    } label: {
                        Circle()
                            .fill(p.color)
                            .frame(width: 22, height: 22)
                            .overlay(
                                Circle()
                                    .stroke(.white, lineWidth: appState.hudConfig.windshieldPalette == p ? 2.2 : 0)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(p.label)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.75), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
    }

    // MARK: - Landscape Projection (Ideal Flat on Dashboard)

    private var landscapeProjection: some View {
        HStack(spacing: 24) {
            // Left Half: Corner Call + Giant Arrow + Braking Urgency Bar
            VStack(alignment: .leading, spacing: 14) {
                cornerBlock(compact: false)
                brakingUrgencyBar
                nextCornerPreviewLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle()
                .fill(primaryColor.opacity(0.25))
                .frame(width: 2)
                .padding(.vertical, 20)

            // Right Half: Giant Speed + Limit + RPM + Chrono + BPM
            VStack(alignment: .trailing, spacing: 16) {
                speedBlock(fontSize: 112)
                telemetryRow
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    // MARK: - Portrait Projection

    private var portraitProjection: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 24)
            cornerBlock(compact: true)
            brakingUrgencyBar
            nextCornerPreviewLine
            Spacer(minLength: 10)
            Rectangle()
                .fill(primaryColor.opacity(0.28))
                .frame(height: 2)
            speedBlock(fontSize: 108)
            telemetryRow
            Spacer(minLength: 20)
        }
    }

    // MARK: - Projection Sub-Views

    @ViewBuilder
    private func cornerBlock(compact: Bool) -> some View {
        if let note = appState.upcomingPaceNote {
            let dist = max(0, Int((appState.distanceToUpcomingNote ?? 0).rounded()))
            let accent = severityColor(for: note)
            let dirText = note.direction == .left ? "GAUCHE" : "DROITE"
            let gradeText = note.severity == .hairpin ? "ÉPINGLE" : note.notationValue

            VStack(alignment: compact ? .center : .leading, spacing: 8) {
                HStack(spacing: 16) {
                    Image(systemName: turnArrowSymbol(for: note))
                        .font(.system(size: compact ? 76 : 86, weight: .black))
                        .foregroundStyle(accent)

                    VStack(alignment: .leading, spacing: 0) {
                        Text("\(dirText)")
                            .font(.system(size: compact ? 26 : 30, weight: .black, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(gradeText)
                            .font(.system(size: compact ? 48 : 56, weight: .black, design: .rounded))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("\(dist)")
                            .font(.system(size: compact ? 52 : 60, weight: .black, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(dist <= 50 ? .red : primaryColor)
                        Text("m")
                            .font(.title3.bold())
                            .foregroundStyle(primaryColor.opacity(0.8))
                    }
                }

                HStack(spacing: 8) {
                    if note.brakingLevel == .hardBrake {
                        badge("GROS FREIN", color: .red)
                    } else if note.brakingLevel == .brake {
                        badge("FREIN", color: .orange)
                    } else if note.brakingLevel == .lift {
                        badge("SOULAGE", color: .yellow)
                    }
                    let targetKmh = Int((note.targetSpeedMPS * 3.6).rounded())
                    badge("CIBLE \(targetKmh) km/h", color: accent)
                    ForEach(modifierTags(for: note).prefix(2), id: \.self) { tag in
                        badge(tag, color: primaryColor)
                    }
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 74, weight: .black))
                    .foregroundStyle(primaryColor)
                Text("LIGNE DROITE")
                    .font(.system(size: 32, weight: .black, design: .rounded))
                    .foregroundStyle(primaryColor)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var brakingUrgencyBar: some View {
        let dist = appState.distanceToUpcomingNote ?? 999.0
        let targetKmh = appState.upcomingPaceNote.map { $0.targetSpeedMPS * 3.6 } ?? 999.0
        let overTarget = Double(appState.currentSpeedKmh) - targetKmh
        let progress: Double = {
            guard appState.upcomingPaceNote != nil, dist < 240.0 else { return 0.0 }
            return min(1.0, max(0.0, 1.0 - (dist / 240.0)))
        }()
        let barColor: Color = {
            if overTarget > 12 && dist <= 130 { return .red }
            if overTarget > 4 && dist <= 160 { return .orange }
            return primaryColor
        }()

        return VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                        .frame(height: 16)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(0, geo.size.width * progress), height: 16)
                }
            }
            .frame(height: 16)
        }
    }

    @ViewBuilder
    private var nextCornerPreviewLine: some View {
        if let next = appState.nextPaceNotePreview {
            let dir = next.direction == .left ? "←" : "→"
            let label = next.severity == .hairpin ? "ÉPINGLE" : next.notationValue
            HStack(spacing: 8) {
                Text("ENSUITE")
                    .font(.caption.weight(.black))
                    .foregroundStyle(.white.opacity(0.65))
                Text("\(dir) \(label)")
                    .font(.title3.weight(.black))
                    .foregroundStyle(severityColor(for: next))
                if let d = appState.upcomingPaceNote?.distanceToNext {
                    Text("• \(Int(d.rounded())) m")
                        .font(.callout.bold().monospacedDigit())
                        .foregroundStyle(primaryColor.opacity(0.9))
                }
            }
        }
    }

    private func speedBlock(fontSize: CGFloat) -> some View {
        let overLimit = appState.isOverSpeedLimit
        return HStack(alignment: .lastTextBaseline, spacing: 14) {
            Text("\(appState.currentSpeedKmh)")
                .font(.system(size: fontSize, weight: .black, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(overLimit ? .red : primaryColor)
                .minimumScaleFactor(0.6)
                .lineLimit(1)

            VStack(alignment: .leading, spacing: 6) {
                Text("km/h")
                    .font(.title2.weight(.black))
                    .foregroundStyle(primaryColor.opacity(0.85))
                if let lim = appState.currentSpeedLimitKmh {
                    Text("\(lim)")
                        .font(.title3.weight(.black).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .overlay(Circle().stroke(.red, lineWidth: 5))
                }
            }
        }
    }

    private var telemetryRow: some View {
        HStack(spacing: 16) {
            if let rpm = appState.currentOBDRPM {
                let shiftColor: Color = rpm >= 6100 ? .red : (rpm >= 4800 ? .orange : .green)
                HStack(spacing: 5) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .foregroundStyle(shiftColor)
                    Text("\(rpm) tr/m")
                        .font(.title3.weight(.black).monospacedDigit())
                        .foregroundStyle(shiftColor)
                }
            }
            if case .running(let elapsed, _, let delta) = appState.liveSegmentState {
                HStack(spacing: 6) {
                    Text(formatChrono(elapsed))
                        .font(.title3.weight(.black).monospacedDigit())
                        .foregroundStyle(.white)
                    if let delta {
                        Text(String(format: "%+.2fs", delta))
                            .font(.callout.weight(.black).monospacedDigit())
                            .foregroundStyle(delta <= 0 ? .green : .red)
                    }
                }
            }
            if let bpm = appState.currentBPM {
                HStack(spacing: 4) {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(.red)
                    Text("\(bpm)")
                        .font(.title3.weight(.black).monospacedDigit())
                        .foregroundStyle(.white)
                }
            }
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.black))
            .foregroundStyle(.black)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(color, in: Capsule())
    }

    private func severityColor(for note: PaceNote) -> Color {
        switch note.severity {
        case .hairpin, .grade1: return Color(red: 1.0, green: 0.25, blue: 0.25)
        case .grade2: return Color(red: 1.0, green: 0.52, blue: 0.14)
        case .grade3: return Color(red: 1.0, green: 0.78, blue: 0.12)
        case .grade4: return Color(red: 0.95, green: 0.95, blue: 0.22)
        case .grade5, .grade6: return Color(red: 0.28, green: 0.95, blue: 0.48)
        }
    }

    private func turnArrowSymbol(for note: PaceNote) -> String {
        if note.severity == .hairpin {
            return note.direction == .left ? "arrow.uturn.left" : "arrow.uturn.right"
        }
        return note.direction == .left ? "arrow.turn.up.left" : "arrow.turn.up.right"
    }

    private func modifierTags(for note: PaceNote) -> [String] {
        var tags: [String] = []
        for m in note.modifiers {
            switch m {
            case .tightens: tags.append("REFERME")
            case .opens: tags.append("OUVRE")
            case .long, .veryLong: tags.append("LONG")
            case .overCrest: tags.append("CRÊTE")
            case .dontCut: tags.append("NO CUT")
            default: break
            }
        }
        return tags
    }

    private func formatChrono(_ seconds: Double) -> String {
        let clamped = max(0.0, seconds)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        return String(format: "%02d:%05.2f", mins, secs)
    }
}
