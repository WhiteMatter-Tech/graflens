import Foundation

struct NativeTable {
    struct Column: Identifiable {
        let id: String
        let title: String
        let width: Int
        let wrap: Bool
        let filterable: Bool
    }

    struct Cell {
        let text: String
        let color: String?
    }

    struct Row: Identifiable {
        let id: Int
        let cells: [Cell]
    }

    private struct Organize {
        var valueLabel: String?
        var excluded: Set<String> = []
        var positions: [String: Int] = [:]
        var renamed: [String: String] = [:]
    }

    private struct Sort {
        let title: String
        let descending: Bool
    }

    private struct Style {
        var noValue = "No data"
        var unit = "none"
        var decimals: Int?
        var width = 128
        var wrap = false
        var filterable = false
        var colorText = false
        var mappings: [String: Cell] = [:]
    }

    private struct Settings {
        let header: Bool
        let organization: Organize
        let sort: Sort?
        let defaults: Style
        let overrides: [String: [String: JSONValue]]
    }

    private enum FieldType: String {
        case number, string, time, boolean
    }

    private struct Field {
        let column: Column
        let type: FieldType
        let style: Style
        let values: [JSONValue]
    }

    static let expandedPageSize = 20
    let columns: [Column]
    let rows: [Row]
    let showsHeader: Bool
    let missing: String

    func matching(_ filters: [String: String]) -> [Row] {
        let active = columns.enumerated().compactMap { index, column in
            column.filterable ? filters[column.id].map { (index, $0) } : nil
        }
        guard !active.isEmpty else { return rows }
        return rows.filter { row in active.allSatisfy { row.cells[$0.0].text == $0.1 } }
    }

    static func configuration(_ panel: Panel) -> NativePanelConfiguration? {
        guard settings(for: panel) != nil else { return nil }
        return NativePanelConfiguration(
            kind: "table", unit: "none", decimals: nil, minimum: nil,
            maximum: nil, reducer: "last", fixedColor: nil, thresholds: [])
    }

