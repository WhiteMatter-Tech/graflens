import Foundation

@main struct EventsTests {
    static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    static func main() throws {
        let document = #"""
        {"type":"logs","datasource":{"type":"loki","uid":"example"},
         "options":{"dedupStrategy":"none","enableLogDetails":true,"showLabels":false,"showTime":true,"sortOrder":"Descending","wrapLogMessage":true},
         "targets":[{"direction":"backward","expr":"{job=\"fixture\"}","maxLines":3,"queryType":"range","refId":"A"}]}
        """#
        func accepted(_ text: String) throws -> Bool {
            let panel = Panel(document: try json(text).object!)
            return NativePanelConfiguration.supported(panel) != nil
        }
        let valid = try accepted(document)
        precondition(valid)
        for (old, new) in [("none", "exact"), ("Descending", "Ascending"), ("fixture", "$unknown"),
                           ("backward", "forward"), ("loki", "other"), ("maxLines\":3", "maxLines\":99999")] {
            let invalid = try accepted(document.replacingOccurrences(of: old, with: new))
            precondition(!invalid)
        }
        let response = #"""
        {"results":{"A":{"status":200,"frames":[{"schema":{"fields":[{"name":"Time","type":"time"},
          {"name":"Line","type":"string"},{"name":"labels","type":"other"}]},
          "data":{"values":[[3000,1000,3000],["one","old","two"],[{"tag":"test"},{},{}]]}}]}}}
        """#
        func events(_ response: String) throws -> NativeEvents {
            try NativeEvents.logs(json(response), ref: "A", limit: 3, missing: "Missing")
        }
        let loaded = try events(response)
        precondition(loaded.entries.map(\.message) == ["one", "two", "old"])
        precondition(!loaded.isSnapshot && loaded.entries.first?.labels["tag"] == "test")
        let empty = try events(#"{"results":{"A":{"frames":[]}}}"#)
        precondition(empty.entries.isEmpty && empty.missing == "Missing")
        for bad in ["{}", response.replacingOccurrences(of: "200", with: "403"),
                    response.replacingOccurrences(of: "1000,", with: ""),
                    response.replacingOccurrences(of: "Line", with: "Unknown")] {
            precondition((try? events(bad)) == nil)
        }

        let stream = #"""
        {"type":"table","datasource":{"type":"datasource","uid":"grafana"},"options":{"showHeader":false},
         "targets":[{"refId":"A","queryType":"measurements","buffer":10,"channel":"stream/example/activity"}],
         "transformations":[{"id":"filterFieldsByName","options":{"include":{"names":["note"]}}}]}
        """#
        let table = try accepted(stream)
        precondition(table)
        for path in ["https://other.invalid", "stream/x/../y", "stream/one/$query"] {
            let invalid = try accepted(stream.replacingOccurrences(of: "stream/example/activity", with: path))
            precondition(!invalid)
        }
        let frame = try json(#"{"schema":{"fields":[{"name":"other","type":"number"},{"name":"note","type":"string"}]},"data":{"values":[[1,2],["active",null]]}}"#)
        let snapshot = try NativeEvents.measurement(frame, field: "note", limit: 2, missing: "Missing")
        precondition(snapshot.isSnapshot && snapshot.entries.map(\.message) == ["active","Missing"])
        precondition((try? NativeEvents.measurement(frame, field: "note", limit: 1, missing: "")) == nil)
        precondition((try? NativeEvents.measurement(frame, field: "other", limit: 2, missing: "")) == nil)

        let day = Panel(document: try json(#"{"type":"stat","timeFrom":"now/d","targets":[{"instant":true,"expr":"sum_over_time(m[$__range])"}]}"#).object!)
        let now = ISO8601DateFormatter().date(from: "2026-03-29T02:05:00Z")!
        let window = day.resolvingRange("now-1h").resolvingDay(in: TimeZone(identifier: "Europe/Paris")!, now: now)!
        precondition(now.timeIntervalSince(window.start) == 11100)
        precondition(window.panel.document["targets"]?.array?.first?["expr"] == .string("sum_over_time(m[11100s])"))
        let query = Panel(document: try json(#"{"targets":[{"interval":"30s","expr":"rate(m[$__interval]) / $__range_s"}]}"#).object!)
        precondition(query.resolvingRange("now-1h").document["targets"]?.array?.first?["expr"] == .string("rate(m[30s]) / 3600"))
        precondition(query.resolvingRange("now-1d").document["targets"]?.array?.first?["expr"] == .string("rate(m[144s]) / 86400"))
        let sparse = Panel(document: try json(#"{"maxDataPoints":60,"targets":[{"interval":"30s","expr":"rate(m[$__interval])"}]}"#).object!)
        precondition(sparse.resolvingRange("now-1h").document["targets"]?.array?.first?["expr"] == .string("rate(m[60s])"))
        let unknown = Panel(document: try json(#"{"targets":[{"expr":"rate(m[$__interval])"}]}"#).object!)
        precondition(unknown.resolvingRange("now-1h").document["targets"]?.array?.first?["expr"] == .string("rate(m[$__interval])"),
                     "Without a minimum interval, Grafana must choose one")
        print("PASS: log ranges, Live measurements, calendar days and interval macros")
    }
}
