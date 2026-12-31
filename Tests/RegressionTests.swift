import Foundation

@main
struct RegressionTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message); checks += 1
    }
    static func json(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
    static func widgetLinks() {
        let config = ["BandwidthDashboard": "router-wan", "FleetDashboard": "meter_group"]
        for (link, uid) in [(WidgetLink.bandwidth, "router-wan"), (.fleetPower, "meter_group")] {
            guard let url = link.url else { fatalError("Missing widget URL") }
            check(WidgetLink(url: url)?.destination(settings: config)?.uid == uid, "Wrong widget destination")
            check(link.destination(settings: config) != link.destination(settings: config), "Every tap gets a fresh navigation identity")
            check(!url.absoluteString.contains(uid), "Private dashboard UID leaked into URL")
            check(link.destination(settings: [:]) == nil, "Unconfigured widget should not navigate")
        }
        check(WidgetLink.fleetPower.url != WidgetLink.bandwidth.url, "Widget links must be distinct")
        check(DashboardRefresh.initial == .off, "Auto-refresh requires an explicit choice on every dashboard")
        let connection = UUID()
        let key = DashboardRefresh.key(for: "one", connectionID: connection)
        check(key != DashboardRefresh.key(for: "two", connectionID: connection), "Refresh preferences are per dashboard")
        check(key != DashboardRefresh.key(for: "one", connectionID: UUID()), "Refresh preferences are per connection")
        for value in ["", "$(FLEET_DASHBOARD)", "other/path", "example?q=1", "power\n", ".."] {
            check(WidgetLink.fleetPower.destination(settings: ["FleetDashboard": value]) == nil, "Invalid UID")
        }
        for raw in ["https://widget/bandwidth", "graflens://other/fleet-power", "graflens://widget/unknown",
                    "graflens://widget/fleet-power?uid=other", "graflens://widget/bandwidth/extra"] {
            guard let url = URL(string: raw) else { fatalError("Malformed test fixture") }
            check(WidgetLink(url: url) == nil, "Unexpected URL must not select a dashboard")
        }
    }

    static func bandwidth() throws {
        let doc = try json(#"""
        {"type":"timeseries","links":[{"url":"?from=$__from"}],
         "fieldConfig":{"defaults":{"unit":"bps","color":{"mode":"palette-classic"}},"overrides":[{"properties":[{"id":"color"}]}]},
         "targets":[{"refId":"B","expr":"sent","range":true,"legendFormat":"Transmit"},
                    {"refId":"A","expr":"received","range":true,"legendFormat":"Receive"}]}
        """#).object!
        let queries = try BandwidthSource.Queries(Panel(document: doc))
        check(queries.history.document["targets"] == doc["targets"], "Preserve the WAN range targets")
        for (panel, expression) in [(queries.download, "received"), (queries.upload, "sent")] {
            let target = panel.document["targets"]?.array?.first
            check(target?["expr"]?.string == expression, "Direction must follow legend, not array order")
            check(target?["instant"]?.bool == true && target?["range"]?.bool == false, "Evaluate at now")
            check(NativePanelConfiguration.supported(panel) != nil, "Instant query must use the native path")
        }
        for change in [
            ["fieldConfig": try json(#"{"defaults":{"unit":"Bps"}}"#)],
            ["fieldConfig": try json(#"{"defaults":{"unit":"bps"},"overrides":[{"properties":[{"id":"unit"}]}]}"#)],
            ["transformations": try json(#"[{"id":"reduce"}]"#)],
            ["targets": try json(#"[{"refId":"A","expr":"x","legendFormat":"Receive"},{"refId":"A","expr":"y","legendFormat":"Transmit"}]"#)],
            ["targets": try json(#"[{"refId":"A","expr":"x","legendFormat":"Receive"},{"refId":"B","expr":"y","legendFormat":"Receive"}]"#)]
        ] {
            let panel = Panel(document: doc.merging(change) { _, value in value })
            check((try? BandwidthSource.Queries(panel)) == nil, "Refuse incompatible or ambiguous WAN data")
        }

        let end = Date(timeIntervalSince1970: 1_800_000_000)
        func line(_ name: String, _ points: [(Double, Double?)]) -> NativeSeries {
            NativeSeries(id: name, name: name, samples: points.map {
                NativeSample(timestamp: end.addingTimeInterval($0.0), value: $0.1)
            })
        }
        func result(_ lines: NativeSeries...) -> NativePanelResult {
            NativePanelResult(series: lines, from: end.addingTimeInterval(-86_400), to: end, loadedAt: end)
        }
        let rx = line("Receive", [(-86401, 999), (-86400, 50), (-86100, 80), (-900, 20),
                                  (-600, nil), (-300, 30), (0, 40), (1, 200)])
        let tx = line("Transmit", [(-300, 1), (0, 2)])
        let sample = Bandwidth(download: result(line("Receive", [(0, 0)])),
                               upload: result(line("Transmit", [(0, 1_000_000)])), history: result(tx, rx))
        check(sample.download.current == 0 && sample.upload.current == 1_000_000, "Preserve zero and units")
        check(sample.download.runs.map(\.count) == [2, 1, 2], "Keep gaps, nulls and 24h boundaries")
        check(sample.download.peak == 80 && sample.upload.peak == 2, "Keep independent peaks")
        check(MetricFormat.string(sample.upload.current, unit: "bps") == "1 Mbit/s", "Decimal network units")
        for value in [(-121.0, 10.0 as Double?), (0, nil), (0, -1), (1, 5)] {
            let missing = Bandwidth(download: result(line("Receive", [value])), upload: nil, history: result(tx, rx))
            check(missing.download.current == nil && missing.upload.current == nil, "Never backfill from history")
        }
        let ambiguous = Bandwidth(download: result(rx, rx), upload: result(line("Receive", [(0, 42)])),
                                  history: result(tx, rx, rx))
        check(ambiguous.download.runs.isEmpty && ambiguous.upload.peak == 2, "Reject ambiguous direction only")
        check(ambiguous.download.current == nil && ambiguous.upload.current == nil, "Reject mismatched frames")
        let cached = try JSONDecoder().decode(Bandwidth.self, from: JSONEncoder().encode(sample))
        check(cached.isUsable(at: end) && cached.upload.current == 1_000_000, "Round-trip the cache")
        check(!cached.isUsable(at: end.addingTimeInterval(86_400)), "Expire the cache after a day")
        check(!cached.isUsable(at: end.addingTimeInterval(-1)), "Reject future caches")
    }

    static func nativeLinks() {
        let origin = URL(string: "https://metrics.example.org:7443")!
        let start = Date(timeIntervalSince1970: 12.5)
        let end = Date(timeIntervalSince1970: 18)
        func link(_ path: String) -> JSONValue {
            .object(["url": .string(path), "title": .string("Inspect")])
        }
        let item = link("/explore?from=${__from}&to=${__to}&q=a%2Bb")
        let destination = NativePanelLinks.destination(item, origin: origin, from: start, to: end)
        check(destination?.url.absoluteString == "https://metrics.example.org:7443/explore?from=12500&to=18000&q=a%2Bb", "Keep origin, encoding and query window")
        for path in ["https://other.invalid", "//other.invalid", "/%2Fhost", "/%5chost", "/a/../b", "/$host", "/?v=%24host", "javascript:void(0)"] {
            check(!NativePanelLinks.supports(Panel(document: ["links": .array([link(path)])])), "Reject unsafe or unresolved links")
        }
        check(NativePanelLinks.destination(item, origin: origin, from: end, to: start) == nil, "Reject reversed link window")
        check(NativePanelLinks.destination(item, origin: origin, from: start, to: Date(timeIntervalSince1970: .infinity)) == nil, "Reject invalid date")
    }

    static func nativeSelectors() throws {
        let variable = try JSONDecoder().decode(TemplateVariable.self, from: Data(
            #"{"name":"zone","multi":true,"includeAll":true,"allValue":".*","current":{"value":"$__all"}}"#.utf8))
        let panel = Panel(document: try json(#"""
        {"type":"timeseries","targets":[{"expr":"rate(m{zone=~\"$zone\"}[$__range])"},
        {"expr":"max_over_time(m{zone=~\"${zone:regex}\"}[$__range:5m])"}],
        "links":[{"title":"View","url":"/explore?zone=${zone:regex}&from=${__from}"}]}
        """#).object!)
        for (selection, expected) in [([], ".*"), (["east"], "east"), (["east", "west"], "east|west")] {
            let prepared = panel.resolvingSelectors([variable], selections: selection.isEmpty ? [:] : ["zone": selection])
            for range in ["5m", "24h", "7d"] {
                let current = prepared.resolvingRange("now-" + range)
                check(NativePanelConfiguration.supported(current) != nil, "Resolved template rejected")
                for target in current.document["targets"]!.array! {
                    let expression = target["expr"]!.string!
                    check(expression.contains("=~\"\(expected)\"") && expression.contains("[\(range)"), "Incorrect matcher or range")
                }
                check(current.document["links"]?.array?.first?["url"]?.string?.contains(
                    "zone=" + expected.replacingOccurrences(of: "|", with: "%7C") + "&") == true, "Link selection differs")
            }
        }
        check(NativePanelConfiguration.supported(panel) == nil, "Original template was mutated")
        for bad in [[".*"], ["east|west"], ["a\""], ["$__all", "east"], [], Array(repeating: "a", count: 65)] {
            let result = panel.resolvingSelectors([variable], selections: ["zone": bad]).resolvingRange("now-1h")
            check(NativePanelConfiguration.supported(result) == nil, "Unsafe selector was interpolated")
        }
        check(NativePanelConfiguration.isLiteralExpression(#"label_replace(m, "x", "$1", "y", "(.+)")"#), "Capture rejected")
        check(!NativePanelConfiguration.isLiteralExpression(#"label_replace($var, "x", "$1", "y", "(.+)")"#), "Variable leaked")
        let vector = try json(#"""
        {"results":{"A":{"frames":[{"schema":{"fields":[{"type":"time"},{"name":"v","type":"number"}]},
        "data":{"values":[[0],[1]]}}]}}}
        """#)
        let atLimit = try NativeFrameDecoder.decode(vector, targets: [[:]], limit: 1)
        check(atLimit.count == 1, "Limit excluded final series")
        do {
            _ = try NativeFrameDecoder.decode(vector, targets: [[:]], limit: 0)
            check(false, "Truncated result should fall back")
        } catch NativePanelError.unsupported {}
        let neutral = try json(#"{"type":"stat","fieldConfig":{"defaults":{"unit":"dtdurations","thresholds":{"steps":[{"color":"text","value":null}]}}}}"#)
        check(NativePanelConfiguration.supported(Panel(document: neutral.object!))?.thresholds.first?.color == "text", "Neutral threshold rejected")
        let origin = URL(string: "https://grafana.invalid")!
        let now = Date()
        func permits(_ path: String) -> Bool {
            let link = JSONValue.object(["url": .string(path), "title": .string("Inspect")])
            return NativePanelLinks.destination(link, origin: origin, from: now, to: now) != nil
        }
        check(permits("/explore?panes=label_replace%28%5C%22$1%5C%22%29"), "Explore capture link rejected")
        check(!permits("/explore?panes=label_replace%28%5C%22$1%5C%22%29&var=$host"), "Unresolved link variable")
        check(!permits("//elsewhere.invalid/explore?panes=label_replace%28%5C%22$1%5C%22%29"), "External link")
        check(GrafanaAPIClient.supportsQueryMode(kind: "stat", instant: true, range: nil), "Implicit instant stat rejected")
    }

    static func main() throws {
        try nativeSelectors()
        nativeLinks()
        try fleetPower()
        widgetLinks()
        try bandwidth()
        try instantStats()
        try nativeDisplayOptions()
        try basicBarGauge()
        let server = ServerConnection(url: "https://metrics.example.org", apiKey: "test-placeholder")
        let metadata = try JSONEncoder().encode(server)
        let restored = try JSONDecoder().decode(ServerConnection.self, from: metadata)
        check(restored.id == server.id && restored.apiKey.isEmpty && restored.useServiceAccount,
              "Preferences must persist connection metadata without the Keychain secret")
        check(!String(decoding: metadata, as: UTF8.self).contains("test-placeholder"), "Token leaked into preferences")
        let origin = server.baseURL!
        check(ServerConnection.sameOrigin(origin, URL(string: "https://METRICS.example.org:443/d")!), "Default HTTPS port")
        for raw in ["https://metrics.example.org.other", "https://metrics.example.org:444",
                    "http://metrics.example.org", "https://name@metrics.example.org"] {
            check(!ServerConnection.sameOrigin(origin, URL(string: raw)!), "Different origin or userinfo accepted")
        }
        for raw in ["ftp://metrics.example.org", "https://name@metrics.example.org", "file:///tmp", "https://"] {
            check(ServerConnection(url: raw).baseURL == nil, "Unsafe server address accepted")
        }
        check(ServerConnection(url: "metrics.example.org/d/view?query=discard#fragment").originURL == origin,
              "Extract the origin independently from the pasted dashboard path")
        for (unit, suffix) in [("watt", "W"), ("kwatth", "kWh"), ("rotrpm", "RPM"), ("suffix: tok/s", "tok/s")] {
            check(MetricFormat.supportedUnits.contains(unit), "Metric missing from native units")
            check(MetricFormat.string(12, unit: unit) == "12 " + suffix, "Unit conversion changed physical value")
            check(MetricFormat.string(nil, unit: unit) == "—", "Missing sample must stay unavailable")
        }
        for unit in ["bogus", "suffix:", "suffix: \t", "suffix: $variable", "suffix: {{label}}", "suffix: one\ntwo"] {
            check(!MetricFormat.supports(unit), "Unsupported or nonliteral units require web fallback")
        }
        check(GrafanaAPIClient.supportsQueryMode(kind: "stat", instant: true, range: false), "Instant stat rejected")
        check(!GrafanaAPIClient.supportsQueryMode(kind: "stat", instant: true, range: true), "Mixed query accepted")
        check(!GrafanaAPIClient.supportsQueryMode(kind: "timeseries", instant: true, range: false), "Instant chart accepted")
        check(GrafanaAPIClient.supportsQueryMode(kind: "timeseries", instant: false, range: nil), "Default range rejected")
        // Viewport and hinge examples are synthetic; no physical device dimensions assumed.
        let phoneLayout = DashboardLayout(width: 390)
        check(phoneLayout.capacity(compact: true, gauge: false, wide: false, accessible: false) == 2, "Compact phone metrics should fit two columns")
        check(phoneLayout.capacity(compact: false, gauge: false, wide: false, accessible: false) == 1, "Phone charts must remain readable")
        check(phoneLayout.capacity(compact: true, gauge: false, wide: true, accessible: false) == 2, "Number panels should retain compact tiles regardless of Grafana grid span")
        let narrowLayout = DashboardLayout(width: 280)
        check(narrowLayout.capacity(compact: true, gauge: false, wide: false, accessible: false) == 1, "Narrow windows should use one metric column")
        let openLayout = DashboardLayout(width: 744)
        check(openLayout.capacity(compact: false, gauge: false, wide: false, accessible: false) == 2, "Open viewports should fit two charts")
        let bookLayout = DashboardLayout(width: 940, division: CGRect(x: 440, y: 0, width: 60, height: 700))
        let bookCapacity = bookLayout.capacity(compact: true, gauge: false, wide: false, accessible: false)
        check(bookCapacity == 4, "Book metrics should use an even number of columns")
        let tile = bookLayout.panelWidth(at: 0, capacity: bookCapacity, spacing: 12)
        check(tile * 2 + 12 == bookLayout.leadingWidth, "Leading tiles must end before the hinge")
        check(bookLayout.gap(after: 1, capacity: 4, spacing: 12) == 60, "Center spacing must clear the hinge")
        check(bookLayout.panelWidth(at: 0, capacity: 1, spacing: 16) == bookLayout.trailingWidth, "Wide panels must stay within a usable region")
        check(bookLayout.capacity(compact: true, gauge: false, wide: false, accessible: true) == 1, "Accessibility sizes must use one card per row")
        check(openLayout.capacity(compact: true, gauge: false, wide: false, accessible: false) == 4, "Unfolding should restore normal metric capacity")
        check(DashboardLayout(width: 0).panelWidth(at: 0, capacity: 1, spacing: 16) == 0, "Transient zero-width viewports must remain valid")

        let original = try json(#"{"id":1,"uid":"test","title":"Before","version":7,"schemaVersion":39,"templating":{"list":[{"name":"host"}]},"annotations":{"list":[]},"pluginSetting":{"keep":true},"panels":[{"id":1,"type":"timeseries","title":"Temperature","fieldConfig":{"defaults":{"unit":"fahrenheit"}},"options":{"legend":{"showLegend":true}},"transformations":[{"id":"organize"}],"targets":[{"refId":"A","expr":"temperature","legendFormat":"Room"}]}]}"#)
        let dashboard = DashboardDetail(document: original.object!)
        let edited = dashboard.updatingMetadata(title: "After", description: "New description", tags: ["important"])
        for key in ["panels", "templating", "annotations", "pluginSetting", "schemaVersion", "version"] {
            check(edited[key] == original[key], "Metadata edit dropped \(key)")
        }
        let encoded = try JSONEncoder().encode(DashboardSaveRequest(dashboard: edited, folderUid: "folder", message: "test", overwrite: false))
        let request = try JSONDecoder().decode(JSONValue.self, from: encoded)
        check(request["overwrite"] == .bool(false), "Version protection must remain enabled")
        check(request["dashboard"]?["panels"] == original["panels"], "Encoding lost graph configuration")
        check(request["dashboard"]?["title"] == .string("After"), "Title not changed")
        check(dashboard.allowsNativeRendering, "Unused variables should not disable unrelated panels")
        let annotated = DashboardDetail(document: try json(#"{"annotations":{"list":[{"builtIn":1,"enable":true,"target":{"type":"dashboard"}}]}}"#).object!)
        check(annotated.allowsNativeRendering && annotated.hasNativeAnnotations, "Built-in annotations should be supported")
        let customAnnotated = DashboardDetail(document: try json(#"{"annotations":{"list":[{"enable":true,"expr":"custom"}]}}"#).object!)
        check(!customAnnotated.allowsNativeRendering, "Custom annotation queries need Grafana")
        let malformedVariables = try JSONDecoder().decode(DashboardDetail.self, from: Data(#"{"title":"Vars","templating":{"list":[{"label":"no name"}]},"panels":[{"id":1,"type":"stat"}]}"#.utf8))
        check(malformedVariables.templating == nil && malformedVariables.allPanels.count == 1, "Malformed template variables must not fail dashboard loading")

        let nested = DashboardDetail(document: try json(#"{"panels":[{"id":1,"type":"stat"},{"id":2,"type":"row","title":"Room","panels":[{"id":3,"type":"text"}]},{"id":4,"type":"timeseries"}]}"#).object!)
        check(nested.sections.count == 2, "Row grouping lost")
        check(nested.allPanels.map(\.id) == [1,3,4], "Text or nested panels lost")
        check(nested.sections[1].title == "Room", "Row heading lost")

        var panel = try json(#"{"id":1,"type":"timeseries","fieldConfig":{"defaults":{"unit":"fahrenheit","custom":{"stacking":{"mode":"none"},"scaleDistribution":{"type":"linear"}}}},"targets":[{"refId":"A","expr":"temperature","datasource":{"uid":"prom","type":"prometheus"}}]}"#).object!
        check(NativePanelConfiguration.supported(Panel(document: panel)) != nil, "Basic panel should be supported")
        let format = NativePanelConfiguration.supported(Panel(document: panel))!
        let now = Date()
        let one = NativeSeries(id: "A", name: "A", samples: [NativeSample(timestamp: now, value: 32)])
        let single = NativePanelResult(series: [one], from: now, to: now, loadedAt: now)
        let multiple = NativePanelResult(series: [one, one], from: now, to: now, loadedAt: now)
        check(single.widgetReading(configuration: format) == "32 °F", "Widget unit lost")
        check(multiple.widgetReading(configuration: format) == nil, "Widget must not silently discard series")
        panel["transformations"] = .array([.object(["id": .string("organize")])])
        check(NativePanelConfiguration.supported(Panel(document: panel)) == nil, "Transforms must fall back")
        panel["transformations"] = .array([])
        panel["fieldConfig"] = try json(#"{"defaults":{"custom":{"stacking":{"mode":"normal"}}}}"#)
        check(NativePanelConfiguration.supported(Panel(document: panel)) == nil, "Stacked panels must fall back")
        panel["fieldConfig"] = try json(#"{"defaults":{"custom":{"scaleDistribution":{"type":"log"}}}}"#)
        check(NativePanelConfiguration.supported(Panel(document: panel)) == nil, "Log panels must fall back")
        panel["fieldConfig"] = try json(#"{"defaults":{"custom":{"transform":"negative-Y"}}}"#)
        check(NativePanelConfiguration.supported(Panel(document: panel)) == nil, "Value transforms must fall back")
        panel["type"] = .string("gauge"); panel["fieldConfig"] = .object([:])
        check(NativePanelConfiguration.supported(Panel(document: panel)) == nil, "Auto-range gauge needs Grafana")
        panel["fieldConfig"] = try json(#"{"defaults":{"min":0,"max":100,"unit":"percent","thresholds":{"mode":"absolute","steps":[{"value":null,"color":"blue"},{"value":80,"color":"red"}]}}}"#)
        let gauge = NativePanelConfiguration.supported(Panel(document: panel))
        check(gauge?.thresholds.first?.color == "blue" && gauge?.thresholds.first?.value == nil, "Base threshold lost")

        let frames = try json(#"{"results":{"A":{"frames":[{"schema":{"fields":[{"name":"temperature","type":"number","labels":{"room":"Office"}},{"name":"time","type":"time"},{"name":"humidity","type":"number","labels":{"room":"Office"}}]},"data":{"values":[[20,null,22,23],[1000,2000,3000,4000],[40,41,42,43]]}}]}}}"#)
        let targets: [[String: JSONValue]] = [["refId": .string("A"), "legendFormat": .string("{{room}}")]]
        let decoded = try NativeFrameDecoder.decode(frames, targets: targets)
        check(decoded.count == 2, "Must decode every numeric field, regardless of column order")
        check(decoded[0].name == "Office", "Legend template not evaluated")
        check(decoded[0].segments.count == 2, "Must break lines at null values")
        check(decoded[0].samples[1].value == nil, "Null must not become zero")
        check(decoded[0].latest == 23, "Incorrect latest value")
        check(decoded[0].samples[0].timestamp.timeIntervalSince1970 == 1, "Timestamp milliseconds not converted")
        let bad = try json(#"{"results":{"A":{"error":"Permission denied","status":403}}}"#)
        do { _ = try NativeFrameDecoder.decode(bad, targets: targets); fatalError("Query errors must not look like no data") }
        catch let error as NativePanelError {
            guard case .queryFailed = error else { throw error }
            check(!error.localizedDescription.contains("Permission denied"), "Do not repeat data source errors")
        }
        let misaligned = try json(#"{"results":{"A":{"frames":[{"schema":{"fields":[{"name":"time","type":"time"},{"name":"Value","type":"number"}]},"data":{"values":[[1000,2000],[2]]}}]}}}"#)
        do { _ = try NativeFrameDecoder.decode(misaligned, targets: targets); fatalError("Malformed columns must be rejected") }
        catch NativePanelError.invalidFrames { checks += 1 }
        check(MetricFormat.string(.infinity) == "—", "Non-finite values must not crash")
        check(MetricFormat.string(.nan) == "—", "NaN must not crash")
        check(MetricFormat.string(nil) == "—", "Missing values must not become zero")
        check(MetricFormat.string(-2048, unit: "bytes").contains("-2 KiB"), "Signed binary units are wrong")
        check(MetricFormat.string(0.45, unit: "percentunit").contains("45%"), "Fractional percent is wrong")
        check(!MetricFormat.string(1e30).isEmpty, "Large values must not overflow an Int")
        check(GrafanaAPIClient.relativeSeconds("now-5m") == 300, "Wrong 5m range")
        check(GrafanaAPIClient.relativeSeconds("now-30d") == 2592000, "Wrong 30d range")
        check(GrafanaAPIClient.relativeSeconds("now-inf") == nil, "Invalid range must be rejected")
        check(GrafanaAPIClient.relativeSeconds("now-1e308d") == nil, "Overflowing time ranges must be rejected")
        let separator = Locale.current.decimalSeparator ?? "."
        check(MetricFormat.string(1, decimals: 2) == "1\(separator)00", "Explicit decimal precision must be preserved")
        try authenticationResponses()
        try serverConnections()
        print("Passed \(checks) GrafLens regression checks.")
    }
    static func basicBarGauge() throws {
        let source = #"""
        {"type":"bargauge","fieldConfig":{"defaults":{"unit":"percent","min":0,"max":100,
           "noValue":"No sample","color":{"mode":"fixed","fixedColor":"#B877D9"}},"overrides":[]},
         "options":{"displayMode":"basic","orientation":"horizontal","valueMode":"color","namePlacement":"left",
           "showUnfilled":false,"sizing":"auto","reduceOptions":{"values":false,"calcs":["last"],"fields":""}}}
        """#
        func configuration(_ jsonText: String) throws -> NativePanelConfiguration? {
            NativePanelConfiguration.supported(Panel(document: try json(jsonText).object!))
        }
        guard let config = try configuration(source) else { fatalError("Bounded basic bar gauge should be supported") }
        check(config.fixedColor == "#B877D9" && !config.barGaugeShowsUnfilled, "Bar gauge retains color and unfilled-track setting")
        let date = Date()
        func metric(_ name: String, _ points: Double?...) -> NativeSeries {
            NativeSeries(id: name, name: name, samples: points.enumerated().map { index, value in
                .init(timestamp: date.addingTimeInterval(Double(index)), value: value)
            })
        }
        let result = NativePanelResult(series: [metric("Low", -2), metric("Middle", 25), metric("High", 120), metric("Missing", 50, nil)],
                                       from: date, to: date.addingTimeInterval(2), loadedAt: date)
        let readings = result.barGaugeReadings(configuration: config)
        check(readings.map(\.label) == ["Low", "Middle", "High", "Missing"], "Bar gauges retain metric labels and order")
        check(readings.map(\.fraction) == [0, 0.25, 1, nil], "Bar lengths clamp without showing missing data as zero")
        check(readings.map { config.valueText($0.value) } == ["-2%", "25%", "120%", "No sample"], "Labels describe the actual readings")
        let lastNotNull = try configuration(source.replacingOccurrences(of: #"["last"]"#, with: #"["lastNotNull"]"#))!
        check(result.barGaugeReadings(configuration: lastNotNull).last?.fraction == 0.5, "Bar gauge honors lastNotNull")
        for (old, new) in [("\"max\":100,", ""), ("\"max\":100", "\"max\":0"), ("\"basic\"", "\"gradient\""),
                           ("\"horizontal\"", "\"vertical\""), ("\"values\":false", "\"values\":true"),
                           (#""overrides":[]"#, #""overrides":[{"matcher":{"id":"byName","options":"Low"},"properties":[{"id":"links","value":[]}]}]"#)] {
            let rejected = try configuration(source.replacingOccurrences(of: old, with: new))
            check(rejected == nil, "Unsupported bar gauge configuration should fall back")
        }
    }

    static func nativeDisplayOptions() throws {
        let stat = #"""
        {"type":"stat","options":{"graphMode":"none","textMode":"value_and_name"},"fieldConfig":{"defaults":{"unit":"s","noValue":"Unknown",
          "color":{"mode":"fixed","fixedColor":"blue"},
          "mappings":[{"type":"value","options":{"0":{"text":"Off","color":"text","index":0},"1.25":{"text":"Ready","color":"green"}}},
                      {"type":"range","options":{"from":1,"to":2,"result":{"text":"Busy","color":"orange"}}}]}}}
        """#
        func configuration(_ jsonText: String) throws -> NativePanelConfiguration? {
            NativePanelConfiguration.supported(Panel(document: try json(jsonText).object!))
        }
        guard let config = try configuration(stat) else { fatalError("Stat mappings should be supported") }
        check(config.valueText(0) == "Off" && config.mapping(for: 0)?.color == "text", "Map zero before formatting")
        check(config.valueText(1.25) == "Ready" && config.mapping(for: 1.25)?.color == "green", "First matching rule wins")
        check(config.valueText(1) == "Busy" && config.valueText(2) == "Busy", "Range mapping bounds are inclusive")
        check(config.valueText(3) == "3 s" && config.mapping(for: 3) == nil, "Unmapped readings retain their units")
        check(config.valueText(nil) == "Unknown", "Missing readings use configured noValue")
        check(config.statTextMode == .valueAndName && !config.statShowsTrend, "Stat name and graph options must be honored")
        let date = Date()
        let line = NativeSeries(id: "A", name: "Sensor", samples: [.init(timestamp: date, value: 0)])
        let result = NativePanelResult(series: [line], from: date, to: date, loadedAt: date)
        check(result.statAccessibilityValue(configuration: config) == "Sensor, Off", "Accessibility uses the displayed text and name")
        check(result.widgetReading(configuration: config) == "Off", "Widget uses mapped text")
        let nameOnly = try configuration(stat.replacingOccurrences(of: "value_and_name", with: "name")
            .replacingOccurrences(of: "\"blue\"", with: "\"light-blue\""))!
        check(nameOnly.statTextMode == .name && nameOnly.fixedColor == "light-blue", "Name-only mode retains the configured color")
        check(result.statPrimaryText(configuration: nameOnly) == "Sensor" &&
              result.statAccessibilityValue(configuration: nameOnly) == "Sensor" &&
              result.widgetReading(configuration: nameOnly) == "Sensor", "Name-only surfaces use the resolved name")
        check(nameOnly.mapping(for: 0)?.color == "text", "Value mappings still provide the reading color")
        let empty = NativePanelResult(series: [], from: date, to: date, loadedAt: date)
        check(empty.statPrimaryText(configuration: nameOnly) == "Unknown", "An empty name-only stat uses the missing text")

        let special = stat.replacingOccurrences(of: #"{"type":"range","options":{"from":1,"to":2,"result":{"text":"Busy","color":"orange"}}}"#,
                                                 with: #"{"type":"special","options":{"match":"null","result":{"text":"Missing","color":"red"}}}"#)
        let nullMapping = try configuration(special)
        check(nullMapping?.valueText(nil) == "Missing" && nullMapping?.mapping(for: nil)?.color == "red", "Null mapping precedes noValue")
        for (old, new) in [("\"range\"", "\"regex\""), ("\"from\":1", "\"from\":3"), ("\"0\":", "\"00\":"), ("\"orange\"", "\"unsupported\"")] {
            let rejected = try configuration(stat.replacingOccurrences(of: old, with: new))
            check(rejected == nil, "Unsupported stat mapping should fall back")
        }
        let timeseries = #"""
        {"type":"timeseries","fieldConfig":{"defaults":{"color":{"mode":"fixed","fixedColor":"blue"}},"overrides":[
          {"matcher":{"id":"byName","options":"Receive"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"#aabbcc"}}]}]}}
        """#
        guard let chart = try configuration(timeseries) else { fatalError("Literal fixed series colors should be supported") }
        check(chart.fixedColor(for: .init(id: "A|rx", name: "Receive", samples: [])) == "#aabbcc", "Match the displayed name")
        check(chart.fixedColor(for: .init(id: "Receive", name: "receive", samples: [])) == "blue", "Name match is literal and case-sensitive")
        let regex = try configuration(timeseries.replacingOccurrences(of: "byName", with: "byRegexp"))
        check(regex == nil, "Regex color override should fall back")
        let extraProperty = try configuration(timeseries.replacingOccurrences(of: ##""fixedColor":"#aabbcc"}}"##, with: ##""fixedColor":"#aabbcc"}},{"id":"unit","value":"s"}"##))
        check(extraProperty == nil, "Additional series override properties should fall back")

        let prefixRules = #"""
        {"type":"timeseries","fieldConfig":{"defaults":{"unit":"Mbits","custom":{"axisSoftMin":0}},"overrides":[
          {"matcher":{"id":"byRegexp","options":"/^device-1(?: ·|$)/"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"gray"}}]},
          {"matcher":{"id":"byRegexp","options":"/^device-2(?: ·|$)/"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"light-blue"}}]}]}}
        """#
        let prefixes = try configuration(prefixRules)!
        check(prefixes.axisSoftMin == 0, "A configured soft zero is retained")
        let lines = [NativeSeries(id: "A", name: "device-1", samples: line.samples),
                     NativeSeries(id: "B", name: "device-2 · Temperature", samples: line.samples)]
        let colored = try prefixes.applyingSeriesOverrides(to: lines)
        check(colored.map { prefixes.fixedColor(for: $0) } == ["gray", "light-blue"], "Prefix rules follow resolved legend names")
        for unrelated in ["device-10", "xdevice-1", "device-1 Temperature"] {
            do {
                _ = try prefixes.applyingSeriesOverrides(to: [.init(id: "C", name: unrelated, samples: [])])
                fatalError("A prefix must match at the expected boundary")
            } catch NativePanelError.unsupported {}
        }
        let otherSoftMin = try configuration(prefixRules.replacingOccurrences(of: "\"axisSoftMin\":0", with: "\"axisSoftMin\":1"))
        check(otherSoftMin == nil, "Unsupported soft limits require web fallback")
        let generalRegex = try configuration(prefixRules.replacingOccurrences(of: "device-1(?: ·|$)", with: "device-.*"))
        check(generalRegex == nil, "A generic series regex requires web fallback")
        let aliases = #"""
        {"type":"timeseries","fieldConfig":{"defaults":{"color":{"mode":"fixed","fixedColor":"blue"}},"overrides":[
          {"matcher":{"id":"byName","options":"Output 1"},"properties":[{"id":"displayName","value":"Input"}]},
          {"matcher":{"id":"byName","options":"Output 2"},"properties":[{"id":"displayName","value":"Reserve"}]}]}}
        """#
        let renamed = try configuration(aliases)!
        let original = [NativeSeries(id: "A|1", name: "Output 1", samples: line.samples),
                        NativeSeries(id: "A|2", name: "Output 2", samples: line.samples)]
        let applied = try renamed.applyingSeriesOverrides(to: original)
        check(applied.map(\.name) == ["Input", "Reserve"] && applied.map(\.id) == original.map(\.id) &&
              applied.allSatisfy { $0.latest == 0 && renamed.fixedColor(for: $0) == "blue" },
              "Aliases preserve stable IDs, samples and default colors")
        let conflicting = try configuration(aliases.replacingOccurrences(of: "Reserve", with: "Input"))!
        do {
            _ = try conflicting.applyingSeriesOverrides(to: original)
            fatalError("Ambiguous aliases require web fallback")
        } catch NativePanelError.unsupported {}
        let expression = try configuration(aliases.replacingOccurrences(of: "Reserve", with: "${__field.name}"))
        check(expression == nil, "Alias expressions require web fallback")

        let us = Locale(identifier: "en_US")
        let formats: [(Double, String, String)] = [
            (12, "suffix: MHz", "12 MHz"), (12, "suffix:sat/vB", "12 sat/vB"),
            (2, "suffix: / 4", "2 / 4"), (-57, "dBm", "-57 dBm"), (1920, "pixel", "1,920 px"),
            (1250, "ops", "1.25K ops/s"), (500, "pps", "500 p/s"), (0.25, "pps", "250 mp/s"),
            (4, "m", "4 min"), (2500, "Mbits", "2.5 Gb/s"), (0.1, "Mbits", "100 kb/s"),
            (0, "bool", "False"), (-1, "bool", "True"), (5400, "dtdurations", "1 hour"),
            (-5400, "dtdurations", "1 hour ago"), (0, "dtdurations", "0 seconds")
        ]
        for (number, unit, expected) in formats {
            check(MetricFormat.supports(unit) && MetricFormat.string(number, unit: unit, locale: us) == expected &&
                  MetricFormat.string(nil, unit: unit) == "—", "Native unit formatting preserves quantity and missing data")
        }
        check(MetricFormat.string(1234.5, unit: "locale", decimals: 3, locale: Locale(identifier: "de_DE")) == "1.234,5",
              "Locale unit uses the locale and treats decimals as a maximum")
        check(MetricFormat.string(5400, unit: "dtdurations", decimals: 1) == "1 hour, 30 minutes",
              "Duration precision controls the number of components")
        let localDate = Date(timeIntervalSince1970: 1_700_000_000)
        check(MetricFormat.string(1_700_000_000_000, unit: "dateTimeAsLocal", locale: us) ==
              localDate.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second().locale(us)),
              "Local dates use epoch milliseconds")
        let withBooleanUnit = try configuration(#"{"type":"timeseries","fieldConfig":{"defaults":{"unit":"bool"}}}"#)!
        do {
            _ = try withBooleanUnit.applyingSeriesOverrides(to: [.init(id: "A", name: "A", samples: [.init(timestamp: date, value: 0.1)])])
            fatalError("A binary chart must not imply a nonbinary sample was 0 or 1")
        } catch NativePanelError.unsupported {}
    }

    static func instantStats() throws {
        let definition = #"""
        {"type":"stat","datasource":{"uid":"metrics","type":"prometheus"},
         "options":{"graphMode":"none","orientation":"vertical","textMode":"value_and_name",
                    "reduceOptions":{"calcs":["lastNotNull"],"values":false,"fields":""}},
         "targets":[{"refId":"B","expr":"used","legendFormat":"Used","instant":true,"range":false,"format":"time_series"},
                    {"refId":"A","expr":"busy","legendFormat":"Busy","instant":true,"range":false,"format":"time_series"}],
         "fieldConfig":{"defaults":{"noValue":"No fresh sample"},"overrides":[
           {"matcher":{"id":"byFrameRefID","options":"A"},"properties":[{"id":"unit","value":"percent"}]},
           {"matcher":{"id":"byFrameRefID","options":"B"},"properties":[{"id":"unit","value":"bytes"}]}]}}
        """#
        func configuration(_ text: String) throws -> NativePanelConfiguration? {
            NativePanelConfiguration.supported(Panel(document: try json(text).object!))
        }
        guard let config = try configuration(definition), config.isMultiStat else {
            fatalError("Explicit multi-stat units should be supported")
        }
        let rpm = try configuration(definition.replacingOccurrences(of: "percent", with: "rotrpm"))
        check(rpm?.statFields.last?.unit == "rotrpm", "Fan readings can use RPM instead of percent")
        for (old, new) in [("byFrameRefID", "byName"), ("bytes", "money"), ("instant\":true", "instant\":false"),
                           ("Used", "{{host}}"), ("prometheus", "loki"), ("lastNotNull", "sum"),
                           ("refId\":\"B", "refId\":\"A"), ("options\":\"A", "options\":\"B")] {
            let unsupported = try configuration(definition.replacingOccurrences(of: old, with: new))
            check(unsupported == nil, "Unsafe multi-stat shape accepted: \(new)")
        }
        let gpu = definition.replacingOccurrences(of: #""orientation":"vertical""#, with: #""orientation":"horizontal","wideLayout":true"#)
            .replacingOccurrences(of: #""noValue":"No fresh sample""#, with: #""noValue":"No fresh sample","color":{"mode":"fixed","fixedColor":"blue"}"#)
        let gpuConfig = try configuration(gpu)
        check(gpuConfig?.statFields.map(\.unit) == ["bytes", "percent"] && gpuConfig?.fixedColor == "blue", "Horizontal metric groups retain units and fixed color")
        let counts = #"""
        {"type":"stat","datasource":{"uid":"metrics","type":"prometheus"},
         "options":{"graphMode":"none","orientation":"horizontal","textMode":"value_and_name","colorMode":"value",
                    "reduceOptions":{"calcs":["last"],"fields":"","values":false}},
         "targets":[{"refId":"A","expr":"count(up)","legendFormat":"Discovered","instant":true,"range":false},
                    {"refId":"B","expr":"sum(up)","legendFormat":"Up","instant":true,"range":false}],
         "fieldConfig":{"defaults":{"unit":"short","decimals":0,"noValue":"No fresh data","color":{"mode":"fixed","fixedColor":"blue"}},"overrides":[]}}
        """#
        let countConfig = try configuration(counts)
        check(countConfig?.statFields.map(\.unit) == ["short", "short"] && countConfig?.statFields.first?.decimals == 0 &&
              countConfig?.reducer == "last", "Count groups use shared formatting and retain their reducer")
        func readings(_ a: String, _ b: String) throws -> [NativeStatReading] {
            let response = try json(#"{"results":{"A":{"frames":[\#(a)]},"B":{"frames":[\#(b)]}}}"#)
            return try NativeFrameDecoder.multiStats(response, fields: config.statFields)
        }
        let frame = #"{"schema":{"fields":[{"type":"time"},{"type":"number"}]},"data":{"values":[[1000],[2048]]}}"#
        let both = try readings(frame.replacingOccurrences(of: "2048", with: "0"), frame)
        check(both.map(\.id) == ["B", "A"] && both.map(\.label) == ["Used", "Busy"], "Stat order follows targets")
        check(both.map(\.formatted) == ["2 KiB", "0%"], "Apply overrides by refId and retain zero")
        let missing = try readings("", frame.replacingOccurrences(of: "2048", with: "null"))
        check(missing.allSatisfy { $0.value == nil && $0.formatted == "No fresh sample" }, "Filtered and null stats need noValue")
        do {
            let second = frame.replacingOccurrences(of: #""type":"number""#, with: #""type":"number","name":"second""#)
            _ = try readings(frame + "," + second, frame)
            fatalError("A multi-series target must fall back")
        } catch NativePanelError.unsupported { checks += 1 }
        let multiple = frame.replacingOccurrences(of: "[1000],[2048]", with: "[1000,2000],[1,2]")
        do {
            _ = try readings(multiple, frame)
            fatalError("An instant target with multiple rows must fall back")
        } catch NativePanelError.unsupported { checks += 1 }
    }

    static func fleetPower() throws {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        func series(_ values: [(Double, Double?)], copies: Int = 1) -> NativePanelResult {
            let samples = values.map { NativeSample(timestamp: end.addingTimeInterval($0.0), value: $0.1) }
            let data = NativeSeries(id: "A", name: "Total", samples: samples)
            return NativePanelResult(series: Array(repeating: data, count: copies),
                                     from: end.addingTimeInterval(-86_400), to: end, loadedAt: end)
        }
        let trend = series([(-86_401, 999), (-86_400, 40), (-86_100, 50), (-1200, 60),
                            (-900, nil), (-600, 20), (-300, 30), (0, 40), (1, 200)])
        let good = FleetPower(instant: series([(0, 55)]), history: trend)
        check(good.watts == 55 && good.peak == 60, "Instant total and 24-hour peak must be independent")
        check(good.runs.map(\.count) == [2, 1, 3], "Graph must clip the window and split gaps and nulls")
        check(good.runs.first?.first?.date == end.addingTimeInterval(-86400), "First point off by one day")
        check(FleetPower(instant: nil, history: trend).watts == nil, "History must not backfill a missing stat")
        check(FleetPower(instant: series([(-30, 50), (0, nil)]), history: trend).watts == nil, "Null is unavailable")
        check(FleetPower(instant: series([(-180, 50)]), history: nil).watts == nil, "Old stat presented as current")
        check(FleetPower(instant: series([(0, 0)]), history: nil).watts == 0, "Zero watts is a valid sample")
        let ambiguous = series([(0, 40)], copies: 2)
        let missing = FleetPower(instant: ambiguous, history: ambiguous)
        check(missing.watts == nil && missing.runs.isEmpty, "Do not sum or select ambiguous series")
        let restored = try JSONDecoder().decode(FleetPower.self, from: JSONEncoder().encode(good))
        check(restored.asOf == end && restored.peak == 60 && restored.watts == 55, "Cache must retain original time")
    }

    static func serverConnections() throws {
        func base(_ url: String, path: String? = nil) -> String? {
            var connection = ServerConnection(url: url); connection.basePath = path
            return connection.baseURL?.absoluteString
        }
        check(base("https://host.example") == "https://host.example", "A plain host must stay unchanged")
        check(base(" host.example:3000/ ") == "https://host.example:3000", "Default to HTTPS and drop the trailing slash")
        check(base("https://host.example/grafana/?orgId=1#x") == "https://host.example/grafana", "Keep a subpath without its query or fragment")
        check(base("https://host.example/grafana/d/abc/home", path: "/grafana") == "https://host.example/grafana", "The verified path must win over the pasted page")
        check(base("https://host.example/my%20apps/grafana") == "https://host.example/my%20apps/grafana", "Escaped subpaths must not be encoded twice")
        check(ServerConnection(url: "https://host.example").basePathCandidates == [""], "A plain host needs one probe")
        check(ServerConnection(url: "https://host.example/grafana/d/abc").basePathCandidates == ["/grafana/d/abc", "/grafana/d", "/grafana", ""], "Probe the URL as entered first, then each parent")
        var verified = ServerConnection(url: "https://host.example/grafana/d/abc"); verified.basePath = "/grafana"
        check(verified.basePathCandidates.first == "/grafana" && verified.basePathCandidates.count == 4, "Reconnecting should start from the verified path")

        let legacy = #"{"id":"00000000-0000-0000-0000-000000000001","name":"Old","url":"https://host.example/d/abc/home","apiKey":"key","useServiceAccount":true}"#
        let old = try JSONDecoder().decode(ServerConnection.self, from: Data(legacy.utf8))
        check(old.baseURL?.absoluteString == "https://host.example", "Connections saved by 2.0 must keep using the host root")
        verified.certificateFingerprint = "ab12"
        let restored = try JSONDecoder().decode(ServerConnection.self, from: JSONEncoder().encode(verified))
        check(restored == verified, "The verified path and accepted certificate must survive saving")

        func signedIn(_ url: String, base: String) -> Bool { ServerConnection.isSignedInPage(URL(string: url)!, baseURL: URL(string: base)!) }
        check(signedIn("https://host.example/", base: "https://host.example"), "The home page completes a root sign-in")
        check(!signedIn("https://host.example/login", base: "https://host.example"), "The login page is not a completed sign-in")
        check(signedIn("https://host.example/grafana/", base: "https://host.example/grafana"), "The home page completes a subpath sign-in")
        check(!signedIn("https://host.example/grafana/login/generic_oauth", base: "https://host.example/grafana"), "A subpath login page is not a completed sign-in")
        check(!signedIn("https://idp.example/flow", base: "https://host.example/grafana"), "A provider page outside the subpath is not a completed sign-in")
        check(ServerCertificate.display("ab12ff") == "AB:12:FF", "Fingerprints should match the format other tools show")
        let http = URL(string: "http://host.example:3000/grafana")!
        let provider = URL(string: "https://idp.example/authorize")!
        check(ServerConnection.allowsLogin(http.appendingPathComponent("login"), from: http), "Allow explicit HTTP sign-in")
        check(ServerConnection.allowsLogin(provider, from: http), "Allow an external HTTPS sign-in provider")
        check(!ServerConnection.allowsLogin(http, from: provider), "Reject redirects from HTTPS to HTTP")
        check(ServerConnection.allowsLogin(URL(string: "http://idp.example/login")!, from: http), "An HTTP server may use an HTTP provider")
        check(!ServerConnection.allowsLogin(URL(string: "http://idp.example/login")!, from: provider), "Reject external HTTP sign-in for an HTTPS server")
        check(!ServerConnection.allowsLogin(URL(string: "file:///etc/hosts")!, from: http), "Reject local files")
        check(!ServerConnection.allowsLogin(URL(string: "https://user@idp.example/login")!, from: http), "Reject URL credentials")
    }
    static func authenticationResponses() throws {
        func result(_ status: Int, _ body: String, mime: String? = "application/json",
                    path: String = "/api/health") -> String {
            let response = HTTPURLResponse(url: URL(string: "https://grafana.example" + path)!,
                statusCode: status, httpVersion: nil, headerFields: mime.map { ["Content-Type": $0] })!
            do {
                try GrafanaAPIClient.validateAPIResponse(data: Data(body.utf8), response: response)
                return "ok"
            } catch let error as GrafanaAPIError {
                switch error {
                case .unauthorized: return "unauthorized"
                case .forbidden: return "forbidden"
                case .webSignInRequired: return "login"
                case .webPageReturned: return "html"
                case .notFound: return "notFound"
                case .serverError(let status): return "server:\(status)"
                default: return "unexpected"
                }
            } catch { return "unexpected" }
        }
        check(result(401, #"{"message":"Invalid API key"}"#) == "unauthorized", "A Grafana-shaped 401 must not assert a particular rejection source")
        check(result(401, "<html>Unauthorized proxy</html>", mime: "text/html") == "unauthorized", "An HTML proxy 401 needs authentication guidance")
        check(result(403, "<html>Access denied</html>", mime: "text/html") == "forbidden", "A proxy 403 must not be blamed solely on Grafana permissions")
        check(result(200, "<html>Sign in</html>", mime: "text/html", path: "/if/flow/login/?token=secret") == "login", "An Authentik flow redirect should explain browser authentication")
        check(result(200, "<html>Sign in</html>", mime: "text/html", path: "/grafana/login") == "login", "Grafana subpath login redirects should be recognized")
        check(result(200, "<html><input type='password'></html>", mime: "text/html") == "login", "A login form returned at the API URL should be recognized")
        check(result(200, "<html>Welcome</html>", mime: "text/html") == "html", "An arbitrary HTML page must not be called a proven login failure")
        check(result(200, " \u{FEFF}<!DOCTYPE html><html>Welcome</html>", mime: nil) == "html", "Detect HTML without a Content-Type header")
        check(result(200, "<html>Welcome</html>", mime: "application/json") == "html", "Detect mislabeled HTML")
        check(result(200, "<?xml version='1.0'?><html/>", mime: "application/xhtml+xml") == "html", "Detect XHTML responses")
        check(result(502, "<html>Bad Gateway</html>", mime: "text/html") == "server:502", "Keep gateway failures distinct from login problems")
        check(result(404, "<html>Not found</html>", mime: "text/html") == "notFound", "Keep a wrong API path distinct from login problems")
        check(result(200, #"{"version":"13","message":"<html>login</html>"}"#) == "ok", "HTML strings inside valid JSON must not trigger a login error")
        check(result(200, #"{"ok":true}"#, path: "/login/api/health") == "ok", "URL names alone must not reject JSON")
        check(result(204, "") == "ok", "Empty successful responses retain their existing decoding behavior")
        check(result(200, "malformed JSON") == "ok", "Non-HTML parsing failures retain their existing decoding behavior")
        check(GrafanaAPIError.unauthorized.localizedDescription.contains("proxy")
              && !GrafanaAPIError.unauthorized.localizedDescription.contains("v13"), "401 guidance must not infer the server version")
        let privateResponse = HTTPURLResponse(url: URL(string: "https://idp.example/if/flow/login/?code=private-code")!,
            statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
        do {
            try GrafanaAPIClient.validateAPIResponse(data: Data("<html>private-body</html>".utf8), response: privateResponse)
            preconditionFailure("Expected login diagnostic")
        } catch {
            check(!error.localizedDescription.contains("private-code") && !error.localizedDescription.contains("private-body"),
                  "Login diagnostics must not expose response bodies or redirect query values")
        }
    }

}
