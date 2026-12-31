import Foundation
import WebKit

@MainActor
final class WebAuthManager: ObservableObject {
    @Published private(set) var isAuthenticated = false
    @Published private(set) var sessionRevision = 0
    @Published private(set) var isClearing = false
    @Published var needsSignIn = false
    private(set) var connectionID: UUID?
    private(set) var organizationID: Int?
    private(set) var baseURL: URL?
    private(set) var trustPolicy: ServerTrustPolicy?
    private(set) var lastVerificationError: String?
    private(set) var dataStore = WKWebsiteDataStore.nonPersistent()
    private var generation = UUID()
    private var clearing = Set<UUID>()

    func selectConnection(_ connection: ServerConnection?) {
        trustPolicy = connection.map(ServerTrustPolicy.init)
        let id = connection?.id
        connectionID = id
        baseURL = connection?.baseURL
        reset()
        isClearing = id.map(clearing.contains) ?? false
        if let id, id.uuidString != "00000000-0000-0000-0000-000000000000" {
            dataStore = WKWebsiteDataStore(forIdentifier: id)
        } else {
            dataStore = .nonPersistent()
        }
        sessionRevision += 1
    }

    private func reset() {
        generation = UUID()
        isAuthenticated = false
        organizationID = nil
        needsSignIn = false
        lastVerificationError = nil
    }

    func makeWebViewConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        return config
    }

    func requireSignIn(for id: UUID?) {
        guard let id, id == connectionID, !isClearing, !needsSignIn else { return }
        generation = UUID()
        isAuthenticated = false
        organizationID = nil
        needsSignIn = true
    }

    func clearSession() {
        guard let id = connectionID, clearing.insert(id).inserted else { return }
        reset()
        isClearing = true
        dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            guard let self else { return }
            self.clearing.remove(id)
            guard self.connectionID == id else { return }
            self.isClearing = false
            self.sessionRevision += 1
        }
    }

    static func removeData(for id: UUID) {
        guard id.uuidString != "00000000-0000-0000-0000-000000000000" else { return }
        let store = WKWebsiteDataStore(forIdentifier: id)
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        ServerConnection.sameOrigin(lhs, rhs)
    }

    /// Check the browser's own session in an isolated JS world. Only a result
    /// code and organization ID cross the bridge. Never read or copy cookies.
    private static let checkUser = """
        if (location.origin !== new URL(expected).origin) return "origin";
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 6000);
        try {
            const response = await fetch(expected, {
                credentials: 'same-origin', mode: 'same-origin', redirect: 'manual',
                cache: 'no-store', signal: controller.signal, headers: { Accept: 'application/json' }
            });
            if (response.status === 401) return "signin";
            if (response.status === 403) return "forbidden";
            if (response.type === 'opaqueredirect') return "redirect";
            if (!response.ok || new URL(response.url).origin !== location.origin ||
                !response.headers.get('content-type')?.toLowerCase().includes('application/json')) return "invalid";
            const user = await response.json();
            if (!Number.isSafeInteger(user?.id) || user.id <= 0 ||
                !Number.isSafeInteger(user.orgId) || user.orgId <= 0 ||
                typeof user.login !== 'string' || !user.login.trim()) return "invalid";
            return String(user.orgId);
        } catch { return "network"; }
        finally { clearTimeout(timer); }
        """

    func verifySession(in webView: WKWebView, origin: URL) async -> Bool {
        await verify(in: webView, origin: origin, confirmingLogin: false)
    }

    func confirmLogin(in webView: WKWebView, origin: URL) async -> Bool {
        await verify(in: webView, origin: origin, confirmingLogin: true)
    }

    private func verify(in webView: WKWebView, origin: URL, confirmingLogin: Bool) async -> Bool {
        guard !isClearing, let id = connectionID, let baseURL, let url = webView.url,
              ServerConnection.contains(origin, in: baseURL), ServerConnection.contains(url, in: baseURL),
              webView.configuration.websiteDataStore.identifier == dataStore.identifier else { return false }
        let endpoint = baseURL.appendingPathComponent("api").appendingPathComponent("user")
        let attempt = generation
        let result = try? await webView.callAsyncJavaScript(
            Self.checkUser, arguments: ["expected": endpoint.absoluteString],
            in: nil, contentWorld: .defaultClient
        ) as? String
        guard !Task.isCancelled, generation == attempt, let finalURL = webView.url,
              ServerConnection.contains(finalURL, in: baseURL) else { return false }
        lastVerificationError = nil
        if let result, let org = Int(result), org > 0 {
            let changed = organizationID != org
            organizationID = org
            if !isAuthenticated { isAuthenticated = true }
            if needsSignIn { needsSignIn = false }
            if confirmingLogin || changed {
                generation = UUID()
                sessionRevision += 1
            }
            return true
        }
        switch result {
        case "signin":
            requireSignIn(for: id)
        case "forbidden":
            lastVerificationError = "Grafana denied access to the browser account (403). Check its permissions."
        case "redirect":
            lastVerificationError = "Grafana redirected the session check. Complete sign-in on the configured server."
        case "network", nil:
            lastVerificationError = "Could not reach Grafana to verify the browser session. Check your connection."
        default:
            lastVerificationError = "Grafana did not return a valid user and organization for this browser."
        }
        return false
    }
}
