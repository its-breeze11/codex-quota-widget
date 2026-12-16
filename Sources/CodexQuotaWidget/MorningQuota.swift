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

struct QuotaSegment: Equatable {
    let start: Date
    let end: Date
    let cycle: Int? // Index within the displayed day, used for the bar color.
    enum CycleID: Hashable {
        case deadline(Date)
        case firstSample(Date)
    }
    var cycleID: CycleID? = nil
    let opening: Int?
    let closing: Int?
    let percent: Int?
    let tokens: Int64?
    var partial: Bool
    var capacity: Double?
    var carriedCapacity = false
}

struct MorningQuota: Identifiable, Equatable {
    let start: Date
    let isInProgress: Bool
    let sample: QuotaSample?
    private(set) var segments: [QuotaSegment]
    let totalTokens: Int64?
    let percent: Int?
    let partial: Bool
    let resetCount: Int
    let empty: Bool
    var id: Date { start }

    static let beijing = TimeZone(secondsFromGMT: 8 * 3600)!
    static func dayStarts(asOf now: Date) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = beijing
        let six = calendar.startOfDay(for: now).addingTimeInterval(6 * 3600)
        let last = six <= now ? six : six.addingTimeInterval(-86400)
        return (0..<7).reversed().map { last.addingTimeInterval(Double(-$0) * 86400) }
    }

    private struct Cycle {
        var samples: [QuotaSample]
        var deadline: Date?
        var first: QuotaSample { samples[0] }
        var last: QuotaSample { samples[samples.count - 1] }
    }

    private struct Transition {
        let oldEnd: Date
        let newStart: Date
        let full: Bool
        let exact: Bool
        let inferredStart: Date?
        let missingCycles: Bool

        var boundary: Date {
            // An exact deadline takes precedence over the one-second clock tolerance.
            exact ? oldEnd : min(inferredStart ?? newStart, newStart)
        }

        init(old: Cycle, new: Cycle) {
            let length = new.first.windowMinutes
            // A full window's deadline can keep moving after the reset was observed.
            let initialDeadline = new.first.reset ?? new.deadline
            let inferred = length.flatMap { minutes in
                minutes > 0 ? initialDeadline?.addingTimeInterval(-Double(minutes) * 60) : nil
            }
            let plausible = inferred.map {
                $0 >= old.last.time.addingTimeInterval(-1) && $0 <= new.first.time.addingTimeInterval(1)
            } ?? false
            let sameWindow = length != nil && length == old.last.windowMinutes
            inferredStart = sameWindow && plausible ? inferred : nil
            exact = sameWindow && plausible && old.deadline.map { oldEnd in
                inferred.map { abs($0.timeIntervalSince(oldEnd)) <= 1 } == true &&
                    old.last.time < oldEnd && oldEnd <= new.first.time
            } == true
            oldEnd = exact ? old.deadline! : old.last.time
            newStart = exact ? oldEnd : new.first.time
            let oldExpired = old.deadline.map { $0 <= new.first.time } ?? false
            full = new.first.remaining == 100 || (sameWindow && plausible &&
                (oldExpired || (new.samples.count > 1 && new.first.remaining > old.last.remaining)))
            missingCycles = length.map { minutes in
                minutes > 0 && new.first.time.timeIntervalSince(old.last.time) >= Double(minutes) * 60
            } ?? false
        }
    }

    private static func cycles(_ ordered: [QuotaSample]) -> [Cycle] {
        var result: [Cycle] = []
        for sample in ordered {
            // Late token_count messages can repeat the expired window, even after its deadline.
            if let end = sample.reset, sample.time >= end { continue }
            if let lastIndex = result.indices.last {
                let changed = result[lastIndex].deadline.map { end in
                    sample.time >= end || sample.reset.map { abs($0.timeIntervalSince(end)) > 1 } == true
                } ?? false
                if !changed {
                    result[lastIndex].samples.append(sample)
                    if result[lastIndex].deadline == nil { result[lastIndex].deadline = sample.reset }
                    continue
                }
                // A solitary changed deadline followed by the original, still-live
                // window is a contradictory observation, not two resets.
                if result[lastIndex].samples.count == 1, result.count >= 2,
                   let older = result[result.count - 2].deadline, let end = sample.reset,
                   sample.time < older, abs(end.timeIntervalSince(older)) <= 1 {
                    result.removeLast()
                    result[result.count - 1].samples.append(sample)
                    continue
                }
                // While idle, the reported deadline can advance with each poll, then
                // settle on first use. A deadline change alone doesn't reset the balance.
                let previous = result[lastIndex].last
                if let deadline = result[lastIndex].deadline, sample.time < deadline,
                   let updated = sample.reset, sample.windowMinutes == previous.windowMinutes,
                   sample.remaining <= previous.remaining {
                    result[lastIndex].deadline = updated
                    result[lastIndex].samples.append(sample)
                    continue
                }
            }
            result.append(Cycle(samples: [sample], deadline: sample.reset))
        }
        return result
    }

    static func history(asOf now: Date, samples: [QuotaSample], tokens: [TokenObservation]?,
                        quotaComplete: Bool = true, previous: [MorningQuota] = []) -> [MorningQuota] {
        let ordered = samples.filter { $0.time <= now }.sorted { $0.time < $1.time }
        let cycles = cycles(ordered)
        let changes = zip(cycles, cycles.dropFirst()).map { Transition(old: $0, new: $1) }
        let starts = dayStarts(asOf: now)
        var days = starts.enumerated().map { index, start in
            let live = index == starts.count - 1
            let end = live ? now : starts[index + 1]
            let period = Period(start: start, end: end, live: live)
            let dayTokens = tokens?.filter { period.contains($0.date) }
            let observations = ordered.contains { period.contains($0.time) }
            let empty = quotaComplete && !live && !observations && dayTokens?.isEmpty == true
            var segments: [QuotaSegment] = []
            var consumed = Set<Int>()
            var sample: QuotaSample?
            var ordinal = 0
            var incomplete = !quotaComplete
            for (i, cycle) in cycles.enumerated() {
                let entry = i > 0 ? changes[i - 1] : nil
                let exit = i < changes.count ? changes[i] : nil
                // At a known reset instant the new cycle owns the boundary itself.
                // At an observed transition the last old sample still belongs to the old cycle.
                let low = max(start, entry?.oldEnd ?? start)
                let high = min(end, exit?.oldEnd ?? cycle.deadline ?? end)
                if let entry, entry.missingCycles, entry.oldEnd < end, entry.newStart > start {
                    incomplete = true
                }
                let oldSampleAtStart = exit.map { !$0.exact && $0.oldEnd == start } == true
                guard low <= high, high > start || oldSampleAtStart || (live && end == start),
                      low < end || live else { continue }
                // A continuing cycle can close on the next 06:00 reading.
                // A new cycle beginning there belongs only to the new day.
                let boundary = entry?.boundary
                let startsNextDay = !live && cycle.first.time == end && (boundary ?? end) >= end
                let visible = cycle.samples.prefix { $0.time <= high && !startsNextDay }
                let before = visible.last { $0.time <= start }
                let last = visible.last
                let resetInDay = entry.map { change in
                    guard let boundary, period.contains(boundary) else { return false }
                    return change.exact || change.oldEnd >= start || change.inferredStart != nil
                } ?? false
                let opening = resetInDay && entry?.full == true ? 100 : (before ?? visible.first)?.remaining
                let distinct = resetInDay && entry?.full == true || last?.time != (before ?? visible.first)?.time
                let delta = opening.flatMap { a in last.flatMap { b in a >= b.remaining && distinct ? a - b.remaining : nil } }
                let records = dayTokens?.enumerated().filter { item in
                    let t = item.element.date
                    guard t >= low && t <= high else { return false }
                    if let entry, !entry.exact && t == entry.oldEnd { return false }
                    if entry == nil, before == nil, t < cycle.first.time { return false }
                    if let exit, exit.exact && t == exit.oldEnd { return false }
                    if exit == nil, t == cycle.deadline { return false }
                    return true
                }
                // A gap may contain real responses before the first sample of
                // the next window. Retain those, but never invent an empty segment.
                if visible.isEmpty && records?.isEmpty != false { continue }
                records?.forEach { consumed.insert($0.offset) }
                let amount = sum(records?.map(\.element))
                let incompleteStart = before == nil && !(resetInDay && entry?.full == true)
                let unresolvedEnd = exit == nil && cycle.deadline.map { $0 <= end } == true
                let partial = incompleteStart || unresolvedEnd || delta == nil
                var capacity: Double?
                if let delta, delta > 0, let amount, amount > 0 {
                    capacity = Double(amount) * 100 / Double(delta)
                }
                let id = cycle.deadline.map(QuotaSegment.CycleID.deadline) ?? .firstSample(cycle.first.time)
                segments.append(QuotaSegment(start: low, end: high, cycle: ordinal, cycleID: id,
                                             opening: opening, closing: last?.remaining,
                                             percent: delta, tokens: amount, partial: partial, capacity: capacity))
                ordinal += 1
                if high == end, !unresolvedEnd,
                   !(exit.map { $0.exact && $0.oldEnd == end } ?? false) { sample = last }
            }
            if let dayTokens {
                let rest = dayTokens.enumerated().filter { !consumed.contains($0.offset) }.map(\.element)
                if let first = rest.first {
                    let times = rest.map(\.date)
                    segments.append(unassigned(times.min() ?? first.date, times.max() ?? first.date, rest))
                }
            }
            segments.sort { $0.start < $1.start }
            let parts = segments.compactMap(\.percent)
            let resets = changes.filter { !$0.missingCycles && period.contains($0.boundary) }.count
            incomplete = incomplete || segments.contains { $0.cycle != nil && $0.partial }
            return MorningQuota(start: start, isInProgress: live, sample: sample,
                                segments: empty ? [] : segments, totalTokens: sum(dayTokens),
                                percent: empty ? 0 : parts.isEmpty ? nil : parts.reduce(0,+),
                                partial: !empty && incomplete, resetCount: empty ? 0 : resets, empty: empty)
        }
        // Retain the last usable estimate through a failed log refresh. Prefer
        // estimates recomputed from current logs whenever the cycle has any.
        let current = Dictionary(grouping: days.flatMap(\.segments).filter { $0.capacity != nil }, by: \.cycleID)
        let cached = Dictionary(grouping: previous.flatMap(\.segments).filter { $0.capacity != nil && $0.end <= now }, by: \.cycleID)
        for d in days.indices {
            for i in days[d].segments.indices {
                let row = days[d].segments[i]
                guard let id = row.cycleID, (row.percent ?? 0) > 0, row.capacity == nil,
                      let candidates = current[id] ?? cached[id] else { continue }
                let reference = candidates.last { $0.end <= row.end } ?? candidates.first
                days[d].segments[i].capacity = reference?.capacity
                days[d].segments[i].carriedCapacity = true
            }
        }
        return days
    }

    private struct Period {
        let start: Date
        let end: Date
        let live: Bool
        func contains(_ time: Date) -> Bool { time >= start && (live ? time <= end : time < end) }
    }

    private static func sum(_ records: [TokenObservation]?) -> Int64? {
        guard let records else { return nil }
        return records.reduce(Optional(Int64(0))) { total, record in
            guard let total, let amount = record.tokens else { return nil }
            let (next, overflow) = total.addingReportingOverflow(amount)
            return overflow ? nil : next
        }
    }

    private static func unassigned(_ start: Date, _ end: Date, _ events: [TokenObservation]?) -> QuotaSegment {
        QuotaSegment(start: start, end: end, cycle: nil, opening: nil, closing: nil,
                     percent: nil, tokens: sum(events), partial: true, capacity: nil)
    }
}
