import Foundation

struct NativeMarkdown {
    struct Block: Identifiable {
        let id: Int
        let headingLevel: Int?
        var text: AttributedString
    }

    let blocks: [Block]
    var externalLinks: Set<URL> = []
    var badge: String?

    static func configuration(_ panel: Panel) -> NativePanelConfiguration? {
        guard let origin = URL(string: "https://grafana.invalid") else { return nil }
        let epoch = Date(timeIntervalSince1970: 0)
        guard (try? parse(panel, origin: origin, from: epoch, to: epoch)) != nil else { return nil }
        return NativePanelConfiguration(
            kind: "text", unit: "none", decimals: nil, minimum: nil,
            maximum: nil, reducer: "last", fixedColor: nil, thresholds: [])
    }

    static func parse(_ panel: Panel, origin: URL, from: Date, to: Date) throws -> NativeMarkdown {
        let document = panel.document
        let options = panel.options
        let start = from.timeIntervalSince1970 * 1000
        let end = to.timeIntervalSince1970 * 1000
        guard panel.type == "text",
            document["transformations"] == nil || document["transformations"] == .array([]),
            document["repeat"] == nil || document["repeat"] == .string(""),
            !(panel.title?.contains("$") ?? false), !(panel.description?.contains("$") ?? false),
            NativePanelLinks.supports(panel),
            Set(options.keys) == ["mode", "content"], let content = options["content"]?.string,
            !content.isEmpty, content.utf8.count <= 16_384,
            abs(start) < 8.64e15, abs(end) < 8.64e15, start <= end
        else { throw NativePanelError.unsupported }
        if options["mode"] == .string("html") { return try badgeLabel(content) }
        guard options["mode"] == .string("markdown"), !content.contains("<"), !content.contains("![")
        else { throw NativePanelError.unsupported }
        let resolved = content.replacingOccurrences(of: "${__from}", with: String(Int64(start)))
            .replacingOccurrences(of: "${__to}", with: String(Int64(end)))
        guard !resolved.contains("$") else { throw NativePanelError.unsupported }

        let parsed = try AttributedString(
            markdown: resolved,
            options: .init(
                interpretedSyntax: .full, failurePolicy: .throwError))
        var blocks: [Block] = []
        var externalLinks = Set<URL>()
        for run in parsed.runs {
            guard let intent = run.presentationIntent, intent.components.count == 1,
                let component = intent.components.first
            else { throw NativePanelError.unsupported }
            let heading: Int?
            switch component.kind {
            case .paragraph: heading = nil
            case .header(let level): heading = level
            default: throw NativePanelError.unsupported
            }

            var text = AttributedString(parsed[run.range])
            text.presentationIntent = nil
            if let link = run.link {
                if let destination = NativePanelLinks.destination(
                    .object(["title": .string("Open link"), "url": .string(link.relativeString)]),
                    origin: origin, from: from, to: to)
                {
                    text.link = destination.url
                } else {
                    // Absolute documentation links require a user-confirmed handoff.
                    // No requests are made through the authenticated Grafana connection.
                    guard link.scheme == "https", link.user == nil, link.password == nil, link.port == nil,
                        link.query == nil, link.fragment == nil, let host = link.host, !host.isEmpty,
                        link.absoluteString.utf8.count <= 2048,
                        link.absoluteString.utf8.allSatisfy({
                            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                                [45, 46, 47, 58, 95].contains($0)
                        })
                    else { throw NativePanelError.unsupported }
                    externalLinks.insert(link)
                }
            }

            if blocks.last?.id == component.identity {
                blocks[blocks.count - 1].text += text
            } else {
                blocks.append(Block(id: component.identity, headingLevel: heading, text: text))
            }
        }
        guard !blocks.isEmpty else { throw NativePanelError.unsupported }
        return NativeMarkdown(blocks: blocks, externalLinks: externalLinks)
    }

    // Recognize a static flex badge plus label, using only the image's alt text.
    // No browser, HTML parser, SVG rendering or asset requests are involved.
    private static func badgeLabel(_ content: String) throws -> NativeMarkdown {
        let pattern = #"\A<div style="display:flex;justify-content:flex-start;align-items:center;gap:[0-9]{1,2}px"><span style="display:inline-flex;align-items:center;justify-content:center;width:[0-9]{1,3}px;height:[0-9]{1,3}px;border-radius:[0-9]{1,2}px;background:#[a-fA-F0-9]{6}"><img src="/public/img/(?:[A-Za-z0-9_-]+/){0,4}[A-Za-z0-9_-]+\.svg" alt="([A-Za-z0-9_-]{1,24})" width="[0-9]{1,3}" height="[0-9]{1,3}"></span><span>([A-Za-z0-9_.-]{1,64})</span></div>\z"#
        let expression = try NSRegularExpression(pattern: pattern)
        guard let match = expression.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
            let badge = Range(match.range(at: 1), in: content),
            let label = Range(match.range(at: 2), in: content)
        else { throw NativePanelError.unsupported }
        return NativeMarkdown(blocks: [Block(id: 0, headingLevel: nil, text: AttributedString(String(content[label])))],
                              badge: String(content[badge]))
    }
}

#if os(iOS)
    import SwiftUI

    struct NativeMarkdownView: View {
        let markdown: NativeMarkdown
        @Environment(\.openURL) private var openURL
        @State private var pendingURL: URL?

        var body: some View {
            HStack(spacing: 8) {
                if let badge = markdown.badge {
                    Text(badge).font(.caption.bold()).padding(8)
                        .background(.secondary.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(markdown.blocks) { block in
                        if let level = block.headingLevel {
                            Text(block.text)
                                .font(level == 1 ? .title3 : .headline)
                                .accessibilityAddTraits(.isHeader)
                        } else {
                            Text(block.text)
                                .font(.subheadline)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, OpenURLAction { url in
                guard markdown.externalLinks.contains(url) else { return .systemAction }
                pendingURL = url
                return .handled
            })
            .alert("Open external link?", isPresented: Binding(
                get: { pendingURL != nil }, set: { if !$0 { pendingURL = nil } }
            ), presenting: pendingURL) { url in
                Button("Open in browser") { openURL(url) }
                Button("Cancel", role: .cancel) {}
            } message: { url in
                Text(url.absoluteString)
            }
        }
    }
#endif
