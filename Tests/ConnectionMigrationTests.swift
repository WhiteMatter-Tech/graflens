import Foundation

@main
struct ConnectionMigrationTests {
    private struct LegacyConnection: Codable {
        let id: UUID
        var name = "Synthetic Grafana"
        let url: String
        let apiKey: String
        let useServiceAccount: Bool
        var basePath: String?
        var certificateFingerprint: String?
    }

    static func main() throws {
        let authenticated = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let retried = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let anonymous = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let explicitAnonymous = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let first = LegacyConnection(id: authenticated, url: "https://one.example/dash?sample=discard#state",
                                     apiKey: "synthetic-token-one", useServiceAccount: true)
        let fingerprint = String(repeating: "a", count: 64)
        let second = LegacyConnection(id: retried, url: "https://two.example/monitor/grafana/d/overview?query=discard",
                                      apiKey: "synthetic-token-two", useServiceAccount: true,
                                      basePath: "/monitor/grafana", certificateFingerprint: fingerprint)
        let third = LegacyConnection(id: anonymous, url: "https://three.example",
                                     apiKey: "", useServiceAccount: true)
        let fourth = LegacyConnection(id: explicitAnonymous, url: "https://four.example",
                                      apiKey: "synthetic-unused", useServiceAccount: false)
        let defaults = try JSONEncoder().encode([first, second, third, fourth])
        var keychain: [UUID: String] = [:]
        do {
            _ = try SavedConnectionMigration.load(defaults, readToken: { keychain[$0] }) { token, id in
                guard id != retried else { return false }
                keychain[id] = token
                return true
            }
            preconditionFailure("Migration must wait for the full Keychain batch")
        } catch SavedConnectionMigration.Failure.keychainUnavailable {
            precondition(keychain == [authenticated: first.apiKey])
        }

        do {
            _ = try SavedConnectionMigration.load(defaults, readToken: { _ in
                throw KeychainManager.ReadError.unavailable
            }, writeToken: { _, _ in
                preconditionFailure("An unreadable item must not be overwritten")
            })
            preconditionFailure("Migration must wait until the Keychain is readable")
        } catch KeychainManager.ReadError.unavailable {
            precondition(keychain == [authenticated: first.apiKey])
        }

        // A retry preserves credentials already written to Keychain.
        keychain[authenticated] = "synthetic-newer-token"
        let result = try SavedConnectionMigration.load(defaults, readToken: { keychain[$0] }) { token, id in
            precondition(id == retried)
            keychain[id] = token
            return true
        }
        precondition(result.rewrite)
        precondition(result.connections[0].url == "https://one.example")
        precondition(result.connections[0].apiKey == "synthetic-newer-token")
        precondition(result.connections[1].apiKey == second.apiKey)
        precondition(result.connections[1].basePath == second.basePath)
        precondition(result.connections[1].url == "https://two.example/monitor/grafana")
        precondition(result.connections[1].certificateFingerprint == fingerprint)
        for connection in result.connections.suffix(2) {
            precondition(!connection.useServiceAccount && connection.apiKey.isEmpty)
        }

        let widget = SavedConnectionMigration.legacyConnection(try JSONEncoder().encode(second))
        precondition(widget?.id == retried && widget?.apiKey == second.apiKey && widget?.basePath == second.basePath
                     && widget?.certificateFingerprint == fingerprint, "Widgets keep working before the app migrates")
        let cleaned = try JSONEncoder().encode(result.connections)
        let cleanedText = String(decoding: cleaned, as: UTF8.self)
        precondition(!cleanedText.contains("synthetic-token") && !cleanedText.contains("synthetic-newer-token"))
        precondition(!cleanedText.contains("sample=discard") && !cleanedText.contains("query=discard"))
        let modern = try JSONEncoder().encode(result.connections[0])
        precondition(SavedConnectionMigration.legacyConnection(modern) == nil)
        let rollback = try JSONDecoder().decode([LegacyConnection].self, from: cleaned)
        precondition(rollback.allSatisfy { $0.apiKey.isEmpty })
        precondition(rollback[1].basePath == second.basePath && rollback[1].certificateFingerprint == fingerprint)
        let reloaded = try SavedConnectionMigration.load(cleaned, readToken: { keychain[$0] }) { _, _ in
            preconditionFailure("A migrated record has no inline credential")
        }
        precondition(!reloaded.rewrite && reloaded.connections == result.connections)

        let modernMissingToken = ServerConnection(
            id: retried, url: "https://missing.example", useServiceAccount: true
        )
        let missing = try SavedConnectionMigration.load(
            JSONEncoder().encode([modernMissingToken]), readToken: { _ in nil }, writeToken: { _, _ in false }
        )
        precondition(missing.connections[0].useServiceAccount && missing.connections[0].apiKey.isEmpty && !missing.rewrite)
        let rejected = LegacyConnection(id: authenticated, url: "https://sample:secret@invalid.example/path",
                                        apiKey: "", useServiceAccount: true)
        let insecure = LegacyConnection(id: anonymous, url: "http://insecure.example/path?secret=discard",
                                        apiKey: "", useServiceAccount: true)
        let sanitized = try SavedConnectionMigration.load(
            JSONEncoder().encode([rejected, insecure]), readToken: { _ in nil }, writeToken: { _, _ in false }
        )
        precondition(sanitized.rewrite)
        precondition(sanitized.connections[0].url.isEmpty && sanitized.connections[0].baseURL == nil)
        precondition(sanitized.connections[1].url == "http://insecure.example" && sanitized.connections[1].baseURL?.scheme == "http")
        let pasted = ServerConnection(url: "http://insecure.example/grafana/d/id?secret=discard")
        precondition(pasted.basePathCandidates == ["/grafana/d/id", "/grafana/d", "/grafana", ""])
        let base = URL(string: "https://two.example/monitor/grafana")!
        precondition(ServerConnection.contains(URL(string: "https://two.example:443/monitor/grafana/api/health")!, in: base))
        precondition(!ServerConnection.contains(URL(string: "https://two.example/monitor/grafanaOther/api/health")!, in: base))
        precondition(!ServerConnection.contains(URL(string: "https://two.example/monitor/grafana/%2e%2e/api/health")!, in: base))
        print("Saved connection migration tests passed")
    }
}
