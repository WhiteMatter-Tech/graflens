import SwiftUI
#if DEBUG
import WebKit
#endif

struct DashboardDetailView: View {
    @AppStorage(PanelLoadRequest.nativeOnlyKey) private var nativeOnly = false
    @EnvironmentObject var connectionManager: ConnectionManager
    @EnvironmentObject var webAuthManager: WebAuthManager
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var viewModel: DashboardDetailViewModel
    @StateObject private var panelCache = PanelSessionCache()
    @State private var viewport = DashboardViewport()
    @State private var resolvedInitialRange = false
    @State private var selectedTimeRange = TimeRangeOption.sixHours
    @State private var selectedPanel: Panel?
    @State private var showLogin = false
    @State private var showAnnotation = false
    @State private var showSnapshot = false
    @State private var showEdit = false
    @State private var refreshID = 0
    @State private var manualRefreshID = 0
    @AppStorage private var refresh: DashboardRefresh

    init(uid: String, title: String, connectionID: UUID?) {
        _viewModel = StateObject(wrappedValue: DashboardDetailViewModel(uid: uid, title: title))
        _refresh = AppStorage(wrappedValue: .initial, DashboardRefresh.key(for: uid, connectionID: connectionID))
    }
    private var allowsNative: Bool { viewModel.dashboard?.allowsNativeRendering ?? false }
    private var dashboardSlug: String? {
        if let slug = viewModel.meta?.slug, !slug.isEmpty { return slug }
        guard let path = viewModel.meta?.url.flatMap({ URLComponents(string: $0)?.path }) else { return nil }
        let parts = path.split(separator: "/")
        guard parts.count >= 3, parts[parts.count - 2] == viewModel.dashboardUID else { return nil }
        return String(parts[parts.count - 1])
    }
    var body: some View {
        Group {
            if !resolvedInitialRange && viewModel.error == nil {
                ProgressView("Loading dashboard…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = viewModel.error, viewModel.dashboard == nil {
                ContentUnavailableView {
                    Label("Unable to load dashboard", systemImage: "wifi.exclamationmark")
                } description: { Text(error) } actions: {
                    Button("Try again") { Task { await reload() } }.buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 0) {
                if !viewModel.variables.isEmpty {
                    VariableBar(viewModel: viewModel)
                    Divider()
                }
                GeometryReader { geometry in
                    let layout = dashboardLayout(in: geometry)
                    let rows = dashboardRows(layout: layout)
                    ScrollViewReader { proxy in
                        ScrollView {
                            // A section may contain the entire dashboard. Keep each row lazy.
                            LazyVStack(alignment: .leading, spacing: 16) {
                                dashboardSummary
                                    .frame(width: layout.division == nil ? nil : layout.trailingWidth)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                ForEach(rows) { row in
                                    VStack(alignment: .leading, spacing: 16) {
                                        if let title = row.sectionTitle {
                                            Text(title).font(.title3.weight(.semibold)).padding(.horizontal, 4)
                                                .frame(width: layout.division == nil ? nil : layout.trailingWidth, alignment: .leading)
                                                .frame(maxWidth: .infinity, alignment: .trailing)
                                        }
                                        panelRow(row, layout: layout)
                                    }
                                    .padding(.top, row.startsSection ? 8 : 0)
                                    .onAppear { viewport.show(row.id, cache: panelCache) }
                                    .onDisappear { viewport.hide(row.id, cache: panelCache) }
                                }
                                if rows.isEmpty {
                                    ContentUnavailableView("No panels", systemImage: "chart.xyaxis.line", description: Text("This dashboard doesn't have any panels yet."))
                                }
                            }
                            .padding(20)
                        }
                        #if DEBUG
                        .task(id: rows.map(\.id)) {
                            let args = ProcessInfo.processInfo.arguments
                            if args.contains("--check-rows"), !rows.isEmpty {
                                try? await checkRows(rows, proxy: proxy)
                                return
                            }
                            guard args.contains("--fixture-dashboard"), args.contains("--fixture-scroll"),
                                  let first = rows.first, let last = rows.last else { return }
                            do {
                                try await Task.sleep(for: .seconds(5))
                                proxy.scrollTo(last.id, anchor: .bottom)
                                try await Task.sleep(for: .seconds(5))
                                proxy.scrollTo(first.id, anchor: .top)
                            } catch { return }
                        }
                        #endif
                    }
                    .refreshable { await reload() }
                }
                }
                .background(Color(.systemGroupedBackground))
            }
        }
        .navigationTitle(viewModel.dashboard?.title ?? viewModel.dashboardTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { TimeRangeMenu(selection: $selectedTimeRange) }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { Task { await reload() } } label: { Label("Refresh dashboard", systemImage: "arrow.clockwise") }
                    Picker("Auto-refresh", selection: $refresh) {
                        Text("Off").tag(DashboardRefresh.off)
                        Text("Every 30 seconds").tag(DashboardRefresh.halfMinute)
                        Text("Every minute").tag(DashboardRefresh.minute)
                        Text("Every 5 minutes").tag(DashboardRefresh.fiveMinutes)
                    }
                    Divider()
                    if !nativeOnly {
                        Button { showLogin = true } label: { Label("Sign in to Grafana", systemImage: "person.badge.key") }
                    }
                    Button { showAnnotation = true } label: { Label("Add annotation", systemImage: "note.text.badge.plus") }
                    Button { showSnapshot = true } label: { Label("Create snapshot", systemImage: "camera") }
                    Button { showEdit = true } label: { Label("Edit dashboard", systemImage: "pencil") }
                    Button {
                        Task {
                            if let url = await connectionManager.apiClient?.dashboardURL(uid: viewModel.dashboardUID) { await UIApplication.shared.open(url) }
                        }
                    } label: { Label("Open in browser", systemImage: "safari") }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Dashboard actions")
            }
        }
        .sheet(item: $selectedPanel) { panel in
            PanelFullScreenView(panel: panel, dashboardUID: viewModel.dashboardUID, timeRange: selectedTimeRange,
                panels: viewModel.panels.filter { $0.type != "row" }.map(preparedPanel), allowsNative: allowsNative, includeAnnotations: viewModel.dashboard?.hasNativeAnnotations ?? false,
                variables: viewModel.variableParams, savesForWidget: viewModel.usesDefaultVariables, dashboardSlug: dashboardSlug, refresh: refresh)
        }
        .modifier(WebPanelSignIn(showLogin: $showLogin))
        .onChange(of: nativeOnly) { _, enabled in
            if enabled { panelCache.discardBrowserSessions() }
        }
        .sheet(isPresented: $showAnnotation) { CreateAnnotationView(dashboardUID: viewModel.dashboardUID, panelId: nil) }
        .sheet(isPresented: $showSnapshot) { CreateSnapshotView(dashboard: viewModel.dashboard, meta: viewModel.meta) }
        .sheet(isPresented: $showEdit, onDismiss: { Task { await reload(refreshPanels: false) } }) {
            if let dashboard = viewModel.dashboard { DashboardEditView(dashboard: dashboard, meta: viewModel.meta) }
        }
        .onChange(of: viewModel.panels.map(\.id)) { _, ids in panelCache.retainPanels(ids) }
        .task {
            guard viewModel.dashboard == nil else { return }
            await reload()
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--check-dashboard-load") {
                await recordDashboardLoad()
            }
            #endif
        }
        .modifier(PanelRefresh(interval: refresh,
            covered: selectedPanel != nil || showLogin || showAnnotation || showSnapshot || showEdit) {
            guard !viewModel.isLoading else { return }
            if resolvedInitialRange { refreshID += 1 }
            else { await reload() }
        })
    }
    #if DEBUG
    // Record renderer decisions while cards are on screen. Never include queries, URLs or readings.
    private func checkRows(_ rows: [PanelLayoutRow], proxy: ScrollViewProxy) async throws {
        struct Report: Encodable {
            let revision: Int
            let total: Int
            let nativeOnly: Bool
            var panels: [Int: String] = [:]
            var webViewCreations = 0
            var done = false
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("row-status.json")
        var report = Report(revision: viewModel.dashboard?.document["version"]?.int ?? -1,
                            total: viewModel.panels.count, nativeOnly: nativeOnly)
        func save() throws {
            report.webViewCreations = panelCache.debugStats.webViewCreations
            try JSONEncoder().encode(report).write(to: file, options: [.atomic, .completeFileProtection])
        }
        try save()
        try await Task.sleep(for: .seconds(2))
        for row in rows {
            for attempt in 0..<135 {
                try Task.checkCancellation()
                if attempt.isMultiple(of: 20) { proxy.scrollTo(row.id, anchor: .center) }
                try await Task.sleep(for: .milliseconds(150))
                for panel in row.panels where report.panels[panel.id] == nil {
                    guard viewport.isOnScreen(panel.id), let model = panelCache.existingModel(for: panel.id) else { continue }
                    let web = model.webState
                    if model.result != nil {
                        report.panels[panel.id] = "native"
                    } else if model.error != nil && model.fallbackReason != nil {
                        report.panels[panel.id] = model.configuration == nil ? "unsupported" : "rejected"
                    } else if web.loadedAt != nil, !web.isLoading, web.error == nil, web.webView?.window != nil {
                        let candidate = preparedPanel(panel).resolvingRange(selectedTimeRange.rawValue)
                        let attempted = allowsNative && !model.forceGrafana && NativePanelConfiguration.supported(candidate) != nil
                        report.panels[panel.id] = attempted ? "fallback" : "web"
                    } else if model.error != nil || web.error != nil {
                        report.panels[panel.id] = "error"
                    }
                }
                if row.panels.allSatisfy({ report.panels[$0.id] != nil }) { break }
            }
            for panel in row.panels where report.panels[panel.id] == nil { report.panels[panel.id] = "timeout" }
            try save()
        }
        report.done = true
        try save()
    }

    // Sample the real card lifecycle without exporting URLs, queries or readings.
    private func recordDashboardLoad() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dashboard-status.txt")
        var report = ""
        var elapsed = 0
        for second in [0, 2, 6, 12, 20, 25, 35, 45] {
            do { try await Task.sleep(for: .seconds(second - elapsed)) } catch { return }
            elapsed = second
            let models = viewModel.panels.compactMap { panelCache.existingModel(for: $0.id) }
            let native = models.filter { $0.result != nil }.count
            let groups = models.filter { $0.configuration?.isMultiStat == true }.count
            let web = models.filter { $0.webState.loadedAt != nil }.count
            let errors = models.filter { $0.error != nil || $0.webState.error != nil }.count
            let unsupported = models.filter { $0.error != nil && $0.fallbackReason != nil && $0.configuration == nil }.count
            let loads = models.reduce(0) { $0 + $1.loadCount }
            let retries = models.reduce(0) { $0 + $1.webState.recoveryCount }
            let firstVisible = viewModel.panels.first.map { viewport.contains($0.id) } ?? false
            let lastVisible = viewModel.panels.last.map { viewport.contains($0.id) } ?? false
            let stats = panelCache.debugStats
            report += "\(second)s total=\(viewModel.panels.count) visited=\(models.count) loads=\(loads) native=\(native) groups=\(groups) web=\(web) errors=\(errors) retries=\(retries) live=\(stats.webViews) inactive=\(stats.inactiveWebViews) peak=\(stats.peakActiveNavigations) evictions=\(stats.webViewEvictions) first=\(firstVisible) last=\(lastVisible) nativeOnly=\(nativeOnly) unsupported=\(unsupported) creations=\(stats.webViewCreations)\n"
            try? Data(report.utf8).write(to: file, options: [.atomic, .completeFileProtection])
        }
    }
    #endif
    private var dashboardSummary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("\(viewModel.panels.count) panels", systemImage: "square.grid.2x2")
                Spacer()
                if refresh != .off { Label("Refresh · \(refresh.rawValue)s", systemImage: "arrow.clockwise") }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let description = viewModel.dashboard?.description, !description.isEmpty {
                Text(description).font(.subheadline).foregroundStyle(.secondary)
            }
            if let error = viewModel.error {
                Label("Couldn't refresh: \(error)", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
    }
    private func reload(refreshPanels: Bool = true) async {
        guard let client = connectionManager.apiClient else {
            viewModel.error = "Connect to a server to load this dashboard."
            return
        }
        await viewModel.loadDashboard(client: client)
        if resolvedInitialRange {
            if refreshPanels { manualRefreshID += 1 }
        } else if let dashboard = viewModel.dashboard {
            if let from = dashboard.time?.from, let range = TimeRangeOption(rawValue: from) {
                selectedTimeRange = range
            }
            resolvedInitialRange = true
        }
    }

    private func preparedPanel(_ panel: Panel) -> Panel {
        var prepared = panel.resolvingSelectors(viewModel.dashboard?.templating?.list ?? [], selections: viewModel.selections)
        if panel.document["timeFrom"] == .string("now/d") {
            let zone = viewModel.dashboard?.document["timezone"]?.string ?? "browser"
            prepared.dayZone = zone == "browser" ? .current : TimeZone(identifier: zone)
        }
        return prepared
    }

    private func panelRow(_ row: PanelLayoutRow, layout: DashboardLayout) -> some View {
        let spacing: CGFloat = row.isNumberRow ? 12 : 16
        return HStack(alignment: .top, spacing: 0) {
            ForEach(0..<row.capacity, id: \.self) { index in
                Group {
                    if index < row.panels.count {
                        let panel = preparedPanel(row.panels[index])
                        PanelCardView(panel: panel, dashboardUID: viewModel.dashboardUID, timeRange: selectedTimeRange,
                            refreshID: refreshID, manualRefreshID: manualRefreshID, allowsNative: allowsNative, includeAnnotations: viewModel.dashboard?.hasNativeAnnotations ?? false,
                            variables: viewModel.variableParams, savesForWidget: viewModel.usesDefaultVariables, dashboardSlug: dashboardSlug, cache: panelCache, onExpand: { HapticManager.light(); selectedPanel = panel })
                            .id(panel.id)
                            #if DEBUG
                            .onGeometryChange(for: Bool.self) { geometry in
                                guard let bounds = geometry.bounds(of: .scrollView) else { return false }
                                let size = geometry.size
                                return size.width > 0 && size.height > 0 &&
                                    bounds.intersection(CGRect(origin: .zero, size: size)).height >= min(85, size.height * 0.42)
                            } action: { visible in
                                viewport.record(panel.id, visible: visible)
                            }
                            .onDisappear { viewport.record(panel.id, visible: false) }
                            #endif
                    } else {
                        Color.clear.frame(height: 0)
                    }
                }
                .frame(width: layout.panelWidth(at: index, capacity: row.capacity, spacing: spacing))
                if index < row.capacity - 1 {
                    Color.clear.frame(width: layout.gap(after: index, capacity: row.capacity, spacing: spacing), height: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func dashboardRows(layout: DashboardLayout) -> [PanelLayoutRow] {
        (viewModel.dashboard?.sections ?? []).flatMap { section in
            var rows = layoutRows(section.panels, layout: layout)
            if !rows.isEmpty {
                rows[0].startsSection = true
                rows[0].sectionTitle = section.title
            }
            return rows
        }
    }

    private func dashboardLayout(in geometry: GeometryProxy) -> DashboardLayout {
        if #available(iOS 27.1, *) {
            // Horizontal folds remain under the system ScrollView's handling.
            // For a book pose, keep each card entirely on one side of the fold.
            let division = geometry.reservedRegions(kind: .division).first {
                $0.frame.height > $0.frame.width
            }.map { region in
                region.frame.insetBy(dx: -max(region.margins.leading, region.margins.trailing), dy: 0)
            }
            return DashboardLayout(width: geometry.size.width, division: division)
        }
        return DashboardLayout(width: geometry.size.width)
    }

    private func layoutRows(_ panels: [Panel], layout: DashboardLayout) -> [PanelLayoutRow] {
        var rows: [PanelLayoutRow] = []
        var pending: [Panel] = []
        var previousCapacity = 0
        var previousNumberRow = false
        for panel in panels {
            let compact = panel.isNumberPanel || (panel.type == "gauge" && allowsNative && NativePanelConfiguration.supported(panel) != nil)
            let gauge = ["gauge", "bargauge"].contains(panel.type ?? "")
            let wide = ["table", "logs", "text", "geomap"].contains(panel.type ?? "") || (panel.gridPos?.w ?? 12) >= 18
            let capacity = layout.capacity(compact: compact, gauge: gauge, wide: wide, accessible: typeSize.isAccessibilitySize)
            if capacity != previousCapacity || compact != previousNumberRow || pending.count == capacity {
                if !pending.isEmpty {
                    rows.append(PanelLayoutRow(panels: pending, capacity: previousCapacity, isNumberRow: previousNumberRow))
                    pending = []
                }
            }
            pending.append(panel); previousCapacity = capacity; previousNumberRow = compact
        }
        if !pending.isEmpty { rows.append(PanelLayoutRow(panels: pending, capacity: previousCapacity, isNumberRow: previousNumberRow)) }
        return rows
    }
}

struct TimeRangeMenu: View {
    @Binding var selection: TimeRangeOption
    var body: some View {
        Menu {
            Picker("Time range", selection: $selection) {
                ForEach(TimeRangeOption.allCases) { option in Text(option.label).tag(option) }
            }
        } label: { HStack(spacing: 5) { Image(systemName: "clock"); Text(selection.label).font(.subheadline.monospacedDigit()) } }
        .accessibilityLabel("Time range, \(selection.label)")
    }
}

// MARK: - Time Range

enum TimeRangeOption: String, CaseIterable, Identifiable {
    case fiveMinutes = "now-5m"
    case fifteenMinutes = "now-15m"
    case thirtyMinutes = "now-30m"
    case oneHour = "now-1h"
    case threeHours = "now-3h"
    case sixHours = "now-6h"
    case twelveHours = "now-12h"
    case twentyFourHours = "now-24h"
    case twoDays = "now-2d"
    case sevenDays = "now-7d"
    case thirtyDays = "now-30d"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fiveMinutes: return "5m"
        case .fifteenMinutes: return "15m"
        case .thirtyMinutes: return "30m"
        case .oneHour: return "1h"
        case .threeHours: return "3h"
        case .sixHours: return "6h"
        case .twelveHours: return "12h"
        case .twentyFourHours: return "24h"
        case .twoDays: return "2d"
        case .sevenDays: return "7d"
        case .thirtyDays: return "30d"
        }
    }
}

private struct PanelLayoutRow: Identifiable {
    let panels: [Panel]
    let capacity: Int
    let isNumberRow: Bool
    var startsSection = false
    var sectionTitle: String?
    var id: [Int] { panels.map(\.id) }
}

// A rotation may move panels between rows before old rows disappear.
@MainActor private final class DashboardViewport {
    private var rows = Set<[Int]>()
    #if DEBUG
    private var onScreen = Set<Int>()
    func record(_ id: Int, visible: Bool) {
        if visible { onScreen.insert(id) } else { onScreen.remove(id) }
    }
    func isOnScreen(_ id: Int) -> Bool { onScreen.contains(id) && contains(id) }
    #endif

    func contains(_ panel: Int) -> Bool { rows.contains { $0.contains(panel) } }

    func show(_ row: [Int], cache: PanelSessionCache) {
        rows.insert(row)
        cache.setVisiblePanels(Set(rows.joined()))
    }

    func hide(_ row: [Int], cache: PanelSessionCache) {
        rows.remove(row)
        cache.setVisiblePanels(Set(rows.joined()))
    }
}
