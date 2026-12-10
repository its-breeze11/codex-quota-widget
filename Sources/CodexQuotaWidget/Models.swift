import Foundation

struct CreditsSnapshot: Codable, Equatable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String?
}

struct RateLimitWindow: Codable, Equatable {
    let usedPercent: Int
    let windowDurationMins: Int64?
    let resetsAt: Int64?

    var remainingPercent: Int {
        100 - min(100, max(0, usedPercent))
    }

    var resetDate: Date? {
        resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

/// 额度重置时间的分钟级倒计时文案，纯本地计算，由界面按分钟节拍驱动。
enum ResetCountdownFormatter {
    static func string(resetDate: Date, now: Date) -> String {
        let remaining = resetDate.timeIntervalSince(now)
        guard remaining > 0 else { return "重置中" }
        // 分钟粒度向下取整；不足 1 分钟按 1 分钟显示，避免出现 "0 分后重置"。
        let totalMinutes = max(1, Int(remaining / 60))
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            return "\(days) 天 \(hours) 时 \(minutes) 分后重置"
        }
        if hours > 0 {
            return "\(hours) 时 \(minutes) 分后重置"
        }
        return "\(minutes) 分后重置"
    }
}

struct RateLimitSnapshot: Codable, Equatable, Identifiable {
    let limitId: String?
    let limitName: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    let credits: CreditsSnapshot?
    let planType: String?
    let rateLimitReachedType: String?

    var id: String { limitId ?? limitName ?? "default" }

    var displayName: String {
        if let limitName, !limitName.isEmpty { return limitName }
        if limitId == "codex" { return "Codex" }
        return limitId ?? "Codex"
    }
}

struct ResetCredit: Codable, Equatable, Identifiable {
    let id: String
    let resetType: String
    let status: String
    let grantedAt: Int64
    let expiresAt: Int64?
    let title: String?
    let description: String?

