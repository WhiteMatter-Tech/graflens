import Foundation

enum NativeStatTextMode: String {
    case auto, value, name
    case valueAndName = "value_and_name"
}

enum NativeStatColorMode: String {
    case value, none, background
    case backgroundSolid = "background_solid"

    var usesBackground: Bool { self == .background || self == .backgroundSolid }
}

/// Native rendering is opt-in by capability, with the original panel always available.
struct NativePanelConfiguration {
    let kind: String
    let unit: String
    let decimals: Int?
    let minimum: Double?
    let maximum: Double?
    let reducer: String
    let fixedColor: String?
    let thresholds: [NativeThreshold]
    var statGroup: NativeStatGroup?
    var seriesOverrides: [NativeSeriesOverride] = []
    var seriesStyle = NativeSeriesStyle()
    var noValue: String?
    var mappings: [NativeValueMapping] = []
    var statTextMode: NativeStatTextMode = .auto
    var statColorMode: NativeStatColorMode = .value
    var statShowsTrend = true
    var barGaugeGradient = false
    var barGaugeShowsUnfilled = true
    var barGaugeValueSize: Int?
    var barGaugeMinHeight: Int?
    var axisSoftMin: Double?
    var isMultiStat: Bool { statGroup != nil }
    var statFields: [NativeStatField] {
        guard case .fixed(let fields) = statGroup else { return [] }
        return fields
    }

    // PromQL label_replace uses a literal capture reference. No template evaluation here.
    static func isLiteralExpression(_ expression: String) -> Bool {
        if expression.contains("label_replace(") {
            return !expression.replacingOccurrences(of: "\"$1\"", with: "")
                .replacingOccurrences(of: "\"$1.0\"", with: "").contains("$")
        }
        return !expression.contains("$")
    }

