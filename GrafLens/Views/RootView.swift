import SwiftUI

struct RootView: View {
    @State private var widgetDashboard: WidgetDashboard?
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var connectionManager: ConnectionManager

    @EnvironmentObject var favoritesManager: FavoritesManager
    @EnvironmentObject var webAuthManager: WebAuthManager

    var body: some View {
        Group {
            if connectionManager.isConnected {
                MainTabView(widgetDashboard: $widgetDashboard)
                    .id(connectionManager.activeConnection?.id)
            } else {
                ConnectView()
            }
        }
        .animation(.easeInOut, value: connectionManager.isConnected)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { connectionManager.refreshWidgets() }
        }
        .onOpenURL { url in
            // Keep the latest request here until the connected navigation tree is ready.
            if let destination = WidgetLink(url: url)?.destination() {
                widgetDashboard = destination
                connectionManager.refreshWidgets()
            }
        }
        .onChange(of: connectionManager.activeConnection, initial: true) { _, connection in
            favoritesManager.selectConnection(connection?.id)
            webAuthManager.selectConnection(connection)
        }
    }
}
