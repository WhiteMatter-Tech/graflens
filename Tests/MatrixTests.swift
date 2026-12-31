import Foundation

@main
struct MatrixTests {
    static func main() throws {
        let document = try json(
            #"""
            {"type":"barchart","datasource":{"type":"prometheus","uid":"example"},
             "targets":[{"refId":"A","expr":"sum by(day,category)(test_metric)","instant":true,"range":false,"format":"table"}],
             "transformations":[{"id":"groupingToMatrix","options":{"rowField":"stamp","columnField":"category","valueField":"Value","emptyValue":"zero"}}],
             "fieldConfig":{"defaults":{"unit":"s","decimals":1,"min":0,"noValue":"No samples","custom":{"axisWidth":75}},
                 "overrides":[{"matcher":{"id":"byName","options":"blue"},"properties":[{"id":"displayName","value":"Blue set"},
                 {"id":"color","value":{"mode":"fixed","fixedColor":"#4867AB"}}]}]},
             "options":{"stacking":"normal","legend":{"showLegend":true,"displayMode":"list","placement":"bottom","calcs":[]},
                        "tooltip":{"mode":"multi","sort":"desc","hideZeros":false}}}
            """#
        ).object!
        let panel = Panel(document: document)
        let variable = try JSONDecoder().decode(
            TemplateVariable.self,
            from: Data(
                #"{"name":"zone","includeAll":true,"multi":true,"allValue":"east|west","current":{"value":["$__all"]}}"#.utf8))
        var source = document
        var target = document["targets"]!.array!.first!.object!
        target["expr"] = .string(#"label_replace(metric{zone=~"${zone:regex}"}, "stamp", "$1", "day", "(.*)")"#)
        source["targets"] = .array([.object(target)])
        let unresolved = Panel(document: source)
        precondition(NativePanelConfiguration.supported(unresolved) == nil)
        let prepared = unresolved.resolvingSelectors([variable], selections: [:])
        precondition(NativePanelConfiguration.supported(prepared)?.kind == "barchart")
        precondition(prepared.document["targets"]?.array?.first?["expr"]?.string?.contains("east|west") == true)
        for values in [[".*"], ["a|b"], ["bad\""], ["$host"], []] {
            let unsafe = unresolved.resolvingSelectors([variable], selections: ["zone": values])
            precondition(NativePanelConfiguration.supported(unsafe) == nil)
        }
        let targets = document["targets"]!.array!.compactMap(\.object)
        let fields =
            #"[{"name":"Time","type":"time"},{"name":"Value","type":"number"},{"name":"category","type":"string"},{"name":"stamp","type":"string"}]"#
        func result(_ columns: String, fields schema: String? = nil) throws -> JSONValue {
            try json(
                #"{"results":{"A":{"status":200,"frames":[{"schema":{"fields":"# + (schema ?? fields)
                    + #"},"data":{"values":"# + columns + "}}]}}}")
        }

        let native = NativeMatrix.configuration(panel)
        precondition(native?.kind == "barchart" && native?.unit == "s" && native?.decimals == 1)
        let good = try result(#"[[1,1,1],[2,5,7],["blue","red","red"],["12-31","12-31","01-01"]]"#)
        let output = try NativeMatrix.decode(good, targets: targets, panel: panel)
        precondition(output.settings.stacked && output.settings.noValue == "No samples")
        precondition(output.rows.map(\.id) == ["12-31", "01-01"], "Preserve frame order across year boundaries")
        precondition(output.rows.map(\.values) == [[2, 5], [0, 7]], "Pivot cells and fill only absent combinations with zero")
        precondition(output.series.map(\.label) == ["Blue set", "red"])
        precondition(output.series.map(\.color) == ["#4867AB", nil])

        func sample(_ stamp: String, _ category: String, _ value: String, time: Int = 1000, extraLabel: String = "") -> String {
            #"""
            {"schema":{"refId":"A","fields":[{"name":"Time","type":"time"},{"name":"Value","type":"number",
            "labels":{"stamp":"\#(stamp)","category":"\#(category)"\#(extraLabel)}}]},"data":{"values":[[\#(time)],[\#(value)]]}}
            """#
        }
        func vector(_ samples: [String]) throws -> JSONValue {
            try json(#"{"results":{"A":{"status":200,"frames":["# + samples.joined(separator: ",") + "]}}}")
        }
        let blue = sample("12-31", "blue", "2")
        let red = sample("12-31", "red", "5")
        let next = sample("01-01", "red", "7")
        let combined = try NativeMatrix.decode(vector([blue, red, next]), targets: targets, panel: panel)
        precondition(combined.rows.map(\.id) == output.rows.map(\.id))
        precondition(combined.rows.map(\.values) == output.rows.map(\.values))
        precondition(combined.series.map(\.label) == output.series.map(\.label))
        for bad in [
            try vector([blue, blue]),
            try vector([blue, sample("12-31", "red", "5", time: 1001)]),
            try vector([blue, sample("12-31", "red", "null")]),
            try vector([
                sample("12-31", "blue", "2", extraLabel: #","extra":"A""#),
                sample("12-31", "blue", "5", extraLabel: #","extra":"B""#),
            ]),
        ] {
            precondition((try? NativeMatrix.decode(bad, targets: targets, panel: panel)) == nil)
        }

        var grouped = document
        grouped["options"] = .object(["stacking": .string("none")])
        let groupedMatrix = try NativeMatrix.decode(good, targets: targets, panel: Panel(document: grouped))
        precondition(!groupedMatrix.settings.stacked)
        let empty = try NativeMatrix.decode(json(#"{"results":{"A":{"frames":[]}}}"#), targets: targets, panel: panel)
        precondition(empty.rows.isEmpty && empty.series.isEmpty)

        for patch in [
            [
                "transformations": try json(
                    #"[{"id":"groupingToMatrix","options":{"rowField":"stamp","columnField":"category","valueField":"Value","emptyValue":"null"}}]"#
                )
            ],
            ["options": try json(#"{"stacking":"percent"}"#)],
            ["options": try json(#"{"orientation":"horizontal"}"#)],
            ["targets": try json(#"[{"refId":"A","expr":"test_metric","instant":false,"range":true,"format":"table"}]"#)],
            [
                "fieldConfig": try json(
                    #"{"overrides":[{"matcher":{"id":"byRegexp","options":".*"},"properties":[{"id":"unit","value":"s"}]}]}"#)
            ],
        ] {
            precondition(NativeMatrix.configuration(Panel(document: document.merging(patch) { _, value in value })) == nil)
        }

        for bad in [
            try result(#"[[1,1],[2,5],["blue","blue"],["12-31","12-31"]]"#),
            try result(#"[[1],[null],["blue"],["12-31"]]"#),
            try result(#"[[1],[-1],["blue"],["12-31"]]"#),
            try result(#"[[1],[2],["blue"],[]]"#),
            try result(
                #"[[1],[2],["blue"],["12-31"]]"#,
                fields: fields.replacingOccurrences(of: #""Value","type":"number""#, with: #""Value","type":"string""#)),
            try json(#"{"results":{"A":{"status":403,"error":"denied","frames":[]}}}"#),
            try json(#"{"results":{"B":{"frames":[]}}}"#),
        ] {
            precondition((try? NativeMatrix.decode(bad, targets: targets, panel: panel)) == nil)
        }
        print("PASS: native matrix configuration, pivot, display settings, empty results, and fallback checks")
    }

    private static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }
}