    static func supported(_ panel: Panel) -> NativePanelConfiguration? {
        let panel = panel.withoutHiddenTargets
        guard !JSONValue.object(panel.document).containsLegacyVariable else { return nil }
        var document = panel.document
        if document["links"] != nil {
            guard NativePanelLinks.supports(panel) else { return nil }
            document.removeValue(forKey: "links")
        }
        if panel.type == "text" { return NativeMarkdown.configuration(panel) }
        if panel.type == "state-timeline" { return NativeTimeline.configuration(panel) }
        if let source = NativeEvents.Source(panel) { return source.configuration }
        if panel.type == "barchart" || panel.type == "table" {
            guard let expr = document["targets"]?.array?.first?["expr"]?.string,
                  NativePanelConfiguration.isLiteralExpression(expr) else { return nil }
            return panel.type == "table" ? NativeTable.configuration(panel) : NativeMatrix.configuration(panel)
        }
        if panel.type == "timeseries" {
            guard NativeRenameByRegex.parse(document["transformations"]) != nil else { return nil }
            document.removeValue(forKey: "transformations")
        }
        let overrides = panel.document["fieldConfig"]?["overrides"] ?? .array([])
        guard let rules = overrides.array else { return nil }
        let vectorStat = NativeStatGroup.isVector(panel)
        if vectorStat {
            guard NativeStatGroup.supports(panel), rules.allSatisfy({ rule in
                rule["properties"]?.array?.allSatisfy {
                    ["color", "decimals", "displayName"].contains($0["id"]?.string ?? "")
                } == true
            }) else { return nil }
        }
        if panel.type == "bargauge", !rules.allSatisfy(NativeSeriesOverride.supportsBarGaugeRule) {
            return nil
        }
        var seriesOverrides: [NativeSeriesOverride] = []
        var seriesStyle = NativeSeriesStyle()
        if panel.type == "timeseries" || vectorStat || panel.type == "bargauge" {
            guard let style = NativeSeriesStyle.parse(panel.fieldDefaults["custom"]?.object ?? [:]),
                  let parsed = NativeSeriesOverride.parse(rules, base: style) else { return nil }
            seriesStyle = style
            seriesOverrides = parsed
            // Matcher anchors, field templates and links were checked by the override parser.
            if var fields = document["fieldConfig"]?.object {
                fields.removeValue(forKey: "overrides")
                document["fieldConfig"] = .object(fields)
            }
        }
        if let targets = document["targets"]?.array {
            document["targets"] = .array(targets.map { entry in
                guard var target = entry.object, let expression = target["expr"]?.string,
                      isLiteralExpression(expression) else { return entry }
                target.removeValue(forKey: "expr")
                return .object(target)
            })
        }
        // Titles, query text and other settings may still use dashboard variables.
        guard !JSONValue.object(document).containsVariable else { return nil }
        guard let kind = panel.type, ["timeseries", "stat", "gauge", "bargauge"].contains(kind),
              kind == "timeseries" || (panel.document["transformations"]?.array ?? []).isEmpty,
              panel.document["timeFrom"]?.string?.isEmpty != false,
              panel.document["timeShift"]?.string?.isEmpty != false,
              panel.document["repeat"]?.string?.isEmpty != false else { return nil }
        let f = panel.fieldDefaults
        let grouped = kind == "stat" && !vectorStat && (panel.document["targets"]?.array?.count ?? 0) > 1
        guard kind == "timeseries" || kind == "bargauge" || vectorStat || grouped || rules.isEmpty else { return nil }
        guard let mappings = NativeValueMapping.parse(f["mappings"]),
              kind == "timeseries" || (kind == "stat" && !grouped) || kind == "bargauge" || mappings.isEmpty,
              f["noValue"] == nil || f["noValue"]?.string != nil else { return nil }
        let custom = f["custom"]?.object ?? [:]
        guard f["displayName"]?.string == nil,
              f["links"]?.array?.isEmpty != false,
              custom["scaleDistribution"]?["type"]?.string ?? "linear" == "linear",
              custom["stacking"]?["mode"]?.string ?? "none" == "none",
              custom["axisPlacement"]?.string ?? "auto" != "right",
              custom["axisPlacement"]?.string ?? "auto" != "hidden",
              custom["drawStyle"]?.string ?? "line" == "line",
              kind == "timeseries" || (custom["lineInterpolation"]?.string ?? "linear") == "linear",
              custom["spanNulls"] == nil || custom["spanNulls"] == .bool(false),
              custom["insertNulls"] == nil || custom["insertNulls"] == .bool(false),
              custom["axisSoftMin"] == nil || (kind == "timeseries" && custom["axisSoftMin"]?.double == 0),
              kind == "timeseries" || custom["axisSoftMax"] == nil,
              custom["hideFrom"]?["viz"]?.bool != true,
              custom["axisCenteredZero"]?.bool != true,
              custom["transform"]?.string == nil || custom["transform"]?.string == "none",
              custom["fillBelowTo"]?.string?.isEmpty != false,
              custom["axisLabel"]?.string?.isEmpty != false,
              kind == "timeseries" || (custom["thresholdsStyle"]?["mode"]?.string ?? "off") == "off" else { return nil }
        let unit = f["unit"]?.string ?? "none"
        guard MetricFormat.supports(unit) else { return nil }
        let min = f["min"]?.double, max = f["max"]?.double
        guard min == nil || (min!.isFinite && abs(min!) < 1e100), max == nil || (max!.isFinite && abs(max!) < 1e100),
              min == nil || max == nil || min! < max! else { return nil }
        if unit == "bool" {
            guard kind == "stat" ||
                    (kind == "timeseries" && (min == nil || min == 0) && (max == nil || max == 1)) else { return nil }
        }
        let colorMode = f["color"]?["mode"]?.string ?? (kind == "timeseries" ? "palette-classic" : "thresholds")
        guard (kind == "timeseries" ? ["palette-classic", "fixed"] : ["thresholds", "fixed"]).contains(colorMode) else { return nil }
        guard f["thresholds"]?["mode"]?.string ?? "absolute" == "absolute" else { return nil }
        let thresholdSteps = f["thresholds"]?["steps"]?.array ?? []
        if seriesStyle.thresholdLines {
            guard !thresholdSteps.isEmpty, thresholdSteps.enumerated().allSatisfy({ index, step in
                guard step["color"]?.string != nil else { return false }
                if step["value"] == nil || step["value"] == .null { return index == 0 }
                return step["value"]?.double?.isFinite == true
            }) else { return nil }
        }
        let fixedColor = colorMode == "fixed" ? f["color"]?["fixedColor"]?.string : nil
        if colorMode == "fixed" && (fixedColor == nil || !supportsColor(fixedColor!)) { return nil }
        guard thresholdSteps.allSatisfy({ step in
            let color = step["color"]?.string ?? "green"
            return supportsColor(color) || (["stat", "timeseries"].contains(kind) && color == "text")
        }) else { return nil }
        let reducer = panel.options["reduceOptions"]?["calcs"]?.array?.first?.string ?? "lastNotNull"
        if kind != "timeseries" {
            guard ["lastNotNull", "last"].contains(reducer),
                  (panel.options["reduceOptions"]?["calcs"]?.array?.count ?? 1) <= 1,
                  panel.options["reduceOptions"]?["values"]?.bool != true,
                  panel.options["reduceOptions"]?["fields"]?.string?.isEmpty != false,
                  kind == "stat" || panel.options["textMode"]?.string ?? "auto" != "name" else { return nil }
        }
        let textMode = NativeStatTextMode(rawValue: panel.options["textMode"]?.string ?? "auto")
        let statColorMode = NativeStatColorMode(rawValue: panel.options["colorMode"]?.string ?? "value")
        let graphMode = panel.options["graphMode"]?.string ?? "area"
        if kind == "stat" {
            guard textMode != nil,
                  statColorMode != nil,
                  ["none", "area"].contains(graphMode) else { return nil }
        }
        guard kind != "gauge" || (min != nil && max != nil) else { return nil }
        let gradient = kind == "bargauge" && panel.options["displayMode"] == .string("gradient")
        var barValueSize: Int?
        var barMinHeight: Int?
        if kind == "bargauge" {
            let options = panel.options
            // Text-only ranges change the caption, never the raw bar length or threshold color.
            guard mappings.allSatisfy({ mapping in
                guard !gradient, case .range(_, let output) = mapping else { return false }
                return output.color == nil && output.text?.isEmpty == false
            }) else { return nil }
            if let text = options["text"] {
                guard !gradient, text.object?.count == 1,
                      let size = text["valueSize"]?.int, (8...48).contains(size) else { return nil }
                barValueSize = size
            }
            if let height = options["minVizHeight"] {
                guard !gradient, let points = height.int, (1...128).contains(points) else { return nil }
                barMinHeight = points
            }
            // A shared automatic upper bound is well-defined for nonnegative instant vectors.
            if max == nil {
                guard min == 0, f["max"] == nil, !gradient, colorMode == "fixed",
                      let targets = document["targets"]?.array, !targets.isEmpty,
                      targets.allSatisfy({ $0["instant"] == .bool(true) && $0["range"] == .bool(false) })
                else { return nil }
            }
            if gradient {
                guard let min, let max, colorMode == "thresholds", thresholdSteps.count >= 2,
                      thresholdSteps.first?["value"] == nil || thresholdSteps.first?["value"] == .null,
                      options["namePlacement"] == .string("top") else { return nil }
                var previous = min
                for step in thresholdSteps.dropFirst() {
                    guard let next = step["value"]?.double, next > previous, next <= max else { return nil }
                    previous = next
                }
            }
            guard Set(f.keys).isSubset(of: ["unit", "decimals", "min", "max", "noValue", "color", "thresholds", "mappings", "links"]),
                  f["links"] == nil || f["links"] == .array([]),
                  Set(options.keys).isSubset(of: ["displayMode", "orientation", "namePlacement", "valueMode", "showUnfilled",
                                                 "sizing", "reduceOptions", "text", "minVizHeight"]),
                  min != nil, gradient || options["displayMode"] == .string("basic"),
                  options["orientation"] == .string("horizontal"),
                  gradient || options["namePlacement"] == nil || options["namePlacement"] == .string("left"),
                  options["valueMode"] == nil || options["valueMode"] == .string("color"),
                  options["sizing"] == nil || options["sizing"] == .string("auto"),
                  options["showUnfilled"] == nil || options["showUnfilled"]?.bool != nil,
                  let reduction = options["reduceOptions"]?.object,
                  Set(reduction.keys).isSubset(of: ["calcs", "fields", "values"]),
                  reduction["calcs"] == .array([.string(reducer)]),
                  reduction["fields"] == nil || reduction["fields"] == .string(""),
                  reduction["values"] == nil || reduction["values"] == .bool(false) else { return nil }
        }
        let decimals = f["decimals"]?.int.map { Swift.min(Swift.max($0, 0), 12) }
        var statGroup: NativeStatGroup?
        if grouped {
            guard let fields = NativeStatField.parse(panel, defaultUnit: unit, decimals: decimals) else { return nil }
            statGroup = .fixed(fields)
        } else if vectorStat {
            statGroup = .vector
        }
        return NativePanelConfiguration(kind: kind, unit: unit, decimals: decimals, minimum: min, maximum: max, reducer: reducer,
            fixedColor: fixedColor,
            thresholds: thresholdSteps.map { NativeThreshold(value: $0["value"]?.double, color: $0["color"]?.string ?? "green") },
            statGroup: statGroup, seriesOverrides: seriesOverrides, seriesStyle: seriesStyle,
            noValue: f["noValue"]?.string, mappings: mappings,
            statTextMode: textMode ?? .auto,
            statColorMode: statColorMode ?? .none, statShowsTrend: graphMode == "area",
            barGaugeGradient: gradient,
            barGaugeShowsUnfilled: panel.options["showUnfilled"]?.bool ?? true,
            barGaugeValueSize: barValueSize, barGaugeMinHeight: barMinHeight,
            axisSoftMin: custom["axisSoftMin"]?.double)
    }

