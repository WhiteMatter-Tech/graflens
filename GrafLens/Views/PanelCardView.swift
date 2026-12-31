import SwiftUI
import WebKit

private struct BrowserLoginNeeded: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let next = nextValue()
        value = value || next
    }
}

// One prompt for the visible dashboard or its expanded panel.
struct WebPanelSignIn: ViewModifier {
    @Binding var showLogin: Bool
    @EnvironmentObject private var auth: WebAuthManager
    @State private var blocked = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(BrowserLoginNeeded.self) { blocked = $0 }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if blocked && !auth.isClearing {
                    HStack(spacing: 12) {
                        Label("Web panels need a Grafana login", systemImage: "person.badge.key")
                            .font(.subheadline)
                        Spacer(minLength: 0)
                        Button("Sign in") { showLogin = true }.buttonStyle(.borderedProminent)
                    }
                    .padding(.horizontal).padding(.vertical, 10).background(.regularMaterial)
                }
            }
            .sheet(isPresented: $showLogin) { GrafanaLoginView() }
    }
}

struct PanelCardView: View {
    @AppStorage(PanelLoadRequest.nativeOnlyKey) private var nativeOnly = false
    let panel: Panel
    let dashboardUID: String
    let timeRange: TimeRangeOption
    var refreshID = 0
    var manualRefreshID = 0
    var allowsNative = true
    var includeAnnotations = false
    var variables: [String: [String]] = [:]
    var savesForWidget = true
    let dashboardSlug: String?
    var expanded = false
    var onExpand: (() -> Void)?
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var webAuthManager: WebAuthManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var tileHeight = 108.0
    @ScaledMetric(relativeTo: .body) private var gaugeTileHeight = 130.0
    @ObservedObject private var model: PanelPresentationModel
    @ObservedObject private var webState: PanelWebState
    @State private var sharedImage: SharedPanelImage?
    @State private var isSharing = false
    @State private var shareError: String?
    @State private var showDetails = false

    private var isGaugeTile: Bool {
        panel.type == "gauge" && allowsNative && !model.forceGrafana && NativePanelConfiguration.supported(panel) != nil
    }
    private var isTile: Bool { (panel.isNumberPanel || isGaugeTile) && !expanded && !typeSize.isAccessibilitySize }
    private var compactHeight: CGFloat { isGaugeTile ? gaugeTileHeight : tileHeight }
    private var isListPreview: Bool { !expanded && ["table", "logs"].contains(panel.type ?? "") }
    private var showsCompactTrend: Bool {
        panel.options["graphMode"]?.string == "area" && Set(model.result?.series.first?.samples.compactMap(\.value) ?? []).count > 1
    }
    private var theme: String { colorScheme == .dark ? "dark" : "light" }
    private var embeddedURL: URL? { nativeOnly ? nil : model.webURL }
    private var rangeLabel: String {
        if case .events(let events) = model.result?.content, events.isSnapshot { return "Snapshot" }
        return panel.dayZone == nil ? timeRange.label : "Today"
    }
    init(panel: Panel, dashboardUID: String, timeRange: TimeRangeOption,
         refreshID: Int = 0, manualRefreshID: Int = 0, allowsNative: Bool = true, includeAnnotations: Bool = false,
         variables: [String: [String]] = [:], savesForWidget: Bool = true, dashboardSlug: String? = nil, expanded: Bool = false, cache: PanelSessionCache, onExpand: (() -> Void)? = nil) {
        self.dashboardSlug = dashboardSlug
        self.panel = panel.resolvingRange(timeRange.rawValue)
        self.dashboardUID = dashboardUID; self.timeRange = timeRange
        self.refreshID = refreshID; self.manualRefreshID = manualRefreshID
        self.allowsNative = allowsNative; self.includeAnnotations = includeAnnotations
        self.variables = variables; self.savesForWidget = savesForWidget; self.expanded = expanded; self.onExpand = onExpand
        let model = cache.model(for: panel.id)
        _model = ObservedObject(wrappedValue: model)
        _webState = ObservedObject(wrappedValue: model.webState)
    }

