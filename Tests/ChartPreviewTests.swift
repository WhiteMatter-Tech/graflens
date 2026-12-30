import Foundation

// Compile with GrafanaModels.swift and NativePanelData.swift.
@main struct ChartPreviewTests {
    static func main() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func at(_ seconds: Int) -> Date { start.addingTimeInterval(Double(seconds)) }
        func line(_ values: [Double?], id: String = "A") -> NativeSeries {
            NativeSeries(id: id, name: id, samples: values.enumerated().map {
                NativeSample(timestamp: at($0.offset * 10), value: $0.element)
            })
        }
        func panel(_ series: [NativeSeries]) -> NativePanelResult {
            NativePanelResult(series: series, from: at(-10), to: at(86_390), loadedAt: start)
        }

        let readings = line([12, 14, nil, 22, nil, 10, 11])
        precondition(readings.segments.map(\.count) == [2, 1, 2], "Keep isolated dots and line breaks")
        precondition(readings.nearest(to: at(-5))?.value == 12)
        precondition(readings.nearest(to: at(90))?.value == 11)
        precondition(readings.nearest(to: at(5))?.value == 12, "Ties select the earlier sample")
        precondition(readings.nearest(to: at(21))?.timestamp == at(20), "Do not bridge a missing sample")
        precondition(readings.nearest(to: at(21))?.value == nil)
        precondition(readings.nearest(to: at(30))?.value == 22)
        precondition(line([]).nearest(to: start) == nil)

        let result = panel([readings, line([-100, 100], id: "B")])
        precondition(result.valueDomain(minimum: nil, maximum: nil) == -124.0...124.0)
        precondition(result.valueDomain(minimum: 5, maximum: 25) == 5.0...25.0)
        precondition(result.valueDomain(minimum: 0, maximum: 0.5) == 0...0.5, "Honor narrow explicit domains")
        precondition(result.valueDomain(minimum: 200, maximum: 201, softMaximum: 300) == 200...201,
                     "Explicit bounds win over soft maxima and automatic padding")
        let flat = panel([line([42, 42])]).valueDomain(minimum: nil, maximum: nil)
        precondition(flat.lowerBound < 42 && flat.upperBound > 42)
        precondition(panel([line([42, 42])]).valueDomain(minimum: nil, maximum: nil, softMinimum: 0).lowerBound == 0)
        precondition(result.valueDomain(minimum: nil, maximum: nil, softMinimum: 0) == -124.0...124.0)
        precondition(result.valueDomain(minimum: 5, maximum: 25, softMinimum: 0) == 5.0...25.0)
        let absent = panel([line([nil])]).valueDomain(minimum: nil, maximum: nil)
        precondition(absent.lowerBound.isFinite && absent.upperBound.isFinite && absent.upperBound > absent.lowerBound)
        print("PASS: Chart preview domain, selection, isolated points and gaps")
    }
}
