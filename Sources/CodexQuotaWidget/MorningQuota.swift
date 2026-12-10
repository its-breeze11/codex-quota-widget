import Foundation

struct QuotaSample: Equatable {
    let time: Date
    let remaining: Int
    let reset: Date?
    let windowMinutes: Int64?

    init(time: Date, window: RateLimitWindow) {
        self.time = time
        remaining = window.remainingPercent
        reset = window.resetDate
        windowMinutes = window.windowDurationMins
    }
}

enum DailyQuotaUse: Equatable {
    case measured(from: Int, to: Int)
    case noNewSample, missingSample, reset, increased

    var percent: Int? {
        guard case let .measured(from, to) = self else { return nil }
        return from - to
    }

    var detail: String {
        switch self {
        case let .measured(from, to): return "\(from)% → \(to)% · 使用 \(from - to)%"
        case .noNewSample: return "无新采样"
        case .missingSample: return "缺少有效采样"
        case .reset: return "额度周期已重置"
        case .increased: return "期末剩余额度高于期初"
        }
    }
}

struct MorningQuota: Identifiable, Equatable {
    let start: Date
    let isInProgress: Bool
    let sample: QuotaSample?
    let usage: DailyQuotaUse
    var id: Date { start }

    static let beijing = TimeZone(secondsFromGMT: 8 * 3600)!
    static func dayStarts(asOf now: Date) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = beijing
        let six = calendar.startOfDay(for: now).addingTimeInterval(6 * 3600)
        let last = six <= now ? six : six.addingTimeInterval(-86400)
        return (0..<7).reversed().map { last.addingTimeInterval(Double(-$0) * 86400) }
    }

    static func history(asOf now: Date, samples: [QuotaSample]) -> [MorningQuota] {
        let ordered = samples.filter { $0.time <= now }.sorted { $0.time < $1.time }
        var index = 0
        var previousSample: QuotaSample?
        var previousExpired = false
        var history: [MorningQuota] = []
        let starts = dayStarts(asOf: now)
        // The final boundary moves with refreshes. The seven day labels stay fixed until 06:00.
        for (offset, cutoff) in (starts + [now]).enumerated() {
            let startIndex = index
            while index < ordered.count, ordered[index].time <= cutoff { index += 1 }
            let latest = index > 0 ? ordered[index - 1] : nil
            let expired = latest.map { sample in
                if let reset = sample.reset, reset <= cutoff { return true }
                // A later observation can establish that a new window began during sleep.
                if index < ordered.count, let priorEnd = sample.reset,
                   let nextEnd = ordered[index].reset, abs(nextEnd.timeIntervalSince(priorEnd)) > 1,
                   let minutes = ordered[index].windowMinutes, minutes == sample.windowMinutes, minutes > 0 {
                    let start = nextEnd.addingTimeInterval(-Double(minutes) * 60)
                    return sample.time < start && start <= cutoff
                }
                return false
            } ?? false
            let current = expired ? nil : latest
            if offset > 0 {
                let usage: DailyQuotaUse
                if expired || previousExpired { usage = .reset }
                else if let previousSample, let current {
                    usage = dailyUse(from: previousSample, to: current, observations: ordered[startIndex..<index])
                } else { usage = .missingSample }
                history.append(MorningQuota(start: starts[offset - 1], isInProgress: offset == starts.count,
                                            sample: current, usage: usage))
            }
            previousSample = current
            previousExpired = expired
        }
        return history
    }

    private static func dailyUse(from first: QuotaSample, to last: QuotaSample,
                                 observations: ArraySlice<QuotaSample>) -> DailyQuotaUse {
        guard first.time != last.time else { return .noNewSample }
        var reset = first.reset
        // The same reported reset deadline can alternate between adjacent Unix seconds.
        for sample in observations {
            if let reset {
                if sample.time >= reset { return .reset }
                if let end = sample.reset, abs(end.timeIntervalSince(reset)) > 1 { return .reset }
            } else {
                reset = sample.reset
            }
        }
        return last.remaining > first.remaining ? .increased : .measured(from: first.remaining, to: last.remaining)
    }
}
