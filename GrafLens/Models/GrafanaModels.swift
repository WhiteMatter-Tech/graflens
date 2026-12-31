import Foundation

// MARK: - Widget navigation

/// Only these two links are accepted. Server, credentials and dashboard IDs stay in the app.
enum WidgetLink: String {
    case bandwidth = "graflens://widget/bandwidth"
    case fleetPower = "graflens://widget/fleet-power"

    var url: URL? { URL(string: rawValue) }

    init?(url: URL) {
        self.init(rawValue: url.absoluteString)
    }

    func destination(settings: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> WidgetDashboard? {
        let key = self == .bandwidth ? "BandwidthDashboard" : "FleetDashboard"
        guard let uid = settings[key] as? String, !uid.isEmpty,
              uid.range(of: #"[^a-zA-Z0-9_-]"#, options: .regularExpression) == nil else { return nil }
        return WidgetDashboard(uid: uid, title: self == .bandwidth ? "Bandwidth" : "Power")
    }
}

extension TemplateVariable {
    /// A dashboard's explicit All regex is trusted only in these two bounded forms.
    /// User selections are always plain labels, never arbitrary regex or PromQL.
    fileprivate func selector(_ selected: [String]?) -> String? {
        let values = selected ?? defaultValues
        let labels: [String]
        if values == ["$__all"], includeAll == true, let allValue {
            if allValue == ".*" { return allValue }
            labels = allValue.components(separatedBy: "|")
        } else {
            guard isMultiValue || values.count == 1 else { return nil }
            labels = values
        }
        guard (1...64).contains(labels.count), labels.allSatisfy({ label in
            (1...128).contains(label.utf8.count) && label.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
            }
        }) else { return nil }
        return labels.joined(separator: "|")
    }
}

extension Panel {
    /// Only resolve an entire regex matcher. Unresolved templates retain the browser path.
    func resolvingSelectors(_ variables: [TemplateVariable], selections: [String: [String]]) -> Panel {
        guard !variables.isEmpty, Set(variables.map(\.name)).count == variables.count else { return self }
        var copy = self
        for variable in variables {
            let name = variable.name
            guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil,
                  !name.hasPrefix("__"), let selector = variable.selector(selections[name]) else { continue }
            let regex = "${\(name):regex}"
            copy = copy.mappingExpressions { expr in
                expr.replacingOccurrences(of: "=~\"$\(name)\"", with: "=~\"\(selector)\"")
                    .replacingOccurrences(of: "=~\"\(regex)\"", with: "=~\"\(selector)\"")
            }
            // Only substitute query items. NativePanelLinks revalidates the final destination.
            if let links = copy.document["links"]?.array {
                var doc = copy.document
                doc["links"] = .array(links.map { item in
                    guard var link = item.object, let url = link["url"]?.string,
                          let query = url.firstIndex(of: "?"), !url[..<query].contains("$") else { return item }
                    let encoded = selector.replacingOccurrences(of: "|", with: "%7C")
                    link["url"] = .string(url.replacingOccurrences(of: regex, with: encoded))
                    return .object(link)
                })
                copy = Panel(document: doc)
            }
        }
        return copy
    }

    // Resolve calendar days at load time, including on refresh across midnight.
    func resolvingDay(in zone: TimeZone, now: Date) -> (panel: Panel, start: Date)? {
        guard type == "stat", document["timeFrom"] == .string("now/d"),
              document["targets"]?.array?.allSatisfy({ $0["instant"] == .bool(true) }) == true else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let start = calendar.startOfDay(for: now)
        let elapsed = Int(now.timeIntervalSince(start))
        guard elapsed > 0 else { return nil }
        var doc = document
        doc.removeValue(forKey: "timeFrom")
        return (Panel(document: doc).mappingExpressions {
            $0.replacingOccurrences(of: "[$__range]", with: "[\(elapsed)s]")
        }, start)
    }

