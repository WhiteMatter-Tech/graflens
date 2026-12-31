import SwiftUI
import Charts

struct NativeTimeSeriesPanel: View {
    let title: String
    let result: NativePanelResult
    let configuration: NativePanelConfiguration
    var compact = false
    var onExpand: (() -> Void)?
    var origin: URL?
    @State private var selectedDate: Date?
    @State private var hiddenSeries: Set<String> = []
    @State private var showInspector = false
    @State private var pageIndex = 0

    private var page: NativeSeriesPage { NativeSeriesPage(total: result.series.count, requested: pageIndex) }
    private var series: [NativeSeries] {
        page.count == 1 ? result.series : Array(result.series[page.range])
    }
    private func pattern(_ s: NativeSeries) -> Int { (series.sorted { $0.id < $1.id }.firstIndex(where: { $0.id == s.id }) ?? 0) % 2 }
    private func color(_ series: NativeSeries) -> Color { ChartPalette.color(for: series.id, fixed: configuration.fixedColor(for: series)) }
    private func reading(_ series: NativeSeries) -> Double? {
        guard let selectedDate else { return series.latest }
        return series.nearest(to: selectedDate, interpolation: configuration.style(for: series).interpolation)?.value
    }
    private func formatted(_ value: Double?) -> String { configuration.valueText(value) }
    private func readingColor(_ series: NativeSeries) -> Color {
        configuration.mapping(for: reading(series))?.color.map(ChartPalette.resolve) ?? .primary
    }
    private func dash(_ series: NativeSeries) -> [CGFloat] {
        let custom = configuration.style(for: series).dash
        return custom.isEmpty ? (pattern(series) == 0 ? [] : [6, 4]) : custom.map { CGFloat($0) }
    }

    /// The Canvas handles independent scales, custom marks and large selections
    /// without constructing thousands of Swift Charts views on every drag.
    private var usesCanvas: Bool {
        compact || page.count > 1 || configuration.seriesStyle.thresholdLines ||
        series.contains { line in
            let style = configuration.style(for: line)
            return style.rightAxis != nil || style.points == .always || style.interpolation != .linear
        }
    }

    private func selectPage(_ index: Int) {
        pageIndex = index
        hiddenSeries.removeAll()
        selectedDate = nil
    }

