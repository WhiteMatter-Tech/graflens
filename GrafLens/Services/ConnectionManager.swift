import Foundation
import SwiftUI

@MainActor
class ConnectionManager: ObservableObject {
    @Published var connections: [ServerConnection] = []
    @Published var activeConnection: ServerConnection?
    @Published var isConnected = false
    @Published var serverMajorVersion: Int? = nil

    private let connectionsKey = "savedConnections"
    private let activeConnectionKey = "activeConnectionID"
    private var connectionAttempt = UUID()

    var apiClient: GrafanaAPIClient? {
        guard let connection = activeConnection else { return nil }
        return GrafanaAPIClient(connection: connection)
    }

    init() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--fixture-server"), args.indices.contains(index + 1),
           let url = URL(string: args[index + 1]), ["localhost", "127.0.0.1"].contains(url.host ?? "") {
            let nameIndex = args.firstIndex(of: "--fixture-name").map { args.index(after: $0) }
            let name = nameIndex.flatMap { args.indices.contains($0) ? args[$0] : nil } ?? "Design preview"
            let connection = ServerConnection(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: name, url: url.absoluteString, useServiceAccount: false)
            connections = [connection]; activeConnection = connection; isConnected = true
            return
        }
        #endif
        loadConnections()
    }

    func addConnection(_ connection: ServerConnection) {
        connections.append(connection)
        saveConnections()
    }

    func updateConnection(_ connection: ServerConnection) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
            if activeConnection?.id == connection.id {
                activeConnection = connection
                SharedDataManager.saveActiveConnection(connection)
            }
            saveConnections()
        }
    }

    func removeConnection(_ connection: ServerConnection) {
        connections.removeAll { $0.id == connection.id }
        if activeConnection?.id == connection.id {
            disconnect()
        }
        saveConnections()
    }

    func connect(to connection: ServerConnection) async throws {
        let attempt = UUID(); connectionAttempt = attempt
        let (connection, health) = try await GrafanaAPIClient.locate(connection)
        guard !Task.isCancelled, attempt == connectionAttempt else { throw CancellationError() }
        serverMajorVersion = health.version.flatMap { v in
            Int(v.split(separator: ".").first ?? "")
        }
        activeConnection = connection
        isConnected = true
        UserDefaults.standard.set(connection.id.uuidString, forKey: activeConnectionKey)

        // Share with widget
        SharedDataManager.saveActiveConnection(connection)

        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            // Keep the verified path and any newly accepted certificate.
            connections[index] = connection
            saveConnections()
        } else {
            addConnection(connection)
        }
    }

    func disconnect() {
        connectionAttempt = UUID()
        activeConnection = nil
        SharedDataManager.clearActiveConnection()
        isConnected = false
        serverMajorVersion = nil
        UserDefaults.standard.removeObject(forKey: activeConnectionKey)
    }

    // MARK: - Persistence

    private func saveConnections() {
        if let data = try? JSONEncoder().encode(connections) {
            UserDefaults.standard.set(data, forKey: connectionsKey)
        }
    }

    private func loadConnections() {
        guard let data = UserDefaults.standard.data(forKey: connectionsKey),
              let saved = try? JSONDecoder().decode([ServerConnection].self, from: data) else {
            return
        }
        connections = saved

        if let activeID = UserDefaults.standard.string(forKey: activeConnectionKey),
           let uuid = UUID(uuidString: activeID),
           let connection = connections.first(where: { $0.id == uuid }) {
            activeConnection = connection
            isConnected = true
            // Keep the shared App Group container in sync so the widget
            // can read the active connection on timeline refresh.
            SharedDataManager.saveActiveConnection(connection)
        }
    }
}
