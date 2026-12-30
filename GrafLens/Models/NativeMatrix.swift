import Foundation

struct NativeMatrix {
    struct Series: Identifiable {
        let id: String
        let label: String
        let color: String?
    }

    struct Row: Identifiable {
        let id: String
        let values: [Double]
    }

    struct Settings {
        let row: String
        let column: String
        let value: String
        let unit: String
        let decimals: Int?
        let noValue: String
        let showLegend: Bool
        let stacked: Bool
        let groupWidth: Double
        let barWidth: Double
        let barRadius: Double
        let fill: Double
        let axisWidth: Double?
        let overrides: [String: Series]
    }

    let rows: [Row]
    let series: [Series]
    let settings: Settings

    static func configuration(_ panel: Panel) -> NativePanelConfiguration? {
        guard let settings = settings(for: panel) else { return nil }
        return NativePanelConfiguration(
            kind: "barchart", unit: settings.unit, decimals: settings.decimals,
            minimum: 0, maximum: nil, reducer: "last", fixedColor: nil,
            thresholds: [], noValue: settings.noValue)
    }

    private static func settings(for panel: Panel) -> Settings? {
        let document = panel.document
        guard panel.type == "barchart",
            ["timeFrom", "timeShift", "repeat", "interval"].allSatisfy({ document[$0] == nil || document[$0] == .string("") }),
            document["maxDataPoints"] == nil,
            !(panel.title?.contains("$") ?? false), !(panel.description?.contains("$") ?? false),
            let transforms = document["transformations"]?.array, transforms.count == 1,
            let transform = transforms.first?.object, Set(transform.keys) == ["id", "options"],
            transform["id"] == .string("groupingToMatrix"),
            let grouping = transform["options"]?.object,
            Set(grouping.keys) == ["rowField", "columnField", "valueField", "emptyValue"],
            grouping["emptyValue"] == .string("zero"),
            let row = grouping["rowField"]?.string, validLabel(row),
            let column = grouping["columnField"]?.string, validLabel(column),
            let value = grouping["valueField"]?.string, validLabel(value),
            Set([row, column, value]).count == 3,
            let targets = document["targets"]?.array, targets.count == 1,
            let target = targets.first?.object, validTarget(target, panelSource: document["datasource"]),
            document["options"] == nil || document["options"]?.object != nil,
            document["fieldConfig"] == nil || document["fieldConfig"]?.object != nil,
            document["fieldConfig"]?["defaults"] == nil || document["fieldConfig"]?["defaults"]?.object != nil,
            let overrides = seriesOverrides(document["fieldConfig"]?["overrides"])
        else { return nil }

        let options = panel.options
        guard
            Set(options.keys).isSubset(of: [
                "orientation", "xTickLabelRotation", "xTickLabelSpacing", "showValue",
                "stacking", "barWidth", "groupWidth", "barRadius", "fillOpacity",
                "lineWidth", "legend", "tooltip",
            ]),
            options["orientation"] == nil || options["orientation"] == .string("vertical"),
            options["xTickLabelRotation"] == nil || options["xTickLabelRotation"]?.double == 0,
            options["xTickLabelSpacing"] == nil || options["xTickLabelSpacing"]?.double == 0,
            options["showValue"] == nil || options["showValue"] == .string("never"),
            options["lineWidth"] == nil || options["lineWidth"]?.double == 0,
            options["stacking"] == nil || options["stacking"] == .string("none") || options["stacking"] == .string("normal"),
            options["tooltip"] == nil
                || options["tooltip"]
                    == .object([
                        "mode": .string("multi"), "sort": .string("desc"), "hideZeros": .bool(false),
                    ]),
            let barWidth = number(options["barWidth"], default: 0.88, within: 0.1...1),
            let groupWidth = number(options["groupWidth"], default: 0.8, within: 0.1...1),
            let barRadius = number(options["barRadius"], default: 0, within: 0...0.5),
            let fill = number(options["fillOpacity"], default: 88, within: 1...100),
            let showLegend = showLegend(options["legend"])
        else { return nil }

        let defaults = panel.fieldDefaults
        let custom = defaults["custom"]?.object ?? [:]
        let unit = defaults["unit"]?.string ?? "none"
        let noValue = defaults["noValue"]?.string ?? "No data"
        let decimals = defaults["decimals"]?.int
        let axisWidth = custom["axisWidth"]?.double
        guard Set(defaults.keys).isSubset(of: ["unit", "decimals", "min", "noValue", "color", "custom"]),
            defaults["unit"] == nil || defaults["unit"]?.string != nil,
            MetricFormat.supportedUnits.contains(unit),
            defaults["min"] == nil || defaults["min"]?.double == 0,
            defaults["noValue"] == nil || defaults["noValue"]?.string != nil, validLabel(noValue),
            defaults["decimals"] == nil || decimals.map({ (0...6).contains($0) }) == true,
            defaults["color"] == nil || defaults["color"] == .object(["mode": .string("palette-classic")]),
            defaults["custom"] == nil || defaults["custom"]?.object != nil,
            Set(custom.keys).isSubset(of: ["axisWidth"]),
            custom["axisWidth"] == nil || axisWidth.map({ (0...100).contains($0) }) == true
        else { return nil }
        return Settings(
            row: row, column: column, value: value, unit: unit, decimals: decimals,
            noValue: noValue, showLegend: showLegend, stacked: options["stacking"] == .string("normal"),
            groupWidth: groupWidth, barWidth: barWidth, barRadius: barRadius, fill: fill / 100,
            axisWidth: axisWidth, overrides: overrides)
    }

