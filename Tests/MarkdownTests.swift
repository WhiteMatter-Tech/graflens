import Foundation

@main
struct MarkdownTests {
    static func main() throws {
        let origin = URL(string: "https://grafana.example:9443/grafana/")!
        let start = Date(timeIntervalSince1970: 1)
        let end = Date(timeIntervalSince1970: 4)
        func panel(_ content: String, mode: String = "markdown", extra: [String: JSONValue] = [:]) -> Panel {
            var document = extra
            document["type"] = .string("text")
            document["options"] = .object(["mode": .string(mode), "content": .string(content)])
            return Panel(document: document)
        }

        let content = "# Readings **today**\n\nUse `status` · [Explore](/explore?from=${__from}&to=${__to}) · [Rules](/alerting/list)"
        let supported = panel(content)
        precondition(NativeMarkdown.configuration(supported)?.kind == "text")
        let result = try NativeMarkdown.parse(supported, origin: origin, from: start, to: end)
        precondition(result.blocks.map(\.headingLevel) == [1, nil])
        precondition(String(result.blocks[0].text.characters) == "Readings today")
        precondition(
            result.blocks[0].text.runs.contains {
                $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            })
        precondition(
            result.blocks[1].text.runs.contains {
                $0.inlinePresentationIntent?.contains(.code) == true
            })
        let urls = result.blocks[1].text.runs.compactMap { $0.link?.absoluteString }
        precondition(
            urls == [
                "https://grafana.example:9443/explore?from=1000&to=4000",
                "https://grafana.example:9443/alerting/list",
            ])

        let badge = #"<div style="display:flex;justify-content:flex-start;align-items:center;gap:8px"><span style="display:inline-flex;align-items:center;justify-content:center;width:52px;height:34px;border-radius:6px;background:#eef0f3"><img src="/public/img/demo/vendor.svg" alt="Vendor" width="34" height="30"></span><span>node-3</span></div>"#
        let label = try NativeMarkdown.parse(panel(badge, mode: "html"), origin: origin, from: start, to: end)
        precondition(label.badge == "Vendor" && label.blocks.count == 1)
        precondition(String(label.blocks[0].text.characters) == "node-3")
        let documentation = try NativeMarkdown.parse(
            panel("[Guide](https://external.example/guide.md) · [Local](/d/test)"),
            origin: origin, from: start, to: end)
        precondition(documentation.externalLinks == [URL(string: "https://external.example/guide.md")!])

        let unsupported = [
            panel("<img src='/private'>"),
            panel("Read [the guide](http://external.example/guide)."),
            panel("Read [the guide](https://user@external.example/guide)."),
            panel("Read [the guide](https://external.example/guide?from=0)."),
            panel("Read [the guide](https://external.example/%0Aguide)."),
            panel(badge.replacingOccurrences(of: "/public/img/", with: "https://external.example/"), mode: "html"),
            panel(badge.replacingOccurrences(of: "node-3", with: "<script>alert(1)</script>"), mode: "html"),
            panel(badge.replacingOccurrences(of: "alt=", with: "onerror="), mode: "html"),
            panel("Read [the guide](//external.example/guide)."),
            panel("Read [the guide](/%2fexternal.example/guide)."),
            panel("Read [the guide](javascript:alert%281%29)."),
            panel("Read [the guide](/x?value=$variable)."),
            panel("![Image](/public/img/icon.svg)"),
            panel("- list item"),
            panel("```swift\nlet value = 2\n```"),
            panel("Hello", mode: "html"),
            panel("Hello", extra: ["repeat": .string("device")]),
        ]
        for item in unsupported {
            precondition(NativeMarkdown.configuration(item) == nil)
        }
        print("PASS: Native Markdown headings, inline styles, internal links and fallback")
    }
}
