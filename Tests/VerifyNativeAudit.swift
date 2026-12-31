// Run with swift Tests/VerifyNativeAudit.swift INVENTORY.json REPORT_DIRECTORY [--automatic]
// Use a fresh directory per build, with one <dashboard UID>.json per row check.
import Foundation

private struct Inventory: Decodable {
    let uid: String
    let revision: Int
    let ids: [Int]
}

private struct Report: Decodable {
    let revision: Int
    let done: Bool
    let nativeOnly: Bool
    let total: Int
    let panels: [Int: String]
    let webViewCreations: Int
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(EXIT_FAILURE)
}

private func read<T: Decodable>(_ type: T.Type, at file: URL) -> T {
    do { return try JSONDecoder().decode(type, from: Data(contentsOf: file)) }
    catch { fail("Missing or invalid \(file.lastPathComponent)") }
}

private func verify() {
    let options = Array(CommandLine.arguments.dropFirst(3))
    guard CommandLine.arguments.count >= 3, options.isEmpty || options == ["--automatic"] else {
        fail("Supply an inventory JSON file, a report directory and optionally --automatic.")
    }
    let inventory = read([Inventory].self, at: URL(fileURLWithPath: CommandLine.arguments[1]))
    let directory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    guard !inventory.isEmpty, Set(inventory.map(\.uid)).count == inventory.count else {
        fail("The inventory is empty or contains duplicate dashboards.")
    }
    var checked = 0
    for dashboard in inventory {
        let uid = dashboard.uid
        guard uid.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil,
              !dashboard.ids.isEmpty, Set(dashboard.ids).count == dashboard.ids.count else {
            fail("Invalid UID, empty dashboard or duplicate panel IDs in inventory.")
        }
        let report = read(Report.self, at: directory.appendingPathComponent(uid + ".json"))
        guard report.done, report.revision == dashboard.revision, report.total == dashboard.ids.count,
              Set(report.panels.keys) == Set(dashboard.ids) else {
            fail("\(uid) has a different revision or an incomplete set of panels.")
        }
        guard report.nativeOnly == options.isEmpty, report.webViewCreations == 0 else {
            fail("\(uid) did not run in the requested mode with zero WebViews.")
        }
        let failures = report.panels.filter { $0.value != "native" }.keys.sorted()
        guard failures.isEmpty else { fail("\(uid) missing native results for panel IDs \(failures).") }
        checked += report.panels.count
    }
    print("PASS: \(checked) native results across \(inventory.count) dashboards, zero panel WebViews.")
}

verify()
