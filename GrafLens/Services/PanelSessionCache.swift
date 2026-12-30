import SwiftUI
import WebKit

/// Owns dashboard panel results and a bounded set of inactive browser pages.
@MainActor final class PanelSessionCache: ObservableObject {
    private static let inactiveLimit = 4
    private static let navigationLimit = 2
    private var warmOrigin: URL?
    fileprivate let coldStartTimeout: TimeInterval
    private var panels: [Int: PanelPresentationModel] = [:]
    private var visibleIDs: Set<Int>?
    private var inactiveOrder: [Int] = []
    private var queued: [Int] = []
    private var navigating: Set<Int> = []
    private var reconciliation: Task<Void, Never>?
    private var memoryWarning: (any NSObjectProtocol)?

    #if DEBUG
    struct DebugStats {
        let webViews: Int
        let inactiveWebViews: Int
        let activeNavigations: Int
        let queuedNavigations: Int
        let peakActiveNavigations: Int
        let webViewCreations: Int
        let webViewEvictions: Int
    }
    private var peakActiveNavigations = 0
    private var webViewCreations = 0
    private var webViewEvictions = 0

    fileprivate func recordWebViewCreation() { webViewCreations += 1 }

    var debugStats: DebugStats {
        let live = panels.keys.filter { panels[$0]?.webState.webView != nil }
        return DebugStats(webViews: live.count, inactiveWebViews: live.filter { !isVisible($0) }.count,
                          activeNavigations: navigating.count, queuedNavigations: queued.count,
                          peakActiveNavigations: peakActiveNavigations, webViewCreations: webViewCreations,
                          webViewEvictions: webViewEvictions)
    }
    #endif