    /// The expanded card can change its time range independently of the dashboard.
    func resolvingRange(_ from: String) -> Panel {
        guard document["timeFrom"]?.string?.isEmpty != false,
              document["targets"]?.array?.contains(where: { $0["expr"]?.string?.contains("$__") == true }) == true,
              from.range(of: #"^now-[1-9][0-9]{0,2}[mhd]$"#, options: .regularExpression) != nil,
              let value = Int(from.dropFirst(4).dropLast()), let unit = from.last,
              let factor = ["m": 60, "h": 3600, "d": 86400][String(unit)] else { return self }
        let duration = String(from.dropFirst(4))
        let seconds = value * factor
        var copy = document
        copy["targets"] = .array((document["targets"]?.array ?? []).map { target in
            guard var item = target.object, let expr = item["expr"]?.string else { return target }
            // Grafana's own $__interval also depends on the data source's scrape
            // interval, which isn't known here. A guess below it returns no rate.
            let hasInterval = [document["interval"], item["interval"]].contains { $0?.string?.isEmpty == false }
            let step = hasInterval ? Self.intervalSeconds(seconds, panel: document["interval"], target: item["interval"], points: maxDataPoints) : nil
            var resolved = expr.replacingOccurrences(of: "[$__range]", with: "[\(duration)]")
                .replacingOccurrences(of: "[$__range:", with: "[\(duration):")
                .replacingOccurrences(of: #"/\s*\$__range_s\b"#, with: "/ \(seconds)", options: .regularExpression)
            if let step { resolved = resolved.replacingOccurrences(of: "[$__interval]", with: "[\(step)s]") }
            item["expr"] = .string(resolved)
            return .object(item)
        })
        return Panel(document: copy)
    }

    var maxDataPoints: Int { min(max(document["maxDataPoints"]?.int ?? 600, 1), 600) }

    /// Hidden queries never reach the chart, so they can't affect how it's drawn.
    var withoutHiddenTargets: Panel {
        guard let targets = document["targets"]?.array, targets.contains(where: { $0["hide"]?.bool == true }) else { return self }
        var copy = self
        var visible = document
        visible["targets"] = .array(targets.filter { $0["hide"]?.bool != true })
        copy.document = visible
        return copy
    }

    static func intervalSeconds(_ seconds: Int, panel: JSONValue?, target: JSONValue?, points: Int = 600) -> Int? {
        var step = max(1, (seconds + points - 1) / points)
        for setting in [panel, target].compactMap({ $0 }) where setting != .string("") {
            guard let raw = setting.string, let unit = raw.last,
                  let n = Int(raw.dropLast()), (1...86400).contains(n),
                  let scale = ["s": 1, "m": 60, "h": 3600][String(unit)] else { return nil }
            step = max(step, n * scale)
        }
        return step
    }

    private func mappingExpressions(_ transform: (String) -> String) -> Panel {
        guard let targets = document["targets"]?.array else { return self }
        var copy = document
        copy["targets"] = .array(targets.map { item in
            guard var target = item.object, let expr = target["expr"]?.string, expr.contains("$") else { return item }
            target["expr"] = .string(transform(expr))
            return .object(target)
        })
        return Panel(document: copy)
    }
}

struct WidgetDashboard: Hashable, Identifiable {
    // Two taps on the same link are separate requests, even if the top route is unchanged.
    let id = UUID()
    let uid: String
    let title: String
}

enum DashboardRefresh: Int, CaseIterable {
    case off = 0, halfMinute = 30, minute = 60, fiveMinutes = 300

    static let initial: Self = .off

    static func key(for uid: String, connectionID: UUID?) -> String {
        "dashboardRefresh.\(connectionID?.uuidString ?? "offline").\(uid)"
    }
}

// MARK: - Health Check

struct GrafanaHealth: Codable {
    let commit: String?
    let database: String?
    let version: String?
}

// MARK: - Dashboard Search Result

struct DashboardSearchResult: Codable, Identifiable, Hashable {
    let id: Int
    let uid: String
    let title: String
    let uri: String?
    let url: String?
    let type: String?
    let tags: [String]?
    let isStarred: Bool?
    let folderUid: String?
    let folderTitle: String?
    let folderUrl: String?

    var displayFolderTitle: String {
        folderTitle ?? "General"
    }
}

// MARK: - Dashboard Detail

struct DashboardResponse: Codable {
    let dashboard: DashboardDetail
    let meta: DashboardMeta?
}

struct DashboardMeta: Codable {
    let slug: String?
    let url: String?
    let folderTitle: String?
    let folderUid: String?
    let created: String?
    let updated: String?
    let createdBy: String?
    let updatedBy: String?
}

/// Keep the complete document so metadata edits never discard plugin configuration.
struct DashboardDetail: Codable {
    let document: [String: JSONValue]

    init(document: [String: JSONValue]) { self.document = document }
    init(from decoder: Decoder) throws { document = try decoder.singleValueContainer().decode([String: JSONValue].self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(document)
    }

    var id: Int? { document["id"]?.int }
    var uid: String? { document["uid"]?.string }
    var title: String? { document["title"]?.string }
    var description: String? { document["description"]?.string }
    var tags: [String]? { document["tags"]?.decode() }
    var panels: [Panel]? { document["panels"]?.decode() }
    var rows: [Row]? { document["rows"]?.decode() }
    var time: TimeRange? { document["time"]?.decode() }
    var refresh: RefreshValue? { document["refresh"]?.decode() }
    var templating: Templating? { document["templating"]?.decode() }

    var allPanels: [Panel] { sections.flatMap(\.panels) }
    var hasNativeAnnotations: Bool {
        (document["annotations"]?["list"]?.array ?? []).contains { $0["enable"]?.bool != false }
    }
    var allowsNativeRendering: Bool {
        // Built-in dashboard annotations can be fetched through the annotations API.
        // Custom annotation queries still need Grafana's datasource evaluation context.
        (document["annotations"]?["list"]?.array ?? []).filter { $0["enable"]?.bool != false }.allSatisfy {
            $0["builtIn"]?.int == 1 && ($0["target"]?["type"]?.string ?? "dashboard") == "dashboard"
                && ($0["target"]?["tags"]?.array ?? []).isEmpty
        }
    }

    var sections: [DashboardSection] {
        var sections = [DashboardSection(id: "overview", title: nil, panels: [])]
        for panel in panels ?? [] {
            if panel.type == "row" {
                sections.append(DashboardSection(id: "row-\(panel.id)", title: panel.displayTitle, panels: panel.panels ?? []))
            } else {
                sections[sections.count - 1].panels.append(panel)
            }
        }
        for (index, row) in (rows ?? []).enumerated() {
            sections.append(DashboardSection(id: "legacy-\(index)", title: row.title, panels: row.panels ?? []))
        }
        return sections.filter { !$0.panels.isEmpty }
    }

    func updatingMetadata(title: String, description: String, tags: [String]) -> [String: JSONValue] {
        var updated = document
        updated["title"] = .string(title)
        updated["description"] = .string(description)
        updated["tags"] = .array(tags.map(JSONValue.string))
        return updated
    }
}

struct DashboardSection: Identifiable {
    let id: String
    let title: String?
    var panels: [Panel]
}

enum RefreshValue: Codable {
    case string(String)
    case bool(Bool)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .string(str)
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else {
            self = .string("")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .bool(let b): try container.encode(b)
        }
    }
}

struct TimeRange: Codable {
    let from: String?
    let to: String?
}

struct Row: Codable {
    let title: String?
    let panels: [Panel]?
}

struct Panel: Codable, Identifiable {
    private(set) var document: [String: JSONValue]
    // Transient dashboard context, never part of the stored panel JSON.
    var dayZone: TimeZone?
    init(document: [String: JSONValue]) { self.document = document }
    init(from decoder: Decoder) throws { document = try decoder.singleValueContainer().decode([String: JSONValue].self) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(document)
    }
    var id: Int { document["id"]?.int ?? 0 }
    var title: String? { document["title"]?.string }
    var type: String? { document["type"]?.string }
    var isNumberPanel: Bool {
        let visible = withoutHiddenTargets
        return (type == "stat" || type == "singlestat") && (visible.document["targets"]?.array?.count ?? 0) <= 1
            && !NativeStatGroup.isVector(visible)
    }
    var description: String? { document["description"]?.string }
    var gridPos: GridPos? { document["gridPos"]?.decode() }
    var panels: [Panel]? { document["panels"]?.decode() }
    var targets: [Target]? { document["targets"]?.decode() }
    var datasource: FlexibleDatasource? { document["datasource"]?.decode() }
    var options: [String: JSONValue] { document["options"]?.object ?? [:] }
    var fieldDefaults: [String: JSONValue] { document["fieldConfig"]?["defaults"]?.object ?? [:] }
    var displayTitle: String {
        guard let title, !title.isEmpty else { return "Panel \(id)" }
        return title
    }
    var isVisualization: Bool { type != nil && type != "row" && type != "text" }
}

struct GridPos: Codable {
    let h: Int?
    let w: Int?
    let x: Int?
    let y: Int?
}

/// Grafana datasource references can be a string (name) or an object (uid+type).
enum FlexibleDatasource: Codable {
    case name(String)
    case reference(uid: String?, type: String?)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .name(str)
        } else {
            let obj = try container.decode(DatasourceRef.self)
            self = .reference(uid: obj.uid, type: obj.type)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .name(let n): try container.encode(n)
        case .reference(let uid, let type):
            try container.encode(DatasourceRef(uid: uid, type: type))
        }
    }

