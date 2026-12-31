import Foundation

@main
struct TableTests {
    static func main() throws {
        let panel = fixture()
        expect(NativeTable.configuration(panel)?.kind == "table", "instant table is eligible")
        let data = frame([
            ("Time", "time", [.integer(100_000), .integer(100_000), .integer(100_000), .integer(100_000)]),
            ("severity", "string", [.string("warning"), .string("critical"), .string("critical"), .null]),
            ("subject", "string", [.string("Service"), .string("Storage"), .string("Network"), .string("Unlabeled")]),
            ("Value", "number", [.integer(2), .integer(0), .null, .integer(3)]),
        ])
        let table = try decode(panel, frames: [data])
        expect(table.columns.map(\.title) == ["Subject", "Severity", "Count"], "hide, order and rename from one organize transform")
        expect(table.columns[1].width == 82, "width override matches renamed field")
        expect(table.rows.map(\.id) == [1, 2, 0, 3], "saved sort is stable with missing values last")
        expect(table.rows[0].cells[1].text == "Critical" && table.rows[0].cells[1].color == "red", "string value mapping and colored text")
        expect(table.rows[0].cells[2].text == "0", "measured zero")
        expect(table.rows[1].cells[2].text == "No fresh data", "null value has its own display")
        expect(table.rows[3].cells[1].text == "No fresh data", "null label remains missing")
        expect(table.showsHeader, "header is displayed")

        let empty = try decode(panel, frames: [])
        expect(empty.rows.isEmpty && empty.missing == "No fresh data", "empty query")
        let emptyFrame = try decode(panel, frames: [frame([("Time", "time", []), ("Value", "number", [])])])
        expect(emptyFrame.rows.isEmpty, "empty tabular frame")

        var plain = panel.document
        plain.removeValue(forKey: "transformations")
        plain["options"] = .object(["showHeader": .bool(false)])
        plain.removeValue(forKey: "fieldConfig")
        let plainTable = try decode(Panel(document: plain), frames: [data])
        expect(!plainTable.showsHeader && plainTable.columns.first?.title == "Time", "simple table preserves schema and header setting")

        var durations = panel.document
        durations["fieldConfig"] = .object([
            "overrides": .array([
                override("Count", .array([property("unit", .string("dtdurations"))]))
            ])
        ])
        let timed = try decode(
            Panel(document: durations),
            frames: [
                frame([
                    ("subject", "string", [.string("A")]), ("severity", "string", [.string("warning")]),
                    ("Value", "number", [.integer(3661)]),
                ])
            ])
        expect(timed.rows.first?.cells.last?.text == "1h 1m 1s", "duration unit uses seconds")

        let critical = labeledFrame(subject: "Storage", severity: "critical", value: .integer(0))
        let warning = labeledFrame(subject: "Network", severity: "warning", value: .null)
        let normalized = try decode(panel, frames: [warning, critical])
        expect(normalized.columns.map(\.title) == ["Subject", "Severity", "Count"], "labels become organized columns")
        expect(normalized.rows.map(\.id) == [1, 0], "saved sort applies after normalization")
        expect(normalized.rows[0].cells.map(\.text) == ["Storage", "Critical", "0"], "format and preserve measured zero")
        expect(normalized.rows[1].cells[2].text == "No fresh data", "null remains missing")
        let only = try decode(panel, frames: [critical])
        expect(only.rows.count == 1, "single labeled frame becomes one row")

        reject("duplicate label set") { try decode(panel, frames: [critical, critical]) }
        reject("mixed timestamps") {
            try decode(panel, frames: [critical, labeledFrame(subject: "Network", severity: "warning", time: 100_001)])
        }
        let sparse = try decode(panel, frames: [critical, labeledFrame(subject: "Network")])
        expect(sparse.rows[1].cells[1].text == "No fresh data", "an absent label becomes a missing cell")
        let withEmptyLabel = try decode(panel, frames: [
            labeledFrame(subject: "Network"), labeledFrame(subject: "Network", severity: ""),
        ])
        expect(withEmptyLabel.rows.map(\.id) == [1, 0], "an empty label and an absent label identify different rows")
        let fromMetric = try decode(panel, frames: [
            labeledFrame(subject: "Network", severity: "warning", metric: "fixture_metric"),
        ])
        expect(fromMetric.columns.map(\.title) == ["Subject", "Severity", "Count", "__name__"], "retain the metric label and normalize its number to Value")
        expect(fromMetric.rows.first?.cells.last?.text == "fixture_metric", "metric label remains available to organize")
        reject("non-vector metadata") {
            try decode(panel, frames: [labeledFrame(subject: "Network", severity: "warning", meta: [
                "custom": .object(["resultType": .string("matrix")])
            ])])
        }
        reject("label conflicts with a value field") {
            try decode(panel, frames: [labeledFrame(subject: "Network", labelName: "Value")])
        }
        reject("metadata warnings") {
            try decode(panel, frames: [labeledFrame(subject: "Network", severity: "warning", meta: [
                "notices": .array([.object(["severity": .string("warning")])])
            ])])
        }
        reject("unknown metadata") {
            try decode(panel, frames: [labeledFrame(subject: "Network", severity: "warning", meta: ["custom": .object([:])])])
        }
        reject("normalization cardinality cap") { try decode(panel, frames: Array(repeating: critical, count: 241)) }

        reject("query status failure") { try decode(panel, frames: [], status: 422) }
        reject("multi-frame tables require Grafana") { try decode(panel, frames: [data, data]) }
        reject("missing sort field") {
            try decode(panel, frames: [frame([("subject", "string", [.string("A")])])])
        }
        reject("malformed length") {
            try decode(panel, frames: [frame([("subject", "string", [.string("A")]), ("severity", "string", [])])])
        }
        reject("malformed cell") {
            try decode(panel, frames: [frame([("severity", "string", [.integer(1)])])])
        }
        reject("ambiguous renamed columns") {
            try decode(
                panel, frames: [frame([("severity", "string", [.string("warning")]), ("Severity", "string", [.string("warning")])])])
        }
        reject("cardinality cap") {
            try decode(panel, frames: [frame([("severity", "string", Array(repeating: .string("warning"), count: 241))])])
        }

        var unsupported = panel.document
        unsupported["transformations"] = .array([.object(["id": .string("labelsToFields"), "options": .object([:])])])
        expect(NativeTable.configuration(Panel(document: unsupported)) == nil, "unconfigured pivot is unsupported")
        unsupported = panel.document
        unsupported["targets"] = .array([.object(["refId": .string("A"), "instant": .bool(false), "format": .string("table")])])
        expect(NativeTable.configuration(Panel(document: unsupported)) == nil, "range table is unsupported")
        var filterable = panel.document
        filterable["fieldConfig"] = .object(["defaults": .object(["custom": .object(["filterable": .bool(true)])])])
        let filtered = try decode(Panel(document: filterable), frames: [data])
        expect(filtered.columns.allSatisfy(\.filterable), "filterable columns expose menu options")
        expect(filtered.matching(["severity": "critical"]).map(\.id) == [1, 2], "filters preserve the saved order")
        expect(filtered.matching(["severity": "critical", "subject": "Storage"]).map(\.id) == [1], "filters combine")
        expect(table.matching(["severity": "critical"]).count == 4, "disabled filters have no effect")
        filterable["fieldConfig"] = .object(["defaults": .object(["custom": .object(["filterable": .string("yes")])])])
        expect(NativeTable.configuration(Panel(document: filterable)) == nil, "filterable must be boolean")
        var captured = panel.document
        var target = captured["targets"]!.array![0].object!
        target["expr"] = .string(#"label_replace(test_metric, "target", "$1.0", "source", "(.+)")"#)
        captured["targets"] = .array([.object(target)])
        expect(NativePanelConfiguration.supported(Panel(document: captured)) != nil, "literal capture suffix in table expression")
        target["expr"] = .string(#"label_replace(test_metric, "target", "$1.$host", "source", "(.+)")"#)
        captured["targets"] = .array([.object(target)])
        expect(NativePanelConfiguration.supported(Panel(document: captured)) == nil, "unresolved template in table expression")
        try pivotTests()
        print("Native table tests passed")
    }

    private static func pivotTests() throws {
        var document = fixture().document
        document["targets"] = .array([.object([
            "refId": .string("A"), "expr": .string("fixture_metric"),
            "instant": .bool(true), "format": .string("time_series"), "interval": .string("30s"),
        ])])
        document["fieldConfig"] = .object([
            "defaults": .object([
                "unit": .string("short"), "noValue": .string("Missing"),
                "color": .object(["mode": .string("palette-classic")]),
            ]),
            "overrides": .array([
                override("Signal", .array([property("unit", .string("dBm")), property("decimals", .integer(0))])),
            ]),
        ])
        document["options"] = .object(["sortBy": .array([.object(["displayName": .string("State")])])])
        document["transformations"] = .array([
            .object([
                "id": .string("labelsToFields"),
                "options": .object(["mode": .string("columns"), "valueLabel": .string("severity")]),
            ]),
            .object([
                "id": .string("organize"), "options": .object([
                    "excludeByName": .object(["Time": .bool(true)]),
                    "indexByName": .object(["subject": .integer(0), "State": .integer(1), "Signal": .integer(2)]),
                    "renameByName": .object(["subject": .string("Node")]),
                ]),
            ]),
        ])
        let panel = Panel(document: document)
        let first = labeledFrame(subject: "one", severity: "State", value: .integer(1))
        let second = labeledFrame(subject: "two", severity: "State", value: .integer(0))
        let signal = labeledFrame(subject: "one", severity: "Signal", value: .integer(-71))
        let table = try decode(panel, frames: [first, second, signal])
        expect(table.columns.map(\.title) == ["Node", "State", "Signal"], "organize follows the pivot")
        expect(table.rows[0].cells.map(\.text) == ["two", "0", "Missing"], "missing readings remain absent after sort")
        expect(table.rows[1].cells.map(\.text) == ["one", "1", "-71 dBm"], "pivot preserves per-column units")
        reject("duplicate reading") { try decode(panel, frames: [first, first]) }
        reject("inconsistent timestamp") {
            try decode(panel, frames: [first, labeledFrame(subject: "one", severity: "Signal", time: 99_000)])
        }
        reject("missing pivot label") { try decode(panel, frames: [first, labeledFrame(subject: "two")]) }
        reject("label collides with column name") {
            try decode(panel, frames: [first, labeledFrame(subject: "one", severity: "subject")])
        }
        reject("pivot data has no labels") { try decode(panel, frames: [frame([("State", "number", [.integer(1)])])]) }
    }

    private static func fixture() -> Panel {
        Panel(document: [
            "type": .string("table"),
            "datasource": .object(["type": .string("prometheus"), "uid": .string("fixture-source")]),
            "targets": .array([
                .object([
                    "refId": .string("A"), "expr": .string("test_metric"),
                    "instant": .bool(true), "range": .bool(false), "format": .string("table"),
                ])
            ]),
            "options": .object([
                "showHeader": .bool(true), "cellHeight": .string("sm"),
                "sortBy": .array([.object(["displayName": .string("Severity"), "desc": .bool(false)])]),
            ]),
            "fieldConfig": .object([
                "defaults": .object(["noValue": .string("No fresh data")]),
                "overrides": .array([
                    override("Severity", .array([property("custom.width", .integer(82))])),
                    override(
                        "Severity",
                        .array([
                            property("custom.cellOptions", .object(["type": .string("color-text")])),
                            property(
                                "mappings",
                                .array([
                                    .object([
                                        "type": .string("value"),
                                        "options": .object([
                                            "critical": .object(["text": .string("Critical"), "color": .string("red")]),
                                            "warning": .object(["text": .string("Warning"), "color": .string("orange")]),
                                        ]),
                                    ])
                                ])),
                        ])),
                ]),
            ]),
            "transformations": .array([
                .object([
                    "id": .string("organize"),
                    "options": .object([
                        "excludeByName": .object(["Time": .bool(true)]),
                        "indexByName": .object(["subject": .integer(0), "severity": .integer(1), "Value": .integer(2)]),
                        "renameByName": .object(["severity": .string("Severity"), "subject": .string("Subject"), "Value": .string("Count")]
                        ),
                    ]),
                ])
            ]),
        ])
    }

    private static func frame(_ fields: [(String, String, [JSONValue])]) -> JSONValue {
        .object([
            "schema": .object([
                "fields": .array(
                    fields.map {
                        .object(["name": .string($0.0), "type": .string($0.1)])
                    })
            ]),
            "data": .object(["values": .array(fields.map { .array($0.2) })]),
        ])
    }

    private static func labeledFrame(
        subject: String, severity: String? = nil, labelName: String = "subject",
        time: Int64 = 100_000, value: JSONValue = .integer(1), metric: String? = nil, meta: [String: JSONValue]? = nil
    ) -> JSONValue {
        var labels = [labelName: JSONValue.string(subject)]
        if let severity { labels["severity"] = .string(severity) }
        if let metric { labels["__name__"] = .string(metric) }
        return .object([
            "schema": .object([
                "refId": .string("A"),
                "meta": .object(meta ?? [
                    "type": .string("numeric-multi"), "typeVersion": .array([.integer(0), .integer(1)]),
                    "executedQueryString": .string("test_metric"),
                    "custom": .object(["resultType": .string("vector"), "calculatedMinStep": .integer(30_000)]),
                ]),
                "fields": .array([
                    .object([
                        "name": .string("Time"), "type": .string("time"),
                        "typeInfo": .object(["frame": .string("time.Time")]),
                        "config": .object(["interval": .integer(30_000)]),
                    ]),
                    .object([
                        "name": .string(metric ?? "Value"), "type": .string("number"), "labels": .object(labels),
                        "typeInfo": .object(["frame": .string("float64"), "nullable": .bool(true)]),
                        "config": .object(["displayNameFromDS": .string(subject)]),
                    ]),
                ]),
            ]),
            "data": .object(["values": .array([.array([.integer(time)]), .array([value])])]),
        ])
    }

    private static func override(_ name: String, _ properties: JSONValue) -> JSONValue {
        .object(["matcher": .object(["id": .string("byName"), "options": .string(name)]), "properties": properties])
    }

    private static func property(_ id: String, _ value: JSONValue) -> JSONValue {
        .object(["id": .string(id), "value": value])
    }

    private static func decode(_ panel: Panel, frames: [JSONValue], status: Int64 = 200) throws -> NativeTable {
        try NativeTable.decode(
            .object([
                "results": .object([
                    "A": .object([
                        "frames": .array(frames), "status": .integer(status),
                    ])
                ])
            ]), targets: panel.document["targets"]?.array?.compactMap(\.object) ?? [], panel: panel)
    }

    private static func expect(_ predicate: @autoclosure () -> Bool, _ subject: String) {
        guard predicate() else { fatalError("Failed: \(subject)") }
    }

    private static func reject(_ reason: String, operation: () throws -> NativeTable) {
        do {
            _ = try operation()
            fatalError("Expected failure: \(reason)")
        } catch is NativePanelError {
            return
        } catch {
            fatalError("Unexpected error for \(reason): \(error)")
        }
    }
}