    init(coldStartTimeout: TimeInterval = 15) {
        self.coldStartTimeout = coldStartTimeout
        memoryWarning = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in self?.releaseInactiveWebViews() }
        }
    }

    deinit {
        reconciliation?.cancel()
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
    }

    func existingModel(for panelID: Int) -> PanelPresentationModel? { panels[panelID] }

    func model(for panelID: Int) -> PanelPresentationModel {
        if let model = panels[panelID] { return model }
        let model = PanelPresentationModel()
        model.webState.bind(to: self, panelID: panelID)
        panels[panelID] = model
        return model
    }

    func setVisiblePanels(_ ids: Set<Int>) {
        guard visibleIDs != ids else { return }
        visibleIDs = ids
        scheduleReconciliation()
    }

    func retainPanels(_ ids: [Int]) {
        let retained = Set(ids)
        removePanels(panels.keys.filter { !retained.contains($0) })
    }

    func dispose() { removePanels(Array(panels.keys)) }

    private func removePanels(_ ids: [Int]) {
        for id in ids {
            panels.removeValue(forKey: id)?.dispose()
            stopTrackingNavigation(id)
            inactiveOrder.removeAll { $0 == id }
        }
    }

    func releaseInactiveWebViews() {
        evict(panels.keys.filter { !isVisible($0) })
    }

    // Disabling browser rendering also applies to offscreen cards. Eviction
    // alone would retain a pending navigation and reload it when reattached.
    func discardBrowserSessions() {
        inactiveOrder.removeAll()
        for model in panels.values { model.discardBrowserSession() }
    }

    fileprivate func isVisible(_ id: Int) -> Bool {
        guard let state = panels[id]?.webState, state.hasMountedHost else { return false }
        return visibleIDs?.contains(id) ?? true
    }

    fileprivate func scheduleReconciliation() {
        guard reconciliation == nil else { return }
        reconciliation = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.reconciliation = nil
            self.reconcile()
        }
    }

    private func reconcile() {
        inactiveOrder.removeAll { isVisible($0) || panels[$0]?.webState.webView == nil }
        for id in panels.keys.sorted() {
            if isVisible(id) {
                panels[id]?.webState.prepareViewport()
            } else if panels[id]?.webState.webView != nil, !inactiveOrder.contains(id) {
                inactiveOrder.append(id)
            }
        }
        queued.removeAll { !isVisible($0) }
        // Keep nearby pages warm unless a hidden navigation would block visible work.
        let limit = queued.first.flatMap { panels[$0]?.webState.pendingURL }.map(admissionLimit) ?? Self.navigationLimit
        let needed = max(0, min(queued.count, limit) - (limit - navigating.count))
        if needed > 0 {
            evict(Array(inactiveOrder.filter { navigating.contains($0) }.prefix(needed)))
        }
        let excess = max(inactiveOrder.count - Self.inactiveLimit, 0)
        evict(Array(inactiveOrder.prefix(excess)))
        while navigating.count < Self.navigationLimit, !queued.isEmpty {
            let id = queued[0]
            if let url = panels[id]?.webState.pendingURL, navigating.count >= admissionLimit(for: url) { break }
            panels[id]?.webState.startPendingRequest()
            if queued.first == id { queued.removeFirst() }
        }
    }

    private func evict(_ ids: [Int]) {
        for id in ids {
            guard let state = panels[id]?.webState, state.webView != nil else { continue }
            state.evictWebView()
            #if DEBUG
            webViewEvictions += 1
            #endif
        }
        let evicted = Set(ids)
        inactiveOrder.removeAll { evicted.contains($0) }
    }

    private func admissionLimit(for url: URL) -> Int {
        warmOrigin.map { WebAuthManager.sameOrigin($0, url) } == true ? Self.navigationLimit : 1
    }

    fileprivate func requestNavigation(_ id: Int, url: URL) -> Bool? {
        guard isVisible(id) else { return nil }
        let limit = admissionLimit(for: url)
        let cold = limit == 1
        if navigating.contains(id) { return cold }
        guard navigating.count < limit, queued.first == nil || queued.first == id else {
            if !queued.contains(id) { queued.append(id) }
            return nil
        }
        queued.removeAll { $0 == id }
        navigating.insert(id)
        #if DEBUG
        peakActiveNavigations = max(peakActiveNavigations, navigating.count)
        #endif
        return cold
    }

    fileprivate func finishColdStart(at url: URL) {
        warmOrigin = url
        scheduleReconciliation()
    }

    fileprivate func stopTrackingNavigation(_ id: Int) {
        queued.removeAll { $0 == id }
        if navigating.remove(id) != nil { scheduleReconciliation() }
    }
}

struct PanelLoadRequest: Equatable {
    static let nativeOnlyKey = "nativePanelsOnly"
    let connectionID: UUID?
    let dashboardUID: String
    let panel: [String: JSONValue]
    let from: String
    let theme: String
    var variables: [String: [String]] = [:]
    let native: Bool
    let annotations: Bool
    var refreshID: Int
    let localRefresh: Int
    var sessionRevision: Int
    var organizationID: Int? = nil
    var dashboardSlug: String? = nil
    var nativeOnly = false
    var dayZone: TimeZone? = nil
    var manualRefreshID = 0
}

@MainActor final class PanelPresentationModel: ObservableObject {
    @Published var result: NativePanelResult?
    @Published var configuration: NativePanelConfiguration?
    @Published var webURL: URL?
    @Published var error: String?
    @Published var fallbackReason: String?
    @Published var forceGrafana = false
    @Published var localRefresh = 0
    let webState = PanelWebState()
    private(set) var requestID = UUID()
    #if DEBUG
    private(set) var loadCount = 0
    #endif
    private var request: PanelLoadRequest?
    private var loadTask: Task<Void, Never>?
    private var disposed = false

    deinit { loadTask?.cancel() }

    fileprivate func discardBrowserSession() {
        guard request?.nativeOnly != true, result == nil else { return }
        loadTask?.cancel()
        loadTask = nil
        request = nil
        requestID = UUID()
        webURL = nil
        webState.invalidate()
    }