    func applyingSeriesOverrides(to series: [NativeSeries]) throws -> [NativeSeries] {
        guard MetricFormat.valuesAreSupported(series, unit: unit) else { throw NativePanelError.unsupported }
        if kind == "bargauge", maximum == nil {
            guard series.allSatisfy({ $0.samples.count == 1 && ($0.samples.first?.value ?? 0) >= 0 }) else {
                throw NativePanelError.unsupported
            }
        }
        if statTextMode == .name {
            guard series.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw NativePanelError.unsupported
            }
        }
        if kind == "timeseries" && unit == "bool" {
            guard series.allSatisfy({ $0.samples.allSatisfy { $0.value == nil || $0.value == 0 || $0.value == 1 } }) else {
                throw NativePanelError.unsupported
            }
        }
        guard !seriesOverrides.isEmpty else { return series }
        let strictPrefix = seriesOverrides.contains { if case .anchoredPrefix = $0.matcher { return true }; return false }
        let renames = seriesOverrides.contains(where: \.renames)
        var names: Set<String> = []
        return try series.map { line in
            let matches = seriesOverrides.filter { $0.matcher.matches(line) }
            guard matches.count <= 1, !strictPrefix || !matches.isEmpty else { throw NativePanelError.unsupported }
            let renamed = try matches.first?.applying(to: line) ?? line
            if renames && !names.insert(renamed.name).inserted { throw NativePanelError.unsupported }
            if let axis = matches.first?.style.rightAxis, !MetricFormat.valuesAreSupported([line], unit: axis.unit) {
                throw NativePanelError.unsupported
            }
            return renamed
        }
    }

    func fixedColor(for series: NativeSeries) -> String? {
        seriesOverride(for: series)?.color ?? fixedColor
    }

    func valueText(_ value: Double?) -> String {
        if let text = mapping(for: value)?.text { return text }
        if value == nil, let noValue { return noValue }
        return MetricFormat.string(value, unit: unit, decimals: decimals)
    }

    func mapping(for value: Double?) -> NativeMappedValue? {
        mappings.lazy.compactMap { $0.result(for: value) }.first
    }

    func statColorName(_ value: Double?, fixedFieldColor: String? = nil) -> String? {
        guard statColorMode != .none else { return nil }
        if let mapped = mapping(for: value)?.color { return mapped }
        if statColorMode.usesBackground, value == nil { return nil }
        return fixedFieldColor ?? thresholdColorName(value)
    }

    func thresholdColorName(_ value: Double?) -> String? {
        if let fixedColor { return fixedColor }
        guard let value else { return nil }
        return thresholds.sorted { ($0.value ?? -.infinity) < ($1.value ?? -.infinity) }
            .last { $0.value.map { value >= $0 } ?? true }?.color ?? "orange"
    }

    static func supportsColor(_ value: String) -> Bool {
        if ["green", "red", "yellow", "orange", "blue", "purple", "cyan", "teal", "gray", "light-blue"].contains(value.lowercased()) { return true }
        let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        return hex.count == 6 && UInt64(hex, radix: 16) != nil
    }
}

