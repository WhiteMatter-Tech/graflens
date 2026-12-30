import SwiftUI

struct NativeGaugePanel: View {
    let result: NativePanelResult
    let configuration: NativePanelConfiguration
    var compact = false
    private var value: Double? {
        result.statValue(configuration: configuration)
    }
    private var fraction: Double {
        guard let value, let min = configuration.minimum, let max = configuration.maximum, max > min else { return 0 }
        return Swift.min(Swift.max((value - min) / (max - min), 0), 1)
    }
    var body: some View {
        if compact { compactGauge } else { dial }
    }

    private var compactGauge: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(configuration.valueText(value))
                .font(.system(size: 30, weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                .foregroundStyle(ChartPalette.thresholdColor(value, configuration: configuration))
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.12))
                    if value != nil {
                        Capsule().fill(ChartPalette.thresholdColor(value, configuration: configuration))
                            .frame(width: geometry.size.width * fraction)
                    }
                }
            }
            .frame(height: 6)
            HStack {
                Text(MetricFormat.string(configuration.minimum, unit: configuration.unit))
                Spacer(minLength: 4)
                Text(MetricFormat.string(configuration.maximum, unit: configuration.unit))
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(configuration.valueText(value)), range \(MetricFormat.string(configuration.minimum, unit: configuration.unit)) to \(MetricFormat.string(configuration.maximum, unit: configuration.unit))")
    }

    private var dial: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().trim(from: 0, to: 0.75)
                    .stroke(.secondary.opacity(0.12), style: StrokeStyle(lineWidth: 12, lineCap: .round))
                Circle().trim(from: 0, to: 0.75 * fraction)
                    .stroke(ChartPalette.thresholdColor(value, configuration: configuration), style: StrokeStyle(lineWidth: 12, lineCap: .round))
                VStack(spacing: 5) {
                    Text(configuration.valueText(value))
                        .font(.system(.title, design: .rounded, weight: .semibold))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.5)
                    Text("Latest reading").font(.caption).foregroundStyle(.secondary)
                }
                .rotationEffect(.degrees(-135)).padding(24)
            }
            .rotationEffect(.degrees(135))
            .frame(width: 150, height: 150)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Gauge, \(configuration.valueText(value))")
            HStack {
                Text(MetricFormat.string(configuration.minimum, unit: configuration.unit))
                Spacer()
                Text(MetricFormat.string(configuration.maximum, unit: configuration.unit))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(24).frame(maxWidth: .infinity)
    }
}

struct NativeBarGaugePanel: View {
    let result: NativePanelResult
    let configuration: NativePanelConfiguration
    var origin: URL?
    @ScaledMetric(relativeTo: .body) private var valueScale: CGFloat = 1

    private var gradient: LinearGradient? {
        guard configuration.barGaugeGradient, let low = configuration.minimum,
              let high = configuration.maximum, high > low else { return nil }
        let stops = configuration.thresholds.map { step in
            Gradient.Stop(color: ChartPalette.resolve(step.color),
                          location: ((step.value ?? low) - low) / (high - low))
        }
        return LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
    }

    private func destination(_ reading: NativeBarGaugeReading) -> NativePanelLinks.Destination? {
        guard let link = reading.link, let origin else { return nil }
        return NativePanelLinks.destination(link, origin: origin, from: result.from, to: result.to)
    }

    var body: some View {
        let readings = result.barGaugeReadings(configuration: configuration)
        if readings.isEmpty {
            Text(configuration.valueText(nil))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(readings) { reading in
                    let color = ChartPalette.thresholdColor(reading.value, configuration: configuration)
                    let text = configuration.valueText(reading.value)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            if let link = destination(reading) {
                                Link(destination: link.url) {
                                    Label(reading.label, systemImage: "arrow.up.right")
                                }
                                .accessibilityLabel(link.title)
                            } else {
                                Text(reading.label)
                            }
                            Spacer(minLength: 8)
                            Text(text)
                                .font(configuration.barGaugeValueSize.map { .system(size: CGFloat($0) * valueScale) })
                                .monospacedDigit()
                                .foregroundStyle(color)
                                .layoutPriority(1)
                        }
                        .accessibilityElement(children: .combine)
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                if configuration.barGaugeShowsUnfilled {
                                    Capsule().fill(.secondary.opacity(0.12))
                                }
                                if let fraction = reading.fraction {
                                    let length = geometry.size.width * fraction
                                    if let gradient {
                                        // Clip the full-scale gradient so a small reading only shows its low range.
                                        gradient.mask(alignment: .leading) { Capsule().frame(width: length) }
                                    } else {
                                        Capsule().fill(color).frame(width: length)
                                    }
                                }
                            }
                        }
                        .frame(height: CGFloat(max(8, configuration.barGaugeMinHeight ?? 8)))
                        .accessibilityHidden(true)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
