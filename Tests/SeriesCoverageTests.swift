import Foundation

@main
struct SeriesCoverageTests {
    static func main() throws {
        func parse(_ json: String) throws -> NativePanelConfiguration? {
            NativePanelConfiguration.supported(try JSONDecoder().decode(Panel.self, from: Data(json.utf8)))
        }
        let chart = #"""
        {"type":"timeseries","fieldConfig":{"defaults":{"unit":"percent","min":0,
         "custom":{"lineInterpolation":"stepAfter","axisSoftMax":6,"thresholdsStyle":{"mode":"line"}},
         "thresholds":{"mode":"absolute","steps":[{"color":"text"},{"color":"orange","value":3}]},
         "mappings":[{"type":"value","options":{"0":{"text":"Idle","color":"green"}}}]},
         "overrides":[
          {"matcher":{"id":"byRegexp","options":"/ · core$/"},"properties":[
            {"id":"displayName","value":"${__field.labels.host} · Core"},
            {"id":"color","value":{"mode":"fixed","fixedColor":"purple"}},
            {"id":"custom.lineStyle","value":{"fill":"dash","dash":[6,4]}}]},
          {"matcher":{"id":"byFrameRefID","options":"B"},"properties":[{"id":"decimals","value":1}]},
          {"matcher":{"id":"byName","options":"Events"},"properties":[
            {"id":"custom.axisPlacement","value":"right"},{"id":"custom.axisLabel","value":"Count"},
            {"id":"unit","value":"short"},{"id":"custom.drawStyle","value":"bars"},
            {"id":"custom.fillOpacity","value":25},{"id":"custom.lineWidth","value":0},
            {"id":"custom.showPoints","value":"always"}]},
          {"matcher":{"id":"byName","options":"Service"},"properties":[
            {"id":"links","value":[{"title":"Details","url":"/d/example?from=${__from}&to=${__to}"}]}]}
        ]}}
        """#
        guard let config = try parse(chart) else { fatalError("Supported chart was rejected") }
        precondition(config.seriesStyle.interpolation == .stepAfter)
        precondition(config.seriesStyle.thresholdLines && config.thresholds.last?.value == 3)
        precondition(config.valueText(0) == "Idle" && config.valueText(nil) != "Idle")
        let start = Date(timeIntervalSince1970: 1_000)
        func line(_ name: String, _ ref: String, _ value: Double) -> NativeSeries {
            NativeSeries(id: ref, name: name, samples: [.init(timestamp: start, value: value)],
                         refID: ref, labels: ["host": "Example"])
        }
        let lines = try config.applyingSeriesOverrides(to: [
            line("Host · core", "A", 2), line("Latest", "B", 3.2),
            line("Events", "C", 2500), line("Service", "D", 1)
        ])
        precondition(lines[0].name == "Example · Core" && lines[0].id == "A")
        precondition(config.fixedColor(for: lines[0]) == "purple" && config.style(for: lines[0]).dash == [6, 4])
        precondition(config.style(for: lines[1]).decimals == 1)
        let style = config.style(for: lines[2])
        precondition(style.rightAxis?.unit == "short" && style.drawing == .bars && style.fill == 0.25)
        precondition(config.seriesOverride(for: lines[3])?.links.count == 1)
        let result = NativePanelResult(series: lines, from: start, to: start, loadedAt: start)
        let axes = NativeSeriesAxes(result, series: lines, configuration: config)
        precondition(axes.primary == 0...6 && axes.secondary?.contains(2500) == true)
        let large = NativeSeriesAxes(result, series: [line("Larger", "A", 90)], configuration: config)
        precondition(large.primary.upperBound > 90, "Soft maxima may not clip peaks")
        for (old, new) in [
            ("stepAfter", "smooth"), ("\"stepAfter\"", "false"), ("\"axisSoftMax\":6", "\"axisSoftMax\":true"),
            ("\"value\":3", "\"value\":\"broken\""),
            (" · core$/", " · .*$/"), ("[6,4]", "[6,0]"), ("right", "hidden"), ("/d/example", "//invalid.example"),
            ("${__field.labels.host}", "${__field.values.host}"), ("\"color\":\"orange\"", "\"color\":\"invalid\"")
        ] {
            let invalid = try parse(chart.replacingOccurrences(of: old, with: new))
            precondition(invalid == nil, "Unsafe chart option \(new)")
        }
        let points = try parse(#"{"type":"timeseries","fieldConfig":{"defaults":{"custom":{"lineWidth":0,"showPoints":"always","pointSize":6}}}}"#)
        precondition(points?.seriesStyle.width == 0 && points?.seriesStyle.pointSize == 6)
        let states = NativeSeries(id: "S", name: "State", samples: [
            .init(timestamp: start, value: 0), .init(timestamp: start.addingTimeInterval(10), value: 1),
            .init(timestamp: start.addingTimeInterval(20), value: nil)
        ])
        precondition(states.nearest(to: start.addingTimeInterval(9), interpolation: .stepAfter)?.value == 0)
        precondition(states.nearest(to: start.addingTimeInterval(10), interpolation: .stepAfter)?.value == 1)
        precondition(states.nearest(to: start.addingTimeInterval(11), interpolation: .stepAfter) == nil)
        precondition(states.nearest(to: start.addingTimeInterval(25), interpolation: .stepAfter) == nil)
        var noLabel = line("Host · core", "A", 1)
        noLabel.labels = [:]
        for input in [noLabel, line("Host · core", "B", 5)] {
            do {
                _ = try config.applyingSeriesOverrides(to: [input])
                fatalError("Missing alias label or overlapping overrides must fall back")
            } catch NativePanelError.unsupported {}
        }
        let rawName = try NativeFrameDecoder.legendName("{{name}} · {{other}}", labels: ["name": "{{other}}"],
                                                      fallback: "unknown")
        precondition(rawName == "{{other}} · ", "Do not reinterpret labels or show missing template fields")
        let absent = try NativeFrameDecoder.legendName("{{absent}}", labels: [:], fallback: "Fallback")
        precondition(absent == "Fallback")
        do {
            _ = try NativeFrameDecoder.legendName("{{broken", labels: [:], fallback: "")
            fatalError("Malformed legend")
        } catch NativePanelError.unsupported {}
        let frames = (0..<81).map { index in
            #"{"schema":{"fields":[{"type":"time"},{"type":"number","labels":{"source":"\#(index)"}}]},"data":{"values":[[1000],[\#(index)]]}}"#
        }
        let data = Data(#"{"results":{"A":{"frames":[\#(frames.joined(separator: ","))]}}}"#.utf8)
        let response = try JSONDecoder().decode(JSONValue.self, from: data)
        let targets = [["refId": JSONValue.string("A"), "legendFormat": .string("{{source}}")]]
        let broad = try NativeFrameDecoder.decode(response, targets: targets, limit: 1024)
        precondition(broad.map(\.latest) == (0..<81).map { Double($0) })
        do {
            _ = try NativeFrameDecoder.decode(response, targets: targets, limit: 80)
            fatalError("Over-limit results must never be truncated")
        } catch NativePanelError.unsupported {}
        for total in [0, 1, 16, 17, 64, 65, 103, 1024] {
            let last = NativeSeriesPage(total: total, requested: Int.max)
            let indices = (0..<last.count).flatMap { NativeSeriesPage(total: total, requested: $0).range }
            precondition(indices == Array(0..<total) && last.index == last.count - 1)
            precondition(NativeSeriesPage(total: total, requested: -1).index == 0)
        }
        print("PASS: series styles, independent scales, labels, links, overrides and complete paging")
    }
}