struct NativeThreshold { let value: Double?; let color: String }

struct NativeMappedValue {
    let text: String?
    let color: String?

    init?(_ raw: JSONValue?) {
        guard let raw = raw?.object,
              Set(raw.keys).isSubset(of: ["text", "color", "index"]),
              raw["index"] == nil || raw["index"]?.int != nil,
              raw["text"] == nil || raw["text"]?.string != nil,
              raw["color"] == nil || raw["color"]?.string != nil else { return nil }
        let text = raw["text"]?.string
        let color = raw["color"]?.string
        guard text != nil || color != nil,
              color.map({ $0 == "text" || NativePanelConfiguration.supportsColor($0) }) != false else { return nil }
        self.text = text
        self.color = color
    }
}

enum NativeValueMapping {
    case exact([Double: NativeMappedValue])
    case range(ClosedRange<Double>, NativeMappedValue)
    case null(NativeMappedValue)

    func result(for value: Double?) -> NativeMappedValue? {
        switch self {
        case .exact(let values): return value.flatMap { values[$0] }
        case .range(let range, let result): return value.map(range.contains) == true ? result : nil
        case .null(let result): return value == nil ? result : nil
        }
    }

    static func parse(_ raw: JSONValue?) -> [Self]? {
        guard let raw else { return [] }
        guard let entries = raw.array else { return nil }
        var result: [Self] = []
        for entry in entries {
            guard let object = entry.object, Set(object.keys) == ["type", "options"],
                  let options = entry["options"]?.object else { return nil }
            switch entry["type"]?.string {
            case "value":
                var values: [Double: NativeMappedValue] = [:]
                for (key, rawResult) in options {
                    // Grafana looks up the key using the raw number, before unit formatting.
                    guard let value = Double(key), value.isFinite,
                          abs(value) < 1e15, value == 0 || abs(value) >= 1e-4 else { return nil }
                    let canonical = String(value == 0 ? 0 : value)
                    let number = canonical.hasSuffix(".0") ? String(canonical.dropLast(2)) : canonical
                    guard key == number, let output = NativeMappedValue(rawResult) else { return nil }
                    values[value] = output
                }
                result.append(.exact(values))
            case "range":
                guard Set(options.keys) == ["from", "to", "result"],
                      let from = options["from"]?.double, let to = options["to"]?.double,
                      from.isFinite, to.isFinite, from <= to,
                      let output = NativeMappedValue(options["result"]) else { return nil }
                result.append(.range(from...to, output))
            case "special":
                guard Set(options.keys) == ["match", "result"],
                      options["match"] == .string("null") || options["match"] == .string("null+nan"),
                      let output = NativeMappedValue(options["result"]) else { return nil }
                result.append(.null(output))
            default: return nil
            }
        }
        return result
    }
}

/// One literal label and at most one unit override per instant query.
struct NativeStatField {
    let ref: String
    let label: String
    let unit: String
    let noValue: String
    var decimals: Int?

    static func parse(_ panel: Panel, defaultUnit: String, decimals: Int?) -> [Self]? {
        guard let targets = panel.document["targets"]?.array, (2...8).contains(targets.count),
              let overrides = (panel.document["fieldConfig"]?["overrides"] ?? .array([])).array,
              Set(panel.fieldDefaults.keys).isSubset(of: ["unit", "noValue", "color", "decimals", "thresholds"]),
              Set(panel.options.keys).isSubset(of: ["reduceOptions", "graphMode", "orientation", "textMode", "wideLayout", "colorMode", "justifyMode"]),
              panel.options["justifyMode"] == nil || panel.options["justifyMode"] == .string("auto"),
              panel.options["graphMode"] == .string("none"),
              ["vertical", "horizontal", "auto"].contains(panel.options["orientation"]?.string ?? "auto"),
              panel.options["textMode"] == .string("value_and_name"),
              panel.options["wideLayout"] == nil || panel.options["wideLayout"]?.bool != nil,
              let reduction = panel.options["reduceOptions"]?.object,
              Set(reduction.keys).isSubset(of: ["calcs", "fields", "values"]),
              let calcs = reduction["calcs"]?.array, calcs == [.string("last")] || calcs == [.string("lastNotNull")],
              reduction["fields"] == nil || reduction["fields"] == .string(""),
              reduction["values"] == nil || reduction["values"] == .bool(false) else { return nil }
        let noValue = panel.fieldDefaults["noValue"]?.string ?? "—"
        var units: [String: String] = [:]
        for rule in overrides {
            guard let ref = rule["matcher"]?["options"]?.string, !ref.isEmpty, units[ref] == nil,
                  let unit = rule["properties"]?.array?.first?["value"]?.string,
                  MetricFormat.supports(unit),
                  rule == .object([
                    "matcher": .object(["id": .string("byFrameRefID"), "options": .string(ref)]),
                    "properties": .array([.object(["id": .string("unit"), "value": .string(unit)])])
                  ]) else { return nil }
            units[ref] = unit
        }
        var fields: [Self] = []
        var refs: Set<String> = []
        for target in targets {
            let source = target["datasource"] ?? panel.document["datasource"]
            guard let ref = target["refId"]?.string, !ref.isEmpty, refs.insert(ref).inserted,
                  let label = target["legendFormat"]?.string, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  label != "__auto", !label.contains("{{"), !label.contains("}}"),
                  source?["type"]?.string == "prometheus", source?["uid"]?.string?.isEmpty == false,
                  target["expr"]?.string?.isEmpty == false, target["hide"]?.bool != true,
                  target["instant"] == .bool(true), target["range"] == .bool(false),
                  target["format"] == nil || target["format"] == .string("time_series"),
                  target["exemplar"]?.bool != true else { return nil }
            let unit = units.removeValue(forKey: ref) ?? defaultUnit
            fields.append(Self(ref: ref, label: label, unit: unit, noValue: noValue, decimals: decimals))
        }
        return units.isEmpty ? fields : nil
    }
}

