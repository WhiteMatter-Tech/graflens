import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Widget Entry

struct PanelWidgetEntry: TimelineEntry {
    let date: Date
    let dashboardTitle: String
    let panelTitle: String
    let panelImageData: Data?
    let connectionName: String?
    let isPlaceholder: Bool
    var reading: String?

    static var placeholder: PanelWidgetEntry {
        PanelWidgetEntry(
            date: Date(),
            dashboardTitle: "Dashboard",
            panelTitle: "Panel",
            panelImageData: nil,
            connectionName: "Grafana",
            isPlaceholder: true
        )
    }

    static var unconfigured: PanelWidgetEntry {
        PanelWidgetEntry(
            date: Date(),
            dashboardTitle: "",
            panelTitle: "Tap to configure",
            panelImageData: nil,
            connectionName: nil,
            isPlaceholder: false
        )
    }
}

// MARK: - App Intent Configuration

struct DashboardEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Dashboard")
    static var defaultQuery = DashboardEntityQuery()

    var id: String
    var title: String
    var connectionID: UUID? { UUID(uuidString: String(id.split(separator: ":").first ?? "")) }
    var dashboardUID: String { id.components(separatedBy: "::").dropFirst().joined(separator: "::") }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

struct DashboardEntityQuery: EntityQuery {
    static func identifier(_ uid: String) -> String {
        "\(SharedDataManager.loadActiveConnection()?.id.uuidString ?? "none")::\(uid)"
    }
    func entities(for identifiers: [String]) async throws -> [DashboardEntity] {
        let dashboards = SharedDataManager.loadCachedDashboards()
        return identifiers.map { uid in
            if let dash = dashboards.first(where: { Self.identifier($0.uid) == uid }) {
                return DashboardEntity(id: uid, title: dash.title)
            }
            return DashboardEntity(id: uid, title: uid)
        }
    }

    func suggestedEntities() async throws -> [DashboardEntity] {
        if let connection = SharedDataManager.loadActiveConnection() {
            let client = GrafanaAPIClient(connection: connection)
            if let results = try? await client.searchDashboards() {
                guard SharedDataManager.loadActiveConnection()?.id == connection.id else { return [] }
                SharedDataManager.cacheDashboardList(results, connectionID: connection.id)
                return results.map { DashboardEntity(id: Self.identifier($0.uid), title: $0.title) }
            }
        }
        let cached = SharedDataManager.loadCachedDashboards()
        return cached.map { DashboardEntity(id: Self.identifier($0.uid), title: $0.title) }
    }
}

struct PanelEntity: AppEntity {
    static var typeDisplayRepresentation = TypeDisplayRepresentation(name: "Panel")
    static var defaultQuery = PanelEntityQuery()

    var id: String
    var title: String
    var dashboardUID: String
    var panelID: Int

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

struct PanelEntityQuery: EntityQuery {
    static let separator = "::"

    @IntentParameterDependency<SelectPanelIntent>(
        \.$dashboard
    )
    var dashboardDependency

    func entities(for identifiers: [String]) async throws -> [PanelEntity] {
        var results: [PanelEntity] = []
        for identifier in identifiers {
            guard let range = identifier.range(of: Self.separator, options: .backwards) else { continue }
            let scopedDashboard = String(identifier[..<range.lowerBound])
            let parts = scopedDashboard.components(separatedBy: Self.separator)
            guard let first = parts.first, UUID(uuidString: first) == SharedDataManager.loadActiveConnection()?.id else { continue }
            let dashUID = parts.dropFirst().joined(separator: Self.separator)
            guard let panelID = Int(identifier[range.upperBound...]) else { continue }
            let panels = SharedDataManager.loadCachedPanels(dashboardUID: dashUID)
            let title = panels.first(where: { $0.id == panelID })?.title ?? "Panel \(panelID)"
            results.append(PanelEntity(id: identifier, title: title, dashboardUID: dashUID, panelID: panelID))
        }
        return results
    }

    func suggestedEntities() async throws -> [PanelEntity] {
        if let dashboard = dashboardDependency?.dashboard {
            guard let connection = SharedDataManager.loadActiveConnection(),
                  dashboard.connectionID == connection.id else { return [] }
            let uid = dashboard.dashboardUID
            let client = GrafanaAPIClient(connection: connection)
            if let result = try? await client.getDashboard(uid: uid) {
                let info = result.dashboard.allPanels.filter(\.isVisualization).map {
                    PanelInfo(id: $0.id, title: $0.displayTitle, type: $0.type,
                              datasourceUID: nil, datasourceType: nil, targets: nil)
                }
                SharedDataManager.cachePanelList(dashboardUID: uid, panels: info, connectionID: connection.id)
            }
            guard SharedDataManager.loadActiveConnection()?.id == connection.id else { return [] }
            let panels = SharedDataManager.loadCachedPanels(dashboardUID: uid, connectionID: connection.id)
            return panels.map { panel in
                PanelEntity(
                    id: "\(dashboard.id)\(Self.separator)\(panel.id)",
                    title: panel.title,
                    dashboardUID: dashboard.dashboardUID,
                    panelID: panel.id
                )
            }
        }
        return []
    }
}

struct SelectPanelIntent: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "Select Panel"
    static var description = IntentDescription("Choose a Grafana panel to display")

