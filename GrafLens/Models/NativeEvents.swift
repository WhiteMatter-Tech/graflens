import Foundation

/// A log range or the current snapshot of one string column in a Live measurement.
struct NativeEvents {
    struct Entry: Identifiable {
        let id: Int
        let date: Date?
        let message: String
        var labels: [String: String] = [:]
    }
    let entries: [Entry]
    let missing: String
    let isSnapshot: Bool

    enum Source {
        case logs(ref: String, limit: Int)
        case measurement(channel: String, field: String, limit: Int)

        var configuration: NativePanelConfiguration {
            let kind: String
            switch self {
            case .logs: kind = "logs"
            case .measurement: kind = "table"
            }
            return NativePanelConfiguration(kind: kind, unit: "none", decimals: nil, minimum: nil,
                maximum: nil, reducer: "last", fixedColor: nil, thresholds: [])
        }

        init?(_ panel: Panel) {
            let doc = panel.document
            guard panel.type == "logs" || panel.type == "table",
                  !JSONValue.object(doc.filter { $0.key != "links" }).containsVariable,
                  ["repeat","timeShift","timeFrom"].allSatisfy({ doc[$0] == nil || doc[$0] == .string("") }),
                  doc["fieldConfig"]?["overrides"] == nil || doc["fieldConfig"]?["overrides"] == .array([]),
                  Set(panel.fieldDefaults.keys).isSubset(of: ["noValue", "color", "unit"]),
                  panel.fieldDefaults["unit"] == nil || panel.fieldDefaults["unit"] == .string("short"),
                  panel.fieldDefaults["color"] == nil || panel.fieldDefaults["color"] == .object(["mode": .string("palette-classic")]),
                  panel.fieldDefaults["noValue"] == nil || panel.fieldDefaults["noValue"]?.string != nil,
                  let queries = doc["targets"]?.array, queries.count == 1, let query = queries.first?.object,
                  query["hide"] == nil || query["hide"] == .bool(false),
                  let ref = query["refId"]?.string, !ref.isEmpty,
                  let source = query["datasource"] ?? doc["datasource"], let uid = source["uid"]?.string, !uid.isEmpty
            else { return nil }
            let options = panel.options
            if panel.type == "logs" {
                guard source["type"] == .string("loki"), query["queryType"] == .string("range"),
                      Set(query.keys).isSubset(of: ["datasource", "refId", "expr", "queryType", "maxLines", "direction", "hide"]),
                      query["direction"] == .string("backward"), query["expr"]?.string?.isEmpty == false,
                      let limit = query["maxLines"]?.int, (1...5000).contains(limit),
                      doc["transformations"] == nil || doc["transformations"] == .array([]),
                      options["sortOrder"] == .string("Descending"), options["showTime"] == .bool(true),
                      options["showLabels"] == .bool(false), options["dedupStrategy"] == .string("none"),
                      options["wrapLogMessage"] == .bool(true), options["enableLogDetails"] == .bool(true),
                      Set(options.keys).isSubset(of: ["sortOrder","showTime","showLabels","dedupStrategy","wrapLogMessage","enableLogDetails"])
                else { return nil }
                self = .logs(ref: ref, limit: limit)
            } else {
                guard source["type"] == .string("datasource"), uid == "grafana",
                      Set(query.keys).isSubset(of: ["datasource", "refId", "queryType", "buffer", "channel", "hide"]),
                      query["queryType"] == .string("measurements"),
                      let channel = query["channel"]?.string, channel.utf8.count <= 150,
                      channel.range(of: #"^stream/[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil,
                      let limit = query["buffer"]?.int, (1...5000).contains(limit),
                      options == ["showHeader": .bool(false)],
                      let transforms = doc["transformations"]?.array, transforms.count == 1,
                      let field = transforms.first?["options"]?["include"]?["names"]?.array?.first?.string, !field.isEmpty,
                      transforms[0] == .object(["id": .string("filterFieldsByName"),
                        "options": .object(["include": .object(["names": .array([.string(field)])])])])
                else { return nil }
                self = .measurement(channel: channel, field: field, limit: limit)
            }
        }
    }

