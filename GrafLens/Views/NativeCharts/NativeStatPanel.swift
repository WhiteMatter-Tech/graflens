import SwiftUI
import Charts

private struct NativeStatColors {
    let value: Double?
    let configuration: NativePanelConfiguration
    let environment: EnvironmentValues
    var fixedFieldColor: String? = nil

    private var fill: Color? {
        guard configuration.statColorMode.usesBackground else { return nil }
        return configuration.statColorName(value, fixedFieldColor: fixedFieldColor).map(ChartPalette.resolve)
    }

    private func prefersDarkText(on color: Color) -> Bool {
        let channels = color.resolve(in: environment)
        // The break-even luminance for WCAG contrast against black and white.
        return 0.2126 * channels.linearRed + 0.7152 * channels.linearGreen + 0.0722 * channels.linearBlue >= 0.179
    }

    var foreground: Color {
        if let fill { return prefersDarkText(on: fill) ? .black : .white }
        return ChartPalette.statColor(value, configuration: configuration, fixedFieldColor: fixedFieldColor)
    }

    func label(default defaultColor: Color = .secondary) -> Color {
        if let fill { return prefersDarkText(on: fill) ? .black : .white }
        return defaultColor
    }

    @ViewBuilder var background: some View {
        if let fill {
            if configuration.statColorMode == .backgroundSolid {
                fill
            } else {
                let shade: Color = prefersDarkText(on: fill) ? .white : .black
                fill.overlay {
                    LinearGradient(colors: [.clear, shade.opacity(0.35)], startPoint: .top, endPoint: .bottom)
                }
            }
        }
    }
}

/// Both fixed query groups and labeled instant vectors use the full card width.
struct NativeStatGroupView: View {
    let result: NativePanelResult
    let configuration: NativePanelConfiguration
    @Environment(\.self) private var environment

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if result.multiStats.isEmpty {
                let colors = NativeStatColors(value: nil, configuration: configuration, environment: environment)
                Text(configuration.valueText(nil))
                    .foregroundStyle(colors.foreground)
                    .padding(configuration.statColorMode.usesBackground ? 8 : 0)
                    .background { colors.background }
            }
            ForEach(result.multiStats) { reading in
                let colors = NativeStatColors(value: reading.value, configuration: configuration,
                                              environment: environment, fixedFieldColor: reading.fixedColor)
                LabeledContent {
                    Text(reading.formatted).monospacedDigit().fontWeight(.semibold)
                        .foregroundStyle(colors.foreground)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Text(reading.label).foregroundStyle(colors.label(default: .primary))
                }
                .padding(configuration.statColorMode.usesBackground ? 8 : 0)
                .background { colors.background }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

struct NativeStatPanel: View {
    let result: NativePanelResult
    let configuration: NativePanelConfiguration
    var compact = false
    var showsTrend = true
    @Environment(\.self) private var environment
    private var series: NativeSeries? { result.series.first }
    private var value: Double? { result.statValue(configuration: configuration) }
    private var colors: NativeStatColors {
        NativeStatColors(value: value, configuration: configuration, environment: environment)
    }
    private var nameOnly: Bool { configuration.statTextMode == .name }

    private var compactDate: Bool { compact && configuration.unit == "dateTimeAsLocal" && !nameOnly }

    private var primaryText: String {
        if compactDate, let value, configuration.mapping(for: value)?.text == nil {
            let date = Date(timeIntervalSince1970: value / 1000)
            return date.formatted(date: .numeric, time: .omitted) + "\n" + date.formatted(date: .omitted, time: .standard)
        }
        return result.statPrimaryText(configuration: configuration)
    }

    private var domain: ClosedRange<Double> {
        let values = series?.samples.compactMap(\.value) ?? []
        let low = values.min() ?? 0, high = values.max() ?? 1
        let padding = max((high - low) * 0.15, max(abs(high) * 0.02, 0.1))
        let lower = configuration.minimum ?? (low - padding)
        return lower...max(configuration.maximum ?? (high + padding), lower + max(abs(lower) * 0.01, 1))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 18) {
            VStack(alignment: .leading, spacing: 4) {
                if configuration.statTextMode == .valueAndName, let series {
                    Text(series.name).font(.caption).foregroundStyle(colors.label())
                        .lineLimit(2)
                }
                Text(primaryText)
                    .font(.system(size: compactDate ? 20 : (compact ? 32 : 42), weight: .semibold, design: .rounded))
                    .monospacedDigit().foregroundStyle(colors.foreground)
                    .lineLimit(nameOnly || compactDate ? 2 : 1).minimumScaleFactor(0.5)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(result.statAccessibilityValue(configuration: configuration))
            if showsTrend, configuration.statShowsTrend, let series, !series.samples.isEmpty, !compact || value != nil {
                Chart {
                    ForEach(Array(series.segments.enumerated()), id: \.offset) { index, samples in
                        ForEach(samples) { point in
                            if let v = point.value {
                                LineMark(x: .value("Time", point.timestamp), y: .value("Value", v), series: .value("Segment", index))
                                    .foregroundStyle(colors.foreground).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                            }
                        }
                    }
                }
                .chartYScale(domain: domain)
                .chartPlotStyle { $0.clipped() }
                .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
                .chartXScale(domain: result.from...result.to)
                .frame(height: compact ? 16 : 60)
                .accessibilityLabel("Trend over the selected time range")
            }
            if value == nil || (!compact && !nameOnly) {
                Text(value == nil ? "No reading in this range" : "Latest reading")
                    .font(.caption).foregroundStyle(colors.label())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, compact ? 12 : 20).padding(.vertical, compact ? 2 : 20)
        .frame(maxHeight: compact && configuration.statColorMode.usesBackground ? .infinity : nil)
        .background { colors.background }
    }
}