struct NativeStatReading: Identifiable {
    let id: String
    let label: String
    let unit: String
    let value: Double?
    let noValue: String
    var decimals: Int?
    var mappedText: String?
    var fixedColor: String?
    var formatted: String { mappedText ?? value.map { MetricFormat.string($0, unit: unit, decimals: decimals) } ?? noValue }
}

struct NativeBarGaugeReading: Identifiable {
    let id: String
    let label: String
    let value: Double?
    let fraction: Double?
    let link: JSONValue?
}

struct NativeSample: Identifiable {
    let timestamp: Date
    let value: Double?
    var id: Date { timestamp }
}

struct NativeSeries: Identifiable {
    let id: String
    var name: String
    let samples: [NativeSample]
    var overrideSourceName: String?
    var refID: String = ""
    var labels: [String: String] = [:]
    var latest: Double? { samples.last(where: { $0.value != nil })?.value }

    // Samples are in timestamp order. Keep nulls selectable and prefer the
    // earlier sample at an exact midpoint, as in the full chart.
    func nearest(to date: Date, interpolation: NativeSeriesStyle.Interpolation = .linear) -> NativeSample? {
        guard !samples.isEmpty else { return nil }
        var low = 0, high = samples.count
        while low < high {
            let mid = low + (high - low) / 2
            if samples[mid].timestamp < date { low = mid + 1 } else { high = mid }
        }
        if interpolation == .stepAfter {
            if low < samples.count && date == samples[low].timestamp { return samples[low] }
            // Hold the previous state only along a drawn horizontal segment.
            guard low > 0, low < samples.count, samples[low].value != nil,
                  let previous = samples[low - 1].value else { return nil }
            return NativeSample(timestamp: date, value: previous)
        }
        if low == 0 { return samples.first }
        if low == samples.count { return samples.last }
        let before = samples[low - 1], after = samples[low]
        return date.timeIntervalSince(before.timestamp) <= after.timestamp.timeIntervalSince(date) ? before : after
    }

    /// A missing sample splits the path. It must never become a zero or a bridge.
    var segments: [[NativeSample]] {
        var result: [[NativeSample]] = []
        var run: [NativeSample] = []
        for sample in samples {
            if sample.value != nil { run.append(sample) }
            else if !run.isEmpty { result.append(run); run = [] }
        }
        if !run.isEmpty { result.append(run) }
        return result
    }
}

struct NativePanelResult {
    let series: [NativeSeries]
    let from: Date
    let to: Date
    let loadedAt: Date
    var annotations: [GrafanaAnnotation] = []
    var multiStats: [NativeStatReading] = []
    enum Content {
        case metrics
        case timeline(NativeTimeline)
        case markdown(NativeMarkdown)
        case table(NativeTable)
        case matrix(NativeMatrix)
        case events(NativeEvents)
    }
    var content: Content = .metrics

    // Read every sample once per chart, including hidden series so toggling
    // the legend never changes the scale. Never rescan inside a chart mark.
    func valueDomain(minimum: Double?, maximum: Double?, softMinimum: Double? = nil,
                     softMaximum: Double? = nil, selecting lines: [NativeSeries]? = nil) -> ClosedRange<Double> {
        if let minimum, let maximum, minimum.isFinite, maximum.isFinite, minimum < maximum {
            return minimum...maximum
        }
        var low = Double.infinity, high = -Double.infinity
        for line in lines ?? series {
            for sample in line.samples {
                guard let value = sample.value else { continue }
                low = min(value, low)
                high = max(value, high)
            }
        }
        if low > high { low = 0; high = 1 }
        let padding = max((high - low) * 0.12, max(abs(high) * 0.02, 0.1))
        // A soft floor includes its value, while samples below it retain
        // the ordinary padded domain. An explicit hard minimum wins.
        let paddedLower = softMinimum.flatMap { low >= $0 ? $0 : nil } ?? (low - padding)
        let lower = minimum ?? paddedLower
        let upper = maximum ?? max(high + padding, softMaximum ?? -.infinity)
        return lower...max(upper, lower + max(abs(lower) * 0.01, 1))
    }

    func statValue(configuration: NativePanelConfiguration) -> Double? {
        configuration.reducer == "last" ? series.first?.samples.last?.value : series.first?.latest
    }

    func statAccessibilityValue(configuration: NativePanelConfiguration) -> String {
        if configuration.isMultiStat {
            if multiStats.isEmpty { return configuration.valueText(nil) }
            return multiStats.map { "\($0.label), \($0.formatted)" }.joined(separator: "; ")
        }
        let text = statPrimaryText(configuration: configuration)
        if configuration.statTextMode == .valueAndName, let name = series.first?.name { return "\(name), \(text)" }
        return text
    }

    func statPrimaryText(configuration: NativePanelConfiguration) -> String {
        if configuration.statTextMode == .name, let name = series.first?.name { return name }
        return configuration.valueText(statValue(configuration: configuration))
    }

