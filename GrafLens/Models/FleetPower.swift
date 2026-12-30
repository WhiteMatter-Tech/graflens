import Foundation

/// Both widgets use the query time, even when a failed reload returns a saved reading.
protocol WidgetReading: Codable {
    var asOf: Date { get }
}

extension WidgetReading {
    static var day: TimeInterval { 86_400 }

    var expiresAt: Date { asOf.addingTimeInterval(Self.day) }
    func isUsable(at now: Date) -> Bool { asOf <= now && now < expiresAt }
}

enum WidgetFreshness {
    static let reloadInterval: TimeInterval = 5 * 60

    enum Phase: Equatable { case current, cached, unavailable }

    // WidgetKit may delay the next request. Schedule the two transitions up front
    // so the last reading can age and expire even when the network is unavailable.
    static func schedule(for reading: (any WidgetReading)?, cached: Bool, now: Date) -> [(date: Date, phase: Phase)] {
        guard let reading, reading.isUsable(at: now) else { return [(now, .unavailable)] }
        let stale = reading.asOf.addingTimeInterval(2 * reloadInterval)
        if cached || stale <= now { return [(now, .cached), (reading.expiresAt, .unavailable)] }
        return [(now, .current), (stale, .cached), (reading.expiresAt, .unavailable)]
    }
}

struct FleetSource {
    let uid: String
    let stat: Int
    let history: Int

    static var configured: Self? {
        configured(settings: Bundle.main.infoDictionary ?? [:])
    }

    static func configured(settings: [String: Any]) -> Self? {
        guard let destination = WidgetLink.fleetPower.destination(settings: settings),
              let a = settings["FleetStat"] as? String, let stat = Int(a), stat > 0,
              let b = settings["FleetHistory"] as? String, let history = Int(b), history > 0,
              stat != history else { return nil }
        return Self(uid: destination.uid, stat: stat, history: history)
    }

    func read(using client: GrafanaAPIClient) async throws -> FleetPower {
        let dashboard = try await client.getDashboard(uid: uid).dashboard
        let panels = dashboard.allPanels
        func find(_ id: Int, _ type: String) -> Panel? {
            panels.first { $0.id == id && $0.type == type && $0.fieldDefaults["unit"]?.string == "watt" }
        }
        // Query each original Grafana target so its completeness rules stay authoritative.
        let currentPanel = find(stat, "stat")
        let trendPanel = find(history, "timeseries")
        async let instant = Self.query(currentPanel, from: "now-5m", client: client)
        async let range = Self.query(trendPanel, from: "now-24h", client: client)
        let (current, trend) = await (instant, range)
        if current == nil && trend == nil { throw NativePanelError.queryFailed }
        return FleetPower(instant: current, history: trend)
    }

    private static func query(_ panel: Panel?, from: String, client: GrafanaAPIClient) async -> NativePanelResult? {
        guard let panel else { return nil }
        return try? await client.queryNativePanel(panel, from: from)
    }
}

struct FleetPower: WidgetReading {
    struct Point: Codable {
        let date: Date
        let watts: Double
    }

    let asOf: Date
    let watts: Double?
    let runs: [[Point]]
    var peak: Double? { runs.lazy.flatMap { $0 }.map(\.watts).max() }

    init(instant: NativePanelResult?, history: NativePanelResult?) {
        let end = history?.to ?? instant?.to ?? Date()
        asOf = end
        // A missing instantaneous sample means that no current total is available.
        if let instant, instant.series.count == 1, let last = instant.series[0].samples.last,
           (0...120).contains(instant.to.timeIntervalSince(last.timestamp)) {
            watts = last.value
        } else {
            watts = nil
        }
        guard let history, history.series.count == 1 else { runs = []; return }
        let start = end.addingTimeInterval(-Self.day)
        let samples = history.series[0].samples.filter { $0.timestamp >= start && $0.timestamp <= end }
        let steps = zip(samples, samples.dropFirst()).map { $1.timestamp.timeIntervalSince($0.timestamp) }.sorted()
        let cadence = steps.isEmpty ? 0 : min(300, steps[(steps.count - 1) / 2])
        var segments = [[Point]]()
        var line = [Point]()
        for sample in samples {
            if sample.value == nil || line.last.map({ sample.timestamp.timeIntervalSince($0.date) > 1.6 * cadence }) == true {
                if !line.isEmpty { segments.append(line); line = [] }
            }
            if let value = sample.value { line.append(Point(date: sample.timestamp, watts: value)) }
        }
        if !line.isEmpty { segments.append(line) }
        runs = segments
    }
}

