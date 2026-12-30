import Foundation

struct NativeRenameByRegex {
    private let regex: NSRegularExpression
    // The two-step form shortens "name · URL" or removes a leading separator
    // when the first label is missing. Keep these patterns fixed and ordered.
    private let removeSeparator: NSRegularExpression?

    static func parse(_ raw: JSONValue?) -> [Self]? {
        guard let raw else { return [] }
        guard let transforms = raw.array else { return nil }
        guard !transforms.isEmpty else { return [] }
        if transforms == [
            .object(["id": .string("renameByRegex"), "options": .object([
                "regex": .string("^([^ ·]+) · .+$"), "renamePattern": .string("$1"),
            ])]),
            .object(["id": .string("renameByRegex"), "options": .object([
                "regex": .string("^ *· +"), "renamePattern": .string(""),
            ])]),
        ], let first = try? NSRegularExpression(pattern: "^([^ ·]+) · .+$"),
           let second = try? NSRegularExpression(pattern: "^ *· +") {
            return [Self(regex: first, removeSeparator: second)]
        }
        guard transforms.count == 1, let transform = transforms.first?.object,
              Set(transform.keys) == ["id", "options"], transform["id"] == .string("renameByRegex"),
              let options = transform["options"]?.object, Set(options.keys) == ["regex", "renamePattern"],
              options["renamePattern"] == .string("$1"), let pattern = options["regex"]?.string,
              pattern.utf8.count <= 256, supports(pattern),
              let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return [Self(regex: regex, removeSeparator: nil)]
    }

    private static func supports(_ pattern: String) -> Bool {
        if pattern == #"^https?://([^/]+)/.*$"# { return true }
        guard pattern.hasPrefix("^"), pattern.hasSuffix("$") else { return false }
        let literals = pattern.dropFirst().dropLast().components(separatedBy: "(.+)")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_- ")
        return literals.count == 2 && literals.contains(where: { !$0.isEmpty })
            && literals.allSatisfy { $0.unicodeScalars.allSatisfy(allowed.contains) }
    }

    func apply(to name: String) throws -> String {
        guard name.utf8.count <= 1024, name.rangeOfCharacter(from: .newlines) == nil else {
            throw NativePanelError.unsupported
        }
        let wholeName = NSRange(name.startIndex..<name.endIndex, in: name)
        var result = name
        if let match = regex.firstMatch(in: name, range: wholeName) {
            guard let range = Range(match.range(at: 1), in: name), !range.isEmpty else {
                throw NativePanelError.unsupported
            }
            result = String(name[range])
        }
        if let removeSeparator {
            result = removeSeparator.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "")
            guard !result.isEmpty else { throw NativePanelError.unsupported }
        }
        return result
    }
}

struct NativeTimeline {
    struct State: Identifiable, Equatable {
        let value: Double
        let text: String
        let color: String
        var id: Double { value }
    }

    struct Segment {
        let start: Date
        let end: Date
        let state: State
    }

    struct Lane: Identifiable {
        let id: String
        let name: String
        let segments: [Segment]
        let endState: State?
        let links: [NativePanelLinks.Destination]

