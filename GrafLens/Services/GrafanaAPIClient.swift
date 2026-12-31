import CryptoKit
import Foundation

enum GrafanaAPIError: LocalizedError {
    case organizationMismatch
    case requiresHTTPS
    case keychainUnavailable
    case invalidURL
    case invalidResponse
    case unauthorized
    case forbidden
    case webSignInRequired
    case webPageReturned
    case notFound
    case serverError(Int)
    case networkError(Error)
    case untrustedCertificate(ServerCertificate)
    case decodingError(Error)

    var errorDescription: String? {
        switch self {
        case .organizationMismatch: return "The browser and service account use different Grafana organizations. Sign in to the dashboard’s organization."
        case .requiresHTTPS: return "This server redirects to HTTPS. Enter its HTTPS address directly."
        case .keychainUnavailable: return "Unable to store this connection in Keychain. Unlock the device and retry."
        case .invalidURL: return "Enter a valid HTTP or HTTPS server URL."
        case .invalidResponse: return "Invalid response from server"
        case .unauthorized: return "Authentication was rejected (HTTP 401). Grafana or a sign-in proxy may have rejected this request. Check your Grafana service account token and whether your proxy allows Grafana API access. This response alone does not prove the token is invalid."
        case .forbidden: return "Access was denied (HTTP 403). Check the service account’s Grafana permissions and any access rules in your sign-in proxy."
        case .webSignInRequired: return "The API request reached a browser sign-in page. A proxy such as Authentik may require a separate session. Browser sign-in in GrafLens does not currently authenticate its API requests. Ask your administrator how Grafana API clients should authenticate."
        case .webPageReturned: return "The server returned a web page instead of Grafana API data. Check that the server URL points to Grafana. A sign-in proxy may be intercepting API requests; browser sign-in in GrafLens does not currently authenticate its API requests."
        case .notFound: return "Resource not found"
        case .serverError(let code): return "Server error (\(code))"
        case .networkError(let error): return "Network error: \(error.localizedDescription)"
        case .untrustedCertificate(let certificate): return "\(certificate.host) presented a certificate this device doesn’t trust. To review it, choose this server again from the connection screen."
        case .decodingError(let error): return "Failed to parse response: \(error.localizedDescription)"
        }
    }
}