#if os(iOS)
import SwiftUI
import WidgetKit

struct WidgetReadingHeader: View {
    let title: String
    let icon: String
    let tint: Color
    let asOf: Date?
    let cached: Bool
    let compact: Bool

    var body: some View {
        let layout = compact
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
            : AnyLayout(HStackLayout(spacing: 5))
        layout {
            HStack(spacing: 4) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
            }
            if let asOf {
                HStack(spacing: 3) {
                    Text(cached ? "Cached" : "Updated")
                    Text(asOf, style: .relative).monospacedDigit()
                }
                .foregroundStyle(cached ? Color.orange : Color.secondary)
                .accessibilityElement(children: .combine)
            }
        }
        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        .lineLimit(1).minimumScaleFactor(0.75)
    }
}

struct FleetPowerView: View {
    let power: FleetPower?
    let cached: Bool
    let message: String?
    @Environment(\.widgetFamily) private var family
    private var compact: Bool { family == .systemSmall }

    static let background = Color(red: 0.065, green: 0.087, blue: 0.12)
    private let accent = Color(red: 1, green: 0.67, blue: 0.24)

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            WidgetReadingHeader(title: "Power", icon: "bolt.fill", tint: accent,
                                asOf: power?.asOf, cached: cached, compact: compact)
            if let power {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(power.watts.map { MetricFormat.string($0, unit: "watt", decimals: 0) } ?? "No total")
                        .font(.system(size: compact ? 25 : 31, weight: .bold, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                    Spacer(minLength: 0)
                    if let peak = power.peak, !compact {
                        Text("24h peak  " + MetricFormat.string(peak, unit: "watt", decimals: 0))
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(accent)
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
                if power.runs.isEmpty {
                    Text("24h history unavailable").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    FleetPlot(power: power, accent: accent)
                        .accessibilityLabel("Power over the last 24 hours")
                        .accessibilityValue("Peak " + MetricFormat.string(power.peak, unit: "watt", decimals: 0))
                }
                HStack {
                    Text("−24h")
                    Spacer()
                    if !compact { Text("−12h"); Spacer() }
                    Text(power.asOf, style: .time)
                }.font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
            } else {
                Text(message ?? "Waiting for data").font(.caption)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

private struct FleetPlot: View {
    let power: FleetPower
    let accent: Color

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let low = min(0, power.runs.flatMap { $0 }.map(\.watts).min() ?? 0)
            let span = max(1, (power.peak ?? 0) - low)
            ZStack {
                Path { grid in
                    for y in [0.0, size.height / 2, size.height] {
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                }.stroke(.white.opacity(0.18), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
                ForEach(power.runs.indices, id: \.self) { i in
                    let points = power.runs[i].map { sample in
                        CGPoint(x: size.width * (1 + sample.date.timeIntervalSince(power.asOf) / FleetPower.day),
                                y: 3 + max(0, size.height - 6) * (1 - (sample.watts - low) / span))
                    }
                    if let first = points.first, let last = points.last {
                        let line = Path { p in p.addLines(points) }
                        Path { p in
                            p.addPath(line)
                            p.addLine(to: CGPoint(x: last.x, y: size.height))
                            p.addLine(to: CGPoint(x: first.x, y: size.height))
                            p.closeSubpath()
                        }.fill(LinearGradient(colors: [accent.opacity(0.46), accent.opacity(0.025)],
                                              startPoint: .top, endPoint: .bottom))
                        line.stroke(accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                        if points.count == 1 || i == power.runs.count - 1 {
                            Circle().fill(accent).frame(width: 5, height: 5).position(last)
                        }
                    }
                }
            }
        }
    }
}
#endif
