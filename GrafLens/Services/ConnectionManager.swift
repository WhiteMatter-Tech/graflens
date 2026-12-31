import Foundation
import SwiftUI
import WidgetKit

@MainActor
class ConnectionManager: ObservableObject {
    @Published var connections: [ServerConnection] = []
    @Published private(set) var activeConnection: ServerConnection?
    private(set) var apiClient: GrafanaAPIClient?
    @Published var isConnected = false
    @Published var serverMajorVersion: Int? = nil

    private let connectionsKey = "savedConnections"
    private let activeConnectionKey = "activeConnectionID"
    private var connectionAttempt = UUID()
    private var lastWidgetReload: ContinuousClock.Instant?
    private var migrationPending = false

    // Widget taps and foreground activation often arrive together. A server
    // change must always replace the old server's widget data immediately.
    func refreshWidgets(connectionChanged: Bool = false) {
        if migrationPending { loadConnections() }
        let now = ContinuousClock.now
        if !connectionChanged {
            guard isConnected else { return }
            if let lastWidgetReload, now - lastWidgetReload < .seconds(15) { return }
        }
        lastWidgetReload = now
        WidgetCenter.shared.reloadAllTimelines()
    }

    init() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--fixture-server"), args.indices.contains(index + 1),
           let url = URL(string: args[index + 1]), ["localhost", "127.0.0.1"].contains(url.host ?? "") {
            let nameIndex = args.firstIndex(of: "--fixture-name").map { args.index(after: $0) }
            let name = nameIndex.flatMap { args.indices.contains($0) ? args[$0] : nil } ?? "Design preview"
            let connection = ServerConnection(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: name, url: url.absoluteString, useServiceAccount: false)
            connections = [connection]
            setActiveConnection(connection)
            isConnected = true
            return
        }
        #endif
        loadConnections()
    }

    func removeConnection(_ connection: ServerConnection) {
        if migrationPending { loadConnections() }
        guard !migrationPending else { return }
        WebAuthManager.removeData(for: connection.id)
        KeychainManager.deleteAPIKey(forConnectionID: connection.id)
        connections.removeAll { $0.id == connection.id }
        if activeConnection?.id == connection.id {
            disconnect()
        }
        saveConnections()
    }

    func connect(to candidate: ServerConnection) async throws {
        if migrationPending { loadConnections() }
        guard !migrationPending else { throw GrafanaAPIError.keychainUnavailable }
        var connection = candidate
        let attempt = UUID(); connectionAttempt = attempt
        guard connection.originURL != nil else { throw GrafanaAPIError.invalidURL }
        if !connection.useServiceAccount { connection.apiKey = "" }
        if connection.useServiceAccount && connection.apiKey.isEmpty {
            throw GrafanaAPIError.unauthorized
        }
        let located = try await GrafanaAPIClient.locate(connection)
        connection = located.connection
        guard let baseURL = connection.baseURL else { throw GrafanaAPIError.invalidURL }
        connection.url = baseURL.absoluteString
        let client = GrafanaAPIClient(connection: connection)
        // A public health endpoint can't establish dashboard access.
        _ = try await client.searchDashboards()
        let health = located.health
        guard !Task.isCancelled, attempt == connectionAttempt else { throw CancellationError() }
        if connection.useServiceAccount,
           !KeychainManager.saveAPIKey(connection.apiKey, forConnectionID: connection.id) {
            throw GrafanaAPIError.keychainUnavailable
        }
        serverMajorVersion = health.version.flatMap { v in
            Int(v.split(separator: ".").first ?? "")
        }
        setActiveConnection(connection, client: client)
        isConnected = true
        UserDefaults.standard.set(connection.id.uuidString, forKey: activeConnectionKey)

        // Share with widget
        SharedDataManager.saveActiveConnection(connection)
        refreshWidgets(connectionChanged: true)

        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        saveConnections()
    }

    func disconnect() {
        connectionAttempt = UUID()
        setActiveConnection(nil)
        SharedDataManager.clearActiveConnection()
        refreshWidgets(connectionChanged: true)
        isConnected = false
        serverMajorVersion = nil
        UserDefaults.standard.removeObject(forKey: activeConnectionKey)
    }

    private func setActiveConnection(_ connection: ServerConnection?, client: GrafanaAPIClient? = nil) {
        if connection != activeConnection {
            apiClient = client ?? connection.map { GrafanaAPIClient(connection: $0) }
        }
        activeConnection = connection
    }

    // MARK: - Persistence

    private func saveConnections() {
        if let data = try? JSONEncoder().encode(connections) {
            UserDefaults.standard.set(data, forKey: connectionsKey)
        }
    }

    private func loadConnections() {
        do {
            if let data = UserDefaults.standard.data(forKey: connectionsKey) {
                let migrated = try SavedConnectionMigration.load(
                    data, readToken: KeychainManager.readAPIKey, writeToken: KeychainManager.saveAPIKey
                )
                connections = migrated.connections
                if migrated.rewrite { saveConnections() }
            }
            migrationPending = false
            SharedDataManager.removeLegacyWidgetConnection()
        } catch is DecodingError {
            // An unreadable list can't be repaired by retrying. Don't let it block new connections.
            migrationPending = false
        } catch {
            migrationPending = true
            return
        }

        if let activeID = UserDefaults.standard.string(forKey: activeConnectionKey),
           let uuid = UUID(uuidString: activeID),
           let connection = connections.first(where: { $0.id == uuid }),
           connection.baseURL != nil,
           !connection.useServiceAccount || !connection.apiKey.isEmpty {
            setActiveConnection(connection)
            isConnected = true
            SharedDataManager.saveActiveConnection(connection)
        } else {
            SharedDataManager.clearActiveConnection()
        }
    }
}