    static func logs(_ response: JSONValue, ref: String, limit: Int, missing: String) throws -> Self {
        guard let results = response["results"]?.object, results.count == 1, let result = results[ref],
              result["error"] == nil, result["status"] == nil || result["status"]?.int == 200,
              let frames = result["frames"]?.array else { throw NativePanelError.invalidFrames }
        var entries: [Entry] = []
        for frame in frames {
            guard let fields = frame["schema"]?["fields"]?.array, let values = frame["data"]?["values"]?.array,
                  fields.count == values.count else { throw NativePanelError.invalidFrames }
            func column(_ name: String, _ type: String) throws -> [JSONValue] {
                let indices = fields.indices.filter { fields[$0]["name"]?.string == name }
                guard indices.count == 1, let i = indices.first, fields[i]["type"]?.string == type,
                      let column = values[i].array else { throw NativePanelError.invalidFrames }
                return column
            }
            let times = try column("Time", "time")
            let lines = try column("Line", "string")
            let labels = try column("labels", "other")
            guard times.count == lines.count, labels.count == lines.count, entries.count + lines.count <= limit
            else { throw NativePanelError.invalidFrames }
            for i in lines.indices {
                guard let ms = times[i].double, abs(ms) < 8.64e15, let line = lines[i].string,
                      let fields = labels[i].object, fields.values.allSatisfy({ $0.string != nil })
                else { throw NativePanelError.invalidFrames }
                entries.append(Entry(id: entries.count, date: Date(timeIntervalSince1970: ms / 1000),
                    message: line, labels: fields.compactMapValues(\.string)))
            }
        }
        // Keep server order for events sharing a millisecond. Never deduplicate identical lines.
        entries.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        return Self(entries: entries, missing: missing, isSnapshot: false)
    }

    static func measurement(_ frame: JSONValue, field: String, limit: Int, missing: String) throws -> Self {
        guard let fields = frame["schema"]?["fields"]?.array, let columns = frame["data"]?["values"]?.array,
              fields.count == columns.count else { throw NativePanelError.invalidFrames }
        let matches = fields.indices.filter { fields[$0]["name"]?.string == field }
        guard matches.count == 1, let index = matches.first, fields[index]["type"] == .string("string"),
              let values = columns[index].array, values.count <= limit else { throw NativePanelError.invalidFrames }
        let entries = try values.enumerated().map { index, value in
            guard value == .null || value.string != nil else { throw NativePanelError.invalidFrames }
            let message = value.string ?? ""
            return Entry(id: index, date: nil, message: message.isEmpty ? missing : message)
        }
        return Self(entries: entries, missing: missing, isSnapshot: true)
    }
}

#if os(iOS)
import SwiftUI

struct NativeEventsView: View {
    let events: NativeEvents
    let expanded: Bool
    let loadedAt: Date
    @State private var page = 0

    var body: some View {
        let count = events.entries.count
        let start = expanded ? min(page, max(0, count - 1) / 20) * 20 : 0
        VStack(alignment: .leading, spacing: 10) {
            if events.isSnapshot {
                Label("Snapshot at \(loadedAt.formatted(date: .omitted, time: .standard)) · Refresh to update",
                      systemImage: "clock").font(.caption).foregroundStyle(.secondary)
            }
            if count == 0 { Text(events.missing).foregroundStyle(.secondary) }
            ForEach(events.entries.dropFirst(start).prefix(expanded ? 20 : 3)) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    if let date = entry.date {
                        Text(date, format: .dateTime.month().day().hour().minute().second())
                            .foregroundStyle(.secondary).font(.caption.monospacedDigit())
                    }
                    Text(verbatim: entry.message).font(.footnote.monospaced())
                        .lineLimit(expanded ? nil : 3).textSelection(.enabled)
                    if expanded && !entry.labels.isEmpty {
                        DisclosureGroup("Log details") {
                            ForEach(entry.labels.keys.sorted(), id: \.self) { name in
                                LabeledContent(name, value: entry.labels[name] ?? "").font(.caption)
                            }
                        }
                    }
                }
                Divider()
            }
            if expanded && count > 20 {
                HStack {
                    Button("Previous") { page = start / 20 - 1 }.disabled(start == 0)
                    Spacer()
                    Text("\(start + 1)–\(min(start + 20, count)) of \(count)").font(.caption)
                    Spacer()
                    Button("Next") { page = start / 20 + 1 }.disabled(start + 20 >= count)
                }
            } else if !expanded && count > 3 {
                Text("Showing 3 of \(count)").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