    private static func validTarget(_ target: [String: JSONValue], panelSource: JSONValue?) -> Bool {
        let source = target["datasource"] ?? panelSource
        guard
            Set(target.keys).isSubset(of: [
                "refId", "expr", "datasource", "instant", "range", "format",
                "legendFormat", "editorMode", "hide", "exemplar",
            ]),
            target["editorMode"] == nil || ["code", "builder"].contains(target["editorMode"]?.string ?? ""),
            let ref = target["refId"]?.string, validLabel(ref),
            let expr = target["expr"]?.string, !expr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            source?["type"]?.string == "prometheus",
            let uid = source?["uid"]?.string, validLabel(uid)
        else { return false }
        return target["instant"] == .bool(true) && target["range"] == .bool(false)
            && target["format"] == .string("table")
            && (target["legendFormat"] == nil || target["legendFormat"] == .string(""))
            && (target["hide"] == nil || target["hide"] == .bool(false))
            && (target["exemplar"] == nil || target["exemplar"] == .bool(false))
    }

    private static func number(_ value: JSONValue?, default fallback: Double, within range: ClosedRange<Double>) -> Double? {
        guard let value else { return fallback }
        guard let number = value.double, range.contains(number) else { return nil }
        return number
    }

    private static func validLabel(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.count <= 120 && !value.contains("$")
    }

    private static func showLegend(_ value: JSONValue?) -> Bool? {
        guard let value else { return true }
        guard let legend = value.object,
            Set(legend.keys).isSubset(of: ["showLegend", "displayMode", "placement", "calcs"]),
            legend["displayMode"] == nil || legend["displayMode"] == .string("list"),
            legend["placement"] == nil || legend["placement"] == .string("bottom"),
            legend["calcs"] == nil || legend["calcs"] == .array([])
        else { return nil }
        return legend["showLegend"] == nil ? true : legend["showLegend"]?.bool
    }

