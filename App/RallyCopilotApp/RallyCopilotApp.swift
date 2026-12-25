import SwiftUI

@main
struct RallyCopilotApp: App {
    @State private var appState = RallyAppState()

    var body: some Scene {
        WindowGroup {
            MainTabView(appState: appState)
                .preferredColorScheme(.dark)
        }
    }
}

struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var appState: RallyAppState

    var body: some View {
        TabView(selection: $appState.selectedTab) {
            WazeNavigationView(appState: appState)
                .tag(AppTab.navigation)
                .tabItem {
                    Label("Navigation", systemImage: "location.north.fill")
                }

            RallyDiscoveryView(appState: appState)
                .tag(AppTab.explore)
                .tabItem {
                    Label("Spéciales", systemImage: "flag.checkered.2.crossed")
                }

            SavedRoutesView(appState: appState)
                .tag(AppTab.routes)
                .tabItem {
                    Label("Itinéraires", systemImage: "map.fill")
                }

            ChronoSegmentsView(appState: appState)
                .tag(AppTab.chrono)
                .tabItem {
                    Label("Chrono", systemImage: "stopwatch.fill")
                }

            SessionsHistoryView(appState: appState)
                .tag(AppTab.sessions)
                .tabItem {
                    Label("Sessions", systemImage: "chart.xyaxis.line")
                }
        }
        .tint(appState.hudConfig.accentTheme.color)
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background, .inactive:
                appState.handleAppMovedToBackground()
            case .active:
                appState.handleAppReturnedToForeground()
            @unknown default:
                break
            }
        }
        .sheet(isPresented: $appState.showSettingsSheet) {
            SettingsView(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showDestinationSearchSheet) {
            DestinationSearchSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showQuickReportSheet) {
            QuickReportSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showRoadbookSheet) {
            RouteRoadbookSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showHUDCustomizerSheet) {
            HUDCustomizerSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showMapTemplateSheet) {
            MapTemplateSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showSensorsSheet) {
            SensorsConnectionSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(item: $appState.selectedMapRallyStage) { stage in
            RallyStageDetailSheet(appState: appState, stage: stage)
                .preferredColorScheme(.dark)
        }
        .fullScreenCover(isPresented: $appState.showWindshieldHUD) {
            WindshieldHUDView(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showCoDriverQuickTuneSheet) {
            CoDriverQuickTuneSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
    }
}