    fileprivate func dispose() {
        disposed = true
        loadTask?.cancel()
        loadTask = nil
        requestID = UUID()
        webState.dispose()
    }

    func load(_ request: PanelLoadRequest, client: GrafanaAPIClient?) {
        // Reappearance and simultaneous appearances share the same in-flight work.
        guard !disposed, self.request != request else { return }
        var refreshOnly = false
        // A completed native result belongs to the API session, which is independent of WebKit.
        if var previous = self.request {
            if result != nil && loadTask == nil {
                previous.sessionRevision = request.sessionRevision
                previous.organizationID = request.organizationID
            }
            if previous == request {
                self.request = request
                return
            }
            previous.refreshID = request.refreshID
            refreshOnly = previous == request
            // A timer must not keep cancelling the same slow query. The next
            // tick may try again once this generation has finished.
            // Grafana owns the live WebView. Keep it through timer and lifecycle refresh
            // so interactive state survives. Explicit refresh and session changes still reload.
            if refreshOnly, client != nil,
               loadTask != nil || (webURL != nil && webState.error == nil &&
                   (webState.loadedAt != nil || webState.isLoading)) {
                self.request = request
                return
            }
        }
        self.request = request
        loadTask?.cancel()
        loadTask = nil
        #if DEBUG
        loadCount += 1
        #endif
        requestID = UUID()
        // Avoid blanking a chart on every tick. Only keep a result for the
        // identical request, and replace it on completion, including failures.
        if !refreshOnly || client == nil || result == nil {
            result = nil
            configuration = nil
        }
        webURL = nil; error = nil; fallbackReason = nil
        webState.invalidate()
        guard let client else { error = "Connect to a server to view this panel."; return }
        let generation = requestID
        // This task belongs to the session, so scrolling away cannot cancel it.
        // Don't retain the model across the fetch: closing the screen cancels work.
        loadTask = Task { [weak self] in
            let response = await Self.fetch(request, client: client)
            guard !Task.isCancelled, let self, generation == self.requestID else { return }
            self.configuration = response.configuration
            self.result = response.result
            self.webURL = response.webURL
            self.error = response.error
            self.fallbackReason = response.fallbackReason
            self.loadTask = nil
        }
    }

    private struct Response {
        var result: NativePanelResult?
        var configuration: NativePanelConfiguration?
        var webURL: URL?
        var error: String?
        var fallbackReason: String?
    }

    private static func fetch(_ request: PanelLoadRequest, client: GrafanaAPIClient) async -> Response {
        let original = Panel(document: request.panel)
        let now = Date()
        let day = request.dayZone.flatMap { original.resolvingDay(in: $0, now: now) }
        let panel = day?.panel ?? original
        var response = Response()
        if request.native, let config = NativePanelConfiguration.supported(panel) {
            do {
                response.result = try await client.queryNativePanel(panel, from: request.from,
                    annotationDashboardUID: request.annotations ? request.dashboardUID : nil,
                    now: now, dayStart: day?.start)
                response.configuration = config
                return response
            } catch {
                guard !Task.isCancelled else { return response }
                response.fallbackReason = error.localizedDescription
                if request.nativeOnly { response.configuration = config }
            }
        } else {
            response.fallbackReason = "Grafana rendering preserves this panel's queries, transformations, annotations, and display settings."
        }
        if request.nativeOnly {
            response.error = response.configuration == nil
                ? "This panel needs Grafana. Choose Open in browser from the panel menu."
                : "Couldn’t load the native panel. Refresh or choose Open in browser."
            return response
        }
        let organization: Int?
        do {
            organization = try await client.panelOrganizationID(browser: request.organizationID)
        } catch GrafanaAPIError.organizationMismatch {
            response.error = GrafanaAPIError.organizationMismatch.localizedDescription
            return response
        } catch {
            response.error = "Unable to verify the dashboard’s Grafana organization. Check API access and refresh."
            return response
        }
        // A first visit verifies WebKit's organization. A verified session
        // increments its revision and reloads with the saved selections.
        let verified = organization == request.organizationID
        response.webURL = await client.panelEmbedURL(dashboardUID: request.dashboardUID, panelID: panel.id,
            from: request.from, theme: request.theme, variables: verified ? request.variables : [:],
            organizationID: organization, dashboardSlug: request.dashboardSlug)
        if response.webURL == nil { response.error = "This server's panel URL is invalid." }
        return response
    }
}

