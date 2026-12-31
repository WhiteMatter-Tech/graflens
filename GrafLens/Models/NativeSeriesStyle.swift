import Foundation

/// Visual rules shared by dashboard previews and expanded chart pages.
struct NativeSeriesStyle {
    enum Interpolation: String { case linear, stepAfter }
    enum Drawing: String { case line, bars }
    enum Points: String { case auto, always, never }
    var interpolation: Interpolation = .linear
    var drawing: Drawing = .line
    var points: Points = .auto
    var width: Double = 2
    var pointSize: Double = 5
    var fill: Double = 0
    var dash: [Double] = []
    var decimals: Int?
    var rightAxis: RightAxis?
    var softMax: Double?
    var thresholdLines = false

    struct RightAxis {
        let label: String
        let unit: String
    }

    static func parse(_ custom: [String: JSONValue]) -> Self? {
        var style = Self()
        guard let interpolation = Interpolation(rawValue: (custom["lineInterpolation"] ?? .string("linear")).string ?? ""),
              let points = Points(rawValue: (custom["showPoints"] ?? .string("auto")).string ?? ""),
              custom["lineStyle"] == nil || custom["lineStyle"]?["fill"] == .string("solid"),
              custom["thresholdsStyle"] == nil ||
                ["off", "line"].contains(custom["thresholdsStyle"]?["mode"]?.string ?? "") else { return nil }
        style.interpolation = interpolation
        style.points = points
        style.thresholdLines = custom["thresholdsStyle"]?["mode"] == .string("line")
        if let soft = custom["axisSoftMax"] {
            guard let n = soft.double, n.isFinite, abs(n) < 1e100 else { return nil }
            style.softMax = n
        }
        if let width = custom["lineWidth"] {
            guard let n = width.double, (0...10).contains(n) else { return nil }
            style.width = n
        }
        if let opacity = custom["fillOpacity"] {
            guard let n = opacity.double, (0...100).contains(n) else { return nil }
            style.fill = n / 100
        }
        if let size = custom["pointSize"] {
            guard let n = size.double, (1...40).contains(n) else { return nil }
            style.pointSize = n
        }
        guard style.width > 0 || style.points == .always else { return nil }
        return style
    }
}

struct NativeSeriesOverride {
    enum Matcher: Equatable {
        case exact(String)
        case anchoredPrefix(String)
        case anchoredSuffix(String)
        case query(String)

        func matches(_ series: NativeSeries) -> Bool {
            let name = series.overrideSourceName ?? series.name
            switch self {
            case .exact(let literal): return name == literal
            case .anchoredPrefix(let literal): return name == literal || name.hasPrefix(literal + " ·")
            case .anchoredSuffix(let literal): return name.hasSuffix(" · " + literal)
            case .query(let ref): return series.refID == ref
            }
        }

        init?(_ raw: JSONValue?) {
            guard let matcher = raw?.object, Set(matcher.keys) == ["id", "options"],
                  let option = matcher["options"]?.string else { return nil }
            switch matcher["id"]?.string {
            case "byName" where isLiteral(option): self = .exact(option)
            case "byFrameRefID" where isIdentifier(option): self = .query(option)
            case "byRegexp":
                // These two anchored forms have no user-controlled regex syntax.
                let tail = "(?: ·|$)/"
                if option.hasPrefix("/^"), option.hasSuffix(tail) {
                    let prefix = String(option.dropFirst(2).dropLast(tail.count))
                    guard isIdentifier(prefix) else { return nil }
                    self = .anchoredPrefix(prefix)
                } else if option.hasPrefix("/ · "), option.hasSuffix("$/") {
                    let suffix = String(option.dropFirst(4).dropLast(2))
                    guard isIdentifier(suffix) else { return nil }
                    self = .anchoredSuffix(suffix)
                } else { return nil }
            default: return nil
            }
        }
    }

    private enum Alias {
        case literal(String)
        case label(String, suffix: String)

        init?(_ value: String) {
            if isLiteral(value) { self = .literal(value); return }
            let prefix = "${__field.labels."
            guard value.hasPrefix(prefix), let end = value.firstIndex(of: "}") else { return nil }
            let key = String(value[..<end].dropFirst(prefix.count))
            let suffix = String(value[value.index(after: end)...])
            guard isIdentifier(key), suffix.isEmpty || isLiteral(suffix) else { return nil }
            self = .label(key, suffix: suffix)
        }
    }

    let matcher: Matcher
    private var alias: Alias?
    private(set) var style: NativeSeriesStyle
    private(set) var color: String?
    private(set) var links: [JSONValue] = []
    var renames: Bool { alias != nil }

    func applying(to series: NativeSeries) throws -> NativeSeries {
        guard let alias else { return series }
        var copy = series
        copy.overrideSourceName = series.name
        switch alias {
        case .literal(let name): copy.name = name
        case .label(let key, let suffix):
            guard let label = series.labels[key], !label.isEmpty else { throw NativePanelError.unsupported }
            copy.name = label + suffix
        }
        return copy
    }

    // Bar rows support one exact-name alias or one link. The shared parser
    // still validates the complete rule and rejects duplicate matchers.
    static func supportsBarGaugeRule(_ rule: JSONValue) -> Bool {
        guard rule["matcher"]?["id"] == .string("byName"),
              let properties = rule["properties"]?.array, properties.count == 1,
              let property = properties.first else { return false }
        switch property["id"]?.string {
        case "displayName": return property["value"]?.string.map(isLiteral) == true
        case "links": return property["value"]?.array?.count == 1
        default: return false
        }
    }

