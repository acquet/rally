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
    @Bindable var appState: RallyAppState

    var body: some View {
        TabView(selection: $appState.selectedTab) {
            WazeNavigationView(appState: appState)
                .tag(AppTab.navigation)
                .tabItem {
                    Label("Navigation", systemImage: "location.north.fill")
                }
        }
        .tint(.cyan)
        .sheet(isPresented: $appState.showSettingsSheet) {
            SettingsView(appState: appState)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $appState.showDestinationSearchSheet) {
            DestinationSearchSheet(appState: appState)
                .preferredColorScheme(.dark)
        }
    }
}
