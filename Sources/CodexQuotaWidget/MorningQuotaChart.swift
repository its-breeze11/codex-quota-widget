import SwiftUI

struct MorningQuotaChart: View {
    let days: [MorningQuota]
    let note: String?
    @State private var selection: Date?

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = MorningQuota.beijing
        f.dateFormat = format
        return f
    }
    private static let date = formatter("M/d")
    private static let clock = formatter("HH:mm")
    private static let precisionClock = formatter("HH:mm:ss")
    private static let colors = [UsagePalette.quotaBrightGreen, UsagePalette.warning, Color.purple, Color.teal]
    private var selected: MorningQuota? { days.first { $0.start == selection } ?? days.last }

    static func axisLimit(_ peak: Double, minimum: Double) -> Double {
        let target = max(minimum, peak * 1.1)
        let unit = pow(10, floor(log10(target)))
        return ([1.0, 2, 4, 5, 10].first { $0 * unit >= target } ?? 10) * unit
    }

    private func tokenLabel(_ tokens: Int64?) -> String {
        guard let tokens else { return "—" }
        return tokens == 0 ? "0" : tokens.millionTokenNumber
    }
    private func percentLabel(_ day: MorningQuota) -> String {
        day.percent.map { "\($0)%" + (day.partial ? "*" : "") } ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("使用比例（%）")
                Spacer()
                Text("● Token（M）").foregroundStyle(UsagePalette.blue)
            }.font(.caption2)
            if let selected {
                graph
                HStack(spacing: 8) {
                    Text(Self.date.string(from: selected.start) + (selected.isInProgress ? " · 进行中" : ""))
                        .fontWeight(.semibold)
                    if selected.segments.compactMap(\.cycle).count > 1 {
                        Text("重置 \(selected.segments.compactMap(\.cycle).count - 1) 次")
                    }
                    Text(selected.sample.map { "剩余 \($0.remaining)%" } ?? "剩余 —")
                    Spacer()
                    Text(percentLabel(selected) + " · " + tokenLabel(selected.totalTokens) + " M")
                }
                .font(.caption).monospacedDigit()
                .help(selected.sample.map { "期末余额采样于 \($0.time.beijingDateTime)" } ?? "缺少有效采样")
                details(selected)
                if let note { Text(note).font(.caption2).foregroundStyle(.secondary) }
            } else {
                Text(note ?? "正在读取额度和 Token 记录…").font(.caption)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var graph: some View {
        let left = Self.axisLimit(Double(days.compactMap(\.percent).max() ?? 0), minimum: 10)
        let right = Self.axisLimit(Double(days.compactMap(\.totalTokens).max() ?? 0) / 1e6, minimum: 1)
        return GeometryReader { geometry in
            let inset: CGFloat = 29
            let width = max(1, (geometry.size.width - 2 * inset) / CGFloat(days.count))
            let height = max(1, geometry.size.height - 40)
            let baseline = height + 23
            ZStack(alignment: .topLeading) {
                ForEach(0..<3) { tick in
                    let f = Double(tick) / 2
                    let y = baseline - height * f
                    Rectangle().fill(UsagePalette.border)
                        .frame(width: width * CGFloat(days.count), height: 1).offset(x: inset, y: y)
                    Text((left*f).formatted(.number.precision(.fractionLength(0...1))))
                        .position(x: inset/2, y: y)
                    Text((right*f).formatted(.number.precision(.fractionLength(0...1))))
                        .foregroundStyle(UsagePalette.blue).position(x: geometry.size.width-inset/2, y: y)
                }
                ForEach(days.indices, id: \.self) { i in
                    let day = days[i]
                    let x = inset + width * (CGFloat(i) + 0.5)
                    if selected?.id == day.id {
                        Rectangle().fill(Color.primary.opacity(0.045)).frame(width: width, height: baseline)
                            .offset(x: x-width/2)
                    }
                    VStack(spacing: 0) {
                        ForEach(day.segments.indices.reversed(), id: \.self) { j in
                            let row = day.segments[j]
                            if let p = row.percent, let cycle = row.cycle {
                                Rectangle().fill(Self.colors[cycle % Self.colors.count])
                                    .frame(width: min(15,width/2), height: height * Double(p)/left)
                            }
                        }
                    }.fixedSize().position(x: x, y: baseline - height * Double(day.percent ?? 0)/left/2)
                }
                Path { path in
                    var previous = false
                    for (i, day) in days.enumerated() {
                        guard let t = day.totalTokens else { previous = false; continue }
                        let point = CGPoint(x: inset + width * (CGFloat(i)+0.5), y: baseline-height*Double(t)/1e6/right)
                        if previous { path.addLine(to: point) } else { path.move(to: point) }
                        previous = true
                    }
                }.stroke(UsagePalette.blue, lineWidth: 1.8)
                ForEach(days.indices, id: \.self) { i in
                    let day = days[i]
                    let x = inset + width * (CGFloat(i)+0.5)
                    let tokenHeight = height * Double(day.totalTokens ?? 0)/1e6/right
                    if day.totalTokens != nil {
                        Circle().fill(UsagePalette.blue).frame(width: 5,height: 5)
                            .position(x: x, y: baseline-tokenHeight)
                    }
                    VStack(spacing: 0) {
                        Text(tokenLabel(day.totalTokens)).foregroundStyle(UsagePalette.blue)
                        Text(percentLabel(day))
                    }.font(.system(size: 10)).monospacedDigit()
                        .background(UsagePalette.card.opacity(0.92))
                        .position(x: x, y: baseline - max(tokenHeight, height * Double(day.percent ?? 0)/left) - 12)
                    Button { selection = day.start } label: {
                        VStack { Spacer(); Text(Self.date.string(from: day.start)) }
                            .frame(width: width, height: geometry.size.height).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(Self.date.string(from: day.start) + " 使用 " + percentLabel(day))
                        .onHover { inside in if inside { selection = day.start } }
                        .position(x: x, y: geometry.size.height/2)
                }
            }.font(.system(size: 10)).monospacedDigit()
        }.frame(minHeight: 80)
    }

    private func details(_ day: MorningQuota) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            fields("时段", "额度", "使用", "Token (M)", "估算容量 (M)")
                .foregroundStyle(.secondary)
            if day.empty {
                fields("全日无记录", "—", "0%", "0", "—")
            } else if day.segments.isEmpty {
                Text("暂无有效采样").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(day.segments.indices, id: \.self) { i in
                            let row = day.segments[i]
                            let period = Self.clock.string(from: row.start) + "–" + Self.clock.string(from: row.end)
                            let quota = row.opening.map(String.init) ?? "—"
                            let remaining = row.closing.map(String.init) ?? "—"
                            let capacity = row.capacity.map {
                                (row.carriedCapacity ? "沿用 ≈" : "≈") + ($0/1e6).formatted(.number.precision(.fractionLength(0...2)))
                            } ?? ((row.percent ?? 0) > 0 ? "数据不足" : "—")
                            fields(row.cycle == nil ? "待归属 " + period : period,
                                   row.cycle == nil ? "—" : quota + "→" + remaining,
                                   row.percent.map { "\($0)%" } ?? "—", tokenLabel(row.tokens),
                                   capacity,
                                   color: row.cycle.map { Self.colors[$0 % Self.colors.count] })
                                .help("\(row.start.beijingDateTime) → \(row.end.beijingDateTime) · " +
                                      (row.tokens.map { "\($0) Token" } ?? "Token 未知") +
                                      (row.carriedCapacity ? " · 沿用同一额度周期的容量估算" : ""))
                        }
                    }
                }.frame(height: min(CGFloat(day.segments.count)*17, 64))
                if day.partial { Text("* 仅合计已知降幅").foregroundStyle(.secondary) }
            }
        }.font(.system(size: 10)).monospacedDigit()
    }

    private func fields(_ time: String, _ balance: String, _ percent: String, _ tokens: String,
                        _ capacity: String, color: Color? = nil) -> some View {
        HStack(spacing: 3) {
            HStack(spacing: 2) {
                if let color { Circle().fill(color).frame(width: 5, height: 5) }
                Text(time)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(balance).frame(width: 43, alignment: .trailing)
            Text(percent).frame(width: 33, alignment: .trailing)
            Text(tokens).frame(width: 53, alignment: .trailing)
            Text(capacity).frame(width: 67, alignment: .trailing)
        }.lineLimit(1).minimumScaleFactor(0.75)
    }
}
