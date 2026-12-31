import Foundation

@main
struct StatCoverageTests {
    private static let group = #"""
        {"type":"stat","datasource":{"uid":"metrics","type":"prometheus"},
         "options":{"graphMode":"none","textMode":"value_and_name","reduceOptions":{"calcs":["last"]}},
         "targets":[{"refId":"A","expr":"meter","legendFormat":"{{zone}} · {{source}}","instant":true},
                    {"refId":"B","expr":"estimated","legendFormat":"Estimate","instant":true,"range":false}],
         "fieldConfig":{"defaults":{"unit":"watt","decimals":0,"noValue":"Unknown","mappings":[
           {"type":"special","options":{"match":"null+nan","result":{"text":"Missing","color":"gray"}}},
           {"type":"value","options":{"0":{"text":"Off","color":"text"}}}]},
           "overrides":[
             {"matcher":{"id":"byRegexp","options":"/ · inlet$/"},"properties":[
                 {"id":"displayName","value":"${__field.labels.zone} · Input"}]},
             {"matcher":{"id":"byName","options":"West · output"},"properties":[
                 {"id":"displayName","value":"West output"}]},
             {"matcher":{"id":"byFrameRefID","options":"B"},"properties":[
                 {"id":"decimals","value":1},{"id":"color","value":{"mode":"fixed","fixedColor":"purple"}}]}
           ]}}
        """#

    private static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private static func panel(_ text: String) throws -> Panel {
        try JSONDecoder().decode(Panel.self, from: Data(text.utf8))
    }

    private static func frame(zone: String, source: String, value: String) -> String {
        #"""
        {"schema":{"fields":[{"type":"time"},{"type":"number","labels":{"zone":"\#(zone)","source":"\#(source)"}}]},
         "data":{"values":[[1000],[\#(value)]]}}
        """#
    }

    static func main() throws {
        let definition = try panel(group)
        guard let config = NativePanelConfiguration.supported(definition), let layout = config.statGroup,
              case .vector = layout, !definition.isNumberPanel else { fatalError("Expected grouped instant results") }
        let targets = definition.document["targets"]!.array!.compactMap(\.object)
        let east = frame(zone: "East", source: "inlet", value: "0")
        let west = frame(zone: "West", source: "output", value: "null")
        let standby = frame(zone: "Standby", source: "meter", value: "10.5")
        func readings(_ a: String, _ b: String) throws -> [NativeStatReading] {
            let response = try json(#"{"results":{"A":{"frames":[\#(a)]},"B":{"frames":[\#(b)]}}}"#)
            return try layout.decode(response, targets: targets, configuration: config)
        }
        let rows = try readings(east + "," + west, standby)
        precondition(rows.map(\.label) == ["East · Input", "West output", "Estimate"])
        precondition(rows.map(\.value) == [0, nil, 10.5] && rows.map(\.formatted).prefix(2) == ["Off", "Missing"])
        precondition(rows.last?.fixedColor == "purple" && rows.last?.decimals == 1)
        do {
            _ = try readings(east, "")
            fatalError("A null mapping must not describe a series that wasn't returned")
        } catch NativePanelError.unsupported {}
        let unmapped = try panel(group.replacingOccurrences(of: "null+nan", with: "null").replacingOccurrences(
            of: #"{"type":"special","options":{"match":"null","result":{"text":"Missing","color":"gray"}}},"#, with: ""))
        let plain = NativePanelConfiguration.supported(unmapped)!
        let absent = try plain.statGroup!.decode(try json(#"{"results":{"A":{"frames":[\#(east)]},"B":{"frames":[]}}}"#),
                                                 targets: targets, configuration: plain)
        precondition(absent.last?.label == "Estimate" && absent.last?.formatted == "Unknown")
        for mode in ["background", "background_solid"] {
            let hidden = try panel(#"""
                {"type":"stat","datasource":{"uid":"metrics","type":"prometheus"},
                 "options":{"colorMode":"\#(mode)","reduceOptions":{"calcs":["lastNotNull"]}},
                 "targets":[{"refId":"A","expr":"up"},{"refId":"B","expr":"down","hide":true}],
                 "fieldConfig":{"defaults":{"unit":"short"},"overrides":[]}}
                """#)
            precondition(hidden.isNumberPanel && NativePanelConfiguration.supported(hidden)?.isMultiStat == false,
                         "A hidden query must not change a stat's layout")
        }
        for expr in [#"up{env=\"[[env]]\"}"#, #"up{env=~\"[[env:regex]]\"}"#] {
            let legacy = try panel(#"{"type":"stat","datasource":{"uid":"m","type":"prometheus"},"options":{"reduceOptions":{"calcs":["lastNotNull"]}},"targets":[{"refId":"A","expr":"\#(expr)"}]}"#)
            precondition(NativePanelConfiguration.supported(legacy) == nil, "Legacy variables need Grafana")
        }
        let posix = try panel(#"{"type":"stat","datasource":{"uid":"m","type":"prometheus"},"options":{"reduceOptions":{"calcs":["lastNotNull"]}},"targets":[{"refId":"A","expr":"up{env=~\"[[:alpha:]]+\"}"}]}"#)
        precondition(NativePanelConfiguration.supported(posix) != nil, "A character class is not a variable")
        for (entities, valid) in [("[null,null]", true), (#"[null,{"Inf":[1]}]"#, false)] {
            let response = try json(#"{"results":{"A":{"frames":[{"data":{"values":[[1,2],[7,null]],"entities":\#(entities)}}]}}}"#)
            precondition(((try? NativeFrameDecoder.checkSpecialValues(response)) != nil) == valid, "Infinity must not read as an older sample")
        }
        let repeated = east.replacingOccurrences(of: "[1000],[0]", with: "[1000,2000],[0,1]")
        for invalid in [repeated, east.replacingOccurrences(of: "East", with: ""), east + "," + east] {
            do {
                _ = try readings(invalid, standby)
                fatalError("A malformed vector cannot be rendered as one instant query")
            } catch NativePanelError.invalidFrames {} catch NativePanelError.unsupported {}
        }
        for (old, new) in [("null+nan", "nan"), ("inlet$/", ".*$/"), ("displayName", "custom.lineWidth"),
                           ("{{zone}}", "{{zone"), ("last", "mean"), ("prometheus", "other")] {
            let badPanel = try panel(group.replacingOccurrences(of: old, with: new))
            precondition(NativePanelConfiguration.supported(badPanel) == nil)
        }
        try backgroundStats()
        try barGauges()
        try portUtilization()
        print("Passed background stats, labeled instant stats, overrides, mappings, missing frames, automatic bars, gradients and port utilization")
    }

    private static func backgroundStats() throws {
        let definition = #"""
        {"type":"stat","targets":[{"refId":"A","expr":"queue_depth"}],
         "fieldConfig":{"defaults":{"unit":"none","noValue":"No sample",
          "thresholds":{"mode":"absolute","steps":[{"value":null,"color":"green"},{"value":80,"color":"red"}]},
          "mappings":[{"type":"value","options":{"0":{"text":"Empty","color":"blue"}}}]}},
         "options":{"colorMode":"background","graphMode":"area","reduceOptions":{"calcs":["last"]}}}
        """#
        let stat = try panel(definition)
        guard let config = NativePanelConfiguration.supported(stat) else {
            fatalError("A beta-compatible background stat must still render natively")
        }
        precondition(stat.isNumberPanel && config.statColorMode == .background && config.statShowsTrend)
        precondition(config.statColorName(79) == "green" && config.statColorName(80) == "red")
        precondition(config.statColorName(0) == "blue" && config.valueText(0) == "Empty")
        precondition(config.statColorName(nil) == nil && config.valueText(nil) == "No sample")
        precondition(config.statColorName(nil, fixedFieldColor: "purple") == nil)
        precondition(config.statColorName(80, fixedFieldColor: "purple") == "purple")
        precondition(config.statColorName(0, fixedFieldColor: "purple") == "blue")

        let solid = try panel(definition.replacingOccurrences(of: "background", with: "background_solid"))
        precondition(NativePanelConfiguration.supported(solid)?.statColorMode == .backgroundSolid)
        for mode in ["none", "value", "unknown"] {
            let modified = try panel(definition.replacingOccurrences(of: "background", with: mode))
            let configuration = NativePanelConfiguration.supported(modified)
            switch mode {
            case "none": precondition(configuration?.statColorMode == NativeStatColorMode.none && configuration?.statColorName(80) == nil)
            case "value": precondition(configuration?.statColorMode == .value && configuration?.statColorName(80) == "red")
            default: precondition(configuration == nil)
            }
        }
        let vector = try panel(group.replacingOccurrences(of: #""graphMode":"none""#,
                                                           with: #""graphMode":"none","colorMode":"background""#))
        guard let vectorConfig = NativePanelConfiguration.supported(vector), vectorConfig.isMultiStat else {
            fatalError("Grouped background stat rejected")
        }
        precondition(vectorConfig.statColorName(nil) == "gray" && vectorConfig.valueText(nil) == "Missing")
    }

    private static func portUtilization() throws {
        let definition = #"""
        {"type":"bargauge","targets":[{"refId":"A","instant":true,"range":false,"legendFormat":"{{zone}} · {{source}}"}],
         "fieldConfig":{"defaults":{"unit":"percentunit","min":0,"max":1,"decimals":3,"noValue":"No sample",
          "color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"value":null,"color":"blue"},
            {"value":0.8,"color":"orange"},{"value":0.95,"color":"red"}]},
          "mappings":[{"type":"range","options":{"from":1e-18,"to":0.000009999999,"result":{"index":0,"text":"<0.001%"}}}]},
          "overrides":[{"matcher":{"id":"byName","options":"West · a"},"properties":[{"id":"displayName","value":"Input"}]},
                       {"matcher":{"id":"byName","options":"West · b"},"properties":[{"id":"displayName","value":"Output"}]},
                       {"matcher":{"id":"byName","options":"Input"},"properties":[{"id":"links","value":[
                         {"title":"Inspect","url":"/d/rates?from=${__from}&to=${__to}"}]}]}]},
         "options":{"displayMode":"basic","namePlacement":"left","orientation":"horizontal","showUnfilled":true,
           "sizing":"auto","minVizHeight":18,"text":{"valueSize":14},"valueMode":"color",
           "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false}}}
        """#
        let gauge = try panel(definition)
        guard let config = NativePanelConfiguration.supported(gauge) else { fatalError("Port gauge rejected") }
        precondition(config.barGaugeValueSize == 14 && config.barGaugeMinHeight == 18 && config.barGaugeShowsUnfilled)
        let frames = zip(["a", "b", "c", "d", "e"], ["0.000002", "0", "null", "0.95", "1.25"])
            .map { frame(zone: "West", source: $0, value: $1) }.joined(separator: ",")
        let response = try json(#"{"results":{"A":{"frames":[\#(frames)]}}}"#)
        let original = try NativeFrameDecoder.decode(response, targets: gauge.document["targets"]!.array!.compactMap(\.object))
        let series = try config.applyingSeriesOverrides(to: original)
        let date = Date()
        let bars = NativePanelResult(series: series, from: date, to: date, loadedAt: date).barGaugeReadings(configuration: config)
        precondition(bars.map(\.id) == original.map(\.id))
        precondition(bars.map(\.label) == ["Input", "Output", "West · c", "West · d", "West · e"])
        precondition(bars[0].link == nil, "An alias must not adopt a different field's link")
        precondition(bars.map(\.fraction) == [0.000002, 0, nil, 0.95, 1])
        precondition(config.valueText(bars[0].value) == "<0.001%" && config.valueText(bars[2].value) == "No sample")
        precondition(config.valueText(1e-18) == "<0.001%" && config.valueText(0.000009999999) == "<0.001%")
        for value in [0.0, 0.00001, 0.95, 1.25] {
            precondition(config.valueText(value) == MetricFormat.string(value, unit: "percentunit", decimals: 3))
        }
        let collision = try panel(definition.replacingOccurrences(of: "Output", with: "West · c"))
        guard let ambiguous = NativePanelConfiguration.supported(collision) else { fatalError("Expected a runtime conflict") }
        do {
            _ = try ambiguous.applyingSeriesOverrides(to: original)
            fatalError("Aliased port must not obscure another port")
        } catch NativePanelError.unsupported {}
        for (old, new) in [("byName", "byFrameRefID"), ("West · a", "West · b"), ("Output", "$unknown"),
                           ("Output", "${__field.labels.zone}"), ("Output", ""), ("displayName", "unit"),
                           (":18,", ":18.5,"), (":18,", ":-1,"), (":18,", ":129,"), (":18,", ":\"18\","),
                           ("14", "0"), ("14", "1000"), ("14", "\"14\""), ("14", "14,\"titleSize\":10"),
                           ("\"index\":0", "\"color\":\"red\""), ("1e-18", "1")] {
            let invalid = try panel(definition.replacingOccurrences(of: old, with: new))
            precondition(NativePanelConfiguration.supported(invalid) == nil)
        }
    }

    private static func barGauges() throws {
        let basic = #"""
        {"type":"bargauge","targets":[{"instant":true,"range":false}],
         "fieldConfig":{"defaults":{"unit":"bps","min":0,"color":{"mode":"fixed","fixedColor":"blue"}},
         "overrides":[{"matcher":{"id":"byName","options":"East"},"properties":[{"id":"links","value":[
           {"title":"Inspect","url":"/d/rates?from=${__from}&to=${__to}"}]}]}]},
         "options":{"displayMode":"basic","namePlacement":"left","orientation":"horizontal",
                    "reduceOptions":{"calcs":["lastNotNull"]}}}
        """#
        let gradient = #"""
        {"type":"bargauge","fieldConfig":{"defaults":{"unit":"percent","min":0,"max":100,
         "thresholds":{"mode":"absolute","steps":[{"color":"green"},{"color":"orange","value":60},{"color":"red","value":80}]}}},
         "options":{"displayMode":"gradient","namePlacement":"top","orientation":"horizontal",
                    "reduceOptions":{"calcs":["lastNotNull"]}}}
        """#
        guard let config = NativePanelConfiguration.supported(try panel(basic)),
              let color = NativePanelConfiguration.supported(try panel(gradient)), color.barGaugeGradient else {
            fatalError("Supported horizontal gauges rejected")
        }
        let date = Date()
        func result(_ values: [Double?]) -> NativePanelResult {
            let series = zip(["East", "West", "North"], values).map { label, value in
                NativeSeries(id: label, name: label, samples: [.init(timestamp: date, value: value)])
            }
            return NativePanelResult(series: series, from: date, to: date, loadedAt: date)
        }
        let bars = result([5, 10, nil]).barGaugeReadings(configuration: config)
        precondition(bars.map(\.fraction) == [0.5, 1, nil] && bars.first?.link != nil && bars[1].link == nil)
        let accepted = try config.applyingSeriesOverrides(to: result([0, nil]).series)
        precondition(accepted.count == 2)
        do {
            _ = try config.applyingSeriesOverrides(to: result([-1]).series)
            fatalError("A negative sample cannot set the upper bound of a zero-based bar")
        } catch NativePanelError.unsupported {}
        precondition(result([0, nil]).barGaugeReadings(configuration: config).map(\.fraction) == [0, nil])
        precondition(result([80]).barGaugeReadings(configuration: color).first?.fraction == 0.8)
        for invalid in [basic.replacingOccurrences(of: "/d/rates", with: "//elsewhere.invalid/d/rates"),
                        gradient.replacingOccurrences(of: "80", with: "50"),
                        gradient.replacingOccurrences(of: "absolute", with: "percentage")] {
            let badPanel = try panel(invalid)
            precondition(NativePanelConfiguration.supported(badPanel) == nil)
        }
    }
}