    private static func seriesOverrides(_ value: JSONValue?) -> [String: Series]? {
        guard let value else { return [:] }
        guard let rules = value.array, rules.count <= 12 else { return nil }
        var result: [String: Series] = [:]
        for rule in rules {
            guard let object = rule.object, Set(object.keys) == ["matcher", "properties"],
                let matcher = object["matcher"]?.object, Set(matcher.keys) == ["id", "options"],
                matcher["id"] == .string("byName"), let name = matcher["options"]?.string,
                validLabel(name), result[name] == nil,
                let properties = object["properties"]?.array, (1...2).contains(properties.count),
                properties.allSatisfy({ $0.object.map { Set($0.keys) == ["id", "value"] } == true }),
                Set(properties.compactMap { $0["id"]?.string }).count == properties.count
            else { return nil }
            var label = name
            var color: String?
            for property in properties {
                switch property["id"]?.string {
                case "displayName":
                    guard let display = property["value"]?.string, validLabel(display) else { return nil }
                    label = display
                case "color":
                    guard let spec = property["value"]?.object, Set(spec.keys) == ["mode", "fixedColor"],
                        spec["mode"] == .string("fixed"), let hex = spec["fixedColor"]?.string,
                        hex.count == 7, hex.hasPrefix("#"), UInt32(hex.dropFirst(), radix: 16) != nil
                    else { return nil }
                    color = hex
                default: return nil
                }
            }
            result[name] = Series(id: name, label: label, color: color)
        }
        return result
    }

    static func decode(_ response: JSONValue, targets: [[String: JSONValue]], panel: Panel) throws -> NativeMatrix {
        guard let settings = settings(for: panel) else { throw NativePanelError.unsupported }
        guard targets.count == 1, let ref = targets.first?["refId"]?.string,
            panel.document["targets"]?.array?.first?["refId"]?.string == ref,
            let results = response["results"]?.object, results.count == 1, let result = results[ref]
        else {
            throw NativePanelError.invalidFrames
        }
        try NativePanelError.checkQuery(result)
        guard let frames = result["frames"]?.array else { throw NativePanelError.invalidFrames }
        let empty = NativeMatrix(rows: [], series: [], settings: settings)
        guard let first = frames.first else { return empty }
        let frame: JSONValue
        if frames.count > 1 || NativeTable.hasNumericLabels(first) {
            frame = try NativeTable.normalizeInstantFrames(frames, ref: ref, rowLimit: 768)
        } else {
            frame = first
        }
        guard frame["schema"]?["meta"]?["notices"] == nil || frame["schema"]?["meta"]?["notices"] == .array([]) else {
            throw NativePanelError.unsupported
        }
        if frame["schema"]?["fields"] == .array([]), frame["data"]?["values"] == .array([]) { return empty }
        let columns = try matrixColumns(frame, settings: settings)
        var rowOrder: [String] = []
        var columnOrder: [String] = []
        var cells: [String: [String: Double]] = [:]
        var seenColumns: Set<String> = []
        for index in columns.rows.indices {
            guard let row = columns.rows[index].string, validLabel(row),
                let column = columns.columns[index].string, validLabel(column),
                let value = columns.values[index].double, (0...1e100).contains(value),
                cells[row]?[column] == nil
            else { throw NativePanelError.invalidFrames }
            if cells[row] == nil { rowOrder.append(row) }
            if seenColumns.insert(column).inserted { columnOrder.append(column) }
            cells[row, default: [:]][column] = value
        }
        guard rowOrder.count <= 64, columnOrder.count <= 12 else { throw NativePanelError.unsupported }
        return NativeMatrix(
            rows: rowOrder.map { row in
                Row(id: row, values: columnOrder.map { cells[row]?[$0] ?? 0 })
            }, series: columnOrder.map { settings.overrides[$0] ?? Series(id: $0, label: $0, color: nil) }, settings: settings)
    }

    private static func matrixColumns(_ frame: JSONValue, settings: Settings) throws
        -> (rows: [JSONValue], columns: [JSONValue], values: [JSONValue])
    {
        guard let fields = frame["schema"]?["fields"]?.array, (3...32).contains(fields.count),
            let data = frame["data"]?["values"]?.array, data.count == fields.count
        else {
            throw NativePanelError.invalidFrames
        }
        let names = fields.compactMap { $0["name"]?.string }
        guard names.count == fields.count, Set(names).count == fields.count,
            let row = names.firstIndex(of: settings.row), fields[row]["type"] == .string("string"),
            let column = names.firstIndex(of: settings.column), fields[column]["type"] == .string("string"),
            let value = names.firstIndex(of: settings.value), fields[value]["type"] == .string("number"),
            [row, column, value].allSatisfy({ index in
                fields[index]["labels"] == nil && (fields[index]["config"] == nil || fields[index]["config"] == .object([:]))
            }),
            let rows = data[row].array, let columns = data[column].array, let values = data[value].array,
            rows.count <= 768, data.allSatisfy({ $0.array?.count == rows.count })
        else {
            throw NativePanelError.invalidFrames
        }
        return (rows, columns, values)
    }
}