actor GrafanaAPIClient {
    private let connection: ServerConnection
    nonisolated let connectionID: UUID
    private let session: URLSession
    private let trustPolicy: ServerTrustPolicy

    init(connection: ServerConnection, timeout: TimeInterval = 30) {
        self.connection = connection
        self.connectionID = connection.id
        let policy = ServerTrustPolicy(connection: connection)
        trustPolicy = policy
        self.session = Self.makeSession(timeout: timeout, policy: policy)
    }

    deinit { session.invalidateAndCancel() }

    nonisolated static func makeSession(timeout: TimeInterval, policy: ServerTrustPolicy) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = 2 * timeout
        return URLSession(configuration: config, delegate: policy, delegateQueue: nil)
    }

    private func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let origin = connection.baseURL, let url = request.url, ServerConnection.contains(url, in: origin)
        else { throw GrafanaAPIError.invalidURL }
        var request = request
        request.setValue(authHeaderValue, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let finalURL = response.url, ServerConnection.contains(finalURL, in: origin)
        else { throw GrafanaAPIError.invalidResponse }
        return (data, response)
    }

    // MARK: - Connecting

    /// Finds where Grafana answers its health check, starting from the URL exactly
    /// as entered. Returns the connection with that base path recorded.
    static func locate(_ connection: ServerConnection) async throws -> (connection: ServerConnection, health: GrafanaHealth) {
        var failure: GrafanaAPIError?
        for path in connection.basePathCandidates {
            var candidate = connection
            candidate.basePath = path
            do {
                let health = try await GrafanaAPIClient(connection: candidate).checkHealth()
                guard health.database != nil || health.version != nil else { throw GrafanaAPIError.invalidResponse }
                return (candidate, health)
            } catch let error as GrafanaAPIError {
                switch error {
                // The host itself is the problem, so other paths can't help.
                case .networkError, .untrustedCertificate, .invalidURL, .requiresHTTPS: throw error
                // "Not found" is expected while probing; anything else explains more.
                case .notFound: break
                default: failure = failure ?? error
                }
            }
        }
        throw failure ?? (connection.basePathCandidates.isEmpty ? .invalidURL : .notFound)
    }

    // MARK: - Health

    func checkHealth() async throws -> GrafanaHealth {
        return try await request(path: "/api/health")
    }

    // MARK: - Dashboards

    func searchDashboards(query: String? = nil, tag: String? = nil, folderUid: String? = nil) async throws -> [DashboardSearchResult] {
        var params: [(String, String)] = [("type", "dash-db"), ("limit", "1000")]
        if let query = query, !query.isEmpty {
            params.append(("query", query))
        }
        if let tag = tag, !tag.isEmpty {
            params.append(("tag", tag))
        }
        if let folderUid = folderUid {
            params.append(("folderUids", folderUid))
        }
        return try await request(path: "/api/search", queryItems: params)
    }

    func getDashboard(uid: String) async throws -> DashboardResponse {
        return try await request(path: "/api/dashboards/uid/\(uid)")
    }

    // MARK: - Folders

    func getFolders() async throws -> [GrafanaFolder] {
        return try await request(path: "/api/folders", queryItems: [("limit", "1000")])
    }

    // MARK: - Data Sources

    func getDataSources() async throws -> [DataSource] {
        return try await request(path: "/api/datasources")
    }

    // MARK: - Orgs

    func getCurrentOrg() async throws -> GrafanaOrg {
        return try await request(path: "/api/org")
    }

    // MARK: - Star / Unstar

    func starDashboard(id: Int) async throws -> MessageResponse {
        return try await postRequest(path: "/api/user/stars/dashboard/\(id)", body: Optional<String>.none)
    }

    func unstarDashboard(id: Int) async throws -> MessageResponse {
        return try await deleteRequest(path: "/api/user/stars/dashboard/\(id)")
    }

    // MARK: - Tags

    func getDashboardTags() async throws -> [DashboardTagCount] {
        return try await request(path: "/api/dashboards/tags")
    }

    // MARK: - Annotations

    func getAnnotations(dashboardUID: String? = nil, from: Int64? = nil, to: Int64? = nil, limit: Int = 100) async throws -> [GrafanaAnnotation] {
        var params: [(String, String)] = [("limit", "\(limit)")]
        if let uid = dashboardUID { params.append(("dashboardUID", uid)) }
        if let from = from { params.append(("from", "\(from)")) }
        if let to = to { params.append(("to", "\(to)")) }
        return try await request(path: "/api/annotations", queryItems: params)
    }

    func createAnnotation(_ annotation: AnnotationCreateRequest) async throws -> AnnotationResponse {
        return try await postRequest(path: "/api/annotations", body: annotation)
    }

    func deleteAnnotation(id: Int) async throws -> MessageResponse {
        return try await deleteRequest(path: "/api/annotations/\(id)")
    }

    // MARK: - Alert Rules

    func getAlertRules() async throws -> AlertRuleGroupResponse {
        return try await request(path: "/api/prometheus/grafana/api/v1/rules")
    }

    // MARK: - Firing Alerts

    func getFiringAlerts() async throws -> [GrafanaAlertInstance] {
        struct AlertsWrapper: Codable {
            let data: AlertsWrapperData?
            let status: String?
        }
        struct AlertsWrapperData: Codable {
            let alerts: [GrafanaAlertInstance]?
        }
        let response: AlertsWrapper = try await request(path: "/api/prometheus/grafana/api/v1/alerts")
        return response.data?.alerts ?? []
    }

    // MARK: - Silences

    func getSilences() async throws -> [AlertSilence] {
        return try await request(path: "/api/alertmanager/grafana/api/v2/silences")
    }

    func createSilence(_ silence: SilenceCreateRequest) async throws -> SilenceResponse {
        return try await postRequest(path: "/api/alertmanager/grafana/api/v2/silences", body: silence)
    }

    func deleteSilence(id: String) async throws -> MessageResponse {
        return try await deleteRequest(path: "/api/alertmanager/grafana/api/v2/silence/\(id)")
    }

    // MARK: - Dashboard Save

    func saveDashboard(_ request: DashboardSaveRequest) async throws -> DashboardSaveResponse {
        return try await postRequest(path: "/api/dashboards/db", body: request)
    }

    // MARK: - Snapshots

    func getSnapshots() async throws -> [SnapshotListItem] {
        return try await request(path: "/api/dashboard/snapshots")
    }

    func createSnapshot(_ snapshot: SnapshotCreateRequest) async throws -> SnapshotResponse {
        return try await postRequest(path: "/api/snapshots", body: snapshot)
    }

    func deleteSnapshot(key: String) async throws -> MessageResponse {
        return try await deleteRequest(path: "/api/snapshots/\(key)")
    }

    // MARK: - Folders CRUD

    func createFolder(_ folder: FolderCreateRequest) async throws -> GrafanaFolder {
        return try await postRequest(path: "/api/folders", body: folder)
    }

    func deleteFolder(uid: String) async throws -> MessageResponse {
        return try await deleteRequest(path: "/api/folders/\(uid)")
    }

    // MARK: - Playlists

    func getPlaylists() async throws -> [GrafanaPlaylist] {
        return try await request(path: "/api/playlists")
    }

    func createPlaylist(_ playlist: PlaylistCreateRequest) async throws -> GrafanaPlaylist {
        return try await postRequest(path: "/api/playlists", body: playlist)
    }

    func deletePlaylist(uid: String) async throws -> MessageResponse {
        return try await deleteRequest(path: "/api/playlists/\(uid)")
    }

    // MARK: - Native panel data

    func queryNativePanel(_ panel: Panel, from: String, to: String = "now", annotationDashboardUID: String? = nil,
                          now: Date = Date(), dayStart: Date? = nil) async throws -> NativePanelResult {
        let panel = panel.withoutHiddenTargets
        guard let configuration = NativePanelConfiguration.supported(panel) else { throw NativePanelError.unsupported }
        let targets = (panel.document["targets"]?.array ?? []).compactMap(\.object).filter { $0["hide"]?.bool != true }
        var queries: [JSONValue] = []
        guard let duration = Self.relativeSeconds(from), to == "now" else { throw NativePanelError.unsupported }
        let start = dayStart ?? now.addingTimeInterval(-duration)
        let seconds = now.timeIntervalSince(start)
        guard seconds > 0, seconds <= 366 * 86400 else { throw NativePanelError.unsupported }
        if let source = NativeEvents.Source(panel) {
            let events: NativeEvents
            let missing = panel.fieldDefaults["noValue"]?.string ?? "No data"
            switch source {
            case .logs(let ref, let limit):
                guard var query = targets.first else { throw NativePanelError.unsupported }
                query["datasource"] = query["datasource"] ?? panel.document["datasource"]
                query["maxDataPoints"] = .integer(600)
                query["intervalMs"] = .integer(Int64(max(1000, seconds * 1000 / 600)))
                let data = try await dataFrames([.object(query)], from: start, to: now)
                events = try NativeEvents.logs(data, ref: ref, limit: limit, missing: missing)
            case .measurement(let channel, let field, let limit):
                let frame = try await liveSnapshot(channel)
                events = try NativeEvents.measurement(frame, field: field, limit: limit, missing: missing)
            }
            return NativePanelResult(series: [], from: start, to: now, loadedAt: Date(), content: .events(events))
        }
        if panel.type == "text" {
            guard let origin = connection.baseURL else { throw GrafanaAPIError.invalidURL }
            let markdown = try NativeMarkdown.parse(panel, origin: origin, from: start, to: now)
            return NativePanelResult(series: [], from: start, to: now, loadedAt: Date(), content: .markdown(markdown))
        }
        guard !targets.isEmpty else { throw NativePanelError.unsupported }
        let labelTable = panel.type == "table" && panel.document["transformations"]?.array?.first?["id"] == .string("labelsToFields")
        let tabular = (panel.type == "table" && !labelTable) || panel.type == "barchart"
        for target in targets {
            let instant = target["instant"]?.bool == true
            guard target["range"] == nil || target["range"]?.bool != nil,
                  target["instant"] == nil || target["instant"]?.bool != nil,
                  Self.supportsQueryMode(kind: panel.type, instant: instant, range: target["range"]?.bool),
                  let expression = target["expr"]?.string, !expression.isEmpty,
                  NativePanelConfiguration.isLiteralExpression(expression),
                  target["exemplar"]?.bool != true,
                  (target["format"]?.string ?? "time_series") == (tabular ? "table" : "time_series") else { throw NativePanelError.unsupported }
            let ds = target["datasource"] ?? panel.document["datasource"]
            guard let uid = ds?["uid"]?.string, !uid.contains("$"),
                  ds?["type"]?.string == "prometheus" else { throw NativePanelError.unsupported }
            var query = target
            query["datasource"] = ds
            query["range"] = .bool(!instant)
            query["instant"] = .bool(instant)
            query["maxDataPoints"] = .integer(Int64(panel.maxDataPoints))
            let step = Panel.intervalSeconds(Int(seconds), panel: panel.document["interval"], target: target["interval"], points: panel.maxDataPoints)
            query["intervalMs"] = .integer(Int64(step.map { Double($0 * 1000) } ?? max(seconds * 1000 / 600, 1000)))
            queries.append(.object(query))
        }
        let response = try await dataFrames(queries, from: start, to: now)
        // Field-level settings supplied by a datasource cannot silently override the native configuration.
        for (ref, result) in response["results"]?.object ?? [:] {
            var defaults = panel.fieldDefaults
            if let field = configuration.statFields.first(where: { $0.ref == ref }) {
                defaults["unit"] = .string(field.unit)
            }
            for frame in result["frames"]?.array ?? [] {
                for field in frame["schema"]?["fields"]?.array ?? [] where field["type"]?.string == "number" {
                    let config = field["config"]?.object ?? [:]
                    for key in ["unit", "decimals", "min", "max", "mappings", "thresholds", "color", "custom"] {
                        if let setting = config[key], setting != .null, setting != defaults[key] { throw NativePanelError.unsupported }
                    }
                }
            }
        }
        if let group = configuration.statGroup {
            let readings = try group.decode(response, targets: targets, configuration: configuration)
            return NativePanelResult(series: [], from: start, to: now, loadedAt: Date(), multiStats: readings)
        }
        if panel.type == "table" {
            let table = try NativeTable.decode(response, targets: targets, panel: panel)
            return NativePanelResult(series: [], from: start, to: now, loadedAt: Date(), content: .table(table))
        }
        if panel.type == "barchart" {
            let matrix = try NativeMatrix.decode(response, targets: targets, panel: panel)
            return NativePanelResult(series: [], from: start, to: now, loadedAt: Date(), content: .matrix(matrix))
        }
        var result: NativePanelResult
        if panel.type == "state-timeline" {
            let timeline = try NativeTimeline.decode(response, targets: targets, panel: panel, from: start, to: now, origin: connection.baseURL)
            result = NativePanelResult(series: [], from: start, to: now, loadedAt: Date(), content: .timeline(timeline))
        } else {
            // Paginate broad selections. Reject the entire response above the memory limit.
            let seriesLimit = panel.type == "timeseries" ? 1024 : (panel.type == "bargauge" ? 32 : 1)
            var series = try NativeFrameDecoder.decode(response, targets: targets, limit: seriesLimit)
            if panel.type == "timeseries" {
                if let rename = NativeRenameByRegex.parse(panel.document["transformations"])?.first {
                    series = try series.map { line in
                        var renamed = line
                        renamed.name = try rename.apply(to: line.name)
                        return renamed
                    }
                    guard Set(series.map(\.name)).count == series.count else { throw NativePanelError.unsupported }
                }
            }
            series = try configuration.applyingSeriesOverrides(to: series)
            result = NativePanelResult(series: series, from: start, to: now, loadedAt: Date())
        }
        if panel.type == "timeseries" || panel.type == "state-timeline", let uid = annotationDashboardUID {
            let annotations = try await getAnnotations(dashboardUID: uid, from: Int64(start.timeIntervalSince1970 * 1000), to: Int64(now.timeIntervalSince1970 * 1000), limit: 1000)
            // Avoid claiming complete annotation support when the server truncated the result.
            guard annotations.count < 1000 else { throw NativePanelError.unsupported }
            result.annotations = annotations.filter { $0.panelId == nil || $0.panelId == 0 || $0.panelId == panel.id }
            // The timeline inspector doesn't draw event markers. Preserve them in Grafana.
            if panel.type == "state-timeline", !result.annotations.isEmpty { throw NativePanelError.unsupported }
        }
        return result
    }

    private func dataFrames(_ queries: [JSONValue], from: Date, to: Date) async throws -> JSONValue {
        let body: [String: JSONValue] = ["queries": .array(queries),
            "from": .string(String(Int64(from.timeIntervalSince1970 * 1000))),
            "to": .string(String(Int64(to.timeIntervalSince1970 * 1000)))]
        let response: JSONValue = try await postRequest(path: "/api/ds/query", body: body)
        try NativeFrameDecoder.checkSpecialValues(response)
        return response
    }

    /// Fetch the initial Grafana Live measurement on each refresh. Keep no streaming
    /// connection for an offscreen card. Never send the token to a dashboard-provided URL.
    private func liveSnapshot(_ channel: String) async throws -> JSONValue {
        guard let base = connection.baseURL, base.scheme == "https",
              var endpoint = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw GrafanaAPIError.invalidURL
        }
        let org = try await getCurrentOrg()
        endpoint.scheme = "wss"
        endpoint.percentEncodedPath += "/api/live/ws"
        guard let url = endpoint.url, org.id > 0 else { throw GrafanaAPIError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(authHeaderValue, forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 4 * 1024 * 1024
        socket.resume()
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel(); socket.cancel(with: .normalClosure, reason: nil) }
        return try await withTaskCancellationHandler {
            try await socket.send(.string(#"{"id":1,"connect":{"name":"GrafLens"}}"#))
            for _ in 0..<8 {
                guard case .string(let message) = try await socket.receive() else { break }
                for line in message.split(separator: "\n") {
                    let reply = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
                    guard reply["error"] == nil else { throw GrafanaAPIError.invalidResponse }
                    if reply["id"]?.int == 1, reply["connect"]?.object != nil {
                        let subscription: JSONValue = .object(["id": .integer(2), "subscribe":
                            .object(["channel": .string("\(org.id)/\(channel)")])])
                        let data = try JSONEncoder().encode(subscription)
                        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
                    } else if reply["id"]?.int == 2, let frame = reply["subscribe"]?["data"] {
                        return frame
                    } else if reply == .object([:]) {
                        try await socket.send(.string("{}"))
                    }
                }
            }
            throw NativePanelError.invalidFrames
        } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
    }

    static func supportsQueryMode(kind: String?, instant: Bool, range: Bool?) -> Bool {
        if kind == "table" { return instant && range != true }
        if kind == "barchart" { return instant && range == false }
        if instant && (kind == "stat" || kind == "state-timeline") { return range != true }
        if instant { return (kind == "gauge" || kind == "bargauge") && range == false }
        return range != false
    }

    static func relativeSeconds(_ from: String) -> TimeInterval? {
        guard from.hasPrefix("now-"), let unit = from.last,
              let n = Double(from.dropFirst(4).dropLast()), n.isFinite, n > 0,
              let multiplier: Double = ["m": 60, "h": 3600, "d": 86400][String(unit)] else { return nil }
        let seconds = n * multiplier
        return seconds.isFinite && seconds <= 366 * 86400 ? seconds : nil
    }

    // MARK: - Synthetic Monitoring

    /// Lists Synthetic Monitoring checks via the SM datasource's proxy route.
    /// Throws `.notFound` when the SM app isn't installed (or its backend isn't
    /// ready), which the UI renders as a clean "not available" state.
    func getSyntheticChecks() async throws -> [SyntheticCheck] {
        guard let uid = try await findSyntheticDatasourceUID() else {
            throw GrafanaAPIError.notFound
        }
        do {
            return try await request(
                path: "/api/datasources/proxy/uid/\(uid)/sm/check/list",
                queryItems: [("includeAlerts", "false")]
            )
        } catch GrafanaAPIError.serverError {
            // Datasource exists but the SM backend isn't reachable/initialized.
            // Treat as unavailable rather than surfacing a raw 5xx.
            throw GrafanaAPIError.notFound
        }
    }

    /// Finds the Synthetic Monitoring datasource UID. Prefers
    /// `/api/frontend/settings` (readable by any authenticated user, including
    /// Viewer tokens) and only falls back to the admin-only `/api/datasources`
    /// if that endpoint is unavailable. Returns nil when no SM datasource
    /// exists — without hitting the admin endpoint in that common case.
    private func findSyntheticDatasourceUID() async throws -> String? {
        do {
            let settings: FrontendSettings = try await request(path: "/api/frontend/settings")
            return settings.datasources?.values
                .first(where: { $0.type == "synthetic-monitoring-datasource" })?.uid
        } catch {
            let dataSources = try await getDataSources()
            return dataSources.first(where: { $0.type == "synthetic-monitoring-datasource" })?.uid
        }
    }

    /// The datasource most likely to hold Synthetic Monitoring metrics: a
    /// Prometheus datasource. Uses `/api/frontend/settings` (non-admin) so the
    /// stats overlay works on Viewer tokens too; falls back to the admin
    /// `/api/datasources`. Best-effort — returns nil on any failure.
    func prometheusDatasource() async -> (uid: String, type: String)? {
        if let settings: FrontendSettings = try? await request(path: "/api/frontend/settings"),
           let map = settings.datasources {
            let candidates = map.values.filter { $0.type == "prometheus" }
            if let ds = candidates.first, let uid = ds.uid {
                return (uid, "prometheus")
            }
        }
        guard let dataSources = try? await getDataSources() else { return nil }
        let prom = dataSources.first(where: { $0.type == "prometheus" && $0.isDefault == true })
            ?? dataSources.first(where: { $0.type == "prometheus" })
        guard let ds = prom, let uid = ds.uid else { return nil }
        return (uid, ds.type)
    }

    /// Runs an instant PromQL query and returns labeled samples. Best-effort:
    /// returns `[]` on any error so callers can degrade gracefully.
    func querySyntheticMetric(expr: String, datasourceUID: String, datasourceType: String) async -> [SyntheticMetricSample] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let queries: [[String: Any]] = [[
            "refId": "A",
            "datasource": ["uid": datasourceUID, "type": datasourceType],
            "expr": expr,
            "instant": true,
            "maxDataPoints": 1
        ]]
        let body: [String: Any] = [
            "queries": queries,
            "from": "\(now - 3600000)",
            "to": "\(now)"
        ]

        guard let baseURL = connection.baseURL else { return [] }
        let url = baseURL.appendingPathComponent("/api/ds/query")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, response) = try? await self.data(for: urlRequest),
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [String: Any],
              let refDict = results["A"] as? [String: Any],
              let frames = refDict["frames"] as? [[String: Any]] else {
            return []
        }

        var samples: [SyntheticMetricSample] = []
        for frame in frames {
            guard let schema = frame["schema"] as? [String: Any],
                  let fields = schema["fields"] as? [[String: Any]],
                  let frameData = frame["data"] as? [String: Any],
                  let columns = frameData["values"] as? [[Any]] else { continue }
            let labels = Self.extractSeriesLabels(fields)
            if let valueColumn = columns.last, let last = valueColumn.last,
               let value = Self.numericValue(last) {
                samples.append(SyntheticMetricSample(labels: labels, value: value))
            }
        }
        return samples
    }

    private static func extractSeriesLabels(_ fields: [[String: Any]]) -> [String: String] {
        for field in fields.reversed() {
            if let labels = field["labels"] as? [String: String], !labels.isEmpty {
                return labels
            }
        }
        return [:]
    }

    private static func numericValue(_ value: Any) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let s = value as? String { return Double(s) }
        return nil
    }

    // MARK: - Panel Data Query

    /// Queries a panel's datasource and returns the latest value(s) for stat/gauge widgets.
    func queryPanelValue(panel: Panel, from: String = "now-6h", to: String = "now") async throws -> String? {
        guard let targets = panel.targets, !targets.isEmpty else { return nil }

        // Resolve datasource UID: target-level → panel-level → fetch default.
        let dsUID: String
        let dsType: String
        if let uid = Self.resolveUID(targets.first?.datasource, fallback: panel.datasource) {
            dsUID = uid
            dsType = Self.resolveType(targets.first?.datasource, fallback: panel.datasource) ?? ""
        } else {
            // Look up datasources from the API and use the default one.
            guard let dataSources = try? await getDataSources(),
                  let defaultDS = dataSources.first(where: { $0.isDefault == true }) ?? dataSources.first,
                  let uid = defaultDS.uid else { return nil }
            dsUID = uid
            dsType = defaultDS.type
        }

        // Build a query for each target.
        var queries: [[String: Any]] = []
        for (i, target) in targets.enumerated() {
            var q: [String: Any] = [
                "refId": target.refId ?? String(UnicodeScalar(65 + min(i, 25))!),
                "datasource": ["uid": dsUID, "type": dsType]
            ]
            if let expr = target.expr {
                q["expr"] = expr
                q["instant"] = true
                q["intervalMs"] = 60000
                q["maxDataPoints"] = 1
            }
            if let rawSql = target.rawSql {
                q["rawSql"] = rawSql
                q["format"] = "table"
            }
            queries.append(q)
        }

        let body: [String: Any] = [
            "queries": queries,
            "from": from,
            "to": to
        ]

        guard let baseURL = connection.baseURL else { throw GrafanaAPIError.invalidURL }
        let url = baseURL.appendingPathComponent("/api/ds/query")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.data(for: urlRequest)
        } catch {
            if let certificate = trustPolicy.rejectedCertificate(for: error) {
                throw GrafanaAPIError.untrustedCertificate(certificate)
            }
            throw GrafanaAPIError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            return nil
        }

        // Response: { "results": { "A": { "frames": [{ "data": { "values": [[ts...],[val...]] } }] }, "B": ... } }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [String: Any] else { return nil }

        // Collect the last value from each refId, in order.
        var values: [(String, String)] = []
        let sortedKeys = results.keys.sorted()
        for key in sortedKeys {
            guard let refDict = results[key] as? [String: Any],
                  let frames = refDict["frames"] as? [[String: Any]] else { continue }
            for frame in frames {
                // Try to get the display name from the schema.
                let label = Self.extractFrameLabel(frame)
                guard let frameData = frame["data"] as? [String: Any],
                      let columns = frameData["values"] as? [[Any]] else { continue }
                // Last column = metric values; last element = most recent value.
                if let valueColumn = columns.last, let lastValue = valueColumn.last {
                    values.append((label ?? key, Self.formatPanelValue(lastValue)))
                }
            }
        }

        if values.isEmpty { return nil }
        if values.count == 1 { return values[0].1 }
        // Multi-value: return a compact summary.
        return values.map { "\($0.1)" }.joined(separator: " · ")
    }

    private static func resolveUID(_ target: FlexibleDatasource?, fallback: FlexibleDatasource?) -> String? {
        target?.uid ?? fallback?.uid
    }

    private static func resolveType(_ target: FlexibleDatasource?, fallback: FlexibleDatasource?) -> String? {
        target?.type ?? fallback?.type
    }

    private static func extractFrameLabel(_ frame: [String: Any]) -> String? {
        guard let schema = frame["schema"] as? [String: Any],
              let fields = schema["fields"] as? [[String: Any]] else { return nil }
        // The last field with a displayName or name that isn't "Time"/"time".
        for field in fields.reversed() {
            if let display = field["config"] as? [String: Any],
               let displayName = display["displayName"] as? String, !displayName.isEmpty {
                return displayName
            }
            if let name = field["name"] as? String,
               name.lowercased() != "time" && name.lowercased() != "value" {
                return name
            }
        }
        return nil
    }

    private static func formatPanelValue(_ value: Any) -> String {
        if value is NSNull { return "—" }
        if let n = value as? Double { return MetricFormat.string(n, unit: "short") }
        return "\(value)"
    }

    // MARK: - Widget Query (pre-built)

    /// Executes pre-built queries against /api/ds/query and returns a formatted value string.
    func executeWidgetQuery(queries: [[String: Any]], from: Int64, to: Int64) async -> String? {
        let body: [String: Any] = [
            "queries": queries,
            "from": "\(from)",
            "to": "\(to)"
        ]

        guard let baseURL = connection.baseURL else { return nil }
        let url = baseURL.appendingPathComponent("/api/ds/query")
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, response) = try? await self.data(for: urlRequest),
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [String: Any] else {
            return nil
        }

        var values: [String] = []
        for key in results.keys.sorted() {
            guard let refDict = results[key] as? [String: Any],
                  let frames = refDict["frames"] as? [[String: Any]] else { continue }
            for frame in frames {
                guard let frameData = frame["data"] as? [String: Any],
                      let columns = frameData["values"] as? [[Any]] else { continue }
                if let valueColumn = columns.last, let lastValue = valueColumn.last {
                    values.append(Self.formatPanelValue(lastValue))
                }
            }
        }

        if values.isEmpty { return nil }
        if values.count == 1 { return values[0] }
        return values.joined(separator: " · ")
    }

    // MARK: - Panel Embed URL

    /// The organization this connection's credentials act in, or nil if Grafana
    /// won't say. Tokens belong to one organization, so it is looked up once.
    private func organizationID() async -> Int? {
        guard connection.useServiceAccount else { return nil }
        return await OrganizationCache.shared.id(for: connection) { [self] in
            do {
                return try await getCurrentOrg().id
            } catch GrafanaAPIError.forbidden {
                // Tokens without `orgs:read` can still describe themselves.
                let user: SignedInUser = try await request(path: "/api/user")
                return user.orgId
            }
        }
    }

    /// The organization embedded panels should open in. The token's own comes
    /// first: Grafana switches a signed-in member to the `orgId` it is given, and
    /// the page is checked against it once drawn. When Grafana won't say, use
    /// whatever the browser session is in.
    func panelOrganizationID(browser: Int?) async -> Int? {
        guard connection.useServiceAccount else { return browser }
        return await organizationID() ?? browser
    }

    func panelEmbedURL(dashboardUID: String, panelID: Int, from: String = "now-6h", to: String = "now",
                       theme: String = "dark", variables: [String: [String]] = [:],
                       organizationID: Int? = nil, dashboardSlug: String? = nil) async -> URL? {
        var items = [
            URLQueryItem(name: "from", value: from),
            URLQueryItem(name: "to", value: to),
            URLQueryItem(name: "theme", value: theme),
        ]
        // Template variables: `var-<name>=<value>`, repeated for multi-value.
        for name in variables.keys.sorted() {
            for value in variables[name] ?? [] {
                items.append(URLQueryItem(name: "var-\(name)", value: value))
            }
        }
        return await soloPanelURL("/d-solo", dashboardUID: dashboardUID, panelID: panelID, items: items,
                                  organizationID: organizationID, dashboardSlug: dashboardSlug)
    }

    /// Fetches a PNG from Grafana's /render endpoint (requires grafana-image-renderer).
    func renderedPanelImage(dashboardUID: String, panelID: Int, width: Int, height: Int, from: String, to: String) async -> Data? {
        guard let url = await soloPanelURL("/render/d-solo", dashboardUID: dashboardUID, panelID: panelID, items: [
            URLQueryItem(name: "width", value: "\(width)"),
            URLQueryItem(name: "height", value: "\(height)"),
            URLQueryItem(name: "from", value: from),
            URLQueryItem(name: "to", value: to),
            URLQueryItem(name: "theme", value: "dark"),
        ]) else { return nil }
        guard let (data, response) = try? await data(for: URLRequest(url: url)),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.mimeType?.hasPrefix("image/") == true else { return nil }
        return data
    }

    private func soloPanelURL(_ route: String, dashboardUID: String, panelID: Int, items: [URLQueryItem],
                              organizationID: Int? = nil, dashboardSlug: String? = nil) async -> URL? {
        func validSegment(_ value: String) -> Bool {
            !value.isEmpty && !value.contains("/") && !value.contains("\\") && value != "." && value != ".."
        }
        guard let base = connection.baseURL, validSegment(dashboardUID) else { return nil }
        var url = base.appendingPathComponent(route).appendingPathComponent(dashboardUID)
        if let slug = dashboardSlug, validSegment(slug) { url.appendPathComponent(slug) }
        guard ServerConnection.contains(url, in: base),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var query = [
            URLQueryItem(name: "panelId", value: "\(panelID)"),
            // Recent Grafana versions draw a "Powered by" badge over embedded panels.
            URLQueryItem(name: "hideLogo", value: "true"),
        ]
        // Embeds are scoped to an organization. When it's unknown, leave it out so
        // Grafana uses the browser session's own rather than a wrong guess.
        let resolved: Int?
        if let organizationID { resolved = organizationID }
        else { resolved = await self.organizationID() }
        if let orgID = resolved, orgID > 0 {
            query.insert(URLQueryItem(name: "orgId", value: "\(orgID)"), at: 0)
        }
        components.queryItems = query + items
        return components.url
    }

    func dashboardURL(uid: String) -> URL? {
        guard let base = connection.baseURL else { return nil }
        return base.appendingPathComponent("/d/\(uid)")
    }

    private var authHeaderValue: String? {
        connection.useServiceAccount && !connection.apiKey.isEmpty ? "Bearer \(connection.apiKey)" : nil
    }

    var baseURL: URL? {
        connection.baseURL
    }

    // MARK: - Private

    private func postRequest<T: Decodable, B: Encodable>(path: String, body: B?) async throws -> T {
        guard let baseURL = connection.baseURL else { throw GrafanaAPIError.invalidURL }
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body = body {
            urlRequest.httpBody = try JSONEncoder().encode(body)
        }
        return try await executeRequest(urlRequest)
    }

    private func deleteRequest<T: Decodable>(path: String) async throws -> T {
        guard let baseURL = connection.baseURL else { throw GrafanaAPIError.invalidURL }
        let url = baseURL.appendingPathComponent(path)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "DELETE"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await executeRequest(urlRequest)
    }

    /// Classify only observable response facts. A 401 cannot identify which
    /// authentication layer rejected the request. Never expose response bodies,
    /// redirect queries, or credentials in the user-facing diagnostic.
    nonisolated static func validateAPIResponse(data: Data, response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else {
            throw GrafanaAPIError.invalidResponse
        }
        // Preserve HTTP failures even when a gateway sends an HTML error page.
        switch response.statusCode {
        case 200..<300: break
        case 301, 302, 303, 307, 308:
            if let source = response.url, source.scheme == "http",
               let location = response.value(forHTTPHeaderField: "Location"),
               let target = URL(string: location, relativeTo: source), target.scheme == "https",
               source.host?.lowercased() == target.host?.lowercased() {
                throw GrafanaAPIError.requiresHTTPS
            }
            throw GrafanaAPIError.serverError(response.statusCode)
        case 401: throw GrafanaAPIError.unauthorized
        case 403: throw GrafanaAPIError.forbidden
        case 404: throw GrafanaAPIError.notFound
        default: throw GrafanaAPIError.serverError(response.statusCode)
        }
        let prefix = String(decoding: data.prefix(8192), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .lowercased()
        let isHTML = ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "")
            || prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
            || prefix.hasPrefix("<head") || prefix.hasPrefix("<body") || prefix.hasPrefix("<form")
        guard isHTML else { return }
        let segments = Set((response.url?.path.lowercased() ?? "").split(separator: "/").map(String.init))
        let loginPaths: Set<String> = ["login", "signin", "sign-in", "authorize", "oauth", "oauth2", "flow"]
        let hasPasswordField = prefix.contains("<input")
            && ["type=\"password\"", "type='password'", "type=password"].contains(where: prefix.contains)
        if !segments.isDisjoint(with: loginPaths) || hasPasswordField {
            throw GrafanaAPIError.webSignInRequired
        }
        throw GrafanaAPIError.webPageReturned
    }

    private func executeRequest<T: Decodable>(_ urlRequest: URLRequest) async throws -> T {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.data(for: urlRequest)
        } catch {
            if let certificate = trustPolicy.rejectedCertificate(for: error) {
                throw GrafanaAPIError.untrustedCertificate(certificate)
            }
            throw GrafanaAPIError.networkError(error)
        }
        try Self.validateAPIResponse(data: data, response: response)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GrafanaAPIError.decodingError(error)
        }
    }

    private func request<T: Decodable>(path: String, queryItems: [(String, String)] = []) async throws -> T {
        guard let baseURL = connection.baseURL else {
            throw GrafanaAPIError.invalidURL
        }

        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !queryItems.isEmpty {
            components?.queryItems = queryItems.map { URLQueryItem(name: $0.0, value: $0.1) }
        }

        guard let url = components?.url else {
            throw GrafanaAPIError.invalidURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        return try await executeRequest(urlRequest)
    }
}