    var uid: String? {
        switch self {
        case .name: return nil
        case .reference(let uid, _): return uid
        }
    }

    var type: String? {
        switch self {
        case .name: return nil
        case .reference(_, let type): return type
        }
    }

    var nameValue: String? {
        switch self {
        case .name(let n): return n
        case .reference: return nil
        }
    }

    private struct DatasourceRef: Codable {
        let uid: String?
        let type: String?
    }
}

struct Target: Codable {
    let refId: String?
    let expr: String?
    let rawSql: String?
    let datasource: FlexibleDatasource?
}

// MARK: - Template Variables

struct Templating: Codable {
    let list: [TemplateVariable]?
}

/// A dashboard template variable (`dashboard.templating.list[]`).
struct TemplateVariable: Codable, Identifiable {
    let name: String
    let label: String?
    let type: String?
    let hide: Int?
    let query: TemplateQuery?
    let current: TemplateSelection?
    let options: [TemplateOption]?
    let multi: Bool?
    let includeAll: Bool?
    let allValue: String?
    let datasource: FlexibleDatasource?

    var id: String { name }

    var displayLabel: String {
        if let label = label, !label.isEmpty { return label }
        return name
    }

    /// 0 = show label + control, 1 = show control only, 2 = do not render.
    var hideMode: Int { hide ?? 0 }

