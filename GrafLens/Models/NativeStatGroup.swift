import Foundation

/// A query can return one instant value for each distinct set of labels.
/// Preserve that order and the full set of labels, including on narrow screens.
enum NativeStatGroup {
    case fixed([NativeStatField])
    case vector

    static func isVector(_ panel: Panel) -> Bool {
        guard panel.type == "stat", panel.options["graphMode"] == .string("none"),
              ["auto", "value_and_name"].contains(panel.options["textMode"]?.string ?? "auto"),
              let targets = panel.document["targets"]?.array else { return false }
        return targets.contains { $0["legendFormat"]?.string?.contains("{{") == true }
            && targets.allSatisfy { $0["instant"] == .bool(true) && $0["range"]?.bool != true }
    }

    static func supports(_ panel: Panel) -> Bool {
        guard let targets = panel.document["targets"]?.array, (1...8).contains(targets.count),
              Set(panel.fieldDefaults.keys).isSubset(of: ["unit", "noValue", "color", "decimals", "thresholds",
                                                          "mappings", "min", "max"]),
              Set(panel.options.keys).isSubset(of: ["reduceOptions", "graphMode", "orientation", "textMode",
                                                    "wideLayout", "colorMode", "justifyMode", "text"]),
              let reduction = panel.options["reduceOptions"]?.object,
              Set(reduction.keys).isSubset(of: ["calcs", "fields", "values"]),
              reduction["fields"] == nil || reduction["fields"] == .string(""),
              reduction["values"] == nil || reduction["values"] == .bool(false),
              reduction["calcs"] == .array([.string("last")]) ||
                reduction["calcs"] == .array([.string("lastNotNull")]) else { return false }
        var refs = Set<String>()
        for target in targets {
            let source = target["datasource"] ?? panel.document["datasource"]
            guard source?["type"] == .string("prometheus"), source?["uid"]?.string?.isEmpty == false,
                  let ref = target["refId"]?.string, !ref.isEmpty, refs.insert(ref).inserted,
                  let legend = target["legendFormat"]?.string, !legend.isEmpty, legend != "__auto",
                  (try? NativeFrameDecoder.legendName(legend, labels: [:], fallback: ref)) != nil,
                  target["expr"]?.string?.isEmpty == false, target["hide"]?.bool != true,
                  target["range"] == nil || target["range"] == .bool(false),
                  target["format"] == nil || target["format"] == .string("time_series"),
                  target["exemplar"]?.bool != true else { return false }
        }
        return true
    }

    func decode(_ response: JSONValue, targets: [[String: JSONValue]],
                configuration: NativePanelConfiguration) throws -> [NativeStatReading] {
        if case .fixed(let fields) = self {
            return try NativeFrameDecoder.multiStats(response, fields: fields)
        }
        guard let results = response["results"]?.object,
              Set(results.keys) == Set(targets.compactMap { $0["refId"]?.string }) else {
            throw NativePanelError.invalidFrames
        }
        let raw = try NativeFrameDecoder.decode(response, targets: targets, limit: 128)
        let lines = try configuration.applyingSeriesOverrides(to: raw)
        let groups = Dictionary(grouping: lines, by: \.refID)
        var readings: [NativeStatReading] = []
        var names = Set<String>()
        for target in targets {
            guard let ref = target["refId"]?.string, let legend = target["legendFormat"]?.string else {
                throw NativePanelError.invalidFrames
            }
            guard let group = groups[ref] else {
                // A filtered-out query alongside other targets is still visibly missing.
                if targets.count > 1 {
                    // A null mapping such as "OK" describes a null sample, not an absent series.
                    guard configuration.mapping(for: nil) == nil else { throw NativePanelError.unsupported }
                    let name = legend.contains("{{") ? "Query \(ref)" : legend
                    guard names.insert(name).inserted else { throw NativePanelError.unsupported }
                    readings.append(NativeStatReading(id: ref, label: name, unit: configuration.unit,
                        value: nil, noValue: configuration.valueText(nil)))
                }
                continue
            }
            for line in group {
                guard line.samples.count == 1, !line.name.isEmpty, names.insert(line.name).inserted else {
                    throw NativePanelError.unsupported
                }
                let value = line.samples.first?.value
                let rule = configuration.seriesOverride(for: line)
                readings.append(NativeStatReading(id: line.id, label: line.name, unit: configuration.unit,
                    value: value, noValue: configuration.valueText(nil),
                    decimals: rule?.style.decimals ?? configuration.decimals,
                    mappedText: configuration.mapping(for: value)?.text, fixedColor: rule?.color))
            }
        }
        return readings
    }
}
