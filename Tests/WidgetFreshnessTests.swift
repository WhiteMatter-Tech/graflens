import Foundation

@main
struct WidgetFreshnessTests {
    static let start = Date(timeIntervalSinceReferenceDate: 700_000_000)

    static func main() throws {
        checkConfiguration()
        precondition(WidgetFreshness.reloadInterval == 300)
        func query(_ offset: TimeInterval) -> NativePanelResult {
            let sample = NativeSample(timestamp: start.addingTimeInterval(offset), value: 0)
            let series = NativeSeries(id: "A", name: "Receive", samples: [sample])
            return NativePanelResult(series: [series], from: start.addingTimeInterval(-300), to: start, loadedAt: start)
        }
        let power = FleetPower(instant: query(-120), history: nil)
        let bandwidth = Bandwidth(download: query(0), upload: nil, history: nil)
        precondition(power.watts == 0 && bandwidth.download.current == 0 && bandwidth.upload.current == nil)
        for offset in [-121.0, 1.0] {
            precondition(FleetPower(instant: query(offset), history: nil).watts == nil)
        }
        try check(power)
        try check(bandwidth)
        let missing = WidgetFreshness.schedule(for: nil, cached: false, now: start)
        precondition(missing.count == 1 && missing[0].phase == .unavailable)
        print("Widget freshness checks passed")
    }

    private static func checkConfiguration() {
        precondition(FleetSource.configured(settings: [:]) == nil)
        precondition(BandwidthSource.configured(settings: [:]) == nil)

        let power = ["FleetDashboard": "power-example", "FleetStat": "1", "FleetHistory": "2"]
        precondition(FleetSource.configured(settings: power)?.uid == "power-example")
        for (key, value) in [("FleetDashboard", "$(FLEET_DASHBOARD)"), ("FleetStat", "0"), ("FleetHistory", "1")] {
            precondition(FleetSource.configured(settings: power.merging([key: value]) { _, new in new }) == nil)
        }

        let bandwidth = ["BandwidthDashboard": "network-example", "BandwidthPanel": "1"]
        precondition(BandwidthSource.configured(settings: bandwidth)?.panelID == 1)
        for (key, value) in [("BandwidthDashboard", "../dashboard"), ("BandwidthPanel", "-1")] {
            precondition(BandwidthSource.configured(settings: bandwidth.merging([key: value]) { _, new in new }) == nil)
        }
    }

    private static func check<T: WidgetReading>(_ live: T) throws {
        let saved = try JSONDecoder().decode(T.self, from: JSONEncoder().encode(live))
        precondition(saved.asOf == start)
        func expect(_ elapsed: TimeInterval, cached: Bool, _ phases: [WidgetFreshness.Phase], at offsets: [TimeInterval]) {
            let now = start.addingTimeInterval(elapsed)
            let plan = WidgetFreshness.schedule(for: cached ? saved : live, cached: cached, now: now)
            precondition(plan.map(\.phase) == phases)
            precondition(plan.map { $0.date.timeIntervalSince(start) } == offsets)
        }
        // Network time and reloading saved data must never move either age boundary.
        expect(3, cached: false, [.current, .cached, .unavailable], at: [3, 600, 86_400])
        expect(42, cached: true, [.cached, .unavailable], at: [42, 86_400])
        expect(599, cached: false, [.current, .cached, .unavailable], at: [599, 600, 86_400])
        expect(600, cached: false, [.cached, .unavailable], at: [600, 86_400])
        expect(86_399, cached: true, [.cached, .unavailable], at: [86_399, 86_400])
        expect(86_400, cached: true, [.unavailable], at: [86_400])
        expect(-1, cached: true, [.unavailable], at: [-1])
    }
}
