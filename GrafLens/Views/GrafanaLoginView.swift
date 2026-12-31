import SwiftUI
import WebKit

struct GrafanaLoginView: View {
    @EnvironmentObject var connectionManager: ConnectionManager
    @EnvironmentObject var webAuthManager: WebAuthManager
    @Environment(\.dismiss) var dismiss
    @State private var error: String?
    @State private var attempt = UUID()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let error {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                        Text(error).font(.caption).foregroundStyle(.red)
                        Spacer()
                        Button("Retry") {
                            self.error = nil
                            attempt = UUID()
                        }
                        .font(.caption.bold())
                    }
                    .padding(10)
                    .background(Color.red.opacity(0.1))
                } else {
                    Text("Use your Grafana Viewer login here. The app keeps your API token separate from browser sign-in.")
                        .font(.footnote).foregroundStyle(.secondary).padding(10)
                }

                if webAuthManager.isClearing {
                    ProgressView("Clearing browser session…")
                } else if let connection = connectionManager.activeConnection,
                          connection.id == webAuthManager.connectionID,
                          let url = connection.baseURL {
                    GrafanaLoginWebView(
                        baseURL: url, webAuthManager: webAuthManager,
                        onAuthenticated: { dismiss() },
                        onError: { error = $0 }
                    )
                    .id(attempt)
                } else {
                    Text("Choose a Grafana connection to sign in.")
                }
            }
            .navigationTitle("Sign In to Grafana")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onChange(of: connectionManager.activeConnection?.id) { _, _ in dismiss() }
        }
    }
}

struct GrafanaLoginWebView: UIViewRepresentable {
    let baseURL: URL
    let webAuthManager: WebAuthManager
    let onAuthenticated: () -> Void
    let onError: (String) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let config = webAuthManager.makeWebViewConfiguration()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.page = webView
        config.websiteDataStore.httpCookieStore.add(context.coordinator)
        webView.load(URLRequest(url: baseURL.appendingPathComponent("login")))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        webView.configuration.websiteDataStore.httpCookieStore.remove(coordinator)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
        private let login: GrafanaLoginWebView
        private var pendingCheck: Task<Void, Never>?
        private var finished = false
        weak var page: WKWebView?

        init(_ login: GrafanaLoginWebView) { self.login = login }

        func stop() {
            pendingCheck?.cancel()
            pendingCheck = nil
            page = nil
        }


        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Okta Verify, Microsoft Authenticator and similar apps finish sign-in outside the page.
            if let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
               !["http", "https", "about", "blob", "data", "file", "javascript"].contains(scheme) {
                if navigationAction.targetFrame?.isMainFrame != false { UIApplication.shared.open(url) }
                return decisionHandler(.cancel)
            }
            guard let url = navigationAction.request.url,
                  ServerConnection.allowsLogin(url, from: login.baseURL) ||
                    url.scheme == "about" || url.scheme == "blob" else {
                if navigationAction.targetFrame?.isMainFrame == true {
                    login.onError("Grafana sign-in redirected to an unsupported address. A server that uses HTTPS needs an HTTPS sign-in provider.")
                }
                return decisionHandler(.cancel)
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            pendingCheck?.cancel()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            scheduleCheck()
        }

        // A single-page login may set the session without a new navigation.
        // Changes only trigger verification. Cookie names and values are never inspected.
        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            scheduleCheck()
        }

        private func scheduleCheck() {
            guard !finished, let page, let url = page.url,
                  ServerConnection.contains(url, in: login.baseURL) else { return }
            pendingCheck?.cancel()
            pendingCheck = Task { [weak self, weak page] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, let page, !page.isLoading, !self.finished else { return }
                let auth = self.login.webAuthManager
                let verified = await auth.confirmLogin(in: page, origin: self.login.baseURL)
                guard !Task.isCancelled, self.page === page else { return }
                if verified {
                    self.finished = true
                    self.login.onAuthenticated()
                } else if let message = auth.lastVerificationError {
                    self.login.onError(message)
                }
            }
        }

        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard webView === page, login.webAuthManager.baseURL == login.baseURL else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let (disposition, credential) = login.webAuthManager.trustPolicy?.respond(to: challenge) ?? (.performDefaultHandling, nil)
            completionHandler(disposition, credential)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            showFailure(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            showFailure(error)
        }

        private func showFailure(_ error: Error) {
            pendingCheck?.cancel()
            switch (error as NSError).code {
            case NSURLErrorCancelled: return
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                login.onError("Could not resolve the Grafana hostname. Check the network and server address.")
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateNotYetValid, NSURLErrorUserCancelledAuthentication:
                login.onError("Cannot verify the HTTPS connection. Check the hostname and certificate.")
            default:
                login.onError("Unable to load Grafana sign-in. Check your connection and retry.")
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url, ServerConnection.allowsLogin(url, from: login.baseURL) {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}