#if os(iOS)
    import Charts
    import SwiftUI

    struct NativeMatrixView: View {
        let matrix: NativeMatrix
        let expanded: Bool
        @State private var selectedRow: String?

        private var settings: NativeMatrix.Settings { matrix.settings }
        private var palette: [Color] {
            let standard: [Color] = [
                .blue, .green, .orange, .purple, .pink, .teal, .cyan, .indigo,
                .mint, .yellow, .red, .brown,
            ]
            return matrix.series.enumerated().map { index, series in
                series.color.map(ChartPalette.resolve) ?? standard[index]
            }
        }

        var body: some View {
            if matrix.rows.isEmpty {
                Text(settings.noValue).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if expanded {
                        chart.chartXSelection(value: $selectedRow).frame(height: 360)
                    } else {
                        chart.frame(height: 190)
                    }
                    if let row = matrix.rows.first(where: { $0.id == selectedRow }) {
                        Text(row.id).font(.caption.weight(.semibold))
                        ForEach(matrix.series.indices.sorted(by: { row.values[$0] > row.values[$1] }), id: \.self) { index in
                            HStack {
                                seriesLabel(index)
                                Spacer()
                                Text(format(row.values[index])).monospacedDigit()
                            }
                            .font(.caption)
                        }
                    } else if settings.showLegend {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack { ForEach(matrix.series.indices, id: \.self) { seriesLabel($0) } }
                                .font(.caption)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        }

        private var chart: some View {
            let dates = matrix.rows.map(\.id)
            let step = max(1, (dates.count + 5) / 6)
            let ticks = stride(from: 0, to: dates.count, by: step).map { dates[$0] }
            return Chart {
                ForEach(matrix.rows) { row in
                    ForEach(matrix.series.indices, id: \.self) { index in
                        let series = matrix.series[index]
                        if settings.stacked {
                            bar(row, series: series, index: index, width: settings.barWidth * settings.groupWidth)
                        } else {
                            bar(row, series: series, index: index, width: settings.barWidth)
                                .position(by: .value("Series", series.id), span: .ratio(settings.groupWidth))
                        }
                    }
                }
            }
            .chartXScale(domain: dates)
            .chartXAxis { AxisMarks(values: ticks) }
            .chartYAxis {
                AxisMarks(position: .leading) { mark in
                    AxisGridLine()
                    AxisValueLabel {
                        if let value = mark.as(Double.self) {
                            Text(format(value)).frame(minWidth: settings.axisWidth.map { CGFloat($0) }, alignment: .trailing)
                        }
                    }
                }
            }
            .chartForegroundStyleScale(domain: matrix.series.map(\.id), range: palette)
            .chartLegend(.hidden)

        }

        private func bar(_ row: NativeMatrix.Row, series: NativeMatrix.Series, index: Int, width: Double) -> some ChartContent {
            BarMark(x: .value("Day", row.id), y: .value("Value", row.values[index]), width: .ratio(width))
                .foregroundStyle(by: .value("Series", series.id))
                .opacity(settings.fill)
                .cornerRadius(settings.barRadius * 12)
                .accessibilityLabel("\(row.id), \(series.label)")
                .accessibilityValue(format(row.values[index]))
        }

        private func seriesLabel(_ index: Int) -> some View {
            Label {
                Text(matrix.series[index].label)
            } icon: {
                Circle().fill(palette[index]).frame(width: 8, height: 8).accessibilityHidden(true)
            }
        }

        private func format(_ value: Double) -> String {
            MetricFormat.string(value, unit: settings.unit, decimals: settings.decimals)
        }
    }
#endif