    static func decode(_ response: JSONValue, targets: [[String: JSONValue]], panel: Panel) throws -> NativeTable {
        guard let settings = settings(for: panel), targets.count == 1, let ref = targets[0]["refId"]?.string else {
            throw NativePanelError.unsupported
        }
        guard let results = response["results"]?.object, Set(results.keys) == [ref], let result = results[ref] else {
            throw NativePanelError.invalidFrames
        }
        try NativePanelError.checkQuery(result)
        guard let frames = result["frames"]?.array else { throw NativePanelError.invalidFrames }
        let empty = NativeTable(columns: [], rows: [], showsHeader: settings.header, missing: settings.defaults.noValue)
        guard let first = frames.first else { return empty }
        let frame: JSONValue
        if let valueLabel = settings.organization.valueLabel {
            if frames.count == 1, first["schema"]?["fields"] == .array([]), first["data"]?["values"] == .array([]),
                knownInstantMetadata(first["schema"]?["meta"], series: true) { return empty }
            frame = try normalizeInstantFrames(frames, ref: ref, rowLimit: 240 * 16, valueLabel: valueLabel)
        } else if frames.count > 1 || Self.hasNumericLabels(first) {
            frame = try normalizeInstantFrames(frames, ref: ref, rowLimit: 240)
        } else {
            frame = first
        }
        guard let schema = frame["schema"], let descriptors = schema["fields"]?.array,
            let data = frame["data"], let columns = data["values"]?.array,
            descriptors.count == columns.count
        else { throw NativePanelError.invalidFrames }
        guard schema["meta"]?["notices"] == nil || schema["meta"]?["notices"] == .array([]) else {
            throw NativePanelError.unsupported
        }
        guard descriptors.count <= 32 else { throw NativePanelError.unsupported }
        if descriptors.isEmpty { return empty }
        guard let rowCount = columns.first?.array?.count else { throw NativePanelError.invalidFrames }
        guard rowCount <= 240 else { throw NativePanelError.unsupported }

        var fields: [(position: Int, index: Int, field: Field)] = []
        var names = Set<String>()
        var titles = Set<String>()
        for (index, descriptor) in descriptors.enumerated() {
            guard let name = descriptor["name"]?.string, !name.isEmpty, names.insert(name).inserted,
                let values = columns[index].array, values.count == rowCount
            else { throw NativePanelError.invalidFrames }
            if settings.organization.excluded.contains(name) { continue }
            guard let typeName = descriptor["type"]?.string, let type = FieldType(rawValue: typeName),
                values.allSatisfy({ validCell($0, type: type) })
            else { throw NativePanelError.unsupported }
            if let config = descriptor["config"] {
                guard let object = config.object, object.isEmpty else { throw NativePanelError.unsupported }
            }
            guard descriptor["labels"] == nil else { throw NativePanelError.unsupported }
            let title = settings.organization.renamed[name] ?? name
            guard titles.insert(title).inserted, validText(title) else { throw NativePanelError.unsupported }
            let style = try columnStyle(title, settings: settings)
            let column = Column(id: name, title: title, width: style.width, wrap: style.wrap, filterable: style.filterable)
            let field = Field(column: column, type: type, style: style, values: values)
            fields.append((settings.organization.positions[name] ?? Int.max, index, field))
        }
        if rowCount == 0 { return empty }
        guard (1...16).contains(fields.count) else { throw NativePanelError.unsupported }
        fields.sort { ($0.position, $0.index) < ($1.position, $1.index) }
        let ordered = fields.map(\.field)
        var rowIndices = Array(0..<rowCount)
        if let sort = settings.sort {
            guard let field = ordered.first(where: { $0.column.title == sort.title }) else { throw NativePanelError.unsupported }
            rowIndices.sort { left, right in
                let lhs = field.values[left]
                let rhs = field.values[right]
                if lhs == .null || rhs == .null {
                    return lhs == rhs ? left < right : rhs == .null
                }
                let order = compare(lhs, rhs, type: field.type)
                if order == .orderedSame { return left < right }
                return order == (sort.descending ? .orderedDescending : .orderedAscending)
            }
        }
        var rows: [Row] = []
        for index in rowIndices {
            let cells = try ordered.map { try format($0.values[index], type: $0.type, style: $0.style) }
            rows.append(Row(id: index, cells: cells))
        }
        return NativeTable(
            columns: ordered.map(\.column), rows: rows, showsHeader: settings.header,
            missing: settings.defaults.noValue)
    }

    static func hasNumericLabels(_ frame: JSONValue) -> Bool {
        frame["schema"]?["fields"]?.array?.contains {
            $0["type"] == .string("number") && $0["labels"] != nil
        } == true
    }

