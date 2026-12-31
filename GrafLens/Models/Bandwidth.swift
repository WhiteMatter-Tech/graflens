import Foundation

/// A single time series panel defines both rates, including averaging and freshness.
struct BandwidthSource {
    let uid: String
    let panelID: Int

    static var configured: Self? {
        configured(settings: Bundle.main.infoDictionary ?? [:])
    }

    static func configured(settings: [String: Any]) -> Self? {
        guard let destination = WidgetLink.bandwidth.destination(settings: settings),
            let raw = settings["BandwidthPanel"] as? String,
            let id = Int(raw), id > 0
        else { return nil }
        return Self(uid: destination.uid, panelID: id)
    }

    struct Queries {
        let history: Panel
        let download: Panel
        let upload: Panel

        init(_ panel: Panel) throws {
            guard panel.type == "timeseries", panel.fieldDefaults["unit"]?.string == "bps",
                var fields = panel.document["fieldConfig"]?.object,
                let targets = panel.document["targets"]?.array, targets.count == 2,
                let rx = targets.first(where: { $0["legendFormat"]?.string == "Receive" })?.object,
                let tx = targets.first(where: { $0["legendFormat"]?.string == "Transmit" })?.object,
                let a = rx["refId"]?.string, let b = tx["refId"]?.string, !a.isEmpty, !b.isEmpty, a != b,
                targets.allSatisfy({
                    $0["hide"]?.bool != true && $0["range"]?.bool != false && $0["instant"]?.bool != true
                        && $0["expr"]?.string?.isEmpty == false
                })
            else { throw NativePanelError.unsupported }

            // Ignore navigation macros and line colors, never data transformations or units.
            for override in fields["overrides"]?.array ?? [] {
                guard let properties = override["properties"]?.array,
                    properties.allSatisfy({ $0["id"]?.string == "color" })
                else {
                    throw NativePanelError.unsupported
                }
            }
            fields["overrides"] = .array([])
            var doc = panel.document
            doc.removeValue(forKey: "links")
            doc["fieldConfig"] = .object(fields)
            let chart = Panel(document: doc)
            guard NativePanelConfiguration.supported(chart) != nil else { throw NativePanelError.unsupported }
            history = chart
            // Evaluate the saved expressions at now, independently of the 24h graph's coarser step.
            func instant(_ target: [String: JSONValue]) -> Panel {
                var query = target
                query["instant"] = .bool(true)
                query["range"] = .bool(false)
                var stat = doc
                stat["type"] = .string("stat")
                // A chart palette is not a stat color mode. Only the validated unit applies here.
                stat["fieldConfig"] = .object(["defaults": .object(["unit": .string("bps")])])
                stat["options"] = .object([:])
                stat["targets"] = .array([.object(query)])
                return Panel(document: stat)
            }
            download = instant(rx)
            upload = instant(tx)
        }
    }

    func read(using client: GrafanaAPIClient) async throws -> Bandwidth {
        let dashboard = try await client.getDashboard(uid: uid).dashboard
        guard let panel = dashboard.allPanels.first(where: { $0.id == panelID }) else {
            throw NativePanelError.unsupported
        }
        let queries = try Queries(panel)
        async let rx = try? client.queryNativePanel(queries.download, from: "now-5m")
        async let tx = try? client.queryNativePanel(queries.upload, from: "now-5m")
        async let chart = try? client.queryNativePanel(queries.history, from: "now-24h")
        let (down, up, history) = await (rx, tx, chart)
        guard down != nil || up != nil || history != nil else { throw NativePanelError.invalidFrames }
        return Bandwidth(download: down, upload: up, history: history)
    }
}

struct Bandwidth: WidgetReading {
    struct Point: Codable {
        let date: Date
        let bps: Double
    }

    struct Direction: Codable {
        let current: Double?
        let runs: [[Point]]
        var peak: Double? { runs.lazy.flatMap { $0 }.map(\.bps).max() }

        init(name: String, instant: NativePanelResult?, history: NativePanelResult?, end: Date) {
            if let instant, instant.series.count == 1, instant.series[0].name == name,
                instant.series[0].samples.count == 1, let sample = instant.series[0].samples.first,
                (0...120).contains(instant.to.timeIntervalSince(sample.timestamp)),
                let value = sample.value, value.isFinite, value >= 0
            {
                current = value
            } else {
                current = nil
            }
            // NativeFrameDecoder applies the validated literal legends even when frames are reordered.
            let matches = history?.series.filter { $0.name == name } ?? []
            guard matches.count == 1 else {
                runs = []
                return
            }
            let start = end.addingTimeInterval(-Bandwidth.day)
            let samples = matches[0].samples.filter { (start...end).contains($0.timestamp) }
            let intervals = zip(samples, samples.dropFirst()).map { $1.timestamp.timeIntervalSince($0.timestamp) }
                .sorted()
            let step = intervals.isEmpty ? 0 : min(300, intervals[(intervals.count - 1) / 2])
            var segments: [[Point]] = []
            var run: [Point] = []
            for sample in samples {
                let value = sample.value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                if let last = run.last, value == nil || sample.timestamp.timeIntervalSince(last.date) > 1.6 * step {
                    segments.append(run)
                    run = []
                }
                if let value { run.append(Point(date: sample.timestamp, bps: value)) }
            }
            if !run.isEmpty { segments.append(run) }
            runs = segments
        }
    }