@MainActor final class PanelWebState: NSObject, ObservableObject, WKNavigationDelegate {

    @Published var isLoading = true
    @Published private(set) var needsSignIn = false
    @Published var error: String?
    @Published var loadedAt: Date?
    private weak var auth: WebAuthManager?
    private var connectionID: UUID?
    private(set) var webView: WKWebView?
    private var requestID: UUID?
    private var navigation: WKNavigation?
    private var pendingRequest: (url: URL, id: UUID)?
    private var currentURL: URL?
    private(set) var recoveryCount = 0
    private weak var cache: PanelSessionCache?
    private var panelID: Int?
    private weak var host: PanelWebContainer?
    private var disposed = false
    private var recoveryPending = false
    private var needsResize = false
    private var readinessTask: Task<Void, Never>?
    private var navigationDeadline: Task<Void, Never>?
    private let renderTimeout: TimeInterval

    init(renderTimeout: TimeInterval = 30) {
        self.renderTimeout = renderTimeout
        super.init()
    }

    deinit {
        readinessTask?.cancel()
        navigationDeadline?.cancel()
    }

    fileprivate func bind(to cache: PanelSessionCache, panelID: Int) {
        self.cache = cache
        self.panelID = panelID
    }

    fileprivate var hasMountedHost: Bool { host?.window != nil }
    fileprivate var pendingURL: URL? { pendingRequest?.url }

    private var mayStart: Bool {
        guard !disposed else { return false }
        guard let panelID else { return true }
        return cache?.isVisible(panelID) == true
    }

    fileprivate func attach(_ host: PanelWebContainer) {
        guard !disposed else { return }
        self.host = host
        if panelID == nil { installWebView(in: host) }
    }

    fileprivate func detach(_ host: PanelWebContainer) {
        guard self.host === host else { return }
        self.host = nil
        cache?.scheduleReconciliation()
    }

    private func installWebView(in host: PanelWebContainer) {
        let page = makeWebView(auth: host.auth)
        if page.superview !== host {
            host.addSubview(page)
            needsResize = loadedAt != nil
        }
        host.sizePage()
        if needsResize, page.window != nil, page.bounds.width > 1, page.bounds.height > 1 {
            needsResize = false
            // A retained Grafana page can repaint without a navigation.
            page.evaluateJavaScript("window.dispatchEvent(new Event('resize'))", completionHandler: nil)
        }
    }

    private func makeWebView(auth: WebAuthManager) -> WKWebView {
        if let webView, self.auth === auth, connectionID == auth.connectionID { return webView }
        if webView != nil {
            evictWebView()
            error = nil
            needsSignIn = false
        }
        self.auth = auth
        connectionID = auth.connectionID
        let webView = WKWebView(frame: .zero, configuration: auth.makeWebViewConfiguration())
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = true
        // The dashboard already handles safe areas.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.navigationDelegate = self
        self.webView = webView
        #if DEBUG
        cache?.recordWebViewCreation()
        #endif
        return webView
    }

    func load(_ url: URL, requestID: UUID) {
        guard !disposed, self.requestID != requestID else { return }
        pendingRequest = (url, requestID)
        viewportDidLayout()
    }

    fileprivate func load(_ url: URL, requestID: UUID, in host: PanelWebContainer) {
        guard self.host === host else { return }
        load(url, requestID: requestID)
    }