    /// Convert a Prometheus instant vector into the explicit columns expected by table transforms.
    static func normalizeInstantFrames(_ frames: [JSONValue], ref: String, rowLimit: Int, valueLabel: String? = nil) throws -> JSONValue {
        guard (1...rowLimit).contains(frames.count) else { throw NativePanelError.unsupported }
        var timeName: String?
        var timestamp: Double?
        var labelKeys = Set<String>()
        var labelsByRow: [[String: JSONValue]] = []
        var seenLabels = Set<[String]>()
        var times: [JSONValue] = []
        var values: [JSONValue] = []
        for frame in frames {
            guard let object = frame.object, Set(object.keys) == ["schema", "data"],
                let schema = object["schema"]?.object,
                Set(schema.keys).isSubset(of: ["name", "refId", "meta", "fields"]),
                schema["refId"] == nil || schema["refId"] == .string(ref),
                schema["name"] == nil || schema["name"]?.string.map(validText) == true,
                knownInstantMetadata(schema["meta"], series: valueLabel != nil),
                let fields = schema["fields"]?.array, fields.count == 2,
                let time = fields.firstIndex(where: { $0["type"] == .string("time") }),
                let number = fields.firstIndex(where: { $0["type"] == .string("number") }),
                let timeField = fields[time].object, let numberField = fields[number].object,
                Set(timeField.keys).isSubset(of: ["name", "type", "typeInfo", "config"]),
                Set(numberField.keys).isSubset(of: ["name", "type", "typeInfo", "config", "labels"]),
                validInstantField(timeField, frameType: "time.Time"),
                validInstantField(numberField, frameType: "float64"),
                let timeFieldName = timeField["name"]?.string, validText(timeFieldName),
                let numberFieldName = numberField["name"]?.string, validText(numberFieldName),
                timeFieldName != "Value", timeFieldName != numberFieldName,
                let labels = numberField["labels"]?.object, (1...30).contains(labels.count),
                numberFieldName == "Value" || labels["__name__"] == .string(numberFieldName),
                labels.keys.allSatisfy({ validText($0) && $0 != timeFieldName && $0 != "Value" }),
                let data = object["data"]?.object, Set(data.keys) == ["values"],
                let columns = data["values"]?.array, columns.count == 2,
                let timeSamples = columns[time].array, timeSamples.count == 1,
                let numberSamples = columns[number].array, numberSamples.count == 1,
                let sampleTimestamp = timeSamples[0].double, validCell(timeSamples[0], type: .time),
                sampleTimestamp.rounded() == sampleTimestamp,
                validCell(numberSamples[0], type: .number)
            else { throw NativePanelError.invalidFrames }

            if let timestamp {
                guard sampleTimestamp == timestamp, timeName == timeFieldName else { throw NativePanelError.invalidFrames }
            } else {
                timestamp = sampleTimestamp
                timeName = timeFieldName
            }
            let identity = labels.keys.sorted().flatMap { key in
                labels[key]?.string.map { [key, $0] } ?? []
            }
            guard identity.count == labels.count * 2, labels.values.allSatisfy({ validCell($0, type: .string) }),
                seenLabels.insert(identity).inserted
            else { throw NativePanelError.invalidFrames }
            labelKeys.formUnion(labels.keys)
            guard labelKeys.count <= 30 else { throw NativePanelError.unsupported }
            labelsByRow.append(labels)
            times.append(timeSamples[0])
            values.append(numberSamples[0])
        }

        guard let timeName else { throw NativePanelError.invalidFrames }
        func field(_ name: String, _ type: String) -> JSONValue {
            .object(["name": .string(name), "type": .string(type)])
        }
        if let valueLabel {
            // labelsToFields joins on every remaining label and the common instant.
            // Missing readings stay null. Never choose between duplicate cells.
            let keys = labelKeys.subtracting([valueLabel]).sorted()
            var rows: [[String?]: Int] = [:]
            var rowLabels: [[String?]] = []
            var measures: [String: [Int: JSONValue]] = [:]
            for (index, labels) in labelsByRow.enumerated() {
                guard let measure = labels[valueLabel]?.string, validText(measure),
                      measure != timeName, !labelKeys.contains(measure)
                else { throw NativePanelError.unsupported }
                let key = keys.map { labels[$0]?.string }
                let row = rows[key] ?? rows.count
                guard row < 240, measures[measure]?[row] == nil else { throw NativePanelError.unsupported }
                if row == rows.count {
                    rows[key] = row
                    rowLabels.append(key)
                }
                measures[measure, default: [:]][row] = values[index]
                guard measures.count <= 16 else { throw NativePanelError.unsupported }
            }
            let names = measures.keys.sorted()
            let fields = [field(timeName, "time")] + keys.map { field($0, "string") } + names.map { field($0, "number") }
            var columns: [JSONValue] = [.array(Array(times.prefix(rows.count)))]
            for column in keys.indices {
                columns.append(.array(rowLabels.map { $0[column].map(JSONValue.string) ?? .null }))
            }
            for name in names {
                columns.append(.array(rowLabels.indices.map { measures[name]?[$0] ?? .null }))
            }
            return .object(["schema": .object(["fields": .array(fields)]), "data": .object(["values": .array(columns)])])
        }
        let sortedKeys = labelKeys.sorted()
        let fields = [field(timeName, "time")] + sortedKeys.map { field($0, "string") } + [field("Value", "number")]
        let columns = [.array(times)] + sortedKeys.map { key in
            JSONValue.array(labelsByRow.map { $0[key] ?? .null })
        } + [.array(values)]
        return .object(["schema": .object(["fields": .array(fields)]), "data": .object(["values": .array(columns)])])
    }