    func barGaugeReadings(configuration: NativePanelConfiguration) -> [NativeBarGaugeReading] {
        guard configuration.kind == "bargauge", let minimum = configuration.minimum else { return [] }
        let values = series.map { configuration.reducer == "last" ? $0.samples.last?.value : $0.latest }
        let maximum = configuration.maximum ?? values.compactMap { $0 }.max() ?? minimum
        return zip(series, values).map { line, value in
            let fraction = value.map { maximum > minimum ? min(1, max(0, ($0 - minimum) / (maximum - minimum))) : 0 }
            return NativeBarGaugeReading(id: line.id, label: line.name, value: value, fraction: fraction,
                                         link: configuration.seriesOverride(for: line)?.links.first)
        }
    }

    func widgetReading(configuration: NativePanelConfiguration) -> String? {
        guard series.count == 1, let line = series.first else { return nil }
        // A chart series can have its own unit and decimals.
        if configuration.kind == "timeseries" {
            return configuration.formattedReading(statValue(configuration: configuration), for: line)
        }
        return statPrimaryText(configuration: configuration)
    }

    /// When the widget's reading was measured, which can be long before the query.
    func widgetReadingDate(configuration: NativePanelConfiguration) -> Date {
        let samples = series.first?.samples ?? []
        let sample = configuration.reducer == "last" ? samples.last : samples.last { $0.value != nil }
        return min(sample?.timestamp ?? loadedAt, loadedAt)
    }
}

enum NativePanelError: LocalizedError {
    case unsupported, invalidFrames, queryFailed

    /// Data sources can include the full query or readings in their errors.
    static func checkQuery(_ result: JSONValue) throws {
        if result["error"]?.string != nil || (result["status"]?.int ?? 200) >= 400 {
            throw NativePanelError.queryFailed
        }
    }

    var errorDescription: String? {
        switch self {
        case .unsupported: return "This panel uses Grafana rendering to preserve its configuration."
        case .invalidFrames: return "The data cannot be displayed faithfully as a native chart."
        case .queryFailed: return "Grafana could not complete the panel query. Check the data source and permissions."
        }
    }
}

enum NativeFrameDecoder {
    /// Enough for a long multi-series chart. Larger results stay in Grafana.
    static let sampleLimit = 150_000

    /// Grafana encodes NaN and infinities as null and lists them separately.
    /// Reading only the null would show an older sample as the latest.
    static func checkSpecialValues(_ response: JSONValue) throws {
        for result in (response["results"]?.object ?? [:]).values {
            for frame in result["frames"]?.array ?? [] {
                guard frame["data"]?["entities"]?.array?.allSatisfy({ $0 == .null }) != false else {
                    throw NativePanelError.unsupported
                }
            }
        }
    }

    /// Templates are scanned once. A missing label contributes an empty field.
    /// Never interpret braces in a returned label as another template.
    static func legendName(_ template: String, labels: [String: String], fallback: String) throws -> String {
        var remainder = template[...]
        var result = ""
        var hasLabel = false
        var hasValue = false
        while let open = remainder.range(of: "{{") {
            result += remainder[..<open.lowerBound]
            remainder = remainder[open.upperBound...]
            guard let close = remainder.range(of: "}}") else { throw NativePanelError.unsupported }
            let key = remainder[..<close.lowerBound].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
                throw NativePanelError.unsupported
            }
            hasLabel = true
            if let value = labels[key], !value.isEmpty { result += value; hasValue = true }
            remainder = remainder[close.upperBound...]
        }
        guard !remainder.contains("}}") else { throw NativePanelError.unsupported }
        result += remainder
        return hasLabel && !hasValue ? fallback : result
    }

    static func multiStats(_ response: JSONValue, fields: [NativeStatField]) throws -> [NativeStatReading] {
        guard let results = response["results"]?.object, Set(results.keys) == Set(fields.map(\.ref)) else {
            throw NativePanelError.invalidFrames
        }
        return try fields.map { field in
            let lines = try decode(response, targets: [["refId": .string(field.ref)]])
            guard lines.count <= 1, (lines.first?.samples.count ?? 0) <= 1,
                  MetricFormat.valuesAreSupported(lines, unit: field.unit) else {
                throw NativePanelError.unsupported
            }
            // The query owns freshness. A filtered-out series or null must not become zero.
            return NativeStatReading(id: field.ref, label: field.label, unit: field.unit,
                                     value: lines.first?.samples.first?.value, noValue: field.noValue, decimals: field.decimals)
        }
    }

    static func decode(_ response: JSONValue, targets: [[String: JSONValue]], limit: Int = .max) throws -> [NativeSeries] {
        guard let results = response["results"]?.object else { throw NativePanelError.invalidFrames }
        var series: [NativeSeries] = []
        var seenIDs: Set<String> = []
        var sampleCount = 0
        for target in targets {
            let ref = target["refId"]?.string ?? "A"
            guard let result = results[ref] else { throw NativePanelError.invalidFrames }
            try NativePanelError.checkQuery(result)
            guard let frames = result["frames"]?.array else { throw NativePanelError.invalidFrames }
            for frame in frames {
                guard let fields = frame["schema"]?["fields"]?.array,
                      let columns = frame["data"]?["values"]?.array,
                      columns.count == fields.count else { throw NativePanelError.invalidFrames }
                if columns.allSatisfy({ $0.array?.isEmpty == true }) { continue }
                guard fields.contains(where: { $0["type"]?.string == "number" }) else { throw NativePanelError.invalidFrames }
                guard let timeIndex = fields.firstIndex(where: { $0["type"]?.string == "time" }),
                      let timestamps = columns[timeIndex].array else { throw NativePanelError.invalidFrames }
                for (fieldIndex, field) in fields.enumerated() where field["type"]?.string == "number" {
                    guard series.count < limit else { throw NativePanelError.unsupported }
                    guard let values = columns[fieldIndex].array, values.count == timestamps.count else { throw NativePanelError.invalidFrames }
                    sampleCount += values.count
                    guard sampleCount <= sampleLimit else { throw NativePanelError.unsupported }
                    let rawLabels = field["labels"]?.object ?? [:]
                    let labels = rawLabels.compactMapValues(\.string)
                    guard labels.count == rawLabels.count else { throw NativePanelError.invalidFrames }
                    let labelText = labels.keys.sorted().map { "\($0)=\(labels[$0] ?? "")" }.joined(separator: ", ")
                    let base = field["config"]?["displayNameFromDS"]?.string ?? field["name"]?.string ?? ref
                    var name = labelText.isEmpty || field["config"]?["displayNameFromDS"]?.string != nil ? base : "\(base) {\(labelText)}"
                    // A name from the data source already has the legend format applied.
                    if field["config"]?["displayNameFromDS"]?.string?.isEmpty != false,
                       let template = target["legendFormat"]?.string, !template.isEmpty, template != "__auto" {
                        name = try legendName(template, labels: labels, fallback: name)
                    }
                    var samples: [NativeSample] = []
                    for (time, value) in zip(timestamps, values) {
                        guard let ms = time.double, ms.isFinite, abs(ms) < 8.64e15 else { throw NativePanelError.invalidFrames }
                        guard value == .null || value.double != nil else { throw NativePanelError.invalidFrames }
                        let n = value.double.flatMap { $0.isFinite ? $0 : nil }
                        if let n, abs(n) > 1e100 { throw NativePanelError.unsupported }
                        samples.append(NativeSample(timestamp: Date(timeIntervalSince1970: ms / 1000), value: n))
                    }
                    samples.sort { $0.timestamp < $1.timestamp }
                    guard Set(samples.map(\.timestamp)).count == samples.count else { throw NativePanelError.invalidFrames }
                    let id = "\(ref)|\(base)|\(labelText)"
                    guard seenIDs.insert(id).inserted else { throw NativePanelError.invalidFrames }
                    series.append(NativeSeries(id: id, name: name, samples: samples, refID: ref, labels: labels))
                }
            }
        }
        return series
    }
}

