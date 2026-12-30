import Foundation
import WebKit

@MainActor
class WebAuthManager: ObservableObject {
    @Published var isAuthenticated = false

    let dataStore: WKWebsiteDataStore

    @Published var sessionRevision = 0
    private var authCheckKey = "webAuthCompleted-unscoped"
    /// Applies the active connection's accepted certificate to its web pages.
    private(set) var trustPolicy: ServerTrustPolicy?

    func selectConnection(_ connection: ServerConnection?) {
        trustPolicy = connection.map(ServerTrustPolicy.init)
        authCheckKey = "webAuthCompleted-" + (connection?.id.uuidString ?? "none")
        isAuthenticated = UserDefaults.standard.bool(forKey: authCheckKey)
        sessionRevision += 1
    }

    init() {
        self.dataStore = WKWebsiteDataStore.default()
        self.isAuthenticated = UserDefaults.standard.bool(forKey: authCheckKey)
    }

    func makeWebViewConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        return config
    }

    func markAuthenticated() {
        sessionRevision += 1
        isAuthenticated = true
        UserDefaults.standard.set(true, forKey: authCheckKey)
    }

    func clearSession() {
        isAuthenticated = false
        UserDefaults.standard.set(false, forKey: authCheckKey)
        dataStore.httpCookieStore.getAllCookies { cookies in
            for cookie in cookies {
                self.dataStore.httpCookieStore.delete(cookie)
            }
        }
    }
}