    private var identity: PanelLoadRequest {
        PanelLoadRequest(connectionID: connectionManager.activeConnection?.id, dashboardUID: dashboardUID,
            panel: panel.document, from: timeRange.rawValue, theme: theme, variables: variables,
            native: allowsNative && (!model.forceGrafana || nativeOnly), annotations: includeAnnotations,
            refreshID: refreshID, localRefresh: model.localRefresh, sessionRevision: webAuthManager.sessionRevision,
            organizationID: webAuthManager.organizationID, dashboardSlug: dashboardSlug,
            nativeOnly: nativeOnly, dayZone: panel.dayZone, manualRefreshID: manualRefreshID)
    }
    private var webHeight: CGFloat {
        if expanded { return 600 }
        switch panel.type {
        case "stat", "gauge", "bargauge": return 250
        case "table", "logs": return typeSize.isAccessibilitySize ? 300 : 180
        case "geomap", "heatmap": return 400
        case "timeseries", "graph": return 240
        default: return 320
        }
    }
    private var canShare: Bool { model.result != nil || (embeddedURL != nil && webState.loadedAt != nil && !webState.isLoading && webState.error == nil) }

    var body: some View {
        Group {
            if isTile { compactCard } else { regularCard }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.primary.opacity(0.06), lineWidth: 1))
        .preference(key: BrowserLoginNeeded.self, value: webState.needsSignIn && embeddedURL != nil)
        .task(id: identity) {
            model.load(identity, client: connectionManager.apiClient)
        }
        .onChange(of: model.result?.loadedAt) { _, date in
            if date != nil && !expanded { cacheNativeSnapshot() }
        }
        .sheet(item: $sharedImage) { ShareSheetView(items: [$0.image]) }
        .alert("Couldn't share this panel", isPresented: Binding(get: { shareError != nil }, set: { if !$0 { shareError = nil } })) {
            Button("OK") { shareError = nil }
        } message: { Text(shareError ?? "") }
        .sheet(isPresented: $showDetails) {
            NavigationStack {
                Form {
                    Section("Panel") {
                        LabeledContent("Title", value: panel.displayTitle)
                        LabeledContent("Type", value: panel.type ?? "Unknown")
                        LabeledContent("Rendering", value: model.result != nil ? "Native" :
                            (embeddedURL != nil ? "Grafana" : (model.error == nil ? "Loading" : "Unavailable")))
                        LabeledContent("Time range", value: rangeLabel)
                        if let date = model.result?.loadedAt ?? webState.loadedAt {
                            LabeledContent(model.result == nil ? "Page loaded" : "Updated", value: date.formatted())
                        }
                    }
                    if let description = panel.description, !description.isEmpty {
                        Section("Description") { Text(description) }
                    }
                    if let result = model.result, !result.series.isEmpty {
                        Section("Series") {
                            ForEach(result.series) { series in Text(series.name).font(.callout) }
                        }
                    }
                    if let error = model.error ?? webState.error {
                        Section("Loading error") { Text(error) }
                    }
                    if let reason = model.fallbackReason {
                        Section("Rendering details") { Text(reason).foregroundStyle(.secondary) }
                    }
                }
                .navigationTitle("Panel details").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showDetails = false } } }
            }
        }
    }

    private var panelActions: some View {
        Menu {
            if let onExpand { Button(action: onExpand) { Label("Expand panel", systemImage: "arrow.up.left.and.arrow.down.right") } }
            Button { Task { await share() } } label: { Label("Share image", systemImage: "square.and.arrow.up") }
                .disabled(!canShare || isSharing)
            Button { model.localRefresh += 1 } label: { Label("Refresh panel", systemImage: "arrow.clockwise") }
            if !nativeOnly && allowsNative && NativePanelConfiguration.supported(panel) != nil {
                Toggle("Use Grafana rendering", isOn: $model.forceGrafana)
            }
            if let result = model.result, let origin = connectionManager.activeConnection?.baseURL {
                let links = (panel.document["links"]?.array ?? []).compactMap {
                    NativePanelLinks.destination($0, origin: origin, from: result.from, to: result.to)
                }
                ForEach(links.indices, id: \.self) { index in
                    Link(destination: links[index].url) { Label(links[index].title, systemImage: "link") }
                }
            }
            Button { showDetails = true } label: { Label("Panel details", systemImage: "info.circle") }
            Button { openOriginal() } label: { Label("Open in browser", systemImage: "safari") }
        } label: {
            Group {
                if isSharing { ProgressView().controlSize(.small) }
                else { Image(systemName: "ellipsis") }
            }
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Actions for \(panel.displayTitle)")
    }

    private var regularCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if embeddedURL == nil || expanded {
                HStack(alignment: .center, spacing: 4) {
                    if embeddedURL == nil {
                        Text(panel.displayTitle).font(.headline).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(rangeLabel).font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    panelActions
                    if let onExpand {
                        Button(action: onExpand) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Expand \(panel.displayTitle)")
                    }
                }
                .tint(.secondary).padding(.horizontal, 12).padding(.top, 2)
            }

            if let result = model.result, let config = model.configuration {
                nativeContent(result: result, config: config, overview: !expanded)
            } else if let url = embeddedURL {
                ZStack {
                    GrafanaPanelWebView(url: url, requestID: model.requestID, webAuthManager: webAuthManager, state: webState)
                        .id(model.requestID)
                    if webState.isLoading {
                        ProgressView("Loading panel…").padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                    if let error = webState.error {
                        VStack(spacing: 8) {
                            Text(error).font(.callout).multilineTextAlignment(.center).lineLimit(expanded ? nil : 3)
                            if !webState.needsSignIn { Button("Try again") { model.localRefresh += 1 }.buttonStyle(.bordered) }
                        }
                        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(.secondarySystemGroupedBackground))
                    }
                }
                .frame(height: webHeight)
            } else if let error = model.error {
                ContentUnavailableView {
                    Label("Unable to load panel", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try again") { model.localRefresh += 1 }
                    if nativeOnly { Button("Open in browser") { openOriginal() } }
                }.frame(minHeight: 180)
            } else {
                ProgressView("Loading readings…").frame(maxWidth: .infinity, minHeight: 180)
            }

            if embeddedURL != nil && !expanded {
                HStack {
                    if let onExpand {
                        Button(action: onExpand) {
                            Label(isListPreview ? (panel.type == "logs" ? "View logs" : "View all rows") : "Expand panel",
                                  systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption.weight(.medium)).frame(minHeight: 44)
                        }
                    }
                    Spacer(minLength: 0)
                    panelActions
                }
                .padding(.leading, 12).padding(.trailing, 4).tint(.secondary)
            }
            if expanded {
                HStack(spacing: 6) {
                    Image(systemName: "clock").font(.caption2)
                    if let date = model.result?.loadedAt ?? webState.loadedAt {
                        Text("\(model.result == nil ? "Page loaded" : "Updated") \(date.formatted(date: .omitted, time: .shortened))")
                    } else { Text("Waiting for panel") }
                    Spacer()
                    Text(rangeLabel)
                }
                .font(.caption2).foregroundStyle(.secondary)
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
    }

    private var compactCard: some View {
        ZStack {
            if let url = embeddedURL {
                GeometryReader { geometry in
                    // Fit the complete Grafana viewport; preserve plugin formatting,
                    // value mappings, and threshold colors instead of scraping values.
                    GrafanaPanelWebView(url: url, requestID: model.requestID,
                        webAuthManager: webAuthManager, state: webState)
                        .id(model.requestID)
                        .frame(width: geometry.size.width / 0.7, height: geometry.size.height / 0.7)
                        .scaleEffect(0.7, anchor: .topLeading)
                }
                .clipped().allowsHitTesting(false).accessibilityHidden(true)
                if webState.isLoading { ProgressView().accessibilityLabel("Loading \(panel.displayTitle)") }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(panel.displayTitle).font(.subheadline.weight(.medium)).lineLimit(2)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .padding(.leading, 12).padding(.trailing, 40)
                    if let result = model.result, let config = model.configuration {
                        Group {
                            if config.kind == "gauge" {
                                NativeGaugePanel(result: result, configuration: config, compact: true)
                            } else {
                                NativeStatPanel(result: result, configuration: config, compact: true, showsTrend: showsCompactTrend)
                            }
                        }
                        .frame(maxHeight: .infinity)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                            .accessibilityLabel("Loading \(panel.displayTitle)")
                    }
                }
                if let result = model.result, let config = model.configuration, !config.statColorMode.usesBackground {
                    let value = result.statValue(configuration: config)
                    HStack { Capsule().fill(ChartPalette.statColor(value, configuration: config)).frame(width: 3, height: 24); Spacer() }
                        .padding(.leading, 1).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            if model.error != nil || webState.error != nil {
                compactFailure
            } else if let onExpand {
                Button(action: onExpand) { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Expand \(panel.displayTitle)")
                    .accessibilityValue(compactAccessibilityValue)
            }
        }
        .frame(height: compactHeight)
        .overlay(alignment: embeddedURL == nil ? .topTrailing : .bottomTrailing) {
            panelActions
                .background {
                    if embeddedURL != nil {
                        Circle().fill(.regularMaterial).frame(width: 28, height: 28)
                    }
                }
                .tint(.secondary)
        }
    }

    private var compactAccessibilityValue: String {
        guard let result = model.result, let config = model.configuration else { return "Grafana panel. Open to inspect readings." }
        return result.statAccessibilityValue(configuration: config)
    }

    private var compactFailure: some View {
        VStack(spacing: 4) {
            Text(panel.displayTitle).font(.caption.weight(.medium)).lineLimit(1)
            if webState.needsSignIn {
                Label("Sign-in needed", systemImage: "lock").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Try again") { model.localRefresh += 1 }
                    .font(.caption).frame(minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemGroupedBackground))
    }

    @ViewBuilder private func nativeContent(result: NativePanelResult, config: NativePanelConfiguration, overview: Bool = false) -> some View {
        switch result.content {
        case .timeline(let timeline): NativeTimelineView(timeline: timeline, expanded: !overview)
        case .markdown(let markdown): NativeMarkdownView(markdown: markdown)
        case .table(let table): NativeTableView(table: table, expanded: !overview)
        case .matrix(let matrix): NativeMatrixView(matrix: matrix, expanded: !overview)
        case .events(let events): NativeEventsView(events: events, expanded: !overview, loadedAt: result.loadedAt)
        case .metrics: nativeMetrics(result: result, config: config, overview: overview)
        }
    }

    @ViewBuilder private func nativeMetrics(result: NativePanelResult, config: NativePanelConfiguration, overview: Bool) -> some View {
        switch config.kind {
        case "bargauge": NativeBarGaugePanel(result: result, configuration: config, origin: connectionManager.activeConnection?.baseURL)
        case "stat" where config.isMultiStat:
            NativeStatGroupView(result: result, configuration: config)
        case "stat": NativeStatPanel(result: result, configuration: config)
        case "gauge": NativeGaugePanel(result: result, configuration: config)
        default: NativeTimeSeriesPanel(title: panel.displayTitle, result: result, configuration: config, compact: overview,
                                      onExpand: onExpand, origin: connectionManager.activeConnection?.baseURL)
        }
    }

    @MainActor private func share() async {
        guard !isSharing, let connectionID = connectionManager.activeConnection?.id else { return }
        let requestIdentity = identity
        isSharing = true
        defer { isSharing = false }
        do {
            let image: UIImage
            if let result = model.result, let config = model.configuration {
                let content = VStack(alignment: .leading, spacing: 0) {
                    Text(panel.displayTitle).font(.title3.bold()).padding(20)
                    nativeContent(result: result, config: config)
                    Text("\(rangeLabel) · \(result.loadedAt.formatted())").font(.caption).foregroundStyle(.secondary).padding(20)
                }
                .frame(width: 700).background(Color(.systemBackground)).environment(\.colorScheme, colorScheme)
                let renderer = ImageRenderer(content: content)
                renderer.scale = 2
                guard let rendered = renderer.uiImage else { throw GrafanaAPIError.invalidResponse }
                image = rendered
            } else {
                image = try await webState.snapshot()
            }
            guard requestIdentity == identity, !Task.isCancelled else { return }
            if savesForWidget, let data = image.jpegData(compressionQuality: 0.9) {
                SharedDataManager.savePanelSnapshot(connectionID: connectionID, dashboardUID: dashboardUID,
                    panelID: panel.id, from: timeRange.rawValue, theme: theme, imageData: data)
            }
            sharedImage = SharedPanelImage(image: image)
        } catch { shareError = "Wait for the panel to finish loading, then try again. \(error.localizedDescription)" }
    }


    @MainActor private func cacheNativeSnapshot() {
        // The widget has no variable picker. Never show a filtered result for
        // the default query, or substitute one series of a multi-series panel.
        guard savesForWidget, let result = model.result, let config = model.configuration,
              case .metrics = result.content,
              let connectionID = connectionManager.activeConnection?.id else { return }
        let content = VStack(alignment: .leading, spacing: 0) {
            Text(panel.displayTitle).font(.headline).padding(16)
            nativeContent(result: result, config: config, overview: true)
        }
        .frame(width: 500).background(Color(.systemBackground)).environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let data = renderer.uiImage?.jpegData(compressionQuality: 0.85) else { return }
        SharedDataManager.savePanelSnapshot(connectionID: connectionID, dashboardUID: dashboardUID,
            panelID: panel.id, from: timeRange.rawValue, theme: "dark", imageData: data)
    }

    private func openOriginal() {
        Task {
            guard let client = connectionManager.apiClient else { return }
            let organization = await client.panelOrganizationID(browser: webAuthManager.organizationID)
            guard let url = await client.panelEmbedURL(dashboardUID: dashboardUID, panelID: panel.id,
                from: timeRange.rawValue, theme: theme, variables: variables,
                organizationID: organization, dashboardSlug: dashboardSlug),
                client.connectionID == connectionManager.activeConnection?.id else { return }
            await UIApplication.shared.open(url)
        }
    }
}

struct SharedPanelImage: Identifiable { let id = UUID(); let image: UIImage }
struct ShareSheetView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Pause the optional native refresh timer while covered or in the background.
struct PanelRefresh: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let interval: DashboardRefresh
    let covered: Bool
    let refresh: @MainActor () async -> Void

    func body(content: Content) -> some View {
        let active = phase == .active && !covered
        content
            .task(id: active ? interval : .off) {
                guard active, interval != .off else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(interval.rawValue)) } catch { return }
                    guard !Task.isCancelled else { return }
                    await refresh()
                }
            }
    }
}

struct PanelFullScreenView: View {
    @AppStorage(PanelLoadRequest.nativeOnlyKey) private var nativeOnly = false
    let dashboardSlug: String?
    @State private var showLogin = false
    let panel: Panel
    let dashboardUID: String
    let panels: [Panel]
    let allowsNative: Bool
    let includeAnnotations: Bool
    let variables: [String: [String]]
    let savesForWidget: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var timeRange: TimeRangeOption
    @State private var currentIndex: Int
    // A separate surface must never reparent the dashboard's live WKWebView.
    @StateObject private var panelCache = PanelSessionCache()
    @State private var refreshID = 0
    @State private var manualRefreshID = 0
    @State private var showAnnotation = false
    let refresh: DashboardRefresh
    init(panel: Panel, dashboardUID: String, timeRange: TimeRangeOption, panels: [Panel] = [], allowsNative: Bool = true, includeAnnotations: Bool = false, variables: [String: [String]] = [:], savesForWidget: Bool = true, dashboardSlug: String? = nil, refresh: DashboardRefresh) {
        self.refresh = refresh
        self.dashboardSlug = dashboardSlug
        self.panel = panel; self.dashboardUID = dashboardUID; self.panels = panels; self.allowsNative = allowsNative; self.includeAnnotations = includeAnnotations
        self.variables = variables; self.savesForWidget = savesForWidget
        _timeRange = State(initialValue: timeRange)
        _currentIndex = State(initialValue: panels.firstIndex(where: { $0.id == panel.id }) ?? 0)
    }
    // A refresh can shorten the dashboard while this is open.
    private var currentPanel: Panel { panels.indices.contains(currentIndex) ? panels[currentIndex] : panels.last ?? panel }
    var body: some View {
        NavigationStack {
            ScrollView {
                PanelCardView(panel: currentPanel, dashboardUID: dashboardUID, timeRange: timeRange, refreshID: refreshID, manualRefreshID: manualRefreshID, allowsNative: allowsNative, includeAnnotations: includeAnnotations, variables: variables, savesForWidget: savesForWidget, dashboardSlug: dashboardSlug, expanded: true, cache: panelCache)
                    .id(currentPanel.id).padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(currentPanel.displayTitle).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { TimeRangeMenu(selection: $timeRange) }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { manualRefreshID += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        Button { showAnnotation = true } label: { Label("Add annotation", systemImage: "note.text.badge.plus") }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Panel actions")
                }
                if panels.count > 1 {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button { currentIndex = min(currentIndex, panels.count) - 1 } label: { Label("Previous", systemImage: "chevron.left") }.disabled(currentIndex == 0)
                        Spacer()
                        Text("\(min(currentIndex + 1, panels.count)) of \(panels.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Button { currentIndex += 1 } label: { Label("Next", systemImage: "chevron.right") }.disabled(currentIndex >= panels.count - 1)
                    }
                }
            }
            .modifier(WebPanelSignIn(showLogin: $showLogin))
            .onChange(of: nativeOnly) { _, enabled in
                if enabled { panelCache.discardBrowserSessions() }
            }
            .sheet(isPresented: $showAnnotation) { CreateAnnotationView(dashboardUID: dashboardUID, panelId: currentPanel.id) }
        }
        .modifier(PanelRefresh(interval: refresh, covered: showLogin || showAnnotation) { refreshID += 1 })
    }
}
