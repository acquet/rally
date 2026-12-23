import SwiftUI

@main
struct RallyCopilotApp: App {
    @State private var appState = RallyAppState()

    var body: some Scene {
        WindowGroup {
            MainTabView(appState: appState)
                .preferredColorScheme(.dark)
                .sheet(isPresented: Binding(
                    get: { !appState.hasAcceptedSafetyNotice },
                    set: { _ in }
                )) {
                    SafetyDisclaimerSheet {
                        appState.acceptSafetyNotice()
                        appState.sensorManager.requestPermissions()
                    }
                    .interactiveDismissDisabled()
                }
        }
    }
}

struct MainTabView: View {
    @Bindable var appState: RallyAppState

    var body: some View {
        TabView {
            ProjectsView(appState: appState)
                .tabItem {
                    Label("Projets", systemImage: "folder.fill")
                }

            RouteMapWaypointsView(appState: appState)
                .tabItem {
                    Label("Carte & Calls", systemImage: "map.fill")
                }

            DriveHUDView(appState: appState)
                .tabItem {
                    Label("Conduite", systemImage: "gauge.with.needle.fill")
                }

            BriefingView(appState: appState)
                .tabItem {
                    Label("Briefing", systemImage: "chart.xyaxis.line")
                }

            SettingsView(appState: appState)
                .tabItem {
                    Label("Réglages", systemImage: "slider.horizontal.3")
                }
        }
        .tint(.cyan)
    }
}

struct SafetyDisclaimerSheet: View {
    let onAccept: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                .font(.system(size: 56))
                .foregroundStyle(.yellow)

            Text("Aide à la Lecture de Route")
                .font(.title.bold())
                .multilineTextAlignment(.center)

            Text("""
            Les annonces générées par RallyCopilot sont une aide indicative basée sur la cartographie, les capteurs et les données disponibles.

            Elles restent soumises aux aléas de GPS, de météo, d'obstacles temporaires ou d'imprécisions cartographiques et ne remplacent jamais ta visibilité réelle ni le strict respect du Code de la route.
            """)
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal)

            Spacer()

            Button {
                onAccept()
            } label: {
                Text("J'ai compris — Continuer")
                    .font(.headline.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}
