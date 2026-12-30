import Foundation

@main
struct TimelineTests {
    private static let from = Date(timeIntervalSince1970: 100)
    private static let to = Date(timeIntervalSince1970: 160)

    static func main() throws {
        let panel = fixture()
        expect(NativeTimeline.configuration(panel)?.kind == "state-timeline", "mapped range panel is eligible")
        let timeline = try decode(
            panel,
            frames: [
                frame(
                    name: "Primary", times: [90, 100, 110, 120, 140, 160],
                    values: [.integer(0), .integer(1), .integer(1), .null, .integer(0), .integer(1)]),
                frame(
                    name: "Backup", times: [100, 110, 120, 130, 140, 150],
                    values: [.integer(-1), .integer(-1), .integer(0), .integer(0), .integer(0), .null]),
            ])
        expect(timeline.lanes.map(\.name) == ["Primary", "Backup"], "multi-series order and legend templates")
        expect(
            timeline.pageCount == 2 && timeline.page(1).first?.name == "Backup" && timeline.page(2).isEmpty,
            "bounded pagination")
        expect(timeline.settings.orderedStates.map(\.text) == ["Down", "Up", "Stale"], "explicit mapping indexes")
        let primary = timeline.lanes[0]
        expect(primary.segments.count == 2, "runs merge without bridging null and omitted samples")
        expect(primary.segments[0].start == from && primary.segments[0].end == date(120), "run from first to next missing evaluation")
        expect(primary.segments[1].state.text == "Down" && primary.segments[1].state.color == "red", "measured zero")
        expect(primary.state(at: date(120), rangeEnd: to) == nil, "explicit null")
        expect(primary.state(at: date(150), rangeEnd: to) == nil, "omitted sample splits horizon")
        expect(primary.state(at: to, rangeEnd: to)?.text == "Up", "exact final evaluation is inspectable")
        expect(timeline.lanes[1].endState == nil, "missing final evaluation stays missing")

        let clipped = try decode(
            panel,
            frames: [
                frame(
                    name: "Target", times: [95, 105, 115], values: [.integer(1), .integer(0), .integer(0)],
                    step: nil, executedQuery: "Expr: test_metric\nStep: 10s")
            ])
        expect(clipped.lanes[0].segments[0].start == from, "aligned evaluation before range is clipped")
        expect(clipped.lanes[0].segments.last?.end == date(125), "sample expires after one evaluation step")
        expect(clipped.lanes[0].endState == nil, "last known value is never stretched across stale tail")

        var unmerged = panel.document
        unmerged["options"] = .object(["mergeValues": .bool(false)])
        let discrete = try decode(
            Panel(document: unmerged),
            frames: [
                frame(name: "Target", times: [100, 110], values: [.integer(1), .integer(1)])
            ])
        expect(discrete.lanes[0].segments.count == 2, "merge off preserves consecutive evaluations")

        let empty = try decode(panel, frames: [])
        expect(empty.lanes.isEmpty && empty.missingQueries == 1 && empty.settings.missing == "No fresh data", "no data is explicit")
        let emptyFrame: JSONValue = .object([
            "schema": .object(["refId": .string("A"), "fields": .array([])]),
            "data": .object(["values": .array([])]),
        ])
        let fieldless = try decode(panel, frames: [emptyFrame])
        expect(fieldless.lanes.isEmpty && fieldless.missingQueries == 1 && fieldless.settings.missing == "No fresh data",
               "a single fieldless frame has no synthetic state")
        let prometheusEmpty = try decode(panel, frames: [emptyPrometheusFrame(step: .integer(30_000))])
        expect(prometheusEmpty.lanes.isEmpty && prometheusEmpty.missingQueries == 1,
               "Prometheus step metadata can accompany an empty result")
        for step: JSONValue in [.integer(0), .integer(-1), .string("30000")] {
            rejects("invalid empty Prometheus step metadata") {
                try decode(panel, frames: [emptyPrometheusFrame(step: step)])
            }
        }
        rejects("two fieldless frames") { try decode(panel, frames: [emptyFrame, emptyFrame]) }
        rejects("fieldless frame mixed with a reading") {
            try decode(panel, frames: [emptyFrame, frame(name: "Target", times: [100], values: [.integer(1)])])
        }
        rejects("fieldless frame with unknown schema metadata") {
            try decode(panel, frames: [.object([
                "schema": .object(["fields": .array([]), "meta": .object(["unknown": .bool(true)])]),
                "data": .object(["values": .array([])]),
            ])])
        }
        rejects("fieldless frame carrying values") {
            try decode(panel, frames: [.object([
                "schema": .object(["fields": .array([])]),
                "data": .object(["values": .array([.array([.integer(0)])])]),
            ])])
        }
        let onlyNull = try decode(
            panel,
            frames: [
                frame(name: "Target", times: [100, 110], values: [.null, .null])
            ])
        expect(onlyNull.lanes[0].segments.isEmpty && onlyNull.lanes[0].endState == nil, "null-only lane")
        let multi = fixture(secondTarget: true)
        let partial = try decode(multi, frames: [frame(name: "Primary", times: [100], values: [.integer(1)])], secondary: [])
        expect(partial.lanes.count == 1 && partial.missingQueries == 1, "partial query coverage")

        let urlRename = rename(#"^https?://([^/]+)/.*$"#)
        var renamedDocument = panel.document
        renamedDocument["transformations"] = .array([urlRename])
        let renamedPanel = Panel(document: renamedDocument)
        expect(NativeTimeline.configuration(renamedPanel) != nil, "a supported rename is eligible")
        let renamed = try decode(renamedPanel, frames: [
            frame(name: "https://example.invalid/path", times: [100], values: [.integer(0)]),
            frame(name: "Backup", times: [100], values: [.integer(1)]),
        ])
        expect(renamed.lanes.map(\.name) == ["example.invalid", "Backup"], "only matching legend names change")
        expect(renamed.lanes[0].segments.first?.state.value == 0, "renaming preserves measured zero")
        rejects("rename collision") {
            try decode(renamedPanel, frames: [
                frame(name: "https://example.invalid/first", times: [100], values: [.integer(0)]),
                frame(name: "http://example.invalid/second", times: [100], values: [.integer(1)]),
            ])
        }
        let prefixRename = NativeRenameByRegex.parse(.array([rename("^sample_(.+)_count$")]))?.first
        let captured = try prefixRename?.apply(to: "sample_catalog_count")
        expect(captured == "catalog", "anchored capture preserves the text between literals")
        renamedDocument["transformations"] = .array([
            rename("^([^ ·]+) · .+$"), rename("^ *· +", replacement: ""),
        ])
        let shortened = try decode(Panel(document: renamedDocument), frames: [
            frame(name: "Probe · https://one.example", times: [100], values: [.integer(1)]),
            frame(name: " · https://two.example", times: [100], values: [.integer(1)]),
        ])
        expect(shortened.lanes.map(\.name) == ["Probe", "https://two.example"], "two ordered legend substitutions")
        for transforms: JSONValue in [
            .array([urlRename, urlRename]), .array([rename("(?i)^(.*)$")]), .array([rename("^(a+)+$")]),
            .array([rename("^sample_(.+)_count$", replacement: "$2")]), .object([:]),
        ] {
            renamedDocument["transformations"] = transforms
            expect(NativeTimeline.configuration(Panel(document: renamedDocument)) == nil, "unknown transform configurations fall back")
        }

        rejects("unmapped numeric state") {
            try decode(panel, frames: [frame(name: "Target", times: [100], values: [.integer(9)])])
        }
        rejects("ambiguous time step") {
            try decode(panel, frames: [frame(name: "Target", times: [100], values: [.integer(1)], step: nil)])
        }
        rejects("conflicting time step") {
            try decode(
                panel,
                frames: [
                    frame(
                        name: "Target", times: [100], values: [.integer(1)],
                        executedQuery: "Expr: test_metric\nStep: 30s")
                ])
        }
        rejects("off-grid timestamps") {
            try decode(panel, frames: [frame(name: "Target", times: [100, 106], values: [.integer(1), .integer(0)])])
        }
        rejects("duplicate lane names") {
            try decode(
                panel,
                frames: [
                    frame(name: "Same", times: [100], values: [.integer(1)], discriminator: "A"),
                    frame(name: "Same", times: [100], values: [.integer(0)], discriminator: "B"),
                ])
        }
        rejects("unsupported cardinality") {
            try decode(
                panel,
                frames: (0..<49).map {
                    frame(name: "Lane \($0)", times: [100], values: [.integer(1)])
                })
        }
        rejects("oversized frame") {
            try decode(
                panel,
                frames: [
                    frame(name: "Target", times: (0..<961).map { Int64($0 * 10) }, values: Array(repeating: .integer(1), count: 961))
                ])
        }
        rejects("malformed frame") {
            try decode(panel, frames: [frame(name: "Target", times: [100, 110], values: [.integer(1)])])
        }
        rejects("query status failure") {
            try decode(panel, frames: [], status: 500)
        }
        rejects("incomplete response") {
            try decode(multi, frames: [])
        }

        for options: [String: JSONValue] in [
            ["perPage": .integer(999)],
            ["legend": .object(["placement": .string("right")])],
            ["tooltip": .object(["mode": .string("all")])],
        ] {
            var unsupported = panel.document
            unsupported["options"] = .object(options)
            expect(NativeTimeline.configuration(Panel(document: unsupported)) == nil, "unsupported display options")
        }
        var unsupported = panel.document
        unsupported["transformations"] = .array([.object(["id": .string("renameByRegex")])])
        expect(NativeTimeline.configuration(Panel(document: unsupported)) == nil, "transforms stay in Grafana")
        var defaults = panel.fieldDefaults
        defaults["custom"] = .object(["spanNulls": .bool(true)])
        unsupported = panel.document
        unsupported["fieldConfig"] = .object(["defaults": .object(defaults)])
        expect(NativeTimeline.configuration(Panel(document: unsupported)) == nil, "connected gaps stay in Grafana")
        var instant = panel.document
        var instantTarget: [String: JSONValue] = [
            "refId": .string("A"), "expr": .string("test_metric"), "instant": .bool(true),
            "legendFormat": .string("{{state_name}}"),
        ]
        instant["targets"] = .array([.object(instantTarget)])
        let snapshot = try decode(Panel(document: instant), frames: [
            frame(name: "Port", times: [160], values: [.integer(0)], step: nil),
        ])
        expect(snapshot.settings.instant && snapshot.lanes[0].segments.isEmpty, "instant queries never imply history")
        expect(snapshot.lanes[0].endState?.text == "Down", "an instant zero is mapped")
        var unresolved = panel.document
        var unresolvedDefaults = panel.fieldDefaults
        unresolvedDefaults["unit"] = .string("$unit")
        unresolved["fieldConfig"] = .object(["defaults": .object(unresolvedDefaults)])
        expect(NativePanelConfiguration.supported(Panel(document: unresolved)) == nil, "unresolved field defaults still fall back")
        rejects("stale instant reading") {
            try decode(Panel(document: instant), frames: [frame(name: "Port", times: [120], values: [.integer(1)])])
        }
        rejects("instant query with multiple samples") {
            try decode(Panel(document: instant), frames: [frame(name: "Port", times: [150, 160], values: [.integer(1), .integer(0)])])
        }
        instantTarget["range"] = .bool(true)
        instant["targets"] = .array([.object(instantTarget)])
        expect(NativeTimeline.configuration(Panel(document: instant)) == nil, "mixed range and instant modes stay in Grafana")

        func rule(_ matcher: String, _ pattern: String, _ id: String, _ value: JSONValue) -> JSONValue {
            .object([
                "matcher": .object(["id": .string(matcher), "options": .string(pattern)]),
                "properties": .array([.object(["id": .string(id), "value": value])]),
            ])
        }
        func withLink(_ url: String) -> Panel {
            var linked = panel.document
            linked["fieldConfig"] = .object([
                "defaults": .object(panel.fieldDefaults),
                "overrides": .array([rule("byName", "Port", "links", .array([
                    .object(["title": .string("Details"), "url": .string(url)]),
                ]))]),
            ])
            return Panel(document: linked)
        }
        let linked = try decode(withLink("/d/test?from=${__from}&to=${__to}"), frames: [
            frame(name: "Port", times: [100], values: [.integer(1)]),
            frame(name: "Another", times: [100], values: [.integer(0)]),
        ])
        expect(linked.lanes[0].links.first?.url.absoluteString == "https://monitor.example/d/test?from=100000&to=160000",
            "link is bound to the query window")
        expect(linked.lanes[1].links.isEmpty, "links match exact lane name only")
        expect(NativeTimeline.configuration(withLink("https://external.example/")) == nil, "external lane links are rejected")
        var contextual = panel.document
        contextual["options"] = .object(["legend": .object(["showLegend": .bool(false)])])
        func statusRule(_ prefix: String, text: String, color: String) -> JSONValue {
            rule("byRegexp", "/^\(prefix) · /", "mappings", .array([
                .object(["type": .string("value"), "options": .object(["1": mapping(text, color, index: 0)])]),
            ]))
        }
        contextual["fieldConfig"] = .object(["overrides": .array([
            statusRule("early", text: "Early", color: "blue"),
            statusRule("late", text: "Late", color: "orange"),
        ])])
        let alerts = try decode(Panel(document: contextual), frames: [
            frame(name: "early · alert", times: [160], values: [.integer(1)]),
            frame(name: "late · alert", times: [160], values: [.integer(1)]),
        ])
        expect(alerts.lanes.map { $0.endState?.text } == ["Early", "Late"], "prefix-specific states are independent")
        contextual["options"] = .object([
            "legend": .object(["showLegend": .bool(false)]), "perPage": .integer(4),
        ])
        let sparse = (0..<195).map { index in
            frame(name: "early · alert", times: [100, 120], values: [.integer(1), .integer(1)], discriminator: "site-\(index)")
        }
        let history = try decode(Panel(document: contextual), frames: sparse)
        expect(history.lanes.count == 195 && history.pageCount == 49 && history.page(48).count == 3,
            "a sparse alert history keeps all pages")
        expect(history.lanes[0].name == "early · alert · extra=site-0" && history.lanes[194].name.hasSuffix("extra=site-194"),
            "repeated legends include only distinguishing labels")
        expect(history.lanes[0].segments.count == 2 && history.lanes[0].segments[0].state.text == "Early",
            "distinct alerts retain the correct mapping and gaps")
        rejects("paged alert lane limit") {
            try decode(Panel(document: contextual), frames: Array(repeating: sparse[0], count: 513))
        }
        let times = (0..<960).map { Int64($0 * 10) }
        let dense = (0..<91).map { index in
            frame(name: "late · alert", times: times, values: Array(repeating: .integer(1), count: times.count),
                discriminator: "site-\(index)")
        }
        let atLimit = try decode(Panel(document: contextual), frames: Array(dense.prefix(90)))
        expect(atLimit.lanes.count == 90, "86,400 alert samples fit the bounded history")
        rejects("paged alert sample limit") {
            try decode(Panel(document: contextual), frames: dense)
        }
        rejects("prefix mapping must not match mid-string") {
            try decode(Panel(document: contextual), frames: [frame(name: "xearly · alert", times: [160], values: [.integer(1)])])
        }
        contextual["fieldConfig"] = .object(["overrides": .array([statusRule(".*", text: "Any", color: "red")])])
        expect(NativeTimeline.configuration(Panel(document: contextual)) == nil, "arbitrary override regex is rejected")
        print("Native timeline tests passed")
    }

    private static func fixture(secondTarget: Bool = false) -> Panel {
        var targets: [JSONValue] = [
            .object([
                "refId": .string("A"), "expr": .string("test_metric"), "legendFormat": .string("{{state_name}}"),
                "range": .bool(true), "instant": .bool(false), "format": .string("time_series"),
            ])
        ]
        if secondTarget {
            targets.append(.object(["refId": .string("B"), "expr": .string("second_metric"), "legendFormat": .string("Secondary")]))
        }
        return Panel(document: [
            "type": .string("state-timeline"), "targets": .array(targets),
            "datasource": .object(["type": .string("prometheus"), "uid": .string("fixture-source")]),
            "options": .object(["mergeValues": .bool(true), "perPage": .integer(1)]),
            "fieldConfig": .object([
                "defaults": .object([
                    "noValue": .string("No fresh data"),
                    "mappings": .array([
                        .object([
                            "type": .string("value"),
                            "options": .object([
                                "0": mapping("Down", "red", index: 0),
                                "1": mapping("Up", "green", index: 1),
                                "-1": mapping("Stale", "#aa6600", index: 2),
                            ]),
                        ])
                    ]),
                ]), "overrides": .array([]),
            ]),
        ])
    }

    private static func mapping(_ text: String, _ color: String, index: Int64) -> JSONValue {
        .object(["text": .string(text), "color": .string(color), "index": .integer(index)])
    }

    private static func rename(_ regex: String, replacement: String = "$1") -> JSONValue {
        .object([
            "id": .string("renameByRegex"),
            "options": .object(["regex": .string(regex), "renamePattern": .string(replacement)]),
        ])
    }

    private static func emptyPrometheusFrame(step: JSONValue) -> JSONValue {
        .object([
            "schema": .object([
                "refId": .string("A"), "fields": .array([]),
                "meta": .object([
                    "typeVersion": .array([.integer(0), .integer(0)]),
                    "executedQueryString": .string("Expr: test_metric\nStep: 30s"),
                    "custom": .object(["calculatedMinStep": step]),
                ]),
            ]),
            "data": .object(["values": .array([])]),
        ])
    }

    private static func frame(
        name: String, times: [Int64], values: [JSONValue], step: Int64? = 10_000,
        executedQuery: String? = nil, discriminator: String = ""
    ) -> JSONValue {
        var time: [String: JSONValue] = ["name": .string("Time"), "type": .string("time")]
        if let step { time["config"] = .object(["interval": .integer(step)]) }
        var schema: [String: JSONValue] = [
            "fields": .array([
                .object(time),
                .object([
                    "name": .string("Value"), "type": .string("number"),
                    "labels": .object(["state_name": .string(name), "extra": .string(discriminator)]),
                ]),
            ])
        ]
        if let executedQuery { schema["meta"] = .object(["executedQueryString": .string(executedQuery)]) }
        return .object([
            "schema": .object(schema),
            "data": .object([
                "values": .array([.array(times.map { .integer($0 * 1000) }), .array(values)])
            ]),
        ])
    }

    private static func decode(
        _ panel: Panel, frames: [JSONValue], secondary: [JSONValue]? = nil,
        status: Int64 = 200
    ) throws -> NativeTimeline {
        var results: [String: JSONValue] = ["A": .object(["frames": .array(frames), "status": .integer(status)])]
        if let secondary { results["B"] = .object(["frames": .array(secondary)]) }
        return try NativeTimeline.decode(
            .object(["results": .object(results)]),
            targets: panel.document["targets"]?.array?.compactMap(\.object) ?? [],
            panel: panel, from: from, to: to, origin: URL(string: "https://monitor.example"))
    }

    private static func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    private static func expect(_ predicate: @autoclosure () -> Bool, _ subject: String) {
        guard predicate() else { fatalError("Failed: \(subject)") }
    }

    private static func rejects(_ subject: String, _ operation: () throws -> NativeTimeline) {
        do {
            _ = try operation()
            fatalError("Expected failure: \(subject)")
        } catch is NativePanelError {
            return
        } catch {
            fatalError("Unexpected error for \(subject): \(error)")
        }
    }
}