    let asOf: Date
    let download: Direction
    let upload: Direction

    init(download: NativePanelResult?, upload: NativePanelResult?, history: NativePanelResult?) {
        let end = history?.to ?? download?.to ?? upload?.to ?? Date()
        asOf = end
        self.download = Direction(name: "Receive", instant: download, history: history, end: end)
        self.upload = Direction(name: "Transmit", instant: upload, history: history, end: end)
    }
}

#if os(iOS)
    import SwiftUI
    import WidgetKit

    struct BandwidthView: View {
        let reading: Bandwidth?
        let cached: Bool
        let message: String?
        let family: WidgetFamily

        private var compact: Bool { family == .systemSmall }
        private var large: Bool { family == .systemLarge }
        private let blue = Color(red: 0.32, green: 0.78, blue: 1)
        private let purple = Color(red: 0.77, green: 0.61, blue: 1)

        static var title: String {
            let label = (Bundle.main.object(forInfoDictionaryKey: "BandwidthLabel") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return label.isEmpty || label.contains("$(") ? "Bandwidth" : "\(label) bandwidth"
        }

        var body: some View {
            VStack(alignment: .leading, spacing: large ? 8 : 4) {
                WidgetReadingHeader(title: Self.title, icon: "network", tint: blue,
                                    asOf: reading?.asOf, cached: cached, compact: compact)
                if let reading {
                    if large {
                        lane(reading.download, down: true, end: reading.asOf)
                        lane(reading.upload, down: false, end: reading.asOf)
                    } else {
                        let layout =
                            compact
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                            : AnyLayout(HStackLayout(spacing: 10))
                        layout {
                            rate(reading.download, down: true)
                            rate(reading.upload, down: false)
                        }
                        plot([(reading.download, blue), (reading.upload, purple)], end: reading.asOf)
                    }
                    HStack(spacing: 3) {
                        Text("−24h")
                        Spacer()
                        if !compact {
                            Text("−12h")
                            Spacer()
                        }
                        Text(reading.asOf, style: .time)
                    }.font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                } else {
                    Text(message ?? "Waiting for data").font(.caption)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            }
            .foregroundStyle(.white)
            .environment(\.colorScheme, .dark)
        }

        private func rate(_ direction: Bandwidth.Direction, down: Bool) -> some View {
            let name = down ? "Download" : "Upload"
            let formatted = MetricFormat.string(direction.current, unit: "bps")
            return VStack(alignment: .leading, spacing: 1) {
                if !compact {
                    Text(name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    Image(systemName: down ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: compact ? 14 : 17))
                    Text(formatted).font(.system(size: compact ? 17 : large ? 25 : 21, weight: .bold, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.62)
                }.foregroundStyle(down ? blue : purple)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(direction.current == nil ? "Unavailable" : formatted)
        }

        private func lane(_ direction: Bandwidth.Direction, down: Bool, end: Date) -> some View {
            let color = down ? blue : purple
            return VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .bottom) {
                    rate(direction, down: down)
                    if let peak = direction.peak {
                        Text("24h peak  " + MetricFormat.string(peak, unit: "bps"))
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(color)
                            .lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
                plot([(direction, color)], end: end)
            }
        }

        @ViewBuilder private func plot(_ lines: [(Bandwidth.Direction, Color)], end: Date) -> some View {
            if let peak = lines.compactMap({ $0.0.peak }).max() {
                GeometryReader { geo in
                    let size = geo.size
                    ZStack {
                        Path { p in
                            for y in [2.0, size.height / 2, size.height - 2] {
                                p.move(to: CGPoint(x: 0, y: y))
                                p.addLine(to: CGPoint(x: size.width, y: y))
                            }
                        }.stroke(.white.opacity(0.2), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                        ForEach(lines.indices, id: \.self) { i in
                            let (direction, color) = lines[i]
                            BandwidthTrace(runs: direction.runs, end: end, ceiling: max(1, peak), fill: true)
                                .fill(
                                    LinearGradient(
                                        colors: [color.opacity(0.36), color.opacity(0.03)],
                                        startPoint: .top, endPoint: .bottom))
                            BandwidthTrace(runs: direction.runs, end: end, ceiling: max(1, peak), fill: false)
                                .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Bandwidth over the last 24 hours")
            } else {
                Text("No 24h history").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private struct BandwidthTrace: Shape {
        let runs: [[Bandwidth.Point]]
        let end: Date
        let ceiling: Double
        let fill: Bool

        func path(in rect: CGRect) -> Path {
            var path = Path()
            for run in runs {
                let points = run.map { sample in
                    CGPoint(
                        x: rect.width * (1 + sample.date.timeIntervalSince(end) / Bandwidth.day),
                        y: 2 + max(0, rect.height - 4) * (1 - sample.bps / ceiling))
                }
                guard let first = points.first, let last = points.last else { continue }
                path.move(to: first)
                for point in points.dropFirst() { path.addLine(to: point) }
                if fill {
                    path.addLine(to: CGPoint(x: last.x, y: rect.maxY - 2))
                    path.addLine(to: CGPoint(x: first.x, y: rect.maxY - 2))
                    path.closeSubpath()
                } else if points.count == 1 {
                    path.addLine(to: first)
                }
            }
            return path
        }
    }
#endif
