import SwiftUI
import Charts

struct MorningQuotaChart: View {
    let days: [MorningQuota]
    let note: String?
    @State private var selected: Int?

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = MorningQuota.beijing
        formatter.dateFormat = format
        return formatter
    }
    private static let dayLabel = formatter("M/d")
    private static let timestamp = formatter("MM/dd HH:mm:ss")

    private func label(_ day: MorningQuota) -> String {
        let prefix = Self.dayLabel.string(from: day.start) + (day.isInProgress ? "（进行中）" : " 期末")
        guard let sample = day.sample else { return prefix + " · 无有效采样" }
        return prefix + " · 剩余 " + String(sample.remaining) + "% · 采样于 " + Self.timestamp.string(from: sample.time)
    }

    private func usageLabel(_ day: MorningQuota) -> String {
        let start = Self.dayLabel.string(from: day.start)
        let end: String
        if day.isInProgress {
            if let sample = day.sample, sample.time >= day.start {
                end = Self.timestamp.string(from: sample.time)
            } else {
                end = "当前"
            }
        } else {
            end = Self.dayLabel.string(from: day.start.addingTimeInterval(86400)) + " 06:00"
        }
        return "\(start) 06:00 → \(end) · " + day.usage.detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(selected.flatMap { days.indices.contains($0) ? label(days[$0]) : nil }
                 ?? note ?? "期末剩余额度 · 进行中取最新采样")
                .font(.caption2)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if days.isEmpty {
                Text(note == nil ? "正在读取额度记录…" : "暂无可用采样")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                chart(lineChart, upperBound: 100, showDates: false)
                Text(selected.flatMap { days.indices.contains($0) ? usageLabel(days[$0]) : nil } ?? "每日使用比例")
                    .font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
                let peak = days.compactMap { $0.usage.percent }.max() ?? 0
                chart(barChart, upperBound: max(10, ((peak + 9) / 10) * 10), showDates: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var lineChart: some View {
        Chart {
            ForEach(days.indices, id: \.self) { i in
                if let sample = days[i].sample {
                    let segment = days[..<i].lastIndex { $0.sample == nil } ?? -1
                    LineMark(x: .value("日期", i), y: .value("剩余额度", sample.remaining),
                             series: .value("连续日期", segment))
                    PointMark(x: .value("日期", i), y: .value("剩余额度", sample.remaining))
                        .symbol {
                            if i > 0 && days[i-1].sample?.time == sample.time {
                                Circle().fill(UsagePalette.card).overlay(Circle().stroke(lineWidth: 1.5))
                                    .frame(width: 6, height: 6)
                            } else {
                                Circle().frame(width: 6, height: 6)
                            }
                        }
                        .accessibilityLabel(label(days[i]))
                }
            }
        }
        .foregroundStyle(UsagePalette.blue)
    }

    private var barChart: some View {
        Chart {
            ForEach(days.indices, id: \.self) { i in
                let day = days[i]
                BarMark(x: .value("日期", i), y: .value("每日使用比例", day.usage.percent ?? 0), width: 14)
                    .foregroundStyle(UsagePalette.quotaBrightGreen)
                    .annotation(position: .top, spacing: 1) {
                        Text(day.usage.percent.map { "\($0)%" } ?? "—")
                            .font(.caption2.monospacedDigit())
                    }
                    .accessibilityLabel(usageLabel(day))
            }
        }
    }

    private func chart(_ content: some View, upperBound: Int, showDates: Bool) -> some View {
        content
            .chartXScale(domain: 0...6, range: .plotDimension(padding: 16))
            .chartYScale(domain: 0...upperBound, range: .plotDimension(startPadding: 0, endPadding: showDates ? 14 : 3))
            .chartYAxis {
                AxisMarks(position: .leading, values: [0, upperBound]) { value in
                    AxisGridLine()
                    if let n = value.as(Int.self) {
                        AxisValueLabel { Text("\(n)%").frame(width: 32, alignment: .trailing) }
                    }
                }
            }
            .chartXAxis {
                if showDates {
                    AxisMarks(values: Array(days.indices)) { value in
                        if let i = value.as(Int.self), days.indices.contains(i) {
                            AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled) {
                                Text(Self.dayLabel.string(from: days[i].start))
                            }
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let plot = geometry[proxy.plotAreaFrame]
                            guard plot.contains(location),
                                  let x: Double = proxy.value(atX: location.x - plot.minX) else {
                                selected = nil
                                return
                            }
                            selected = min(6, max(0, Int(x.rounded())))
                        case .ended: selected = nil
                        }
                    }
                }
            }
    }
}
