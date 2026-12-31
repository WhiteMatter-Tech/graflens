import Foundation

@main struct ServerSetupIntegrationTests {
    static let base = "http://127.0.0.1:18769"
    static let secure = "https://127.0.0.1:18770"
    static var checks = 0
    static func check(_ condition: Bool, _ message: String) { precondition(condition, message); checks += 1 }

    static func rejected(_ connection: ServerConnection) async throws -> ServerCertificate? {
        do { _ = try await GrafanaAPIClient.locate(connection); return nil }
        catch GrafanaAPIError.untrustedCertificate(let certificate) { return certificate }
    }
    static func orgID(_ token: String) async throws -> (org: String?, url: URL) {
        let (connection, _) = try await GrafanaAPIClient.locate(ServerConnection(url: base + "/grafana", apiKey: token))
        // Clients are created per use in the app, so ask through separate ones.
        async let first = GrafanaAPIClient(connection: connection).panelEmbedURL(dashboardUID: "abc", panelID: 4)
        async let second = GrafanaAPIClient(connection: connection).panelEmbedURL(dashboardUID: "abc", panelID: 5)
        let urls = await [first!, second!]
        let items = URLComponents(url: urls[0], resolvingAgainstBaseURL: false)!.queryItems!
        check(items.contains(URLQueryItem(name: "hideLogo", value: "true")), "Embeds should hide the Grafana logo")
        return (items.first { $0.name == "orgId" }?.value, urls[0])
    }

    static func main() async throws {
        // Subpaths
        for url in ["/grafana", "/grafana/", "/grafana/d/abc/home?orgId=2"] {
            let (connection, health) = try await GrafanaAPIClient.locate(ServerConnection(url: base + url))
            check(connection.basePath == "/grafana" && health.version == "13.2.2", "Must find the subpath from \(url)")
        }
        do { _ = try await GrafanaAPIClient.locate(ServerConnection(url: base + "/missing")); fatalError("Expected not found") }
        catch GrafanaAPIError.notFound { checks += 1 }
        do { _ = try await GrafanaAPIClient.locate(ServerConnection(url: base + "/private/d/abc")); fatalError("Expected a 401") }
        catch GrafanaAPIError.unauthorized { checks += 1 }
        do {
            _ = try await GrafanaAPIClient.locate(ServerConnection(url: base + "/upgrade"))
            fatalError("The user should enter the HTTPS address explicitly")
        } catch GrafanaAPIError.requiresHTTPS { checks += 1 }
        do {
            _ = try await GrafanaAPIClient(connection: ServerConnection(url: base + "/grafana", apiKey: "escape")).checkHealth()
            fatalError("Followed a redirect outside the configured subpath")
        } catch GrafanaAPIError.serverError(302) { checks += 1 }

        // Organizations
        let two = try await orgID("org-two")
        check(two.org == "2" && two.url.path == "/grafana/d-solo/abc", "Embeds must use the token's organization and the subpath")
        check(try await orgID("no-org-read").org == "3", "Fall back to the token's own profile")
        check(try await orgID("").org == nil, "An unknown organization must be omitted, not guessed")
        let (data, _) = try await URLSession.shared.data(from: URL(string: base + "/requests")!)
        let requests = try JSONDecoder().decode([String: Int].self, from: data)
        check(requests["/grafana/api/org org-two"] == 1, "Panels must share one organization lookup")
        check(requests["/grafana/api/org "] == 1, "A refused lookup must not repeat for every panel")
        check(requests["/elsewhere escape"] == nil, "The service token must stay within the verified subpath")
        let nested = GrafanaAPIClient(connection: ServerConnection(url: base + "/grafana", apiKey: "org-two"))
        let image = await nested.renderedPanelImage(dashboardUID: "abc", panelID: 4, width: 400, height: 200,
                                                    from: "now-6h", to: "now")
        check(image == Data("fixture-image".utf8), "Widget renders use the Grafana subpath, token organization and hideLogo")
        let unknown = GrafanaAPIClient(connection: ServerConnection(url: base + "/grafana", apiKey: "unknown"))
        do {
            _ = try await unknown.panelOrganizationID(browser: 3)
            fatalError("The browser cannot vouch for a service account's organization")
        } catch GrafanaAPIError.invalidResponse { checks += 1 }

        // Certificates
        guard let certificate = try await rejected(ServerConnection(url: secure)) else { fatalError("Expected rejection") }
        let expected = CommandLine.arguments[1].replacingOccurrences(of: ":", with: "").lowercased()
        check(certificate.fingerprint == expected, "The fingerprint must match openssl's")
        check(certificate.host == "127.0.0.1" && certificate.subject == "graflens-fixture" && certificate.isSelfSigned, "Certificate details must describe the server")
        var accepted = ServerConnection(url: secure)
        accepted.certificateFingerprint = certificate.fingerprint
        check(try await rejected(accepted) == nil, "The accepted certificate must connect")
        accepted.certificateFingerprint = String(repeating: "0", count: 64)
        check(try await rejected(accepted)?.fingerprint == expected, "A different certificate must be rejected and reported")
        print("Passed \(checks) server setup checks: subpath discovery, organization lookup, and certificate acceptance.")
    }
}