enum MetricFormat {
    static let supportedUnits: Set<String> = [
        "none", "short", "", "percent", "percentunit", "ms", "s", "m", "bytes", "decbytes",
        "bps", "Bps", "hertz", "celsius", "fahrenheit", "watt", "kwatth", "rotrpm",
        "ops", "pps", "dBm", "Mbits", "pixel", "locale", "bool", "dateTimeAsLocal", "dtdurations", "suffix: tok/s"
    ]

    static func supports(_ unit: String) -> Bool {
        supportedUnits.contains(unit) || literalSuffix(unit) != nil
    }

    private static func literalSuffix(_ unit: String) -> String? {
        guard unit.hasPrefix("suffix:") else { return nil }
        let literal = unit.dropFirst("suffix:".count)
        guard !literal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let suffix = literal.trimmingCharacters(in: .whitespaces)
        guard !suffix.isEmpty, suffix.count <= 40, !suffix.contains("$"),
              !suffix.contains("{{"), !suffix.contains("}}") else { return nil }
        return " " + suffix
    }

    static func valuesAreSupported(_ series: [NativeSeries], unit: String) -> Bool {
        let bounds: ClosedRange<Double>
        switch unit {
        case "dateTimeAsLocal": bounds = -62_135_596_800_000...253_402_300_799_999
        case "dtdurations": bounds = -31_622_400_000...31_622_400_000
        default: return true
        }
        return series.allSatisfy { $0.samples.allSatisfy { $0.value.map(bounds.contains) ?? true } }
    }