    private static func knownInstantMetadata(_ value: JSONValue?, series: Bool = false) -> Bool {
        guard let value else { return true }
        guard let meta = value.object,
            Set(meta.keys).isSubset(of: ["type", "typeVersion", "preferredVisualisationType", "executedQueryString", "notices", "custom"]),
            meta["type"] == nil || ["table", "numeric-multi"].contains(meta["type"]?.string ?? "")
                || (series && meta["type"] == .string("timeseries-multi")),
            meta["typeVersion"] == nil || meta["typeVersion"] == .array([.integer(0), .integer(0)])
                || meta["typeVersion"] == .array([.integer(0), .integer(1)]),
            meta["preferredVisualisationType"] == nil || meta["preferredVisualisationType"] == .string("table")
                || (series && meta["preferredVisualisationType"] == .string("graph")),
            meta["executedQueryString"] == nil || meta["executedQueryString"]?.string != nil,
            meta["notices"] == nil || meta["notices"] == .array([])
        else { return false }
        guard let raw = meta["custom"] else { return true }
        guard let custom = raw.object, Set(custom.keys).isSubset(of: ["resultType", "calculatedMinStep"]),
            custom["resultType"] == .string("vector")
        else { return false }
        return custom["calculatedMinStep"] == nil || positiveFinite(custom["calculatedMinStep"])
    }

    private static func positiveFinite(_ value: JSONValue?) -> Bool {
        value?.double.map { $0.isFinite && $0 > 0 } == true
    }

    private static func validInstantField(_ field: [String: JSONValue], frameType: String) -> Bool {
        if let rawConfig = field["config"] {
            guard let config = rawConfig.object else { return false }
            if frameType == "time.Time" {
                guard Set(config.keys).isSubset(of: ["interval"]),
                    config["interval"] == nil || positiveFinite(config["interval"])
                else { return false }
            } else {
                // A Prometheus legend describes the raw series. The resulting table uses the Value column.
                guard Set(config.keys).isSubset(of: ["displayNameFromDS"]),
                    config["displayNameFromDS"] == nil || config["displayNameFromDS"]?.string != nil
                else { return false }
            }
        }
        guard let raw = field["typeInfo"] else { return true }
        guard let info = raw.object, Set(info.keys).isSubset(of: ["frame", "nullable"]),
            info["frame"] == .string(frameType),
            info["nullable"] == nil || info["nullable"]?.bool != nil
        else { return false }
        return true
    }

    private static func settings(for panel: Panel) -> Settings? {
        let document = panel.document
        guard panel.type == "table",
            document["timeFrom"] == nil || document["timeFrom"] == .string(""),
            document["timeShift"] == nil || document["timeShift"] == .string(""),
            document["repeat"] == nil || document["repeat"] == .string(""),
            document["interval"] == nil || document["interval"] == .string(""),
            document["maxDataPoints"] == nil,
            !(panel.title?.contains("$") ?? false), !(panel.description?.contains("$") ?? false),
            let targets = document["targets"]?.array, targets.count == 1,
            let target = targets.first?.object,
            document["options"] == nil || document["options"]?.object != nil,
            let organization = parseOrganize(document["transformations"]),
            validTarget(target, panel: panel, pivot: organization.valueLabel != nil),
            let defaults = parseStyle(panel.fieldDefaults, startingWith: Style()),
            let overrides = parseOverrides(document["fieldConfig"]?["overrides"], defaults: defaults)
        else { return nil }

        let options = panel.options
        guard Set(options.keys).isSubset(of: ["showHeader", "cellHeight", "sortBy", "legend", "footer", "enablePagination"]),
            !defaults.filterable || options["showHeader"] != .bool(false),
            options["showHeader"] == nil || options["showHeader"]?.bool != nil,
            options["enablePagination"] == nil || options["enablePagination"]?.bool != nil,
            options["cellHeight"] == nil || ["sm", "md", "lg"].contains(options["cellHeight"]?.string ?? ""),
            options["footer"] == nil || options["footer"] == .object(["show": .bool(false)]),
            options["legend"] == nil || options["legend"] == .object(["displayMode": .string("list"), "placement": .string("bottom")])
        else { return nil }

        var sort: Sort?
        if let rawSort = options["sortBy"] {
            guard let list = rawSort.array, list.count <= 1 else { return nil }
            if let entry = list.first {
                guard let rule = entry.object, Set(rule.keys).isSubset(of: ["displayName", "desc"]),
                    let title = rule["displayName"]?.string, validText(title),
                    rule["desc"] == nil || rule["desc"]?.bool != nil
                else { return nil }
                sort = Sort(title: title, descending: rule["desc"]?.bool ?? false)
            }
        }
        return Settings(
            header: options["showHeader"]?.bool ?? true, organization: organization,
            sort: sort, defaults: defaults, overrides: overrides)
    }