    var isMultiValue: Bool { multi ?? false }

    /// Types that Phase 1 can resolve and edit purely from dashboard JSON.
    /// `query` (needs datasource resolution), `datasource`, and multi-value
    /// variables are rendered read-only until later phases.
    var isEditable: Bool {
        guard !isMultiValue else { return false }
        switch type {
        case "custom", "interval", "textbox": return true
        default: return false
        }
    }

    /// The selectable options for a custom/interval variable, preferring the
    /// baked `options[]` and falling back to parsing the `query` string.
    var resolvedOptions: [TemplateOption] {
        if let options = options, !options.isEmpty {
            return options.filter { $0.rawValue != "$__all" }
        }
        guard let raw = query?.stringValue, !raw.isEmpty else { return [] }
        return raw.split(separator: ",").map { part -> TemplateOption in
            let piece = part.trimmingCharacters(in: .whitespaces)
            // Custom variables may be written as "Display : value".
            if let range = piece.range(of: " : ") {
                let text = String(piece[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let value = String(piece[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                return TemplateOption(text: .single(text), value: .single(value), selected: nil)
            }
            return TemplateOption(text: .single(piece), value: .single(piece), selected: nil)
        }
    }

    /// The variable's current value(s) from the dashboard JSON, used to seed
    /// selection state before the user changes anything.
    var defaultValues: [String] {
        if let values = current?.value?.values, !values.isEmpty { return values }
        if let constant = query?.stringValue, type == "constant" { return [constant] }
        return []
    }
}

/// A template variable's `query`, which is a string for custom/constant/
/// textbox/interval/datasource variables and an object for query variables.
enum TemplateQuery: Codable {
    case string(String)
    case object

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .string(str)
        } else {
            self = .object
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .object: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

struct TemplateSelection: Codable {
    let text: TemplateValue?
    let value: TemplateValue?
}

struct TemplateOption: Codable, Hashable {
    let text: TemplateValue?
    let value: TemplateValue?
    let selected: Bool?

    var displayText: String { text?.display ?? value?.display ?? "" }
    var rawValue: String { value?.display ?? text?.display ?? "" }
}

/// A template value that Grafana serializes as either a single string or, for
/// multi-value variables, an array of strings.
enum TemplateValue: Codable, Hashable {
    case single(String)
    case multiple([String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .single(str)
        } else if let arr = try? container.decode([String].self) {
            self = .multiple(arr)
        } else {
            self = .single("")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .single(let s): try container.encode(s)
        case .multiple(let a): try container.encode(a)
        }
    }

    var values: [String] {
        switch self {
        case .single(let s): return s.isEmpty ? [] : [s]
        case .multiple(let a): return a
        }
    }

    var display: String {
        switch self {
        case .single(let s): return s
        case .multiple(let a): return a.joined(separator: " + ")
        }
    }
}

// MARK: - Folder

struct GrafanaFolder: Codable, Identifiable {
    let id: Int
    let uid: String
    let title: String
}

// MARK: - Organization

struct GrafanaOrg: Codable, Identifiable {
    let id: Int
    let name: String
}

// MARK: - Data Source

struct DataSource: Codable, Identifiable {
    let id: Int
    let uid: String?
    let name: String
    let type: String
    let url: String?
    let isDefault: Bool?
}

// MARK: - Annotations

struct GrafanaAnnotation: Codable, Identifiable {
    let id: Int
    let dashboardId: Int?
    let dashboardUID: String?
    let panelId: Int?
    let time: Int64
    let timeEnd: Int64?
    let text: String
    let tags: [String]?
    let login: String?
    let email: String?
    let avatarUrl: String?
    let created: Int64?
    let updated: Int64?
}

struct AnnotationCreateRequest: Codable {
    let dashboardUID: String?
    let panelId: Int?
    let time: Int64
    let timeEnd: Int64?
    let text: String
    let tags: [String]?
}

struct AnnotationResponse: Codable {
    let id: Int?
    let message: String?
}

// MARK: - Alert Rules

struct AlertRuleGroupResponse: Codable {
    let data: AlertRuleGroupData?
    let status: String?
}

struct AlertRuleGroupData: Codable {
    let groups: [AlertRuleGroup]?
}

struct AlertRuleGroup: Codable, Identifiable {
    let name: String?
    let file: String?
    let rules: [AlertRule]?

    var id: String { name ?? UUID().uuidString }
}

struct AlertRule: Codable, Identifiable {
    let name: String?
    let query: String?
    let state: String?
    let health: String?
    let type: String?
    let labels: [String: String]?
    let annotations: [String: String]?
    let alerts: [GrafanaAlertInstance]?

    var id: String { name ?? UUID().uuidString }
    var displayName: String { name ?? "Unknown Rule" }
    var severity: String { labels?["severity"] ?? "unknown" }
}

struct GrafanaAlertInstance: Codable, Identifiable {
    let labels: [String: String]?
    let annotations: [String: String]?
    let state: String?
    let activeAt: String?
    let value: String?

    var id: String {
        (labels ?? [:]).sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    }

    var alertName: String { labels?["alertname"] ?? "Unknown" }
    var severity: String { labels?["severity"] ?? "unknown" }
}

// MARK: - Alert Silences

struct AlertSilence: Codable, Identifiable {
    let id: String
    let status: SilenceStatus?
    let comment: String?
    let createdBy: String?
    let startsAt: String?
    let endsAt: String?
    let matchers: [SilenceMatcher]?
}

struct SilenceStatus: Codable {
    let state: String?
}

struct SilenceMatcher: Codable {
    let name: String
    let value: String
    let isRegex: Bool
    let isEqual: Bool?
}

struct SilenceCreateRequest: Codable {
    let matchers: [SilenceMatcher]
    let startsAt: String
    let endsAt: String
    let createdBy: String
    let comment: String
}

struct SilenceResponse: Codable {
    let silenceID: String?
}

// MARK: - Dashboard Save

struct DashboardSaveRequest: Codable {
    let dashboard: DashboardSavePayload
    let folderUid: String?
    let message: String?
    let overwrite: Bool
}

typealias DashboardSavePayload = [String: JSONValue]

struct DashboardSaveResponse: Codable {
    let id: Int?
    let uid: String?
    let url: String?
    let status: String?
    let version: Int?
}

// MARK: - Snapshots

struct SnapshotCreateRequest: Codable {
    let dashboard: DashboardSavePayload
    let expires: Int?
}

struct SnapshotResponse: Codable {
    let deleteKey: String?
    let deleteUrl: String?
    let key: String?
    let url: String?
    let id: Int?
}

struct SnapshotListItem: Codable, Identifiable {
    let id: Int
    let name: String?
    let key: String?
    let externalUrl: String?
    let expires: String?
    let created: String?
}

// MARK: - Playlists

struct GrafanaPlaylist: Codable, Identifiable {
    let id: Int?
    let uid: String?
    let name: String?
    let interval: String?
    let items: [PlaylistItem]?

    var displayName: String { name ?? "Playlist \(id ?? 0)" }
}

struct PlaylistItem: Codable {
    let type: String?
    let value: String?
    let title: String?
}

struct PlaylistCreateRequest: Codable {
    let name: String
    let interval: String
    let items: [PlaylistItem]
}

// MARK: - Folder CRUD

struct FolderCreateRequest: Codable {
    let title: String
    let uid: String?
}

// MARK: - Star / Tags

struct MessageResponse: Codable {
    let message: String?
}

struct DashboardTagCount: Codable {
    let term: String
    let count: Int
}

// MARK: - Synthetic Monitoring

/// A Synthetic Monitoring check, as returned by the SM datasource proxy
/// (`/sm/check/list`). The check type is inferred from which key is present
/// in `settings` (http, ping, dns, tcp, traceroute, ...).
struct SyntheticCheck: Codable, Identifiable {
    let id: Int
    let job: String
    let target: String
    let enabled: Bool
    let frequency: Int?
    let probes: [Int]?
    let labels: [SyntheticLabel]?
    let settings: SyntheticSettings

    var displayName: String { job.isEmpty ? target : job }

    var checkType: String { settings.type }

    var probeCount: Int { probes?.count ?? 0 }

    /// Key used to join a check against its Prometheus series, which carry
    /// `job` and `instance` (= target) labels.
    var metricKey: String { SyntheticCheck.metricKey(job: job, instance: target) }

    static func metricKey(job: String, instance: String) -> String {
        "\(job)\u{1}\(instance)"
    }

    var frequencyDescription: String? {
        guard let ms = frequency else { return nil }
        let seconds = ms / 1000
        if seconds >= 60 && seconds % 60 == 0 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    var typeDisplayName: String {
        switch checkType {
        case "http": return "HTTP"
        case "ping": return "Ping"
        case "dns": return "DNS"
        case "tcp": return "TCP"
        case "traceroute": return "Traceroute"
        case "grpc": return "gRPC"
        case "multihttp": return "MultiHTTP"
        case "scripted", "k6": return "Scripted"
        case "browser": return "Browser"
        default: return checkType.capitalized
        }
    }

    var typeSymbolName: String {
        switch checkType {
        case "http", "multihttp": return "globe"
        case "ping": return "wave.3.right"
        case "dns": return "signpost.right"
        case "tcp", "grpc": return "network"
        case "traceroute": return "point.topleft.down.to.point.bottomright.curvepath"
        case "scripted", "k6", "browser": return "curlybraces"
        default: return "checkmark.shield"
        }
    }
}

struct SyntheticLabel: Codable, Hashable {
    let name: String
    let value: String
}

/// Decodes only the check type from the `settings` object by finding which
/// known check-type key is present.
struct SyntheticSettings: Codable {
    let type: String

    private static let knownTypes = [
        "http", "ping", "dns", "tcp", "traceroute", "grpc",
        "multihttp", "scripted", "k6", "browser"
    ]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        for candidate in SyntheticSettings.knownTypes {
            if let key = DynamicCodingKey(stringValue: candidate), container.contains(key) {
                type = candidate
                return
            }
        }
        type = container.allKeys.first?.stringValue ?? "unknown"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        if let key = DynamicCodingKey(stringValue: type) {
            try container.encodeNil(forKey: key)
        }
    }
}

struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// One labeled sample returned from an instant Prometheus query.
struct SyntheticMetricSample {
    let labels: [String: String]
    let value: Double
}

/// Live status/uptime/latency for a single check, derived from Prometheus.
struct SyntheticCheckStats {
    var up: Bool?
    var uptimePercent: Double?
    var avgDurationSeconds: Double?
}

/// Subset of `/api/frontend/settings` used to discover datasources without
/// the admin-only `/api/datasources` endpoint (available to any user).
struct FrontendSettings: Codable {
    let datasources: [String: FrontendDatasource]?
}

struct FrontendDatasource: Codable {
    let type: String?
    let uid: String?
    let name: String?
}

// MARK: - Server Connection

struct ServerConnection: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var url: String
    var apiKey: String = ""
    var useServiceAccount: Bool
    /// Percent-encoded path Grafana is served from ("" at the host root), set once
    /// a health check has confirmed it. Nil until the first successful connection.
    var basePath: String?
    /// SHA-256 of a certificate the user accepted although the system doesn't trust it.
    var certificateFingerprint: String?

    init(id: UUID = UUID(), name: String = "", url: String = "https://play.grafana.org", apiKey: String = "", useServiceAccount: Bool = true) {
        self.id = id
        self.name = name
        self.url = url
        self.apiKey = apiKey
        self.useServiceAccount = useServiceAccount
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, url, apiKey, useServiceAccount, basePath, certificateFingerprint, credentialStorageVersion
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(url, forKey: .url)
        // Older versions require this field to decode the connection list.
        try c.encode("", forKey: .apiKey)
        try c.encode(useServiceAccount, forKey: .useServiceAccount)
        try c.encodeIfPresent(basePath, forKey: .basePath)
        try c.encodeIfPresent(certificateFingerprint, forKey: .certificateFingerprint)
        try c.encode(1, forKey: .credentialStorageVersion)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        url = try c.decode(String.self, forKey: .url)
        useServiceAccount = try c.decode(Bool.self, forKey: .useServiceAccount)
        // Connections saved before subpath support were always verified at the
        // host root, even when the user had pasted a dashboard URL.
        basePath = try c.decodeIfPresent(String.self, forKey: .basePath) ?? ""
        certificateFingerprint = try c.decodeIfPresent(String.self, forKey: .certificateFingerprint)
    }

    var displayName: String {
        name.isEmpty ? url : name
    }

    var originURL: URL? {
        guard let parsed = parsedURL else { return nil }
        return Self.baseURL(parsed, path: "")
    }

    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        guard let scheme = first.scheme?.lowercased(), scheme == "http" || scheme == "https",
              scheme == second.scheme?.lowercased(),
              let host = first.host?.lowercased(), !host.isEmpty, host == second.host?.lowercased(),
              first.user == nil, first.password == nil, second.user == nil, second.password == nil
        else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return (first.port ?? defaultPort) == (second.port ?? defaultPort)
    }

    /// An HTTPS server never hands sign-in to an unencrypted page. A server the
    /// user configured over HTTP may use its own login or an HTTP provider on
    /// the same network, as home setups do.
    static func allowsLogin(_ url: URL, from baseURL: URL) -> Bool {
        guard url.user == nil, url.password == nil, url.host?.isEmpty == false else { return false }
        switch url.scheme?.lowercased() {
        case "https": return true
        case "http": return baseURL.scheme?.lowercased() == "http"
        default: return false
        }
    }

    static func contains(_ url: URL, in baseURL: URL) -> Bool {
        guard sameOrigin(url, baseURL),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let base = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              isSafePath(path), isSafePath(base)
        else { return false }
        return base.isEmpty || base == "/" || path == base || path.hasPrefix(base + "/")
    }

    /// Where Grafana is served from, without a trailing slash.
    var baseURL: URL? {
        guard let parsed = parsedURL else { return nil }
        return Self.baseURL(parsed, path: basePath ?? Self.prefixes(of: parsed)[0])
    }

    /// Paths Grafana might be served from. Users can paste a subpath
    /// (`/grafana`) or any Grafana page (`/grafana/d/abc/home`), and the two can't
    /// be told apart by name, so connecting probes each prefix, longest first.
    var basePathCandidates: [String] {
        guard let parsed = parsedURL else { return [] }
        let prefixes = Self.prefixes(of: parsed)
        guard let basePath else { return prefixes }
        return ([basePath] + prefixes.filter { $0 != basePath }).filter(Self.isSafePath)
    }

    /// Whether a page reached during browser sign-in means Grafana finished it.
    static func isSignedInPage(_ url: URL, baseURL: URL) -> Bool {
        guard contains(url, in: baseURL) else { return false }
        let base = baseURL.path
        var path = url.path
        if !base.isEmpty && base != "/" {
            guard path == base || path.hasPrefix(base + "/") else { return false }
            path.removeFirst(base.count)
        }
        return !path.hasPrefix("/login") && !path.contains("/auth/") && !path.contains("/oauth/")
    }

    private var parsedURL: URLComponents? {
        var urlString = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !urlString.contains("://") { urlString = "https://" + urlString }
        guard var parsed = URLComponents(string: urlString), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https", parsed.host?.isEmpty == false,
              parsed.user == nil, parsed.password == nil,
              parsed.port.map({ (1...65535).contains($0) }) ?? true,
              Self.isSafePath(parsed.percentEncodedPath)
        else { return nil }
        parsed.scheme = scheme
        return parsed
    }

    private static func baseURL(_ parsed: URLComponents, path: String) -> URL? {
        guard isSafePath(path) else { return nil }
        var components = URLComponents()
        components.scheme = parsed.scheme
        components.host = parsed.host
        components.port = parsed.port
        components.percentEncodedPath = path
        return components.url
    }

    private static func isSafePath(_ path: String) -> Bool {
        guard path.isEmpty || path.hasPrefix("/"),
              let parsed = URLComponents(string: "https://grafana.invalid" + path),
              parsed.percentEncodedPath == path, parsed.query == nil, parsed.fragment == nil
        else { return false }
        return path.split(separator: "/").allSatisfy {
            guard let segment = $0.removingPercentEncoding else { return false }
            return segment != "." && segment != ".." && !segment.contains("/") &&
                !segment.contains("\\") && !segment.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    /// "/a/b" → ["/a/b", "/a", ""]
    private static func prefixes(of parsed: URLComponents) -> [String] {
        let segments = parsed.percentEncodedPath.split(separator: "/")
        return (0...segments.count).reversed().map { count in
            segments.prefix(count).map { "/" + $0 }.joined()
        }
    }
}

// MARK: - Lossless JSON documents

indirect enum JSONValue: Codable, Equatable, Sendable {
    case object([String: JSONValue]), array([JSONValue]), string(String)
    case integer(Int64), number(Double), bool(Bool), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var object: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
    var array: [JSONValue]? { if case .array(let v) = self { return v }; return nil }
    var string: String? { if case .string(let v) = self { return v }; return nil }
    var bool: Bool? { if case .bool(let v) = self { return v }; return nil }
    var double: Double? {
        switch self { case .integer(let v): return Double(v); case .number(let v): return v; default: return nil }
    }
    var int: Int? { double.flatMap { Int(exactly: $0) } }
    subscript(_ key: String) -> JSONValue? { object?[key] }
    func decode<T: Decodable>() -> T? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// Only dashboard-relative Grafana destinations. Never forward a connection's credentials.
enum NativePanelLinks {
    struct Destination {
        let title: String
        let url: URL
    }

    static func supports(_ panel: Panel) -> Bool {
        guard let links = panel.document["links"] else { return true }
        guard let items = links.array, let origin = URL(string: "https://grafana.invalid") else { return false }
        let epoch = Date(timeIntervalSince1970: 0)
        return items.allSatisfy { destination($0, origin: origin, from: epoch, to: epoch) != nil }
    }

    static func destination(_ link: JSONValue, origin: URL, from: Date, to: Date) -> Destination? {
        guard abs(from.timeIntervalSince1970) < 8.64e12, abs(to.timeIntervalSince1970) < 8.64e12, from <= to,
              let title = link["title"]?.string, !title.isEmpty, !title.contains("$"),
              let raw = link["url"]?.string, raw.hasPrefix("/"), !raw.hasPrefix("//"),
              !raw.contains("\\"), !raw.contains(where: { $0.isNewline }),
              let host = origin.host, ["https", "http"].contains(origin.scheme),
              origin.user == nil, origin.password == nil else { return nil }
        let resolved = raw.replacingOccurrences(of: "${__from}", with: String(Int64(from.timeIntervalSince1970 * 1000)))
            .replacingOccurrences(of: "${__to}", with: String(Int64(to.timeIntervalSince1970 * 1000)))
        guard let decoded = resolved.removingPercentEncoding,
              !decoded.contains("$") || (decoded.hasPrefix("/explore?") && decoded.contains("label_replace(")
                  && !decoded.replacingOccurrences(of: "\\\"$1\\\"", with: "")
                    .replacingOccurrences(of: "\\\"$1.0\\\"", with: "").contains("$")),
              let path = URLComponents(string: resolved)?.path,
              !path.hasPrefix("//"), !path.contains("\\"), !path.split(separator: "/").contains(".."),
              let url = URL(string: resolved, relativeTo: origin)?.absoluteURL,
              url.host == host, url.scheme == origin.scheme, url.port == origin.port else { return nil }
        return Destination(title: title, url: url)
    }
}