    static func string(_ value: Double?, unit: String = "none", decimals: Int? = nil, locale: Locale = .current) -> String {
        guard let value, value.isFinite else { return "—" }
        var n = value
        var suffix = ""
        switch unit {
        case "percent": suffix = "%"
        case "percentunit": n *= 100; suffix = "%"
        case "celsius": suffix = " °C"
        case "fahrenheit": suffix = " °F"
        case "ms": suffix = " ms"
        case "s": suffix = " s"
        case "m": suffix = " min"
        case "hertz": suffix = " Hz"
        case "watt": suffix = " W"
        case "kwatth": suffix = " kWh"
        case "rotrpm": suffix = " RPM"
        case "dBm": suffix = " dBm"
        case "pixel": suffix = " px"
        case "bool": return value == 0 ? "False" : "True"
        case "dateTimeAsLocal":
            guard (-62_135_596_800_000...253_402_300_799_999).contains(value) else { return "—" }
            return Date(timeIntervalSince1970: value / 1000)
                .formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute().second().locale(locale))
        case "dtdurations":
            return duration(seconds: value, decimals: decimals, locale: locale)
        case "ops":
            let prefixes = ["", "K", "M", "B", "T"]
            var index = 0
            while abs(n) >= 1000 && index < prefixes.count - 1 { n /= 1000; index += 1 }
            suffix = prefixes[index] + " ops/s"
        case "pps", "Mbits":
            let prefixes = ["f", "p", "n", "µ", "m", "", "k", "M", "G", "T", "P", "E", "Z", "Y"]
            var index = unit == "pps" ? 5 : 7
            while abs(n) >= 1000 && index < prefixes.count - 1 { n /= 1000; index += 1 }
            while n != 0 && abs(n) < 1 && index > 0 { n *= 1000; index -= 1 }
            suffix = " " + prefixes[index] + (unit == "pps" ? "p/s" : "b/s")
        case "bytes", "decbytes", "bps", "Bps", "short":
            let base = unit == "bytes" ? 1024.0 : 1000.0
            let prefixes = unit == "bytes" ? ["", "Ki", "Mi", "Gi", "Ti", "Pi", "Ei"] : ["", "k", "M", "G", "T", "P", "E"]
            var i = 0
            while abs(n) >= base && i < prefixes.count - 1 { n /= base; i += 1 }
            let end = ["bytes": "B", "decbytes": "B", "bps": "bit/s", "Bps": "B/s", "short": ""][unit] ?? ""
            suffix = (end.isEmpty && i == 0 ? "" : " ") + prefixes[i] + end
        default: suffix = literalSuffix(unit) ?? ""
        }
        guard n.isFinite else { return "—" }
        let digits = decimals ?? (abs(n) >= 100 || n == n.rounded() ? 0 : 2)
        let precision = Swift.min(Swift.max(digits, 0), 12)
        let number = FloatingPointFormatStyle<Double>.number.locale(locale)
        if unit == "locale" { return n.formatted(number.precision(.fractionLength(0...(decimals == nil ? 3 : precision)))) }
        if decimals != nil { return n.formatted(number.precision(.fractionLength(precision))) + suffix }
        return n.formatted(number.precision(.fractionLength(0...precision))) + suffix
    }

    private static func duration(seconds: Double, decimals: Int?, locale: Locale) -> String {
        guard abs(seconds) <= 31_622_400_000 else { return "—" }
        if seconds == 0 { return "0 seconds" }
        // The duration unit uses precision for additional components.
        let intervals = [(31_536_000_000.0, "year"), (2_592_000_000, "month"), (604_800_000, "week"),
                         (86_400_000, "day"), (3_600_000, "hour"), (60_000, "minute"),
                         (1000, "second"), (1, "millisecond")]
        var remainder = abs(seconds) * 1000
        let maximumComponents = min(max(decimals ?? 0, 0), intervals.count - 1) + 1
        var parts: [String] = []
        for (interval, name) in intervals {
            let count = Int(remainder / interval)
            if count > 0 || !parts.isEmpty {
                parts.append("\(count) \(name)\(count == 1 ? "" : "s")")
                if parts.count == maximumComponents { break }
                remainder.formTruncatingRemainder(dividingBy: interval)
            }
        }
        if parts.isEmpty {
            let style = FloatingPointFormatStyle<Double>.number.locale(locale)
            let digits = min(16, max(3, Int(-floor(log10(remainder))) + 1))
            parts.append(remainder.formatted(style.precision(.fractionLength(0...digits))) + " milliseconds")
        }
        return parts.joined(separator: ", ") + (seconds < 0 ? " ago" : "")
    }
}

extension JSONValue {
    /// `[[name]]` and `[[name:format]]`, which Grafana still substitutes.
    var containsLegacyVariable: Bool {
        switch self {
        case .string(let s):
            return s.contains("[[") && s.range(of: #"\[\[\w+(:\w+)?\]\]"#, options: .regularExpression) != nil
        case .object(let d): return d.values.contains { $0.containsLegacyVariable }
        case .array(let a): return a.contains { $0.containsLegacyVariable }
        default: return false
        }
    }

    var containsVariable: Bool {
        switch self {
        case .string(let s): return s.contains("$")
        case .object(let d): return d.values.contains { $0.containsVariable }
        case .array(let a): return a.contains { $0.containsVariable }
        default: return false
        }
    }
}

#if os(iOS)
import SwiftUI

enum ChartPalette {
    static let colors: [Color] = [.orange, .teal, .indigo, .pink, .blue, .purple]
    static func hash(_ id: String) -> Int { id.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0x7fffffff } }
    static func pattern(for id: String) -> Int { hash(id) % 2 }
    static func color(for id: String, fixed: String? = nil) -> Color { fixed.map(resolve) ?? colors[hash(id) % colors.count] }
    static func resolve(_ value: String) -> Color {
        switch value.lowercased() {
        case "text": return .primary
        case "green": return .green
        case "red": return .red
        case "yellow": return .yellow
        case "orange": return .orange
        case "blue": return .blue
        case "purple": return .purple
        case "cyan": return .cyan
        case "gray", "grey": return Color(red: 128.0 / 255, green: 128.0 / 255, blue: 128.0 / 255)
        case "light-blue": return Color(red: 138.0 / 255, green: 184.0 / 255, blue: 1)
        case "teal": return .teal
        default:
            let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            if hex.count == 6, let n = UInt64(hex, radix: 16) {
                return Color(red: Double((n >> 16) & 255) / 255, green: Double((n >> 8) & 255) / 255, blue: Double(n & 255) / 255)
            }
            return .orange
        }
    }
    static func statColor(_ value: Double?, configuration: NativePanelConfiguration,
                          fixedFieldColor: String? = nil) -> Color {
        guard configuration.statColorMode == .value else { return .primary }
        return configuration.statColorName(value, fixedFieldColor: fixedFieldColor).map(resolve) ?? .secondary
    }

    static func thresholdColor(_ value: Double?, configuration: NativePanelConfiguration) -> Color {
        configuration.thresholdColorName(value).map(resolve) ?? .secondary
    }
}
#endif