    fileprivate func viewportDidLayout() {
        // SwiftUI can invoke layout while updating its view tree.
        if let cache {
            cache.scheduleReconciliation()
        } else {
            Task { @MainActor [weak self] in self?.prepareViewport() }
        }
    }

    fileprivate func prepareViewport() {
        guard mayStart, let host, host.window != nil,
              host.bounds.width > 1, host.bounds.height > 1 else { return }
        if webView != nil { installWebView(in: host) }
        startPendingRequest()
    }

    fileprivate func startPendingRequest() {
        guard mayStart, let host, host.window != nil,
              host.bounds.width > 1, host.bounds.height > 1,
              let pending = pendingRequest else { return }
        let cold: Bool
        if let panelID, let cache {
            guard let admission = cache.requestNavigation(panelID, url: pending.url) else { return }
            cold = admission
        } else {
            cold = false
        }
        installWebView(in: host)
        guard let webView, webView.superview === host, webView.window != nil,
              host.bounds.size == webView.bounds.size else {
            finishNavigation()
            return
        }
        pendingRequest = nil
        if requestID != pending.id { recoveryCount = 0 }
        if recoveryPending { recoveryCount += 1 }
        recoveryPending = false
        requestID = pending.id
        currentURL = pending.url
        beginNavigation(in: webView, url: pending.url, cold: cold)
    }

    private var coldStartDeadline: Task<Void, Never>?

    private func beginNavigation(in webView: WKWebView, url: URL, cold: Bool = false) {
        readinessTask?.cancel()
        readinessTask = nil
        navigationDeadline?.cancel()
        reset()
        navigation = webView.load(URLRequest(url: url))
        guard let startedNavigation = navigation else {
            finishWithError("Couldn’t load the web panel. Try refreshing the panel.")
            return
        }
        // WebKit can stall before didFinish, including after scrolling away.
        setNavigationDeadline(30, navigation: startedNavigation)
        if cold, let cache {
            let timeout = cache.coldStartTimeout
            coldStartDeadline = Task { @MainActor [weak self, weak cache] in
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                guard let self, self.navigation === startedNavigation else { return }
                // Stop the slow cold page before admitting other work. It may retry once
                // behind the pages already waiting without exceeding the navigation limit.
                cache?.finishColdStart(at: url)
                self.retryAfterColdStart()
            }
        }
    }

    private func retryAfterColdStart() {
        guard recoveryCount < 1, let currentURL, let requestID else {
            finishWithError("Grafana didn’t draw this panel. Try refreshing the panel.")
            return
        }
        readinessTask?.cancel()
        readinessTask = nil
        finishNavigation()
        navigation = nil
        webView?.stopLoading()
        recoveryPending = true
        pendingRequest = (currentURL, requestID)
        viewportDidLayout()
    }