private struct SignedInUser: Decodable { let orgId: Int }

/// Concurrent panels and short-lived widget clients share a single lookup.
/// Keep a credential digest rather than a copy of each service token.
private actor OrganizationCache {
    static let shared = OrganizationCache()
    private struct Key: Hashable {
        let connectionID: UUID
        let url: URL?
        let fingerprint: String?
        let credential: SHA256Digest
    }
    private var lookups: [Key: Task<Int?, Error>] = [:]

    func id(for connection: ServerConnection, fetch: @escaping @Sendable () async throws -> Int) async -> Int? {
        let key = Key(connectionID: connection.id, url: connection.baseURL,
                      fingerprint: connection.certificateFingerprint,
                      credential: SHA256.hash(data: Data(connection.apiKey.utf8)))
        let lookup = lookups[key] ?? Task {
            do {
                let id = try await fetch()
                guard id > 0 else { throw GrafanaAPIError.invalidResponse }
                return id
            } catch GrafanaAPIError.unauthorized, GrafanaAPIError.forbidden, GrafanaAPIError.notFound {
                return nil // A definite answer; asking again for every panel won't change it.
            }
        }
        lookups[key] = lookup
        do {
            return try await lookup.value
        } catch {
            if lookups[key] == lookup { lookups[key] = nil }
            return nil
        }
    }
}