        func state(at time: Date, rangeEnd: Date) -> State? {
            if time == rangeEnd { return endState }
            var lower = 0
            var upper = segments.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if segments[middle].start <= time { lower = middle + 1 } else { upper = middle }
            }
            guard lower > 0 else { return nil }
            let candidate = segments[lower - 1]
            return time < candidate.end ? candidate.state : nil
        }
    }

    struct Settings {
        let states: [Double: State]
        let orderedStates: [State]
        let missing: String
        let merge: Bool
        let pageSize: Int
        let showValues: Bool
        let showLegend: Bool
        let rowHeight: Double
        let opacity: Double
        let lineWidth: Int
        let rename: NativeRenameByRegex?
        let instant: Bool
        let links: [String: [JSONValue]]
        let prefixStates: [String: [Double: State]]

        // A paged alert history can contain hundreds of short-lived series.
        // Limit visible lanes and total samples independently of series count.
        private var isPagedAlertHistory: Bool { pageSize <= 6 && !prefixStates.isEmpty }
        var laneLimit: Int { isPagedAlertHistory ? 512 : 48 }
        var sampleLimit: Int { isPagedAlertHistory ? 86_400 : 28_800 }
    }

    let from: Date
    let to: Date
    let lanes: [Lane]
    let settings: Settings
    let missingQueries: Int

    var pageCount: Int { max(1, (lanes.count + settings.pageSize - 1) / settings.pageSize) }

    func page(_ index: Int) -> ArraySlice<Lane> {
        guard (0..<pageCount).contains(index) else { return lanes.prefix(0) }
        return lanes.dropFirst(index * settings.pageSize).prefix(settings.pageSize)
    }

    static func configuration(_ panel: Panel) -> NativePanelConfiguration? {
        guard settings(for: panel) != nil else { return nil }
        return NativePanelConfiguration(
            kind: "state-timeline", unit: "none", decimals: nil, minimum: nil,
            maximum: nil, reducer: "last", fixedColor: nil, thresholds: [])
    }

    static func settings(for panel: Panel) -> Settings? {
        let document = panel.document
        guard panel.type == "state-timeline",
            let transformations = NativeRenameByRegex.parse(document["transformations"]),
            document["timeFrom"] == nil || document["timeFrom"] == .string(""),
            document["timeShift"] == nil || document["timeShift"] == .string(""),
            document["repeat"] == nil || document["repeat"] == .string(""),
            document["interval"] == nil || document["interval"] == .string(""),
            document["maxDataPoints"] == nil,
            NativePanelLinks.supports(panel),
            let targets = document["targets"]?.array, (1...8).contains(targets.count),
            let options = document["options"]?.object,
            Set(options.keys).isSubset(of: ["mergeValues", "showValue", "rowHeight", "perPage", "legend", "tooltip"]),
            options["mergeValues"] == nil || options["mergeValues"]?.bool != nil,
            let showValue = optionalString(options, key: "showValue", defaultValue: "auto"),
            ["auto", "always", "never"].contains(showValue),
            let rowHeight = optionalNumber(options, key: "rowHeight", defaultValue: 0.9),
            (0.25...1).contains(rowHeight),
            let pageSize = optionalInteger(options, key: "perPage", defaultValue: 12),
            (1...12).contains(pageSize),
            validLegend(options["legend"]), validTooltip(options["tooltip"]),
            !(panel.title?.contains("$") ?? false), !(panel.description?.contains("$") ?? false)
        else { return nil }

        let instant = targets.first?["instant"] == .bool(true)
        var refs = Set<String>()
        for target in targets {
            let source = target["datasource"] ?? document["datasource"]
            guard let object = target.object,
                Set(object.keys).isSubset(of: [
                    "datasource", "expr", "refId", "range", "instant", "format",
                    "legendFormat", "exemplar", "editorMode", "interval", "hide",
                ]),
                let ref = target["refId"]?.string, validText(ref), refs.insert(ref).inserted,
                let expr = target["expr"]?.string, !expr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                NativePanelConfiguration.isLiteralExpression(expr),
                (target["instant"] ?? .bool(false)) == .bool(instant),
                target["range"] == nil || target["range"] == .bool(!instant),
                target["format"] == nil || target["format"] == .string("time_series"),
                target["exemplar"] == nil || target["exemplar"] == .bool(false),
                target["hide"] == nil || target["hide"] == .bool(false),
                let legend = optionalString(object, key: "legendFormat", defaultValue: "__auto"), !legend.contains("$"),
                let interval = optionalString(object, key: "interval", defaultValue: ""),
                interval.isEmpty || stepSeconds(interval) != nil,
                source?["type"]?.string == "prometheus",
                let uid = source?["uid"]?.string, !uid.isEmpty, !uid.contains("$")
            else { return nil }
        }

        let defaults = panel.fieldDefaults
        guard !JSONValue.object(defaults).containsVariable,
            Set(defaults.keys).isSubset(of: ["noValue", "unit", "decimals", "min", "max", "custom", "color", "thresholds", "mappings"]),
            let missing = optionalString(defaults, key: "noValue", defaultValue: "No data"),
            validText(missing), let rules = (document["fieldConfig"]?["overrides"] ?? .array([])).array, rules.count <= 48,
            defaults["custom"] == nil || defaults["custom"]?.object != nil
        else { return nil }

        let custom = defaults["custom"]?.object ?? [:]
        guard Set(custom.keys).isSubset(of: ["spanNulls", "insertNulls", "fillOpacity", "lineWidth"]),
            custom["spanNulls"] == nil || custom["spanNulls"] == .bool(false),
            custom["insertNulls"] == nil || custom["insertNulls"] == .bool(false),
            let opacity = optionalNumber(custom, key: "fillOpacity", defaultValue: 70),
            (1...100).contains(opacity),
            let lineWidth = optionalInteger(custom, key: "lineWidth", defaultValue: 0),
            (0...2).contains(lineWidth)
        else { return nil }

        var links: [String: [JSONValue]] = [:]
        var prefixStates: [String: [Double: State]] = [:]
        for rule in rules {
            guard let object = rule.object, Set(object.keys) == ["matcher", "properties"],
                let matcher = object["matcher"]?.object, Set(matcher.keys) == ["id", "options"],
                let name = matcher["options"]?.string, validText(name),
                let properties = object["properties"]?.array, properties.count == 1,
                let property = properties[0].object, Set(property.keys) == ["id", "value"],
                let value = property["value"]
            else { return nil }
            switch (matcher["id"]?.string, property["id"]?.string) {
            case ("byName", "links"):
                guard links[name] == nil, let items = value.array, (1...8).contains(items.count),
                    NativePanelLinks.supports(Panel(document: ["links": value])) else { return nil }
                links[name] = items
            case ("byRegexp", "mappings"):
                // Only an anchored literal prefix ending with the label separator.
                guard name.hasPrefix("/^"), name.hasSuffix(" · /") else { return nil }
                let literal = name.dropFirst(2).dropLast(4)
                guard !literal.isEmpty, literal.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
                    let mapped = states(value)
                else { return nil }
                let prefix = String(literal) + " · "
                guard prefixStates[prefix] == nil else { return nil }
                prefixStates[prefix] = mapped.byValue
            default: return nil
            }
        }
        let legend = options["legend"]?["showLegend"]?.bool ?? true
        let mapped = defaults["mappings"].flatMap(states)
        guard defaults["mappings"] == nil || mapped != nil,
            mapped != nil || !prefixStates.isEmpty, prefixStates.isEmpty || !legend else { return nil }
        return Settings(
            states: mapped?.byValue ?? [:], orderedStates: mapped?.ordered ?? [], missing: missing,
            merge: options["mergeValues"]?.bool ?? true, pageSize: pageSize, showValues: showValue != "never",
            showLegend: legend, rowHeight: rowHeight, opacity: opacity / 100, lineWidth: lineWidth,
            rename: transformations.first, instant: instant, links: links, prefixStates: prefixStates)
    }

    private static func states(_ raw: JSONValue) -> (byValue: [Double: State], ordered: [State])? {
        guard let mappings = raw.array, mappings.count == 1, mappings[0]["type"] == .string("value"),
            Set(mappings[0].object?.keys.map { $0 } ?? []) == ["type", "options"],
            let entries = mappings[0]["options"]?.object, (1...16).contains(entries.count)
        else { return nil }
        var states: [Double: State] = [:]
        var indexed: [(index: Int?, state: State)] = []
        var indices = Set<Int>()
        for (key, entry) in entries {
            guard let value = Double(key), value.isFinite, abs(value) <= 1e15,
                key == canonicalMappingKey(value), states[value] == nil,
                let object = entry.object, Set(object.keys).isSubset(of: ["text", "color", "index"]),
                let text = object["text"]?.string, validText(text),
                let color = object["color"]?.string, supportsColor(color)
            else { return nil }
            let index = object["index"]?.int
            if object["index"] != nil {
                guard let index, index >= 0, indices.insert(index).inserted else { return nil }
            }
            let state = State(value: value, text: text, color: color)
            states[value] = state
            indexed.append((index, state))
        }
        indexed.sort {
            if $0.index == $1.index { return $0.state.value < $1.state.value }
            switch ($0.index, $1.index) {
            case (let left?, let right?): return left < right
            case (_?, nil): return true
            default: return false
            }
        }
        return (states, indexed.map(\.state))
    }

    static func decode(
        _ response: JSONValue, targets: [[String: JSONValue]], panel: Panel,
        from: Date, to: Date, origin: URL? = nil
    ) throws -> NativeTimeline {
        guard let settings = settings(for: panel), from < to else { throw NativePanelError.unsupported }
        guard let results = response["results"]?.object,
            Set(results.keys) == Set(targets.compactMap { $0["refId"]?.string })
        else {
            throw NativePanelError.invalidFrames
        }
        var steps: [TimeInterval?] = []
        var sampleCount = 0
        var missingQueries = 0
        for target in targets {
            guard let ref = target["refId"]?.string, let result = results[ref] else { throw NativePanelError.invalidFrames }
            try NativePanelError.checkQuery(result)
            guard let frames = result["frames"]?.array else { throw NativePanelError.invalidFrames }
            guard frames.count <= settings.laneLimit else { throw NativePanelError.unsupported }
            let previousLaneCount = steps.count
            for frame in frames {
                guard let schema = frame["schema"],
                    let fields = schema["fields"]?.array, let columns = frame["data"]?["values"]?.array
                else { throw NativePanelError.invalidFrames }
                guard schema["meta"]?["notices"] == nil || schema["meta"]?["notices"] == .array([]) else {
                    throw NativePanelError.unsupported
                }
                if fields.isEmpty && columns.isEmpty {
                    guard frames.count == 1, isEmptyFrame(frame, ref: ref) else { throw NativePanelError.unsupported }
                    continue
                }
                guard fields.count == 2, columns.count == 2,
                    let timeIndex = fields.firstIndex(where: { $0["type"] == .string("time") }),
                    fields[1 - timeIndex]["type"] == .string("number"),
                    let times = columns[timeIndex].array, let values = columns[1 - timeIndex].array,
                    times.count == values.count
                else { throw NativePanelError.invalidFrames }
                if times.isEmpty { continue }
                guard steps.count < settings.laneLimit, times.count <= 960, sampleCount + times.count <= settings.sampleLimit else {
                    throw NativePanelError.unsupported
                }
                if settings.instant {
                    guard times.count == 1 else { throw NativePanelError.unsupported }
                    steps.append(nil)
                } else {
                    guard let step = frameStep(timeField: fields[timeIndex], schema: schema) else {
                        throw NativePanelError.unsupported
                    }
                    steps.append(step)
                }
                sampleCount += times.count
            }
            if previousLaneCount == steps.count { missingQueries += 1 }
        }

        let series = try NativeFrameDecoder.decode(response, targets: targets, limit: settings.laneLimit)
        guard series.count == steps.count else {
            throw NativePanelError.unsupported
        }
        let suffixes = settings.prefixStates.isEmpty ? [:] : try distinguishingLabels(series)
        let lanes = try zip(series, steps).map { line, step -> Lane in
            let name = try settings.rename?.apply(to: line.name) ?? line.name
            let links = try (settings.links[name] ?? []).map { item in
                guard let origin, let link = NativePanelLinks.destination(item, origin: origin, from: from, to: to)
                else { throw NativePanelError.unsupported }
                return link
            }
            let states = settings.prefixStates.first { name.hasPrefix($0.key) }?.value ?? settings.states
            var segments: [Segment] = []
            var previous: Date?
            var endState: State?
            for sample in line.samples {
                let time = sample.timestamp
                let state = sample.value.flatMap { states[$0] }
                if sample.value != nil && state == nil { throw NativePanelError.unsupported }
                guard let step else {
                    // A point-in-time query supplies no history. Never stretch it over the window.
                    guard abs(time.timeIntervalSince(to)) <= 1 else { throw NativePanelError.unsupported }
                    endState = state
                    continue
                }
                if let previous {
                    let intervals = time.timeIntervalSince(previous) / step
                    guard intervals >= 0.9999, abs(intervals - intervals.rounded()) * step < 0.001 else {
                        throw NativePanelError.invalidFrames
                    }
                }
                previous = time
                let expires = time.addingTimeInterval(step)
                if time <= to && expires > to { endState = state }
                guard let state else { continue }
                let start = max(from, time)
                let end = min(to, expires)
                guard start < end else { continue }
                if settings.merge, let last = segments.last, last.state == state,
                    abs(start.timeIntervalSince(last.end)) < 0.000_1
                {
                    segments[segments.count - 1] = Segment(start: last.start, end: end, state: state)
                } else {
                    segments.append(Segment(start: start, end: end, state: state))
                }
            }
            let displayName = suffixes[line.id].map { name.trimmingCharacters(in: .whitespaces) + " · " + $0 } ?? name
            return Lane(id: line.id, name: displayName, segments: segments, endState: endState, links: links)
        }
        guard Set(lanes.map(\.name)).count == lanes.count else { throw NativePanelError.unsupported }
        return Self(from: from, to: to, lanes: lanes, settings: settings, missingQueries: missingQueries)
    }

    // An alert legend can omit the target or resource. Keep each series distinct
    // and append only the labels that differ within a repeated legend.
    private static func distinguishingLabels(_ series: [NativeSeries]) throws -> [String: String] {
        let groups = Dictionary(grouping: series) { $0.name.trimmingCharacters(in: .whitespaces) }
        var suffixes: [String: String] = [:]
        for group in groups.values where group.count > 1 {
            let keys = Set(group.flatMap { $0.labels.keys })
            guard keys.count <= 64 else { throw NativePanelError.unsupported }
            let differing = keys.filter { key in Set(group.map { $0.labels[key] }).count > 1 }.sorted()
            guard !differing.isEmpty else { throw NativePanelError.unsupported }
            for line in group {
                let suffix = differing.compactMap { key in
                    line.labels[key].map { "\(key)=\($0)" }
                }.joined(separator: ", ")
                guard suffix.utf8.count <= 1024, suffix.rangeOfCharacter(from: .controlCharacters) == nil
                else { throw NativePanelError.unsupported }
                if !suffix.isEmpty { suffixes[line.id] = suffix }
            }
        }
        return suffixes
    }

    private static func isEmptyFrame(_ frame: JSONValue, ref: String) -> Bool {
        guard let object = frame.object, Set(object.keys) == ["schema", "data"],
              let schema = frame["schema"]?.object, Set(schema.keys).isSubset(of: ["name", "refId", "fields", "meta"]),
              schema["name"] == nil || schema["name"]?.string != nil,
              schema["refId"] == nil || schema["refId"] == .string(ref),
              frame["data"] == .object(["values": .array([])]) else { return false }
        guard let meta = schema["meta"], meta != .object([:]) else { return true }
        guard let metadata = meta.object, Set(metadata.keys) == ["typeVersion", "executedQueryString", "custom"],
              metadata["typeVersion"] == .array([.integer(0), .integer(0)]),
              metadata["executedQueryString"]?.string != nil,
              let custom = metadata["custom"]?.object, Set(custom.keys) == ["calculatedMinStep"],
              let step = custom["calculatedMinStep"]?.double else { return false }
        return step.isFinite && step > 0
    }

    // Grafana can attach a millisecond interval to the time field or include the
    // Prometheus evaluation step in its executed query metadata.
    private static func frameStep(timeField: JSONValue, schema: JSONValue) -> TimeInterval? {
        let interval = timeField["config"]?["interval"]
        let numeric = interval?.double.map { $0 / 1000 }
        if interval != nil && numeric == nil { return nil }
        let query = schema["meta"]?["executedQueryString"]?.string
        let stepLine = query?.split(whereSeparator: \.isNewline).last
        let textStep = stepLine.flatMap { line -> TimeInterval? in
            guard line.hasPrefix("Step: ") else { return nil }
            return stepSeconds(String(line.dropFirst(6)))
        }
        if let numeric, let textStep, abs(numeric - textStep) > 0.000_1 { return nil }
        guard let step = numeric ?? textStep, (0.001...31_622_400).contains(step) else { return nil }
        return step
    }

    private static func stepSeconds(_ text: String) -> TimeInterval? {
        var rest = text[...]
        var seconds = 0.0
        let units: [(String, Double)] = [("ms", 0.001), ("s", 1), ("m", 60), ("h", 3600), ("d", 86_400), ("w", 604_800)]
        while !rest.isEmpty {
            let number = rest.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
            guard let value = Double(number), value.isFinite, value >= 0 else { return nil }
            rest = rest.dropFirst(number.count)
            guard let (suffix, scale) = units.first(where: { rest.hasPrefix($0.0) }) else { return nil }
            rest = rest.dropFirst(suffix.count)
            seconds += value * scale
        }
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    private static func optionalString(_ object: [String: JSONValue], key: String, defaultValue: String) -> String? {
        object[key] == nil ? defaultValue : object[key]?.string
    }

    private static func optionalNumber(_ object: [String: JSONValue], key: String, defaultValue: Double) -> Double? {
        object[key] == nil ? defaultValue : object[key]?.double
    }

    private static func optionalInteger(_ object: [String: JSONValue], key: String, defaultValue: Int) -> Int? {
        object[key] == nil ? defaultValue : object[key]?.int
    }

    private static func validLegend(_ legend: JSONValue?) -> Bool {
        guard let legend else { return true }
        guard let object = legend.object else { return false }
        return Set(object.keys).isSubset(of: ["displayMode", "placement", "showLegend"])
            && (object["displayMode"] == nil || object["displayMode"] == .string("list"))
            && (object["placement"] == nil || object["placement"] == .string("bottom"))
            && (object["showLegend"] == nil || object["showLegend"]?.bool != nil)
    }

    private static func validTooltip(_ tooltip: JSONValue?) -> Bool {
        guard let tooltip else { return true }
        guard let object = tooltip.object else { return false }
        return Set(object.keys).isSubset(of: ["mode", "sort"]) && (object["mode"] == nil || object["mode"] == .string("single"))
            && (object["sort"] == nil || object["sort"] == .string("none"))
    }

    private static func validText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= 120 && !text.contains("$")
    }

    private static func canonicalMappingKey(_ value: Double) -> String {
        if value == 0 { return "0" }
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    private static func supportsColor(_ color: String) -> Bool {
        if ["red", "green", "blue", "purple", "orange", "yellow", "gray", "grey", "cyan", "teal"].contains(color) { return true }
        return color.hasPrefix("#") && color.count == 7 && UInt32(color.dropFirst(), radix: 16) != nil
    }
}