    @Parameter(title: "Dashboard")
    var dashboard: DashboardEntity?

    @Parameter(title: "Panel")
    var panel: PanelEntity?

    @Parameter(title: "Time Range", default: "6h")
    var timeRange: String?
}

// MARK: - Timeline Provider

struct PanelWidgetProvider: AppIntentTimelineProvider {
    typealias Entry = PanelWidgetEntry
    typealias Intent = SelectPanelIntent

    func placeholder(in context: Context) -> PanelWidgetEntry {
        .placeholder
    }

    func snapshot(for configuration: SelectPanelIntent, in context: Context) async -> PanelWidgetEntry {
        await buildEntry(for: configuration, family: context.family)
    }

    func timeline(for configuration: SelectPanelIntent, in context: Context) async -> Timeline<PanelWidgetEntry> {
        let entry = await buildEntry(for: configuration, family: context.family)
        let nextUpdate = Calendar.current.date(byAdding: .minute, value: 15, to: Date())!
        return Timeline(entries: [entry], policy: .after(nextUpdate))
    }

    private func buildEntry(for configuration: SelectPanelIntent, family: WidgetFamily) async -> PanelWidgetEntry {
        guard let connection = SharedDataManager.loadActiveConnection() else {
            return .unconfigured
        }

        guard let panel = configuration.panel,
              let dashboard = configuration.dashboard,
              dashboard.connectionID == connection.id,
              panel.id.hasPrefix(connection.id.uuidString + "::"),
              panel.dashboardUID == dashboard.dashboardUID else {
            return .unconfigured
        }

        let from = "now-\(configuration.timeRange ?? "6h")"
        let client = GrafanaAPIClient(connection: connection)
        var reading: String?
        var readingDate: Date?
        var isChart = false
        if let detail = try? await client.getDashboard(uid: panel.dashboardUID).dashboard,
           detail.allowsNativeRendering,
           let definition = detail.allPanels.first(where: { $0.id == panel.panelID }),
           let format = NativePanelConfiguration.supported(definition),
           let result = try? await client.queryNativePanel(definition, from: from) {
            reading = result.widgetReading(configuration: format)
            readingDate = result.widgetReadingDate(configuration: format)
            isChart = format.kind == "timeseries"
        }
        guard SharedDataManager.loadActiveConnection()?.id == connection.id else { return .unconfigured }
        // A chart is more useful than its last value, so use the value only without an image.
        let wantsImage = reading == nil || isChart
        let snapshot = wantsImage ? SharedDataManager.loadPanelSnapshot(
            connectionID: connection.id, dashboardUID: panel.dashboardUID,
            panelID: panel.panelID, from: from, theme: "dark"
        ) : nil
        var imageData = snapshot?.imageData
        if wantsImage && imageData == nil {
            let (width, height): (Int, Int) = {
                switch family {
                case .systemSmall:  return (400, 400)
                case .systemMedium: return (800, 400)
                case .systemLarge:  return (800, 800)
                default:            return (800, 400)
                }
            }()
            imageData = await client.renderedPanelImage(
                dashboardUID: panel.dashboardUID,
                panelID: panel.panelID,
                width: width, height: height,
                from: from, to: "now"
            )
        }

        guard SharedDataManager.loadActiveConnection()?.id == connection.id else { return .unconfigured }
        if imageData != nil { reading = nil }
        return PanelWidgetEntry(
            date: snapshot?.capturedAt ?? (reading == nil ? nil : readingDate) ?? Date(),
            dashboardTitle: dashboard.title,
            panelTitle: panel.title,
            panelImageData: imageData,
            connectionName: connection.displayName,
            isPlaceholder: false,
            reading: reading
        )
    }

}

// MARK: - Widget Views

struct PanelWidgetView: View {
    var entry: PanelWidgetEntry
    @Environment(\.widgetFamily) var family

    var body: some View {
        if entry.isPlaceholder {
            placeholderView
        } else if entry.connectionName == nil {
            unconfiguredView
        } else {
            configuredView
        }
    }