    var expirationDate: Date? {
        expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

struct ResetCreditsSummary: Codable, Equatable {
    let availableCount: Int
    let credits: [ResetCredit]?
}

enum ResetCreditsPresentation {
    static func countText(_ summary: ResetCreditsSummary?) -> String {
        guard let summary, summary.availableCount >= 0 else { return "可用次数未知" }
        return "可用 \(summary.availableCount) 次"
    }

    static func emptyDetailsText(_ summary: ResetCreditsSummary?) -> String {
        guard let summary else { return "服务端未提供重置券信息" }
        guard summary.availableCount >= 0 else { return "服务端返回的重置次数无效" }
        return summary.availableCount > 0 ? "可用次数已返回，券明细暂未提供" : "当前没有可用重置券"
    }
}

struct RateLimitsResponse: Codable, Equatable {
    let rateLimits: RateLimitSnapshot
    let rateLimitsByLimitId: [String: RateLimitSnapshot]?
    let rateLimitResetCredits: ResetCreditsSummary?

    var orderedBuckets: [RateLimitSnapshot] {
        let values: [RateLimitSnapshot]
        if let rateLimitsByLimitId, !rateLimitsByLimitId.isEmpty {
            values = Array(rateLimitsByLimitId.values)
        } else {
            values = [rateLimits]
        }
        return values.sorted {
            if ($0.limitId == "codex") != ($1.limitId == "codex") {
                return $0.limitId == "codex"
            }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    var primaryDisplayBuckets: [RateLimitSnapshot] {
        let primaryBuckets = orderedBuckets.filter { $0.limitId == "codex" }
        if !primaryBuckets.isEmpty { return primaryBuckets }
        // Preserve the legacy unnamed default; an explicit other ID is not
        // evidence of the global Codex quota and must not masquerade as it.
        return rateLimits.limitId == nil || rateLimits.limitId == "codex" ? [rateLimits] : []
    }

    var primaryRemainingPercent: Int? {
        primaryDisplayBuckets.first?.primary?.remainingPercent
    }
}

struct AccountTokenUsageSummary: Codable, Equatable {
    let lifetimeTokens: Int64?
    let peakDailyTokens: Int64?
    let longestRunningTurnSec: Int64?
    let currentStreakDays: Int64?
    let longestStreakDays: Int64?
}

struct DailyUsageBucket: Codable, Equatable, Identifiable {
    let startDate: String
    let tokens: Int64

    var id: String { startDate }

    init(startDate: String, tokens: Int64) {
        self.startDate = startDate
        self.tokens = tokens
    }

    private enum CodingKeys: String, CodingKey { case startDate, tokens }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(startDate: try container.decode(String.self, forKey: .startDate),
                  tokens: try container.decode(Int64.self, forKey: .tokens))
        guard isValid else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Invalid daily usage bucket."))
        }
    }

    var date: Date? { Self.utcDate(for: startDate) }

    var isValid: Bool { tokens >= 0 && date != nil }

    static func utcDayKey(for date: Date = .now) -> String {
        dateFormatter.string(from: date)
    }

    static func utcDate(for dayKey: String) -> Date? {
        guard let date = dateFormatter.date(from: dayKey), dateFormatter.string(from: date) == dayKey else { return nil }
        return date
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

struct UsageWindowCalculation: Equatable {
    let dayCount: Int
    let startDate: String?
    let endDate: String?
    let buckets: [DailyUsageBucket]

    var totalTokens: Int64? {
        var total: Int64 = 0
        for bucket in buckets {
            guard bucket.tokens >= 0 else { return nil }
            let (next, overflow) = total.addingReportingOverflow(bucket.tokens)
            guard !overflow else { return nil }
            total = next
        }
        return total
    }
}

enum UsageRollingWindow {
    static func calculate(days: Int, from history: [DailyUsageBucket]) -> UsageWindowCalculation {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard
            days > 0,
            let latestDate = history.compactMap(\.date).max(),
            let lowerBound = calendar.date(
                byAdding: .day,
                value: -(days - 1),
                to: latestDate
            )
        else {
            return UsageWindowCalculation(
                dayCount: days,
                startDate: nil,
                endDate: nil,
                buckets: []
            )
        }

        let buckets = history
            .filter { bucket in
                guard let date = bucket.date else { return false }
                return date >= lowerBound && date <= latestDate
            }
            .sorted { $0.startDate < $1.startDate }

        return UsageWindowCalculation(
            dayCount: days,
            startDate: DailyUsageBucket.utcDayKey(for: lowerBound),
            endDate: DailyUsageBucket.utcDayKey(for: latestDate),
            buckets: buckets
        )
    }
}

enum UsageArchivePolicy {
    static func completedBuckets(
        from codexHistory: [DailyUsageBucket],
        currentDay: String,
        recentDays: Int? = nil
    ) -> [DailyUsageBucket] {
        let completed = codexHistory.filter { $0.startDate < currentDay }
        guard
            let recentDays,
            recentDays > 0,
            let currentDate = DailyUsageBucket.utcDate(for: currentDay)
        else {
            return completed
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let lowerBound = calendar.date(
                byAdding: .day,
                value: -recentDays,
                to: currentDate
        ) else {
            return completed
        }

        return completed.filter { bucket in
            guard let date = bucket.date else { return false }
            return date >= lowerBound
        }
    }

    static func displayedHistory(
        archive: [DailyUsageBucket],
        codexHistory: [DailyUsageBucket],
        currentDay: String
    ) -> [DailyUsageBucket] {
        let archivedDays = archive.filter { $0.startDate < currentDay }
        let liveCurrentDay = codexHistory.filter { $0.startDate == currentDay }
        return (archivedDays + liveCurrentDay).sorted { $0.startDate < $1.startDate }
    }

    static func repairBuckets(
        archive: [DailyUsageBucket],
        codexHistory: [DailyUsageBucket],
        currentDay: String,
        recentDays: Int? = nil
    ) -> [DailyUsageBucket] {
        let archivedTokens = archive.reduce(into: [String: Int64]()) { values, bucket in
            values[bucket.startDate] = bucket.tokens
        }
        return completedBuckets(
            from: codexHistory,
            currentDay: currentDay,
            recentDays: recentDays
        ).filter {
            archivedTokens[$0.startDate] != $0.tokens
        }
    }
}

enum ArchiveVerificationStatus: Equatable {
    case idle
    case verifying
    case completed(checkedDays: Int, repairedDays: Int)
    case failed(String)
}

struct TokenUsageResponse: Codable, Equatable {
    let summary: AccountTokenUsageSummary
    let dailyUsageBuckets: [DailyUsageBucket]?
}

struct DashboardSnapshot: Equatable {
    let rateLimits: RateLimitsResponse
    let usage: TokenUsageResponse
    let fetchedAt: Date
    let quotaSampledAt: Date
}

extension Int64 {
    var millionTokenCount: String {
        millionTokenNumber + "M"
    }

    var millionTokenNumber: String {
        let millions = Double(self) / 1_000_000
        let magnitude = abs(millions)
        if magnitude >= 100 {
            return String(format: "%.0f", millions)
        }
        if magnitude >= 10 {
            return String(format: "%.1f", millions)
        }
        return String(format: "%.2f", millions)
    }
}

extension Date {
    /// 固定东八区（UTC+8）、精确到秒的时刻，如 `2026-09-28 14:30:45`，不受系统时区影响。
    var beijingDateTime: String {
        Self.beijingDateTimeFormatter.string(from: self)
    }

    private static let beijingDateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}