#if os(iOS)
    import SwiftUI

    struct NativeTimelineView: View {
        let timeline: NativeTimeline
        let expanded: Bool

        @State private var pageIndex = 0
        @State private var position = 1.0

        private var page: Int { min(pageIndex, timeline.pageCount - 1) }
        private var duration: TimeInterval { timeline.to.timeIntervalSince(timeline.from) }
        private var selectedDate: Date { position == 1 ? timeline.to : timeline.from.addingTimeInterval(duration * position) }
        private var visibleLanes: ArraySlice<NativeTimeline.Lane> {
            expanded ? timeline.page(page) : timeline.page(0).prefix(2)
        }

        var body: some View {
            VStack(alignment: .leading, spacing: expanded ? 12 : 5) {
                if timeline.lanes.isEmpty {
                    Text(timeline.settings.missing)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if timeline.settings.instant {
                        Text("Snapshot at \(timeline.to.formatted(date: .abbreviated, time: .standard))")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else if expanded {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(selectedDate.formatted(.dateTime.month().day().hour().minute().second()))
                                .font(.caption.monospacedDigit())
                            Slider(value: $position, in: 0...1) {
                                Text("Inspect time")
                            }
                            .accessibilityValue(selectedDate.formatted(.dateTime.month().day().hour().minute().second()))
                        }
                    }

                    ForEach(visibleLanes) { lane in
                        laneView(lane)
                    }

                    if !timeline.settings.instant {
                        HStack {
                            Text(timeline.from, style: duration >= 86_400 ? .date : .time)
                            Spacer()
                            Text(timeline.to, style: duration >= 86_400 ? .date : .time)
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }

                    if expanded {
                        if timeline.settings.showLegend {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 10) {
                                    ForEach(timeline.settings.orderedStates) { state in legendItem(state) }
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(timeline.settings.orderedStates) { state in legendItem(state) }
                                }
                            }
                        }
                        if timeline.missingQueries > 0 {
                            Text("Queries without data: \(timeline.missingQueries)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if timeline.pageCount > 1 {
                            HStack {
                                Button {
                                    pageIndex = page - 1
                                } label: {
                                    Image(systemName: "chevron.left").frame(minWidth: 44, minHeight: 44)
                                }
                                .accessibilityLabel("Previous lanes")
                                .disabled(page == 0)
                                Spacer()
                                Text("Page \(page + 1) of \(timeline.pageCount)").font(.caption)
                                Spacer()
                                Button {
                                    pageIndex = page + 1
                                } label: {
                                    Image(systemName: "chevron.right").frame(minWidth: 44, minHeight: 44)
                                }
                                .accessibilityLabel("Next lanes")
                                .disabled(page + 1 == timeline.pageCount)
                            }
                            .buttonStyle(.borderless)
                        }
                    } else if timeline.lanes.count > visibleLanes.count {
                        Text("+\(timeline.lanes.count - visibleLanes.count) more lanes")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4).padding(.bottom, 12)
        }

        private func laneView(_ lane: NativeTimeline.Lane) -> some View {
            let state = timeline.settings.instant ? lane.endState : lane.state(at: selectedDate, rangeEnd: timeline.to)
            return VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(lane.name).font(expanded ? .caption : .caption2)
                        .lineLimit(expanded ? nil : 1)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    if timeline.settings.instant, let state {
                        Circle().fill(ChartPalette.resolve(state.color)).frame(width: 8, height: 8)
                    }
                    Text(state?.text ?? timeline.settings.missing)
                        .font(expanded ? .caption.weight(.semibold) : .caption2.weight(.semibold))
                        .foregroundStyle(state == nil ? .secondary : .primary)
                        .lineLimit(expanded ? nil : 1)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(lane.name)
                .accessibilityValue(state?.text ?? timeline.settings.missing)

                if !timeline.settings.instant { track(lane) }
                if expanded {
                    ForEach(lane.links.indices, id: \.self) { index in
                        let link = lane.links[index]
                        Link(link.title, destination: link.url).font(.caption).frame(minHeight: 44)
                    }
                }
            }
        }

        private func track(_ lane: NativeTimeline.Lane) -> some View {
            Canvas { context, size in
                let height = size.height * timeline.settings.rowHeight
                let y = (size.height - height) / 2
                let track = CGRect(x: 0, y: y, width: size.width, height: height)
                context.fill(Path(track), with: .color(.secondary.opacity(0.13)))
                for interval in lane.segments {
                    let x = size.width * interval.start.timeIntervalSince(timeline.from) / duration
                    let width = size.width * interval.end.timeIntervalSince(interval.start) / duration
                    let rect = CGRect(x: x, y: y, width: width, height: height)
                    let paint = ChartPalette.resolve(interval.state.color)
                    context.fill(Path(rect), with: .color(paint.opacity(timeline.settings.opacity)))
                    if timeline.settings.lineWidth > 0 {
                        let stroke = min(CGFloat(timeline.settings.lineWidth), width / 2)
                        let outline = Path(rect.insetBy(dx: stroke / 2, dy: stroke / 2))
                        context.stroke(outline, with: .color(paint), lineWidth: stroke)
                    }
                    if expanded && timeline.settings.showValues && width >= 24 {
                        var label = context.resolve(Text(interval.state.text).font(.caption2.weight(.semibold)))
                        label.shading = .foreground
                        if label.measure(in: size).width + 8 <= width {
                            context.draw(label, at: CGPoint(x: rect.midX, y: rect.midY))
                        }
                    }
                }
                if expanded {
                    let x = min(max(size.width * position, 1), max(size.width - 1, 1))
                    let cursor = Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height))
                    context.fill(cursor, with: .color(.primary))
                }
            }
            .frame(height: expanded ? 24 : 12)
            .accessibilityHidden(true)
        }

        private func legendItem(_ state: NativeTimeline.State) -> some View {
            Label {
                Text(state.text)
            } icon: {
                Circle().fill(ChartPalette.resolve(state.color)).frame(width: 8, height: 8)
            }
            .font(.caption)
        }
    }
#endif