    private func setNavigationDeadline(_ seconds: TimeInterval, navigation: WKNavigation) {
        navigationDeadline?.cancel()
        navigationDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.navigation === navigation else { return }
            self.recoverBlankPage("Grafana didn’t draw this panel. Check the dashboard, organization and connection.")
        }
    }

    private func finishNavigation() {
        coldStartDeadline?.cancel()
        coldStartDeadline = nil
        navigationDeadline?.cancel()
        navigationDeadline = nil
        if let panelID { cache?.stopTrackingNavigation(panelID) }
    }

    fileprivate func evictWebView() {
        if error == nil, pendingRequest == nil, let currentURL, let requestID {
            pendingRequest = (currentURL, requestID)
        }
        destroyWebView()
        loadedAt = nil
        if error == nil { isLoading = true }
    }

    private func destroyWebView() {
        readinessTask?.cancel()
        readinessTask = nil
        finishNavigation()
        navigation = nil
        needsResize = false
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        auth = nil
        connectionID = nil
    }

    func invalidate() {
        destroyWebView()
        pendingRequest = nil
        currentURL = nil
        recoveryPending = false
        recoveryCount = 0
        requestID = nil
        reset()
    }

    fileprivate func dispose() {
        disposed = true
        host = nil
        invalidate()
    }

    private func reset() { isLoading = true; error = nil; loadedAt = nil; needsSignIn = false }

    private static let certificateError = "Couldn’t verify Grafana’s HTTPS certificate. Check the server name and certificate."
    private static let forbidden = "Access denied (HTTP 403). Check your Grafana user’s dashboard and data source permissions."

    private func finishWithError(_ message: String, signIn: Bool = false) {
        readinessTask?.cancel()
        readinessTask = nil
        finishNavigation()
        webView?.stopLoading()
        loadedAt = nil
        isLoading = false
        error = message
        needsSignIn = signIn
        if signIn, let auth, auth.connectionID == connectionID {
            auth.requireSignIn(for: connectionID)
        }
    }

    private func requestSignIn() {
        finishWithError("Sign in to Grafana to view this web panel.", signIn: true)
    }

    private func checkDestination(_ url: URL?, redirected: Bool = false) -> Bool {
        guard let currentURL, let url, WebAuthManager.sameOrigin(currentURL, url),
              auth?.baseURL.map({ ServerConnection.contains(url, in: $0) }) != false else {
            if redirected, let scheme = url?.scheme?.lowercased(), scheme == "https" || scheme == "http" {
                requestSignIn()
            } else {
                finishWithError("The panel redirected away from Grafana. Check your Grafana address.")
            }
            return false
        }
        let loginPath = auth?.baseURL?.appendingPathComponent("login").path ?? "/login"
        if url.path == loginPath || url.path.hasPrefix(loginPath + "/") {
            requestSignIn()
            return false
        }
        return true
    }

    func snapshot() async throws -> UIImage {
        guard let webView, !isLoading, error == nil else { throw GrafanaAPIError.invalidResponse }
        return try await webView.takeSnapshot(configuration: nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView, navigation === self.navigation else { return }
        reset()
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, let navigation, navigation === self.navigation, error == nil,
              checkDestination(webView.url) else { return }
        setNavigationDeadline(renderTimeout, navigation: navigation)
        checkForRenderedContent(webView, navigation: navigation)
    }

    private func checkForRenderedContent(_ webView: WKWebView, navigation: WKNavigation?) {
        readinessTask?.cancel()
        readinessTask = Task { @MainActor [weak self, weak webView] in
            while !Task.isCancelled {
                guard let webView else { return }
                let status = try? await webView.evaluateJavaScript(Self.visibleContentProbe) as? String
                guard !Task.isCancelled, self?.webView === webView, self?.navigation === navigation,
                      self?.error == nil, self?.checkDestination(webView.url) == true else { return }
                switch status {
                case "login": self?.requestSignIn(); return
                case "forbidden": self?.finishWithError(Self.forbidden); return
                case "query": self?.finishWithError("Grafana couldn’t load the panel data. Check the query and data source."); return
                case "startup":
                    self?.recoverBlankPage("Grafana couldn’t start the panel. Check server access and reload.")
                    return
                case "ready":
                    let soloPath = (self?.auth?.baseURL?.appendingPathComponent("d-solo").path ?? "/d-solo") + "/"
                    if let origin = self?.currentURL, origin.path.hasPrefix(soloPath) {
                        guard webView.url?.path.hasPrefix(soloPath) == true else {
                            self?.finishWithError("Grafana redirected away from this panel. Check the dashboard and organization.")
                            return
                        }
                        // Only the session manager may mark an existing login verified.
                        // A public panel can render without a signed-in user.
                        if let auth = self?.auth, let id = self?.connectionID,
                           auth.connectionID == id, auth.organizationID == nil {
                            _ = await auth.verifySession(in: webView, origin: origin)
                            guard !Task.isCancelled, self?.navigation === navigation, auth.connectionID == id else { return }
                        }
                        if let expected = URLComponents(url: origin, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "orgId" })?.value {
                            guard let actual = self?.auth?.organizationID else {
                                self?.requestSignIn()
                                return
                            }
                            guard String(actual) == expected else {
                                self?.finishWithError(GrafanaAPIError.organizationMismatch.localizedDescription)
                                return
                            }
                        }
                    }
                    self?.isLoading = false
                    self?.loadedAt = Date()
                    self?.readinessTask = nil
                    if let origin = self?.currentURL { self?.cache?.finishColdStart(at: origin) }
                    self?.finishNavigation()
                    return
                default: break
                }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
    }

    private func recoverBlankPage(_ message: String) {
        readinessTask?.cancel()
        readinessTask = nil
        guard recoveryCount < 1, let webView, let currentURL, let requestID else {
            finishWithError(message)
            return
        }
        // An in-flight retry keeps its existing slot. A previously ready
        // page needs admission again, and waits for its host to return.
        if coldStartDeadline != nil {
            cache?.finishColdStart(at: currentURL)
            retryAfterColdStart()
        } else if navigationDeadline != nil {
            recoveryCount += 1
            beginNavigation(in: webView, url: currentURL)
        } else {
            reset()
            recoveryPending = true
            pendingRequest = (currentURL, requestID)
            viewportDidLayout()
        }
    }

    // Report a fixed category only. No page text, URLs or cookies leave WebKit.
    private static let visibleContentProbe = #"""
    (() => {
        if (!document.body || innerWidth < 2 || innerHeight < 2) return 'waiting';
        const visible = el => {
            const r = el.getBoundingClientRect();
            if (r.width < 2 || r.height < 2 || r.bottom <= 0 || r.right <= 0 || r.top >= innerHeight || r.left >= innerWidth) return false;
            const style = getComputedStyle(el);
            return style.visibility === 'visible' && Number(style.opacity) > 0;
        };
        const showing = selector => Array.from(document.querySelectorAll(selector)).some(visible);
        if (/^\/login(?:\/|$)/i.test(location.pathname) ||
            showing('input[type=password], form[action*="/login"], input[autocomplete="username"]')) return 'login';
        const message = (document.body.innerText || '').trim().slice(0, 1000);
        if (/^(sign in to grafana|log in to grafana|session expired|401 unauthorized)\b/i.test(message)) return 'login';
        if (/^(403 forbidden|access denied|permission denied|you do not have permission)\b/i.test(message)) return 'forbidden';
        if (/^(if you.re seeing this grafana has failed|failed to load dashboard|dashboard not found|panel not found|application error|something went wrong)/i.test(message)) return 'startup';
        // Same-origin resource status is available on recent WebKit versions.
        const query = performance.getEntriesByType('resource').filter(entry => {
            const url = new URL(entry.name);
            return url.origin === location.origin && url.pathname.endsWith('/api/ds/query');
        }).pop();
        if (query?.responseStatus === 401) return 'login';
        if (query?.responseStatus === 403) return 'forbidden';
        if (query?.responseStatus >= 400 || showing('[data-testid*="Panel status error" i], .panel-alert-state--error') ||
            /^(query failed|data source error|error loading panel|an error occurred within the plugin)\b/i.test(message)) return 'query';
        if (showing('[aria-busy=true], [role=progressbar], .preloader, #splash-screen') ||
            /^loading(?:[ .…]|$)/i.test(message)) return 'waiting';
        if (showing('canvas, table tbody tr, [role=row] [role=gridcell], [data-testid*="data-testid Panel content"] svg, .panel-content svg')) return 'ready';
        // A Grafana shell, header or menu icon isn't a rendered panel. Text
        // panels, logs and explicit no-data messages are legitimate content.
        const panel = document.querySelector('.panel-content, [data-testid*="Panel content" i], [data-testid*="panel-body" i]');
        if (panel && visible(panel) && (panel.innerText.trim() ||
            Array.from(panel.querySelectorAll('img')).some(img =>
                img.complete && img.naturalWidth > 0 && visible(img)))) return 'ready';
        if (/\bno data(?: points)?\b/i.test(message)) return 'ready';
        if (window.grafanaBootData || document.querySelector('#reactRoot')) {
            if (showing('[role=alert], .alert-error')) return 'query';
            return 'waiting';
        }
        return message || showing('svg, img') ? 'ready' : 'waiting';
    })()
    """#

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(navigation, error: error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(navigation, error: error) }
    private func fail(_ navigation: WKNavigation?, error: Error) {
        guard let navigation, navigation === self.navigation, self.error == nil else { return }
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain {
            switch failure.code {
            case NSURLErrorCancelled: return
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid:
                return finishWithError(Self.certificateError)
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return finishWithError("Couldn’t resolve the Grafana hostname. Check DNS and network access.")
            default: break
            }
        }
        finishWithError("Couldn’t load the web panel. Check your connection and local network access.")
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard webView === self.webView, let frame = navigationAction.targetFrame else {
            decisionHandler(.cancel)
            return
        }
        // The separate sign-in sheet handles external identity providers.
        if frame.isMainFrame && !checkDestination(navigationAction.request.url, redirected: navigationAction.navigationType == .other) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard webView === self.webView else { decisionHandler(.cancel); return }
        guard navigationResponse.isForMainFrame else { decisionHandler(.allow); return }
        guard checkDestination(navigationResponse.response.url, redirected: true) else { decisionHandler(.cancel); return }
        switch (navigationResponse.response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 401: requestSignIn()
        case 403: finishWithError(Self.forbidden)
        case 404: finishWithError("Grafana couldn’t find this dashboard or panel (HTTP 404).")
        case let status where status >= 400: finishWithError("Grafana returned HTTP \(status). Try refreshing the panel.")
        default: decisionHandler(.allow); return
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard webView === self.webView, let auth, auth.connectionID == connectionID else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let (disposition, credential) = auth.trustPolicy?.respond(to: challenge) ?? (.performDefaultHandling, nil)
        completionHandler(disposition, credential)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView, error == nil else { return }
        recoverBlankPage("The panel stopped responding. Try again or expand it.")
    }
}

/// A separate UIKit host prevents SwiftUI from resizing or detaching the cached
/// WKWebView through an obsolete representable when cards move between rows.
@MainActor final class PanelWebContainer: UIView {
    private let state: PanelWebState
    fileprivate let auth: WebAuthManager

    init(state: PanelWebState, auth: WebAuthManager) {
        self.state = state
        self.auth = auth
        super.init(frame: .zero)
        clipsToBounds = true
        state.attach(self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        sizePage()
        state.viewportDidLayout()
    }

    fileprivate func sizePage() {
        if let page = state.webView, page.superview === self, bounds.width > 1, bounds.height > 1 {
            page.frame = bounds
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        state.viewportDidLayout()
    }

    func detach() {
        // A replacement host might already own this page.
        if let page = state.webView, page.superview === self { page.removeFromSuperview() }
        state.detach(self)
    }
}

struct GrafanaPanelWebView: UIViewRepresentable {
    let url: URL
    let requestID: UUID
    let webAuthManager: WebAuthManager
    @ObservedObject var state: PanelWebState

    func makeUIView(context: Context) -> PanelWebContainer { PanelWebContainer(state: state, auth: webAuthManager) }
    func updateUIView(_ container: PanelWebContainer, context: Context) {
        state.load(url, requestID: requestID, in: container)
        container.setNeedsLayout()
    }
    func makeCoordinator() -> PanelWebState { state }
    static func dismantleUIView(_ container: PanelWebContainer, coordinator: PanelWebState) {
        // Retain the page and navigation in the session while detaching its host.
        container.detach()
    }
}