    @ViewBuilder private var pageControls: some View {
        if page.count > 1 {
            HStack {
                Button { selectPage(page.index - 1) } label: {
                    Image(systemName: "chevron.left").frame(width: 44, height: 44)
                }
                .disabled(page.index == 0).accessibilityLabel("Previous series")
                Spacer(minLength: 0)
                Menu {
                    ForEach(0..<page.count, id: \.self) { index in
                        let slice = NativeSeriesPage(total: result.series.count, requested: index)
                        Button("\(slice.range.lowerBound + 1)–\(slice.range.upperBound)") { selectPage(index) }
                    }
                } label: {
                    Text("Series \(page.range.lowerBound + 1)–\(page.range.upperBound) of \(result.series.count)")
                        .font(.caption.monospacedDigit()).frame(minHeight: 44)
                }
                Spacer(minLength: 0)
                Button { selectPage(page.index + 1) } label: {
                    Image(systemName: "chevron.right").frame(width: 44, height: 44)
                }
                .disabled(page.index + 1 == page.count).accessibilityLabel("Next series")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 16) {
            pageControls
            if series.allSatisfy({ $0.samples.allSatisfy { $0.value == nil } }) {
                ContentUnavailableView(configuration.noValue ?? "No readings", systemImage: "chart.xyaxis.line",
                    description: Text(page.count == 1 ? "No data in the selected time range." : "No data on this page."))
            } else {
                if series.count == 1, let first = series.first {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(configuration.formattedReading(reading(first), for: first))
                            .foregroundStyle(readingColor(first))
                            .font(.system(compact ? .title2 : .largeTitle, design: .rounded, weight: .semibold))
                            .monospacedDigit().contentTransition(.numericText())
                            .lineLimit(1).minimumScaleFactor(0.6)
                        Text(selectedDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Latest reading")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                let axes = NativeSeriesAxes(result, series: series, configuration: configuration)
                if let axis = axes.rightAxis {
                    HStack {
                        Spacer()
                        Label(axis.label, systemImage: "arrow.right").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if usesCanvas {
                    preview(axes: axes).frame(height: compact ? 200 : 260)
                } else {
                    chart(domain: axes.primary).frame(height: 260)
                }
                VStack(spacing: 4) {
                    ForEach(compact ? Array(series.prefix(2)) : series) { s in
                        legendRow(s)
                    }
                }
                if compact, result.series.count > 2, let onExpand {
                    Button("View all \(result.series.count) series", action: onExpand)
                        .font(.caption).frame(minHeight: 44)
                }
                if compact, !result.annotations.isEmpty {
                    Label("\(result.annotations.count) annotations", systemImage: "text.bubble")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if !compact && !result.annotations.isEmpty {
                    DisclosureGroup("\(result.annotations.count) annotations") {
                        ForEach(result.annotations) { annotation in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(Date(timeIntervalSince1970: Double(annotation.time) / 1000).formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2).foregroundStyle(.secondary)
                                Text(annotation.text).font(.caption).textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                        }
                    }
                    .font(.caption).tint(.secondary)
                }
                if !compact {
                    DisclosureGroup("Inspect readings", isExpanded: $showInspector) {
                        let times = Array(Set(series.flatMap(\.samples).map(\.timestamp))).sorted()
                        if times.count > 1 {
                            Slider(value: Binding(get: {
                                Double(times.firstIndex(where: { $0 >= (selectedDate ?? times.last!) }) ?? times.count - 1)
                            }, set: { selectedDate = times[Int($0)] }), in: 0...Double(times.count - 1), step: 1)
                            .accessibilityLabel("Reading time")
                            .accessibilityValue((selectedDate ?? times.last!).formatted(date: .abbreviated, time: .shortened))
                            HStack {
                                Text((selectedDate ?? times.last!).formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("Latest") { selectedDate = nil }
                                    .font(.caption).frame(minHeight: 44)
                            }
                        }
                    }
                    .font(.caption).tint(.secondary)
                }
            }
        }
        .padding(compact ? 12 : 20)
        .onChange(of: result.loadedAt) { _, _ in
            pageIndex = page.index
            let visiblePageIDs = Set(series.map(\.id))
            hiddenSeries.formIntersection(visiblePageIDs)
            if hiddenSeries == visiblePageIDs { hiddenSeries.removeAll() }
            if let date = selectedDate, date < result.from || date > result.to {
                selectedDate = nil
            }
        }
    }

    @ViewBuilder private func legendRow(_ line: NativeSeries) -> some View {
        let value = configuration.formattedReading(reading(line), for: line)
        let style = configuration.style(for: line)
        Button {
            if hiddenSeries.contains(line.id) { hiddenSeries.remove(line.id) }
            else if hiddenSeries.count < series.count - 1 { hiddenSeries.insert(line.id) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(style.drawing == .bars ? "▥" : style.width == 0 ? "●" : dash(line).isEmpty ? "━" : "┄")
                    .foregroundStyle(color(line)).font(.body.bold()).accessibilityHidden(true)
                Text(line.name).font(.caption).lineLimit(compact ? 2 : nil).multilineTextAlignment(.leading)
                if style.rightAxis != nil { Image(systemName: "arrow.right").font(.caption2) }
                Spacer(minLength: 8)
                Text(value).font(.caption.monospacedDigit().weight(.medium)).foregroundStyle(readingColor(line))
            }
            .foregroundStyle(.primary)
            .opacity(hiddenSeries.contains(line.id) ? 0.4 : 1)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(line.name), \(value)")
        .accessibilityValue(hiddenSeries.contains(line.id) ? "Hidden" : "Visible")
        .accessibilityHint("Toggle this series. At least one series remains visible.")
        if !compact, let links = configuration.seriesOverride(for: line)?.links, let origin {
            ForEach(links.indices, id: \.self) { index in
                if let link = NativePanelLinks.destination(links[index], origin: origin, from: result.from, to: result.to) {
                    Link(link.title, destination: link.url)
                        .font(.caption).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
            }
        }
    }

    // A dashboard can mount dozens of charts at once. Draw one vector layer
    // per preview instead of constructing Swift Charts marks for every sample.
    private func preview(axes: NativeSeriesAxes) -> some View {
        let domain = axes.primary
        let duration = max(result.to.timeIntervalSince(result.from), 0.001)
        let middle = (domain.upperBound + domain.lowerBound) / 2
        let dateFormat: Date.FormatStyle = duration > 86400 ? .dateTime.month(.abbreviated).day() : .dateTime.hour().minute()
        return HStack(alignment: .top, spacing: 7) {
            VStack(alignment: .trailing, spacing: 0) {
                Text(formatted(domain.upperBound))
                Spacer()
                if configuration.unit != "bool" && (configuration.mappings.isEmpty || domain != 0...1) {
                    Text(formatted(middle))
                    Spacer()
                }
                Text(formatted(domain.lowerBound))
            }
            .lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: 75, alignment: .trailing)
            .padding(.bottom, 20)
            VStack(spacing: 0) {
                GeometryReader { proxy in
                    Canvas { context, size in
                        drawPreview(in: &context, size: size, axes: axes, duration: duration)
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .simultaneousGesture(DragGesture(minimumDistance: 6)
                        .onChanged { drag in
                            guard abs(drag.translation.width) > abs(drag.translation.height), proxy.size.width > 0 else { return }
                            let fraction = min(1, max(0, drag.location.x / proxy.size.width))
                            selectedDate = result.from.addingTimeInterval(duration * Double(fraction))
                        }
                        .onEnded { _ in if compact { selectedDate = nil } })
                }
                .padding(.vertical, 7)
                HStack(spacing: 4) {
                    Text(result.from, format: dateFormat)
                    Spacer(minLength: 0)
                    Text(result.from.addingTimeInterval(duration / 2), format: dateFormat)
                    Spacer(minLength: 0)
                    Text(result.to, format: dateFormat)
                }
                .lineLimit(1).minimumScaleFactor(0.7).frame(height: 20)
            }
            if let range = axes.secondary, let axis = axes.rightAxis {
                VStack(alignment: .leading, spacing: 0) {
                    Text(MetricFormat.string(range.upperBound, unit: axis.unit))
                    Spacer()
                    Text(MetricFormat.string((range.upperBound + range.lowerBound) / 2, unit: axis.unit))
                    Spacer()
                    Text(MetricFormat.string(range.lowerBound, unit: axis.unit))
                }
                .lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: 68, alignment: .leading)
                .padding(.bottom, 20)
            }
        }
        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(series.count) series")
        .accessibilityHint(compact ? "Expand the panel to inspect individual readings and all series." : "Use Inspect readings below for individual values.")
    }

    private func drawPreview(in context: inout GraphicsContext, size: CGSize,
                             axes: NativeSeriesAxes, duration: TimeInterval) {
        guard size.width > 0, size.height > 0 else { return }
        func x(_ date: Date) -> CGFloat { size.width * CGFloat(date.timeIntervalSince(result.from) / duration) }
        func y(_ value: Double, in domain: ClosedRange<Double>) -> CGFloat {
            let fraction = (domain.upperBound - value) / (domain.upperBound - domain.lowerBound)
            return size.height * CGFloat(fraction)
        }
        func rule(_ x: CGFloat, _ color: Color) {
            var path = Path()
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: size.height))
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
        }
        for y in [0, size.height / 2, size.height - 1] {
            context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(.secondary.opacity(0.16)))
        }
        for annotation in result.annotations {
            let start = x(Date(timeIntervalSince1970: Double(annotation.time) / 1000))
            if let end = annotation.timeEnd, end > annotation.time {
                let width = x(Date(timeIntervalSince1970: Double(end) / 1000)) - start
                context.fill(Path(CGRect(x: start, y: 0, width: width, height: size.height)), with: .color(.teal.opacity(0.08)))
            }
            rule(start, .teal.opacity(0.65))
        }
        if let selectedDate { rule(x(selectedDate), .secondary.opacity(0.5)) }
        if configuration.seriesStyle.thresholdLines {
            for threshold in configuration.thresholds {
                guard let level = threshold.value, axes.primary.contains(level) else { continue }
                let height = y(level, in: axes.primary)
                var path = Path()
                path.move(to: CGPoint(x: 0, y: height))
                path.addLine(to: CGPoint(x: size.width, y: height))
                context.stroke(path, with: .color(ChartPalette.resolve(threshold.color)), lineWidth: 1.5)
            }
        }
        for line in series where !hiddenSeries.contains(line.id) {
            let style = configuration.style(for: line)
            let domain = style.rightAxis == nil ? axes.primary : axes.secondary ?? axes.primary
            let baseline = y(min(max(0, domain.lowerBound), domain.upperBound), in: domain)
            func point(_ sample: NativeSample, _ value: Double) -> CGPoint {
                CGPoint(x: x(sample.timestamp), y: y(value, in: domain))
            }
            func dot(_ p: CGPoint, _ diameter: CGFloat) -> CGRect {
                CGRect(x: p.x - diameter / 2, y: p.y - diameter / 2, width: diameter, height: diameter)
            }
            let tint = color(line)
            let bars = style.drawing == .bars
            let width = min(16, max(1, size.width * 0.75 / CGFloat(max(1, line.samples.count))))
            let showPoints = style.points == .always ||
                (style.points == .auto && CGFloat(line.samples.count) * 12 < size.width)
            var lines = Path(), areas = Path(), dots = Path()
            for segment in line.segments {
                var path = Path()
                var first: CGPoint?, previous: CGPoint?
                for sample in segment {
                    guard let value = sample.value else { continue }
                    let p = point(sample, value)
                    if segment.count == 1 || showPoints { dots.addEllipse(in: dot(p, CGFloat(style.pointSize))) }
                    if bars {
                        areas.addRect(CGRect(x: p.x - width / 2, y: min(p.y, baseline),
                                            width: width, height: abs(p.y - baseline)))
                    } else if let last = previous {
                        if style.interpolation == .stepAfter { path.addLine(to: CGPoint(x: p.x, y: last.y)) }
                        path.addLine(to: p)
                    } else {
                        first = p
                        path.move(to: p)
                    }
                    previous = p
                }
                if let first, let last = previous, segment.count > 1 {
                    lines.addPath(path)
                    if style.fill > 0 {
                        path.addLine(to: CGPoint(x: last.x, y: baseline))
                        path.addLine(to: CGPoint(x: first.x, y: baseline))
                        path.closeSubpath()
                        areas.addPath(path)
                    }
                }
            }
            if !areas.isEmpty { context.fill(areas, with: .color(tint.opacity(style.fill))) }
            if style.width > 0 {
                context.stroke(lines, with: .color(tint),
                               style: StrokeStyle(lineWidth: CGFloat(style.width), lineCap: .round,
                                                  lineJoin: .round, dash: dash(line)))
            }
            if let selectedDate, let sample = line.nearest(to: selectedDate, interpolation: style.interpolation),
               let value = sample.value {
                dots.addEllipse(in: dot(point(sample, value), 7))
            }
            context.fill(dots, with: .color(tint))
        }
    }

    private func chart(domain: ClosedRange<Double>) -> some View {
        Chart {
            ForEach(result.annotations) { annotation in
                let start = Date(timeIntervalSince1970: Double(annotation.time) / 1000)
                if let end = annotation.timeEnd, end > annotation.time {
                    RectangleMark(xStart: .value("Start", start), xEnd: .value("End", Date(timeIntervalSince1970: Double(end) / 1000)), yStart: .value("Min", domain.lowerBound), yEnd: .value("Max", domain.upperBound))
                        .foregroundStyle(.teal.opacity(0.08))
                }
                RuleMark(x: .value("Annotation", start))
                    .foregroundStyle(.teal.opacity(0.65)).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
                    .accessibilityLabel(annotation.text)
            }
            ForEach(series.filter { !hiddenSeries.contains($0.id) }) { s in
                let tint = color(s)
                let stroke = configuration.style(for: s)
                let lineDash = dash(s)
                ForEach(Array(s.segments.enumerated()), id: \.offset) { segmentIndex, samples in
                    ForEach(samples) { sample in
                        if let value = sample.value {
                            if stroke.fill > 0 {
                                AreaMark(x: .value("Time", sample.timestamp), yStart: .value("Baseline", min(max(0, domain.lowerBound), domain.upperBound)), yEnd: .value("Value", value), series: .value("Segment", "\(s.id)-\(segmentIndex)"))
                                    .foregroundStyle(tint.opacity(stroke.fill))
                                    .interpolationMethod(.linear)
                            }
                            LineMark(x: .value("Time", sample.timestamp), y: .value("Value", value), series: .value("Segment", "\(s.id)-\(segmentIndex)"))
                                .foregroundStyle(tint)
                                .lineStyle(StrokeStyle(lineWidth: CGFloat(stroke.width), lineCap: .round, lineJoin: .round, dash: lineDash))
                                .interpolationMethod(.linear)
                            if samples.count == 1 {
                                PointMark(x: .value("Time", sample.timestamp), y: .value("Value", value))
                                    .foregroundStyle(tint).symbolSize(24)
                            }
                        }
                    }
                }
            }
            if let selectedDate {
                RuleMark(x: .value("Selected time", selectedDate))
                    .foregroundStyle(.secondary.opacity(0.5))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                ForEach(series.filter { !hiddenSeries.contains($0.id) }) { s in
                    if let sample = s.nearest(to: selectedDate), let value = sample.value {
                        PointMark(x: .value("Time", sample.timestamp), y: .value("Value", value))
                            .foregroundStyle(color(s)).symbolSize(40)
                    }
                }
            }
        }
        .chartXScale(domain: result.from...result.to)
        .chartYScale(domain: domain)
        .chartXSelection(value: $selectedDate)
        .chartLegend(.hidden)
        .chartPlotStyle { plot in plot.clipped() }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(date, format: result.to.timeIntervalSince(result.from) > 86400 ? .dateTime.month(.abbreviated).day() : .dateTime.hour().minute())
                            .font(.caption2)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: configuration.unit == "bool" ? .stride(by: 1.0) : .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                AxisValueLabel {
                    if let n = value.as(Double.self) { Text(formatted(n)).font(.caption2) }
                }
            }
        }
        .accessibilityLabel("\(title), \(series.count) series")
        .accessibilityHint(compact ? "Expand the panel to inspect individual readings and all series." : "Use Inspect readings below for individual values.")
    }
}
