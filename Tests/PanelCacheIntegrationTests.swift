import SwiftUI
import WebKit

/// Simulator-only integration harness. Compiles the production cache and renderer.
@main @MainActor final class PanelCacheIntegrationTests: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var checks = 0
    private let base = "http://127.0.0.1:18765"
    private var log = ""

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Tests", sessionRole: session.role)
        configuration.delegateClass = CacheTestSceneDelegate.self
        return configuration
    }

    func start(in window: UIWindow) {
        self.window = window
        Task {
            do {
                try await run()
                report("PASS: \(checks) panel cache integration checks")
            } catch { report("FAIL: \(error)") }
        }
    }

    private struct Failure: Error { let message: String }
    private func check(_ value: Bool, _ message: String) throws {
        guard value else { throw Failure(message: message) }
        checks += 1
        log += "PASS: \(message)\n"
    }
    private func report(_ result: String) {
        log += result + "\n"
        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("results.txt")
        try? log.write(to: path, atomically: true, encoding: .utf8)
        print(log)
    }
    private func wait(_ message: String, until predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(message: "Timed out: \(message)")
    }
    private func counts() async throws -> [String: Int] {
        let (data, _) = try await URLSession.shared.data(from: URL(string: base + "/cache-counts")!)
        return try JSONDecoder().decode([String: Int].self, from: data)
    }
    private func mount(_ state: PanelWebState, auth: WebAuthManager, url: URL, id: UUID) {
        window?.rootViewController = UIHostingController(rootView:
            GrafanaPanelWebView(url: url, requestID: id, webAuthManager: auth, state: state).id(id))
    }
    private func unmount() { window?.rootViewController = UIViewController() }

    private func run() async throws {
        let connection = ServerConnection(url: base, useServiceAccount: false)
        let client = GrafanaAPIClient(connection: connection)
        let panel = try await client.getDashboard(uid: "preview").dashboard.allPanels.first { $0.id == 4 }!
        func request(from: String = "now-6h", theme: String = "light", refresh: Int = 0,
                     local: Int = 0, auth: Int = 0, connectionID: UUID? = nil,
                     document: [String: JSONValue]? = nil, native: Bool = true,
                     annotations: Bool = false) -> PanelLoadRequest {
            PanelLoadRequest(connectionID: connectionID ?? connection.id, dashboardUID: "preview",
                panel: document ?? panel.document, from: from, theme: theme, native: native,
                annotations: annotations, refreshID: refresh, localRefresh: local, sessionRevision: auth)
        }
        let service = GrafanaAPIClient(connection: ServerConnection(url: base, apiKey: "fixture-token"))
        var scoped = request(connectionID: service.connectionID, native: false)
        scoped.variables = ["site": ["example"]]
        let model = PanelPresentationModel()
        model.load(scoped, client: service)
        try await wait("initial organization") { model.webURL != nil }
        try check(model.webURL?.query?.contains("orgId=7") == true && model.webURL?.query?.contains("var-site=example") == true,
                  "First visit uses the token organization and the current selections")
        scoped.organizationID = 7
        model.load(scoped, client: service)
        try await wait("verified organization") { model.webURL?.query?.contains("var-site=example") == true }
        scoped.organizationID = 9
        model.load(scoped, client: service)
        try await wait("conflicting organizations") { model.webURL != nil }
        try check(model.error == nil && model.webURL?.query?.contains("orgId=7") == true,
                  "A session in another organization still opens the token's, so Grafana can switch it")
        var cache: PanelSessionCache? = PanelSessionCache()
        weak var releasedModel: PanelPresentationModel?
        do {
            let model = cache!.model(for: panel.id)
            releasedModel = model
            let first = request()
            let appearance = Task { model.load(first, client: client) }
            await appearance.value
            appearance.cancel()
            for _ in 0..<20 { cache!.model(for: panel.id).load(first, client: client) }
            let initialID = model.requestID
            try await wait("native load") { model.result != nil }
            var confirmed = first
            confirmed.organizationID = 7
            model.load(confirmed, client: client)
            try check(model.requestID == initialID, "Browser organization confirmation preserves completed native work")
            try check(try await counts()["queries"] == 1, "Reappearances coalesce in-flight native requests, even after the view task is cancelled")
            let loadedAt = model.result!.loadedAt
            for _ in 0..<20 { cache!.model(for: panel.id).load(confirmed, client: client) }
            try check(model.result?.loadedAt == loadedAt, "A completed native result survives repeated appearances")
            model.load(request(auth: 1), client: client)
            try check(model.result?.loadedAt == loadedAt, "A browser session revision preserves the native reading")
            try check(cache!.model(for: panel.id) === model, "Recreated cards receive the same session")
            model.forceGrafana = true; model.localRefresh = 3
            try check(cache!.model(for: panel.id).forceGrafana && cache!.model(for: panel.id).localRefresh == 3,
                "Renderer preference and panel refresh revision survive recycling")

            var changed = panel.document
            changed["title"] = .string("Changed configuration")
            let changes = [request(from: "now-5m"), request(theme: "dark"), request(refresh: 1),
                request(local: 1), request(auth: 1), request(connectionID: UUID()),
                request(document: changed), request(annotations: true)]
            for (index, next) in changes.enumerated() {
                model.load(next, client: client)
                try await wait("invalidated native request") { model.result != nil }
                try check(try await counts()["queries"] == index + 2, "Request change \(index + 1) performs exactly one fresh query")
            }
            model.load(request(native: false), client: client)
            try await wait("renderer switch") { model.webURL != nil }
            try check(model.result == nil, "Switching to Grafana invalidates the native result")
            let pageID = model.requestID
            var page = request(native: false)
            page.organizationID = 7
            model.load(page, client: client)
            try check(model.requestID != pageID, "Browser organization confirmation revalidates the live page")
            let verifiedPageID = model.requestID
            page.sessionRevision += 1
            model.load(page, client: client)
            try check(model.requestID != verifiedPageID, "A fresh login still retries the page")
            var restricted = request(document: ["id": .integer(4), "type": .string("unknown")])
            restricted.nativeOnly = true
            model.load(restricted, client: client)
            try await wait("native-only refusal") { model.error != nil }
            try check(model.webURL == nil && model.result == nil && model.webState.webView == nil,
                "An unsupported panel never creates a page or a fake result in native-only mode")
            restricted = request(document: ["id": .integer(4), "type": .string("stat")])
            restricted.nativeOnly = true
            model.load(restricted, client: client)
            try await wait("native-only failure") { model.error != nil }
            try check(model.webURL == nil && model.result == nil && model.configuration != nil,
                "A failed native query remains an explicit error in native-only mode")
            restricted.nativeOnly = false
            model.load(restricted, client: client)
            try await wait("restore automatic rendering") { model.webURL != nil }
            try check(model.error == nil, "Disabling native-only mode restores the normal fallback")
            model.load(request(from: "now-30d"), client: client)
            try await Task.sleep(for: .milliseconds(100))
            model.load(request(from: "now-5m"), client: client)
            try await wait("superseding request") { model.result != nil }
            try await Task.sleep(for: .milliseconds(400))
            try check(abs(model.result!.to.timeIntervalSince(model.result!.from) - 300) < 1,
                "A superseded slow request cannot overwrite the selected range")
            let before = model.result!.loadedAt
            let startingCount = model.loadCount
            model.load(request(from: "now-5m", refresh: 2), client: client)
            try check(model.result?.loadedAt == before, "A refresh keeps the last chart until new data arrives")
            model.load(request(from: "now-5m", refresh: 3), client: client)
            try check(model.loadCount == startingCount + 1, "A timer tick cannot starve a slow query")
            try await wait("new data") { model.result?.loadedAt != before && model.result != nil }
            model.load(request(from: "now-5m", refresh: 3), client: client)
            try check(model.loadCount == startingCount + 1, "The coalesced generation stays current")
            model.load(request(from: "now-5m", refresh: 4), client: nil)
            try check(model.result == nil && model.error != nil, "A failed refresh cannot keep showing a live value")
            cache!.retainPanels([panel.id])
            try check(cache!.model(for: panel.id) === model, "Dashboard refresh retains surviving panel sessions")
        }
        cache = nil
        try check(releasedModel == nil, "Closing a dashboard releases its native session")

        var pending: PanelSessionCache? = PanelSessionCache()
        weak let pendingModel = pending!.model(for: panel.id)
        pendingModel!.load(request(), client: client)
        try await Task.sleep(for: .milliseconds(80))
        pending = nil
        try check(pendingModel == nil, "In-flight work does not retain a closed dashboard")

        let auth = WebAuthManager()
        var webCache: PanelSessionCache? = PanelSessionCache()
        weak var releasedWebView: WKWebView?
        do {
            let state = webCache!.model(for: 7).webState
            let url = URL(string: base + "/cache-page")!
            let id = UUID()
            mount(state, auth: auth, url: url, id: id)
            try await wait("first web page") { state.loadedAt != nil }
            let webView = state.webView!
            releasedWebView = webView
            let loadedAt = state.loadedAt
            _ = try await webView.evaluateJavaScript("document.getElementById('value').value = 'kept'; window.panelMarker = 42")
            unmount()
            try await Task.sleep(for: .milliseconds(200))
            mount(state, auth: auth, url: url, id: id)
            try await Task.sleep(for: .milliseconds(500))
            try check(state.webView === webView, "Reattaching a card reuses the actual WKWebView")
            try check(try await counts()["pages"] == 1, "Reattaching a loaded web card makes no extra page request")
            try check(state.loadedAt == loadedAt, "Reattaching preserves the original page load time")
            let marker = try await webView.evaluateJavaScript("window.panelMarker") as? Int
            let input = try await webView.evaluateJavaScript("document.getElementById('value').value") as? String
            try check(marker == 42 && input == "kept", "Interactive page state survives detachment")

            unmount()
            webCache!.discardBrowserSessions()
            try check(state.webView == nil && state.loadedAt == nil, "Native-only mode clears cached, detached pages")
            let nextID = UUID()
            mount(state, auth: auth, url: url, id: nextID)
            try await wait("second page starts") { state.webView?.isLoading == true }
            unmount()
            try await wait("offscreen page completes") { state.loadedAt != nil }
            mount(state, auth: auth, url: url, id: nextID)
            try await Task.sleep(for: .milliseconds(500))
            try check(try await counts()["pages"] == 2, "A web navigation finishes offscreen without restarting on return")
            try check(state.webView !== webView, "Invalidation replaces stale web content")
            unmount()
            state.invalidate()
            mount(state, auth: auth, url: URL(string: base + "/cache-page?theme=dark")!, id: UUID())
            try await wait("refreshed web page") { state.loadedAt != nil }
            try check(try await counts()["pages"] == 3, "An explicit web refresh makes exactly one new page request")
            releasedWebView = state.webView
            unmount()
        }
        webCache = nil
        try await wait("web view released") { releasedWebView == nil }
        try check(releasedWebView == nil, "Disposed dashboard pages are released")
        var refresh = request(native: false)
        let refreshed = PanelPresentationModel()
        refreshed.load(refresh, client: client)
        let originalRequestID = refreshed.requestID
        refresh.refreshID += 1
        refreshed.load(refresh, client: client)
        try check(refreshed.requestID == originalRequestID, "Automatic refresh coalesces an in-flight browser request")
        try await wait("browser refresh URL") { refreshed.webURL != nil }
        mount(refreshed.webState, auth: auth, url: refreshed.webURL!, id: refreshed.requestID)
        try await wait("browser refresh fixture") { refreshed.webState.loadedAt != nil }
        let renderedPage = refreshed.webState.webView
        let loadedAt = refreshed.webState.loadedAt
        refresh.refreshID += 1
        refreshed.load(refresh, client: client)
        try check(refreshed.requestID == originalRequestID && refreshed.webState.webView === renderedPage &&
                  refreshed.webState.loadedAt == loadedAt, "Automatic refresh keeps the rendered WebView and its state")
        refresh.manualRefreshID += 1
        refreshed.load(refresh, client: client)
        try check(refreshed.requestID != originalRequestID && refreshed.webState.loadedAt == nil,
                  "Explicit refresh invalidates the rendered page")
        unmount()
        refreshed.webState.invalidate()

        try await webPoolChecks(auth: auth)
        try await coldStartTimeoutChecks(auth: auth)
        try await betaRenderChecks(auth: auth)
        try await renderingChecks(auth: auth)
        try await webSessionChecks()
    }

    private func coldStartTimeoutChecks(auth: WebAuthManager) async throws {
        let cache = PanelSessionCache(coldStartTimeout: 0.5)
        let controller = UIViewController()
        window?.rootViewController = controller
        let slow = cache.model(for: 1).webState
        let next = cache.model(for: 2).webState
        let hosts = [(slow, "/render-cold-stall"), (next, "/cache-page")].map { state, path in
            let host = PanelWebContainer(state: state, auth: auth)
            host.frame = CGRect(x: 0, y: 0, width: 320, height: 250)
            controller.view.addSubview(host)
            host.layoutIfNeeded()
            state.load(URL(string: base + path)!, requestID: UUID())
            return host
        }
        try await wait("cold page starts alone") { slow.webView != nil }
        try check(next.webView == nil, "A waiting page stays unallocated during cold start")
        try await wait("cold timeout releases queue") { next.loadedAt != nil }
        try check(slow.recoveryCount == 1 && cache.debugStats.peakActiveNavigations <= 2,
                  "A slow cold page retries once without exceeding the navigation limit")
        cache.dispose()
        hosts.forEach { $0.detach() }
        unmount()
    }

    private func betaRenderChecks(auth: WebAuthManager) async throws {
        for path in ["spinner", "failure-once", "failure", "warning"] {
            let state = PanelWebState(renderTimeout: 3)
            mount(state, auth: auth, url: URL(string: base + "/render-" + path)!, id: UUID())
            if path == "spinner" {
                try await wait("spinner response") { state.webView?.url != nil && state.webView?.isLoading == false }
                try check(state.isLoading && state.loadedAt == nil, "The startup spinner does not count as a drawn panel")
            }
            try await wait("beta render fixture " + path) { !state.isLoading }
            if path == "failure" {
                try check(state.loadedAt == nil && state.error != nil && state.recoveryCount == 1,
                          "A startup failure becomes an error after one retry")
            } else {
                try check(state.loadedAt != nil && state.error == nil, "The panel draws after " + path)
                if path == "failure-once" {
                    try check(state.recoveryCount == 1, "A transient startup failure permits one recovery")
                }
            }
            unmount()
            state.invalidate()
        }
    }

    private func webPoolChecks(auth: WebAuthManager) async throws {
        let cache = PanelSessionCache()
        let controller = UIViewController()
        window?.rootViewController = controller
        cache.setVisiblePanels([])
        let ids = Array(1...7)
        let baseline = try await counts()["pages"] ?? 0
        let states = ids.map { cache.model(for: $0).webState }
        let hosts = states.map { state in
            let host = PanelWebContainer(state: state, auth: auth)
            host.frame = CGRect(x: 0, y: 0, width: 320, height: 250)
            controller.view.addSubview(host)
            host.layoutIfNeeded()
            state.load(URL(string: base + "/cache-page?pool=\(UUID())")!, requestID: UUID())
            return host
        }

        cache.setVisiblePanels([1, 2, 3, 4])
        try await wait("one cold navigation") { states[0].webView?.isLoading == true }
        try check(states[1...3].allSatisfy { $0.webView == nil }, "Cold start admits just one visible WebView")
        try check(states[4...].allSatisfy { $0.webView == nil }, "Mounted panels outside the viewport allocate no WebViews")
        cache.setVisiblePanels([1, 2, 4])
        try await wait("two warm navigations") {
            states[1].webView?.isLoading == true && states[3].webView?.isLoading == true
        }
        try await wait("visible pages finish") { [0, 1, 3].allSatisfy { states[$0].loadedAt != nil } }
        try check(try await counts()["pages"] == baseline + 3 && states[2].loadedAt == nil,
                  "Leaving the viewport skips a queued panel and frees the queue for the next visible panel")

        for id in 3...7 {
            cache.setVisiblePanels([id])
            try await wait("visit panel \(id)") { states[id - 1].loadedAt != nil }
        }
        try check(states.filter { $0.webView != nil }.count == 5,
                  "The pool retains four inactive pages alongside the visible panel")
        try check(states[0].webView == nil && states[1].webView == nil,
                  "The two least recently visible WebViews are evicted even with mounted hosts")
        weak let nearby = states[5].webView
        let nearbyLoad = states[5].loadedAt
        cache.setVisiblePanels([6])
        try await Task.sleep(for: .milliseconds(150))
        try check(states[5].webView === nearby && states[5].loadedAt == nearbyLoad,
                  "Returning to a retained viewport preserves its page and load time")
        try check(try await counts()["pages"] == baseline + 7, "Returning to a retained page makes no request")
        cache.setVisiblePanels([1])
        try await wait("evicted panel remounts") { states[0].loadedAt != nil }
        try check(try await counts()["pages"] == baseline + 8, "An evicted panel reloads once when it next becomes visible")

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await wait("memory warning evicts inactive pages") { states.dropFirst().allSatisfy { $0.webView == nil } }
        try check(states[0].loadedAt != nil, "A memory warning preserves the visible page")
        #if DEBUG
        try check(cache.debugStats.peakActiveNavigations == 2, "The observed peak stays within the navigation limit")
        try check(cache.debugStats.webViews == 1 && cache.debugStats.inactiveWebViews == 0,
                  "Debug gauges reflect memory-warning eviction")
        #endif

        cache.setVisiblePanels([2, 3])
        try await wait("two returning pages are in flight") {
            states[1].webView?.isLoading == true && states[2].webView?.isLoading == true
        }
        cache.setVisiblePanels([4, 5])
        try await wait("visible pages take priority") { states[3].loadedAt != nil && states[4].loadedAt != nil }
        try check(states[1].webView == nil && states[2].webView == nil,
                  "Slow hidden navigations release both slots for newly visible pages")
        cache.setVisiblePanels([2])
        try await wait("preempted page can return") { states[1].loadedAt != nil }
        try check(states[1].recoveryCount == 0, "Preemption does not consume blank-page recovery")

        cache.dispose()
        try check(states.allSatisfy { $0.webView == nil } && cache.existingModel(for: 1) == nil,
                  "Dashboard disposal releases all pages and removes all panel models")
        hosts.forEach { $0.detach() }
        unmount()
    }

    private func sessionPage(_ path: String, auth: WebAuthManager) async throws -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: auth.makeWebViewConfiguration())
        let controller = UIViewController()
        controller.view = view
        window?.rootViewController = controller
        let url = URL(string: base + "/grafana/session/" + path)!
        view.load(URLRequest(url: url))
        try await wait("session fixture navigation") { view.url == url && !view.isLoading }
        return view
    }

    private func webSessionChecks() async throws {
        let auth = WebAuthManager()
        let first = UUID(), second = UUID()
        let origin = URL(string: base + "/grafana")!
        auth.selectConnection(ServerConnection(id: first, url: origin.absoluteString))
        for path in ["auth-403", "auth-redirect", "auth-form", "auth-401", "auth-external"] {
            let state = PanelWebState()
            mount(state, auth: auth, url: origin.appendingPathComponent(path), id: UUID())
            try await wait("classify \(path)") { !state.isLoading }
            try check(state.loadedAt == nil, "\(path) is never treated as a rendered panel")
            if path == "auth-403" {
                try check(!state.needsSignIn && !auth.needsSignIn && state.error?.contains("403") == true,
                          "A permission failure is distinct from a missing session")
            } else {
                try check(state.needsSignIn && auth.needsSignIn, "\(path) requests one shared sign-in action")
            }
            if path == "auth-external" {
                try check(state.webView?.url?.host != "localhost", "The identity provider cannot replace the panel document")
            }
            unmount()
            state.invalidate()
        }

        var page = try await sessionPage("first", auth: auth)
        try check(await auth.verifySession(in: page, origin: origin), "Current-user JSON verifies the browser session")
        try check(auth.isAuthenticated && !auth.needsSignIn && auth.organizationID == 7,
                  "A verified session clears the sign-in request and uses the browser organization")
        let revision = auth.sessionRevision
        let verifiedAgain = await auth.verifySession(in: page, origin: origin)
        try check(verifiedAgain && auth.sessionRevision == revision, "Repeat verification cannot start a reload loop")

        let mismatch = PanelWebState()
        mount(mismatch, auth: auth, url: URL(string: base + "/grafana/d-solo/needs-session?orgId=9")!, id: UUID())
        try await wait("organization mismatch") { !mismatch.isLoading }
        try check(mismatch.loadedAt == nil && mismatch.error == GrafanaAPIError.organizationMismatch.localizedDescription,
                  "A page in a different organization cannot be marked ready")
        unmount()
        mismatch.invalidate()

        auth.selectConnection(ServerConnection(id: second, url: origin.absoluteString))
        page = try await sessionPage("check", auth: auth)
        let inherited = await auth.verifySession(in: page, origin: origin)
        try check(!inherited && !auth.isAuthenticated, "A new connection cannot reuse the first user's cookies")
        page = try await sessionPage("second", auth: auth)
        let nextVerified = await auth.verifySession(in: page, origin: origin)
        try check(nextVerified && auth.organizationID == 9, "Second connection verifies independently")
        auth.requireSignIn(for: first)
        try check(!auth.needsSignIn && auth.isAuthenticated && auth.organizationID == 9,
                  "A late login redirect from a previous connection cannot invalidate this session")
        auth.clearSession()
        try await wait("scoped cookie removal") { !auth.isClearing }
        page = try await sessionPage("check", auth: auth)
        let signedOut = await auth.verifySession(in: page, origin: origin)
        try check(!signedOut && !auth.isAuthenticated, "Sign-out removes the selected connection's cookie")

        auth.selectConnection(ServerConnection(id: first, url: origin.absoluteString))
        page = try await sessionPage("check", auth: auth)
        let restored = await auth.verifySession(in: page, origin: origin)
        try check(restored && auth.organizationID == 7, "Signing out elsewhere preserves the first session")
        page = try await sessionPage("expired", auth: auth)
        let expired = await auth.verifySession(in: page, origin: origin)
        try check(!expired && !auth.isAuthenticated && auth.organizationID == nil,
                  "An expired cookie also invalidates the previously verified organization")
        let beforeLogin = auth.sessionRevision
        let blocked = PanelWebState()
        let protectedURL = origin.appendingPathComponent("d-solo/needs-session")
        mount(blocked, auth: auth, url: protectedURL, id: UUID())
        try await wait("expired panel login prompt") { blocked.needsSignIn }
        try check(auth.sessionRevision == beforeLogin, "Repeated sign-in requirements cannot cause a refresh loop")
        unmount()
        page = try await sessionPage("first", auth: auth)
        try check(await auth.confirmLogin(in: page, origin: origin), "Confirmed re-login verifies the same organization")
        try check(auth.sessionRevision == beforeLogin + 1 && !auth.needsSignIn, "Confirmed login triggers one retry")
        blocked.invalidate()
        mount(blocked, auth: auth, url: protectedURL, id: UUID())
        try await wait("recovered web panel") { !blocked.isLoading }
        try check(blocked.loadedAt != nil && blocked.error == nil && !blocked.needsSignIn,
                  "An expired panel recovers using the new browser session")
        unmount()
        blocked.invalidate()
        auth.requireSignIn(for: first)
        page = try await sessionPage("html", auth: auth)
        let html = await auth.verifySession(in: page, origin: origin)
        try check(!html && !auth.isAuthenticated, "HTTP 200 sign-in HTML cannot be mistaken for a user")
        page = try await sessionPage("first", auth: auth)
        let wrongOrigin = await auth.verifySession(in: page, origin: URL(string: "http://127.0.0.1:18766")!)
        try check(!wrongOrigin, "A different port is a different origin")

        auth.selectConnection(ServerConnection(id: UUID(), url: origin.absoluteString, apiKey: "fixture-token"))
        let anonymous = PanelWebState()
        mount(anonymous, auth: auth, url: URL(string: base + "/grafana/d-solo/public?orgId=7")!, id: UUID())
        try await wait("anonymous panel") { !anonymous.isLoading }
        try check(anonymous.loadedAt != nil && anonymous.error == nil && !anonymous.needsSignIn,
                  "A panel Grafana draws for anonymous viewers needs no sign-in")
        unmount()
        anonymous.invalidate()

        auth.selectConnection(ServerConnection(id: UUID(), url: origin.absoluteString, apiKey: "fixture-token"))
        page = try await sessionPage("first", auth: auth)
        try check(await auth.confirmLogin(in: page, origin: origin) && auth.organizationID == 7, "Sign in to the default organization")
        let switching = PanelWebState()
        mount(switching, auth: auth, url: URL(string: base + "/grafana/d-solo/switch-organization?orgId=9")!, id: UUID())
        try await wait("organization switch") { !switching.isLoading }
        try check(switching.loadedAt != nil && switching.error == nil && auth.organizationID == 9,
                  "A member's session follows the token's organization")
        unmount()
        switching.invalidate()
        try await sharedSessionChecks(origin: origin)
    }

    /// 2.1 kept every sign-in in the default store, with a flag per connection.
    private func sharedSessionChecks(origin: URL) async throws {
        let shared = WKWebsiteDataStore.default().httpCookieStore
        for (domain, value) in [("127.0.0.1", "first"), ("identity.example", "unrelated")] {
            await shared.setCookie(HTTPCookie(properties: [.domain: domain, .path: "/", .name: "grafana_session",
                .value: value, .expires: Date().addingTimeInterval(3600)])!)
        }
        let signedIn = UUID(), signedOut = UUID()
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: "webAuthCompleted-\(signedIn.uuidString)")
        defaults.set(false, forKey: "webAuthCompleted-\(signedOut.uuidString)")
        let auth = WebAuthManager()
        auth.selectConnection(ServerConnection(id: signedOut, url: origin.absoluteString))
        try await wait("signed-out upgrade") { defaults.object(forKey: "webAuthCompleted-\(signedOut.uuidString)") == nil }
        try check(await auth.dataStore.httpCookieStore.allCookies().isEmpty, "A signed-out connection adopts no cookies")
        let revision = auth.sessionRevision
        auth.selectConnection(ServerConnection(id: signedIn, url: origin.absoluteString))
        try await wait("2.1 session") { auth.sessionRevision == revision + 2 }
        let cookies = await auth.dataStore.httpCookieStore.allCookies()
        try check(cookies.map(\.value) == ["first"], "Upgrading adopts only this server's cookies")
        let remaining = await shared.allCookies()
        try check(remaining.isEmpty, "The shared store is cleared once every connection has moved")
        let page = try await sessionPage("check", auth: auth)
        try check(await auth.verifySession(in: page, origin: origin), "A 2.1 browser sign-in survives the upgrade")
        for (domain, host, expected) in [("Grafana.example", "grafana.example", true), (".example.org", "a.example.org", true),
                                         (".example.org", "example.org", true), ("example.org", "a.example.org", false),
                                         (".example.org", "badexample.org", false)] {
            try check(WebAuthManager.cookie(domain, matches: host) == expected, "Cookie domain \(domain) against \(host)")
        }
        unmount()
    }

    private func renderingChecks(auth: WebAuthManager) async throws {
        let delayed = PanelWebState()
        mount(delayed, auth: auth, url: URL(string: base + "/render-delayed")!, id: UUID())
        try await wait("delayed page navigation") { delayed.webView?.url != nil && delayed.webView?.isLoading == false }
        try check(delayed.isLoading && delayed.loadedAt == nil, "Navigation completion does not mark an empty page ready")
        try await wait("delayed content appears") { delayed.loadedAt != nil }
        try check(!delayed.isLoading && delayed.error == nil, "Asynchronous text and code content completes readiness")
        unmount()
        delayed.invalidate()

        let image = PanelWebState(renderTimeout: 2)
        mount(image, auth: auth, url: URL(string: base + "/render-image")!, id: UUID())
        try await wait("image-only content appears") { image.loadedAt != nil || image.error != nil }
        try check(image.loadedAt != nil && image.recoveryCount == 0, "A loaded panel image needs no blank-page retry")
        unmount()
        image.invalidate()

        let recovered = PanelWebState(renderTimeout: 0.6)
        let recoveryURL = URL(string: base + "/render-recover")!
        let recoveryID = UUID()
        mount(recovered, auth: auth, url: recoveryURL, id: recoveryID)
        try await wait("blank page recovers") { recovered.loadedAt != nil }
        try check(try await counts()["recover"] == 2, "An empty page gets one automatic recovery")
        unmount()
        mount(recovered, auth: auth, url: recoveryURL, id: recoveryID)
        try await Task.sleep(for: .milliseconds(700))
        try check(try await counts()["recover"] == 2, "Reattaching a recovered page does not reload it")
        // Exercise the delegate path without deliberately crashing a WebKit process.
        recovered.webViewWebContentProcessDidTerminate(recovered.webView!)
        try check(recovered.error != nil && recovered.loadedAt == nil, "Process recovery shares the same bounded retry budget")
        unmount()
        recovered.invalidate()

        let blank = PanelWebState(renderTimeout: 0.6)
        let blankURL = URL(string: base + "/render-blank")!
        let blankID = UUID()
        mount(blank, auth: auth, url: blankURL, id: blankID)
        try await wait("persistent blank error") { blank.error != nil }
        let blankRequests = try await counts()["blank"]
        try check(!blank.isLoading && blank.loadedAt == nil && blankRequests == 2,
            "A persistent blank page shows an error after exactly one retry")
        unmount()
        mount(blank, auth: auth, url: blankURL, id: blankID)
        try await Task.sleep(for: .milliseconds(700))
        try check(try await counts()["blank"] == 2, "Scrolling cannot restart a failed page's recovery budget")
        unmount()
        blank.invalidate()

        let layout = PanelWebState()
        let controller = UIViewController()
        window?.rootViewController = controller
        let oldHost = PanelWebContainer(state: layout, auth: auth)
        controller.view.addSubview(oldHost)
        let layoutID = UUID()
        layout.load(URL(string: base + "/render-layout")!, requestID: layoutID)
        try await Task.sleep(for: .milliseconds(400))
        try check(try await counts()["layout"] == nil, "A zero-sized host does not start navigation")
        oldHost.frame = CGRect(x: 0, y: 0, width: 320, height: 250)
        oldHost.layoutIfNeeded()
        try await wait("sized page") { layout.loadedAt != nil }
        let dimensions = try await layout.webView!.evaluateJavaScript("document.body.textContent") as? String
        try check(dimensions == "320 x 250", "The first page script sees the final panel dimensions (actual: \(dimensions ?? "nil"), bounds: \(layout.webView!.bounds))")
        let newHost = PanelWebContainer(state: layout, auth: auth)
        newHost.frame = oldHost.frame
        controller.view.addSubview(newHost)
        newHost.layoutIfNeeded()
        oldHost.detach()
        oldHost.removeFromSuperview()
        try check(layout.webView?.superview === newHost, "Disposing an obsolete host cannot detach the replacement's page")
        layout.load(URL(string: base + "/render-layout")!, requestID: layoutID)
        try await Task.sleep(for: .milliseconds(400))
        try check(try await counts()["layout"] == 1, "Moving between hosts preserves the cached navigation")
        layout.webViewWebContentProcessDidTerminate(layout.webView!)
        try await wait("process recovery") { layout.loadedAt != nil }
        try check(try await counts()["layout"] == 2, "A terminated content process gets one recovery")
        unmount()
        layout.invalidate()
    }
}

@MainActor final class CacheTestSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        (UIApplication.shared.delegate as? PanelCacheIntegrationTests)?.start(in: window)
    }
}
