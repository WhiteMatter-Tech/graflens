import Foundation

@main struct AuthErrorIntegrationTests {
    static func main() async throws {
        func client(_ path: String) -> GrafanaAPIClient {
            GrafanaAPIClient(connection: ServerConnection(url: "http://127.0.0.1:18768", apiKey: "fixture-" + path))
        }
        let health = try await client("ok").checkHealth()
        precondition(health.version == "13.0.0")
        do {
            _ = try await client("reject").checkHealth()
            fatalError("Expected a 401")
        } catch GrafanaAPIError.unauthorized { }
        do {
            _ = try await client("redirect").checkHealth()
            fatalError("Expected a browser login redirect")
        } catch GrafanaAPIError.webSignInRequired { }
        do {
            _ = try await client("deny").starDashboard(id: 1)
            fatalError("Expected a 403 on POST")
        } catch GrafanaAPIError.forbidden { }
        do {
            _ = try await client("html").unstarDashboard(id: 1)
            fatalError("Expected HTML detection on DELETE")
        } catch GrafanaAPIError.webPageReturned { }
        do {
            _ = try await client("other-origin").checkHealth()
            fatalError("Followed a cross-origin redirect")
        } catch GrafanaAPIError.serverError(302) { }
        do {
            _ = try await client("replay").starDashboard(id: 1)
            fatalError("Replayed a mutation through a redirect")
        } catch GrafanaAPIError.serverError(307) { }
        let scoped = client("organization")
        let organization = try await scoped.panelOrganizationID(browser: nil)
        precondition(organization == 7)
        do {
            _ = try await scoped.panelOrganizationID(browser: 9)
            fatalError("Accepted a different browser organization")
        } catch GrafanaAPIError.organizationMismatch { }
        let session = GrafanaAPIClient.makeSession(timeout: 5, policy: ServerTrustPolicy(
            connection: ServerConnection(url: "http://127.0.0.1:18768")))
        defer { session.invalidateAndCancel() }
        let config = session.configuration
        precondition(config.urlCache == nil && config.httpCookieStorage == nil &&
                     !config.httpShouldSetCookies && config.urlCredentialStorage == nil)
        print("Passed authentication, API isolation, redirect and organization checks.")
    }
}