    private static func validTarget(_ target: [String: JSONValue], panel: Panel, pivot: Bool) -> Bool {
        let source = target["datasource"] ?? panel.document["datasource"]
        return Set(target.keys).isSubset(of: [
            "datasource", "expr", "refId", "range", "instant", "format",
            "legendFormat", "exemplar", "editorMode", "hide", "interval",
        ]) && target["refId"]?.string?.isEmpty == false
            && target["expr"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            && NativePanelConfiguration.isLiteralExpression(target["expr"]?.string ?? "") && target["instant"] == .bool(true)
            && (target["range"] == nil || target["range"] == .bool(false))
            && target["format"] == .string(pivot ? "time_series" : "table")
            && (target["interval"] == nil || target["interval"]?.string?.range(of: #"^[1-9][0-9]{0,5}(?:ms|s|m|h|d|w)$"#, options: .regularExpression) != nil)
            && (target["exemplar"] == nil || target["exemplar"] == .bool(false))
            && (target["hide"] == nil || target["hide"] == .bool(false))
            // Table mode uses the returned schema names. Grafana receives the original series legend.
            && (target["legendFormat"] == nil || target["legendFormat"]?.string?.contains("$") == false)
            && source?["type"]?.string == "prometheus" && source?["uid"]?.string?.isEmpty == false
            && source?["uid"]?.string?.contains("$") == false
    }

    private static func parseOrganize(_ value: JSONValue?) -> Organize? {
        var organize = Organize()
        guard let value else { return organize }
        guard var list = value.array, list.count <= 2 else { return nil }
        if let first = list.first, first["id"] == .string("labelsToFields") {
            guard let raw = first.object, Set(raw.keys) == ["id", "options"],
                let options = first["options"]?.object, Set(options.keys) == ["mode", "valueLabel"],
                options["mode"] == .string("columns"), let name = options["valueLabel"]?.string, validText(name)
            else { return nil }
            organize.valueLabel = name
            list.removeFirst()
        }
        guard list.count <= 1 else { return nil }
        guard let transform = list.first else { return organize }
        guard let transform = transform.object, Set(transform.keys) == ["id", "options"],
            transform["id"] == .string("organize"), let options = transform["options"]?.object,
            Set(options.keys).isSubset(of: ["excludeByName", "indexByName", "renameByName"])
        else { return nil }
        if let data = options["excludeByName"] {
            guard let excluded = data.object else { return nil }
            for (name, value) in excluded {
                guard validText(name), let hide = value.bool else { return nil }
                if hide { organize.excluded.insert(name) }
            }
        }
        if let data = options["indexByName"] {
            guard let positions = data.object else { return nil }
            var seen = Set<Int>()
            for (name, value) in positions {
                guard validText(name), let index = value.int, (0...128).contains(index), seen.insert(index).inserted else { return nil }
                organize.positions[name] = index
            }
        }
        if let data = options["renameByName"] {
            guard let renamed = data.object else { return nil }
            for (name, value) in renamed {
                guard validText(name), let title = value.string, title.isEmpty || validText(title) else { return nil }
                if !title.isEmpty { organize.renamed[name] = title }
            }
        }
        return organize
    }

    private static func parseOverrides(_ value: JSONValue?, defaults: Style) -> [String: [String: JSONValue]]? {
        guard let value else { return [:] }
        guard let list = value.array, list.count <= 24 else { return nil }
        var overrides: [String: [String: JSONValue]] = [:]
        for entry in list {
            guard let override = entry.object, Set(override.keys) == ["matcher", "properties"],
                let matcher = override["matcher"]?.object, Set(matcher.keys) == ["id", "options"],
                matcher["id"] == .string("byName"), let title = matcher["options"]?.string, validText(title),
                let properties = override["properties"]?.array, properties.count <= 8
            else { return nil }
            var style = overrides[title] ?? [:]
            for property in properties {
                guard let property = property.object, Set(property.keys) == ["id", "value"],
                    let id = property["id"]?.string, let value = property["value"]
                else { return nil }
                switch id {
                case "unit", "decimals", "noValue", "mappings":
                    style[id] = value
                case "custom.width", "custom.minWidth", "custom.wrapText", "custom.cellOptions":
                    var custom = style["custom"]?.object ?? [:]
                    custom[String(id.dropFirst("custom.".count))] = value
                    style["custom"] = .object(custom)
                default: return nil
                }
            }
            overrides[title] = style
        }
        guard overrides.values.allSatisfy({ parseStyle($0, startingWith: defaults) != nil }) else { return nil }
        return overrides
    }

    private static func parseStyle(_ raw: [String: JSONValue], startingWith initial: Style) -> Style? {
        guard Set(raw.keys).isSubset(of: ["unit", "decimals", "noValue", "custom", "mappings", "color"]),
            raw["color"] == nil || raw["color"] == .object(["mode": .string("palette-classic")]),
            raw["custom"] == nil || raw["custom"]?.object != nil
        else { return nil }
        var style = initial
        if let entry = raw["unit"] {
            guard let unit = entry.string,
                MetricFormat.supportedUnits.contains(unit) || ["dtdurations", "dateTimeAsLocal", "dBm"].contains(unit)
            else { return nil }
            style.unit = unit
        }
        if let entry = raw["decimals"] {
            guard let decimals = entry.int, (0...12).contains(decimals) else { return nil }
            style.decimals = decimals
        }
        if let entry = raw["noValue"] {
            guard let text = entry.string, validText(text) else { return nil }
            style.noValue = text
        }
        let custom = raw["custom"]?.object ?? [:]
        guard Set(custom.keys).isSubset(of: ["width", "minWidth", "wrapText", "cellOptions", "filterable"]) else { return nil }
        if let entry = custom["filterable"] {
            guard let filterable = entry.bool else { return nil }
            style.filterable = filterable
        }
        if let entry = custom["wrapText"] {
            guard let wrap = entry.bool else { return nil }
            style.wrap = wrap
        }
        if let entry = custom["width"] {
            guard let width = entry.int, (48...480).contains(width) else { return nil }
            style.width = width
        }
        if let entry = custom["minWidth"] {
            guard let minWidth = entry.int, (32...480).contains(minWidth) else { return nil }
            style.width = max(style.width, minWidth)
        }
        if let entry = custom["cellOptions"] {
            guard let options = entry.object, Set(options.keys) == ["type"],
                let type = options["type"]?.string, ["auto", "color-text"].contains(type)
            else { return nil }
            style.colorText = type == "color-text"
        }
        if let entry = raw["mappings"] {
            guard let list = entry.array, list.count <= 1 else { return nil }
            style.mappings = [:]
            if let mapping = list.first {
                guard let object = mapping.object, Set(object.keys) == ["type", "options"], object["type"] == .string("value"),
                    let entries = object["options"]?.object, entries.count <= 24
                else { return nil }
                for (key, entry) in entries {
                    guard key.count <= 120, !key.contains("$"), let field = entry.object,
                        Set(field.keys).isSubset(of: ["text", "color", "index"]),
                        let text = field["text"]?.string, validText(text)
                    else { return nil }
                    if let paint = field["color"] {
                        guard let color = paint.string, NativePanelConfiguration.supportsColor(color) || color == "gray" else { return nil }
                    }
                    style.mappings[key] = Cell(text: text, color: field["color"]?.string)
                }
            }
        }
        return style
    }

    private static func columnStyle(_ title: String, settings: Settings) throws -> Style {
        guard let style = parseStyle(settings.overrides[title] ?? [:], startingWith: settings.defaults) else {
            throw NativePanelError.unsupported
        }
        return style
    }

    private static func validText(_ string: String) -> Bool {
        !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && string.count <= 120 && !string.contains("$")
    }

    private static func validCell(_ value: JSONValue, type: FieldType) -> Bool {
        if value == .null { return true }
        switch type {
        case .string: return value.string.map { $0.utf8.count <= 8192 } ?? false
        case .number: return value.double.map { $0.isFinite && abs($0) < 1e100 } ?? false
        case .time: return value.double.map { abs($0) < 8.64e15 } ?? false
        case .boolean: return value.bool != nil
        }
    }

    private static func compare(_ left: JSONValue, _ right: JSONValue, type: FieldType) -> ComparisonResult {
        switch type {
        case .string:
            guard let left = left.string, let right = right.string else { return .orderedSame }
            return left.compare(right, options: [.literal])
        case .number, .time:
            guard let left = left.double, let right = right.double, left != right else { return .orderedSame }
            return left < right ? .orderedAscending : .orderedDescending
        case .boolean:
            guard let left = left.bool, let right = right.bool, left != right else { return .orderedSame }
            return left ? .orderedDescending : .orderedAscending
        }
    }

    private static func format(_ value: JSONValue, type: FieldType, style: Style) throws -> Cell {
        if value == .null { return Cell(text: style.noValue, color: nil) }
        let key = value.string ?? value.bool.map { $0 ? "true" : "false" } ?? value.double.map(mappingKey)
        if let key, let mapping = style.mappings[key] {
            return Cell(text: mapping.text, color: style.colorText ? mapping.color : nil)
        }
        if let text = value.string { return Cell(text: text, color: nil) }
        if let boolean = value.bool { return Cell(text: boolean ? "true" : "false", color: nil) }
        guard let number = value.double else { throw NativePanelError.invalidFrames }

        let text: String
        if type == .time || style.unit == "dateTimeAsLocal" {
            guard abs(number) < 8.64e15 else { throw NativePanelError.unsupported }
            text = Date(timeIntervalSince1970: number / 1000).formatted(date: .abbreviated, time: .standard)
        } else if style.unit == "dtdurations" {
            guard (0...31_622_400_000).contains(number) else { throw NativePanelError.unsupported }
            // Whole seconds would turn 250 ms into zero.
            if number < 60, number != number.rounded() {
                return Cell(text: MetricFormat.string(number, unit: style.unit, decimals: style.decimals), color: nil)
            }
            let seconds = Int(number.rounded())
            let parts = [(86_400, "d"), (3600, "h"), (60, "m"), (1, "s")]
            let values = parts.enumerated().compactMap { index, part -> String? in
                let component = (index == 0 ? seconds : seconds % parts[index - 1].0) / part.0
                return component > 0 ? "\(component)\(part.1)" : nil
            }
            text = values.isEmpty ? "0s" : values.joined(separator: " ")
        } else if style.unit == "dBm" {
            text = MetricFormat.string(number, decimals: style.decimals) + " dBm"
        } else {
            text = MetricFormat.string(number, unit: style.unit, decimals: style.decimals)
        }
        return Cell(text: text, color: nil)
    }

    private static func mappingKey(_ value: Double) -> String {
        if value == 0 { return "0" }
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}

#if os(iOS)
    import SwiftUI

    struct NativeTableView: View {
        let table: NativeTable
        let expanded: Bool

        @State private var pageIndex = 0
        @State private var filters: [String: String] = [:]

        private var filteredRows: [NativeTable.Row] { table.matching(filters) }

        private var pageCount: Int {
            max(1, (filteredRows.count + NativeTable.expandedPageSize - 1) / NativeTable.expandedPageSize)
        }
        private var page: Int { min(pageIndex, pageCount - 1) }
        private var previewRows: Int { 3 }
        private var previewColumns: Int { 2 }

        var body: some View {
            VStack(alignment: .leading, spacing: expanded ? 10 : 4) {
                if table.rows.isEmpty {
                    Text(table.missing)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if expanded {
                    if !filters.isEmpty {
                        HStack {
                            Text("\(filteredRows.count) of \(table.rows.count) rows")
                            Spacer()
                            Button("Clear filters") {
                                filters = [:]
                                pageIndex = 0
                            }
                        }
                        .font(.footnote)
                        .padding(.horizontal, 12)
                    }
                    ScrollView(.horizontal) {
                        rows(
                            filteredRows.dropFirst(page * NativeTable.expandedPageSize).prefix(NativeTable.expandedPageSize),
                            columnCount: table.columns.count
                        )
                        .padding(.horizontal, 12)
                    }
                    if pageCount > 1 { paging }
                } else {
                    rows(table.rows.prefix(previewRows), columnCount: min(previewColumns, table.columns.count))
                        .padding(.horizontal, 16)
                    if table.rows.count > previewRows || table.columns.count > previewColumns {
                        Text(
                            "Showing \(min(previewRows, table.rows.count)) of \(table.rows.count) rows · \(min(previewColumns, table.columns.count)) of \(table.columns.count) columns"
                        )
                        .font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .accessibilityHint("Expand the panel for the complete table.")
                    }
                }
            }
            .padding(.top, 4).padding(.bottom, 12)
        }

        private func rows(_ rows: ArraySlice<NativeTable.Row>, columnCount: Int) -> some View {
            VStack(alignment: .leading, spacing: 0) {
                if table.showsHeader {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(0..<columnCount, id: \.self) { index in
                            let column = table.columns[index]
                            if expanded && column.filterable {
                                Menu {
                                    Button("All values") {
                                        filters[column.id] = nil
                                        pageIndex = 0
                                    }
                                    let choices = Set(table.rows.map { $0.cells[index].text }).sorted()
                                    ForEach(choices, id: \.self) { value in
                                        Button {
                                            filters[column.id] = value
                                            pageIndex = 0
                                        } label: {
                                            if filters[column.id] == value {
                                                Label(value, systemImage: "checkmark")
                                            } else {
                                                Text(value)
                                            }
                                        }
                                    }
                                } label: {
                                    Label(column.title, systemImage: filters[column.id] == nil
                                        ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                                        .font(.footnote.weight(.semibold))
                                        .frame(width: CGFloat(column.width), alignment: .leading)
                                        .frame(minHeight: 44)
                                }
                                .accessibilityLabel("Filter \(column.title)")
                                .accessibilityValue(filters[column.id] ?? "All values")
                            } else {
                                cellLayout(Text(column.title).fontWeight(.semibold), column: column)
                                    .accessibilityAddTraits(.isHeader)
                            }
                        }
                    }
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                    Divider()
                }
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(0..<columnCount, id: \.self) { index in
                            let column = table.columns[index]
                            let cell = row.cells[index]
                            cellLayout(Text(cell.text), column: column)
                                .foregroundStyle(cell.color.map(ChartPalette.resolve) ?? .primary)
                                .accessibilityLabel(column.title)
                                .accessibilityValue(cell.text)
                        }
                    }
                    .padding(.vertical, expanded ? 7 : 3)
                    Divider()
                }
            }
        }

        private func cellLayout(_ text: Text, column: NativeTable.Column) -> some View {
            let text = text.font(expanded ? .footnote : .caption2)
            return Group {
                if expanded {
                    text.lineLimit(column.wrap ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: CGFloat(column.width), alignment: .leading)
                } else {
                    text.lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }

        private var paging: some View {
            HStack {
                Button {
                    pageIndex = page - 1
                } label: {
                    Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Previous rows")
                .disabled(page == 0)
                Spacer()
                Text("Page \(page + 1) of \(pageCount)").font(.caption)
                Spacer()
                Button {
                    pageIndex = page + 1
                } label: {
                    Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Next rows")
                .disabled(page + 1 == pageCount)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
        }
    }
#endif