    private var configuredView: some View {
        Group {
            if let reading = entry.reading {
                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.panelTitle).font(.caption.bold()).lineLimit(2)
                    Text(reading).font(.title.bold().monospacedDigit()).foregroundStyle(.orange)
                        .lineLimit(1).minimumScaleFactor(0.5)
                    Text(entry.date, style: .time).font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding()
            } else if let imageData = entry.panelImageData,
               let uiImage = UIImage(data: imageData) {
                // Full-bleed panel image — looks exactly like Grafana.
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay(alignment: .bottomTrailing) {
                        Text(entry.date, style: .time).font(.caption2.monospacedDigit())
                            .padding(5).background(.regularMaterial, in: Capsule()).padding(6)
                    }
            } else {
                VStack(spacing: 6) {
                    Text(entry.panelTitle)
                        .font(.caption.bold())
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Image(systemName: "chart.bar.xaxis.ascending")
                        .font(.system(size: family == .systemSmall ? 32 : 44))
                        .foregroundStyle(.orange)

                    Text(entry.dashboardTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Text("Open the panel in GrafLens, share a dark-mode panel image, or enable Grafana image rendering.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(8)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var unconfiguredView: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.bar.xaxis.ascending")
                .font(.title)
                .foregroundStyle(.orange)
            Text("Tap to configure")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Select a Grafana panel")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var placeholderView: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(.secondary.opacity(0.3))
                    .frame(width: 80, height: 12)
                Spacer()
            }
            Spacer()
            RoundedRectangle(cornerRadius: 6)
                .fill(.secondary.opacity(0.15))
            HStack {
                RoundedRectangle(cornerRadius: 3)
                    .fill(.secondary.opacity(0.2))
                    .frame(width: 60, height: 10)
                Spacer()
            }
        }
        .padding()
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

// MARK: - Widget Definition

struct GrafLensPanelWidget: Widget {
    let kind = "GrafLensPanelWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: kind,
            intent: SelectPanelIntent.self,
            provider: PanelWidgetProvider()
        ) { entry in
            PanelWidgetView(entry: entry)
        }
        .configurationDisplayName("Grafana Panel")
        .description("Display a Grafana dashboard panel on your home screen.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

// MARK: - Widget Bundle

@main
struct GrafLensWidgetBundle: WidgetBundle {
    var body: some Widget {
        GrafLensPanelWidget()
        #if GRAFLENS_ENABLE_POWER_WIDGET
        FleetPowerWidget()
        #endif
        #if GRAFLENS_ENABLE_BANDWIDTH_WIDGET
        BandwidthWidget()
        #endif
    }
}

private struct ReadingEntry<Reading: WidgetReading>: TimelineEntry {
    let date: Date
    let reading: Reading?
    var cached = false
    var message: String?

    static func resolve(_ live: Reading?, key: String, unavailable: String) -> Self {
        let now = Date()
        if let live, live.isUsable(at: now) {
            if let data = try? JSONEncoder().encode(live) { UserDefaults.standard.set(data, forKey: key) }
            return Self(date: now, reading: live)
        }
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(Reading.self, from: data), saved.isUsable(at: now) {
            return Self(date: now, reading: saved, cached: true)
        }
        return Self(date: now, reading: nil, message: unavailable)
    }

    func timeline(unavailable: String) -> Timeline<Self> {
        let schedule = WidgetFreshness.schedule(for: reading, cached: cached, now: date)
        let entries = schedule.map { step -> Self in
            switch step.phase {
            case .current: return self
            case .cached: return Self(date: step.date, reading: reading, cached: true)
            case .unavailable: return Self(date: step.date, reading: nil, message: message ?? unavailable)
            }
        }
        return Timeline(entries: entries, policy: .after(date.addingTimeInterval(WidgetFreshness.reloadInterval)))
    }
}

private typealias PowerEntry = ReadingEntry<FleetPower>

private struct FleetProvider: TimelineProvider {
    private let unavailable = "Power unavailable. Open GrafLens."

    func placeholder(in context: Context) -> PowerEntry {
        let now = Date()
        let samples = (0...288).map { i in
            NativeSample(timestamp: now.addingTimeInterval(Double(i - 288) * 300),
                         value: 580 + 95 * sin(Double(i) / 13) + 32 * cos(Double(i) / 2))
        }
        let demo = NativePanelResult(series: [NativeSeries(id: "example", name: "Example", samples: samples)],
                                     from: now.addingTimeInterval(-FleetPower.day), to: now, loadedAt: now)
        return PowerEntry(date: now, reading: FleetPower(instant: demo, history: demo))
    }

    func getSnapshot(in context: Context, completion: @escaping (PowerEntry) -> Void) {
        if context.isPreview { completion(placeholder(in: context)); return }
        Task { completion(await load()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PowerEntry>) -> Void) {
        Task {
            let entry = await load()
            completion(entry.timeline(unavailable: unavailable))
        }
    }

    private func load() async -> PowerEntry {
        guard let source = FleetSource.configured else {
            return PowerEntry(date: Date(), reading: nil, message: "Configure the power panels in the build settings.")
        }
        guard let connection = SharedDataManager.loadActiveConnection() else {
            return PowerEntry(date: Date(), reading: nil, message: "Unlock and connect in GrafLens.")
        }
        let key = "fleet.v1.\(connection.id).\(source.uid).\(source.stat).\(source.history)"
        let client = GrafanaAPIClient(connection: connection, timeout: 8)
        let live = try? await source.read(using: client)
        guard SharedDataManager.loadActiveConnection()?.id == connection.id else {
            return PowerEntry(date: Date(), reading: nil, message: "Connection changed. Open GrafLens.")
        }
        return PowerEntry.resolve(live, key: key, unavailable: unavailable)
    }
}

private struct FleetPowerWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FleetPower", provider: FleetProvider()) { entry in
            FleetPowerView(power: entry.reading, cached: entry.cached, message: entry.message)
                .widgetURL(WidgetLink.fleetPower.url)
                .containerBackground(FleetPowerView.background, for: .widget)
        }
        .configurationDisplayName("Power")
        .description("Total metered power in watts and the last 24 hours of readings.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private typealias BandwidthEntry = ReadingEntry<Bandwidth>

private struct BandwidthProvider: TimelineProvider {
    private let unavailable = "Bandwidth unavailable. Open GrafLens."

    func placeholder(in context: Context) -> BandwidthEntry {
        let now = Date()
        func demo(_ name: String, factor: Double, phase: Double) -> NativeSeries {
            let samples = (0...288).map { i in
                let t = Double(i)
                let value = 2 + sin(t / 9) + 10 * pow(abs(cos(t / 23 + phase)), 12) + cos(t / 2)
                return NativeSample(timestamp: now.addingTimeInterval((t - 288) * 300), value: factor * value)
            }
            return NativeSeries(id: name, name: name, samples: samples)
        }
        let rx = demo("Receive", factor: 4e6, phase: 0.1)
        let tx = demo("Transmit", factor: 1.4e6, phase: 1.8)
        func instant(_ line: NativeSeries) -> NativePanelResult {
            let last = NativeSeries(id: line.id, name: line.name, samples: Array(line.samples.suffix(1)))
            return NativePanelResult(series: [last], from: now, to: now, loadedAt: now)
        }
        let history = NativePanelResult(series: [rx, tx], from: now.addingTimeInterval(-Bandwidth.day),
                                        to: now, loadedAt: now)
        return BandwidthEntry(date: now, reading: Bandwidth(download: instant(rx), upload: instant(tx), history: history))
    }

    func getSnapshot(in context: Context, completion: @escaping (BandwidthEntry) -> Void) {
        if context.isPreview { completion(placeholder(in: context)); return }
        Task { completion(await load()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BandwidthEntry>) -> Void) {
        Task {
            let entry = await load()
            completion(entry.timeline(unavailable: unavailable))
        }
    }

    private func load() async -> BandwidthEntry {
        guard let source = BandwidthSource.configured else {
            return BandwidthEntry(date: Date(), reading: nil, message: "Configure the bandwidth panel in the build settings.")
        }
        guard let connection = SharedDataManager.loadActiveConnection() else {
            return BandwidthEntry(date: Date(), reading: nil, message: "Unlock and connect in GrafLens.")
        }
        let key = "bandwidth.v1.\(connection.id).\(source.uid).\(source.panelID)"
        let client = GrafanaAPIClient(connection: connection, timeout: 8)
        let live = try? await source.read(using: client)
        guard SharedDataManager.loadActiveConnection()?.id == connection.id else {
            return BandwidthEntry(date: Date(), reading: nil, message: "Connection changed. Open GrafLens.")
        }
        return BandwidthEntry.resolve(live, key: key, unavailable: unavailable)
    }
}

private struct BandwidthWidget: Widget {

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Bandwidth", provider: BandwidthProvider()) { entry in
            BandwidthWidgetContent(entry: entry)
                .widgetURL(WidgetLink.bandwidth.url)
                .containerBackground(FleetPowerView.background, for: .widget)
        }
        .configurationDisplayName(BandwidthView.title)
        .description("Download and upload rates in bits per second with 24 hours of history.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

private struct BandwidthWidgetContent: View {
    @Environment(\.widgetFamily) private var family
    let entry: BandwidthEntry

    var body: some View {
        BandwidthView(reading: entry.reading, cached: entry.cached, message: entry.message, family: family)
    }
}