    private static func isLiteral(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !value.contains("{{") && !value.contains("}}") && !value.contains("$") &&
        !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func isIdentifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func parse(_ rules: [JSONValue], base: NativeSeriesStyle = .init()) -> [Self]? {
        var parsed: [Self] = []
        for rule in rules {
            guard let raw = rule.object, Set(raw.keys) == ["matcher", "properties"],
                  let match = Matcher(rule["matcher"]),
                  let properties = rule["properties"]?.array, !properties.isEmpty,
                  !parsed.contains(where: { $0.matcher == match }) else { return nil }
            var item = Self(matcher: match, style: base)
            var seen: Set<String> = []
            var unit: String?, axisLabel: String?
            for property in properties {
                guard let object = property.object, Set(object.keys) == ["id", "value"],
                      let id = property["id"]?.string, seen.insert(id).inserted,
                      let value = property["value"] else { return nil }
                switch id {
                case "color":
                    guard let color = value["fixedColor"]?.string, NativePanelConfiguration.supportsColor(color),
                          value == .object(["mode": .string("fixed"), "fixedColor": .string(color)]) else { return nil }
                    item.color = color
                case "displayName":
                    guard let text = value.string, let alias = Alias(text) else { return nil }
                    item.alias = alias
                case "decimals":
                    guard let n = value.int, (0...12).contains(n) else { return nil }
                    item.style.decimals = n
                case "custom.lineStyle":
                    guard value["fill"] == .string("dash"), let dash = value["dash"]?.array,
                          dash.count == 2, dash.allSatisfy({ (1...64).contains($0.double ?? 0) }),
                          value.object?.count == 2 else { return nil }
                    item.style.dash = dash.compactMap(\.double)
                case "custom.fillOpacity":
                    guard let n = value.double, (0...100).contains(n) else { return nil }
                    item.style.fill = n / 100
                case "custom.drawStyle":
                    guard value == .string("bars") else { return nil }
                    item.style.drawing = .bars
                case "custom.lineWidth":
                    guard let n = value.double, (0...10).contains(n) else { return nil }
                    item.style.width = n
                case "custom.showPoints":
                    guard let points = NativeSeriesStyle.Points(rawValue: value.string ?? "") else { return nil }
                    item.style.points = points
                case "links":
                    guard let links = value.array,
                          NativePanelLinks.supports(Panel(document: ["links": value])) else { return nil }
                    item.links = links
                case "unit":
                    guard let text = value.string, MetricFormat.supports(text) else { return nil }
                    unit = text
                case "custom.axisPlacement":
                    guard value == .string("right") else { return nil }
                case "custom.axisLabel":
                    guard let label = value.string, isLiteral(label) else { return nil }
                    axisLabel = label
                default: return nil
                }
            }
            if unit != nil || axisLabel != nil || seen.contains("custom.axisPlacement") {
                guard let unit, let axisLabel, seen.contains("custom.axisPlacement"),
                      !parsed.contains(where: { $0.style.rightAxis != nil }) else { return nil }
                item.style.rightAxis = .init(label: axisLabel, unit: unit)
            }
            if item.style.drawing == .bars {
                guard item.style.rightAxis != nil, item.style.fill > 0, item.style.width == 0,
                      item.style.dash.isEmpty else { return nil }
            } else if item.style.width == 0 && item.style.points != .always { return nil }
            parsed.append(item)
        }
        return parsed
    }
}

extension NativePanelConfiguration {
    func seriesOverride(for series: NativeSeries) -> NativeSeriesOverride? {
        seriesOverrides.first { $0.matcher.matches(series) }
    }

    func style(for series: NativeSeries) -> NativeSeriesStyle {
        seriesOverride(for: series)?.style ?? seriesStyle
    }

    func formattedReading(_ value: Double?, for series: NativeSeries) -> String {
        let style = style(for: series)
        if let text = mapping(for: value)?.text { return text }
        if value == nil, let noValue { return noValue }
        return MetricFormat.string(value, unit: style.rightAxis?.unit ?? unit, decimals: style.decimals ?? decimals)
    }
}

/// Keep every series inspectable, with bounded chart work per page. Refresh
/// may change the result count, so clamp a stale selection to the last page.
struct NativeSeriesPage {
    static let size = 16
    let index: Int
    let count: Int
    let range: Range<Int>

    init(total: Int, requested: Int) {
        let total = max(0, total)
        count = total > 0 ? 1 + (total - 1) / Self.size : 1
        index = min(max(0, requested), count - 1)
        let start = index * Self.size
        range = start..<(start + min(total - start, Self.size))
    }
}

/// The right axis is an independent scale, never a unit conversion.
struct NativeSeriesAxes {
    let primary: ClosedRange<Double>
    let secondary: ClosedRange<Double>?
    let rightAxis: NativeSeriesStyle.RightAxis?

    init(_ result: NativePanelResult, series: [NativeSeries], configuration: NativePanelConfiguration) {
        let left = series.filter { configuration.style(for: $0).rightAxis == nil }
        let right = series.filter { configuration.style(for: $0).rightAxis != nil }
        rightAxis = right.first.flatMap { configuration.style(for: $0).rightAxis }
        let binary = configuration.unit == "bool" ||
            (configuration.mapping(for: 0)?.text != nil && configuration.mapping(for: 1)?.text != nil &&
             (configuration.minimum ?? 0) == 0 && (configuration.maximum ?? 1) == 1 &&
             left.allSatisfy { $0.samples.allSatisfy { $0.value == nil || $0.value == 0 || $0.value == 1 } })
        primary = binary ? 0...1 :
            result.valueDomain(minimum: configuration.minimum, maximum: configuration.maximum,
                               softMinimum: configuration.axisSoftMin, softMaximum: configuration.seriesStyle.softMax,
                               selecting: left)
        secondary = right.isEmpty ? nil :
            result.valueDomain(minimum: configuration.minimum, maximum: configuration.maximum, selecting: right)
    }
}
