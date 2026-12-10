import Foundation
import XCTest
@testable import CodexQuotaWidget

final class MorningQuotaTests: XCTestCase {
    private let six = ISO8601DateFormatter().date(from: "2031-01-02T06:00:00+08:00")!
    private func sample(_ seconds: Double, _ used: Int, expires: Double? = nil) -> QuotaSample {
        QuotaSample(time: six.addingTimeInterval(seconds), window: RateLimitWindow(
            usedPercent: used, windowDurationMins: 10080,
            resetsAt: expires.map { Int64(six.addingTimeInterval($0).timeIntervalSince1970) }))
    }

    func testCutoffUsesExactBoundaryAndNeverUsesLaterBalance() {
        let exact = sample(0, 22)
        let history = MorningQuota.history(asOf: six.addingTimeInterval(60),
                                          samples: [sample(1, 50), sample(-60, 10), exact])
        XCTAssertEqual(history.count, 7)
        XCTAssertEqual(history[5].start, six.addingTimeInterval(-86400))
        XCTAssertEqual(history[5].sample, exact)
        XCTAssertEqual(history[6].start, six)
        XCTAssertEqual(history[6].sample, sample(1, 50))
        XCTAssertEqual(history[6].usage, .measured(from: 78, to: 50))
        XCTAssertEqual(MorningQuota.dayStarts(asOf: six.addingTimeInterval(-1)).last, six.addingTimeInterval(-86400))
    }

    func testCarryAndResetBoundaries() {
        let earlier = sample(-2 * 86400, 20)
        let carried = MorningQuota.history(asOf: six, samples: [earlier])
        XCTAssertEqual(carried.suffix(3).compactMap(\.sample), [earlier, earlier, earlier])
        XCTAssertNil(MorningQuota.history(asOf: six, samples: [sample(-60, 30, expires: 0)]).last?.sample)
        let previous = sample(-60, 30, expires: 86400)
        let afterReset = sample(60, 1, expires: 7 * 86400 - 30)
        XCTAssertNil(MorningQuota.history(asOf: afterReset.time, samples: [previous, afterReset])[5].sample)
        XCTAssertEqual(MorningQuota.history(asOf: six, samples: [previous, afterReset]).last?.sample, previous)
    }

    func testSevenBarsIncludeTheFirstDaysBaseline() {
        let baseline = sample(-6 * 86400, 12)
        let firstDay = sample(-5 * 86400, 21)
        let points = MorningQuota.history(asOf: six, samples: [baseline, firstDay])
        XCTAssertEqual(points.count, 7)
        XCTAssertEqual(points.first?.usage, .measured(from: 88, to: 79))
        XCTAssertEqual(points.last?.usage, .noNewSample)
    }

    func testDailyUseAcrossCutoffsAndReset() {
        func usage(_ samples: [QuotaSample]) -> DailyQuotaUse? {
            MorningQuota.history(asOf: six, samples: samples)[5].usage
        }
        let first = sample(-86400, 50, expires: 86400)
        XCTAssertEqual(usage([first]), .noNewSample)
        XCTAssertEqual(usage([sample(0, 69)]), .missingSample)
        XCTAssertEqual(usage([first, sample(0, 50, expires: 86400)]), .measured(from: 50, to: 50))
        XCTAssertEqual(usage([first, sample(0, 42, expires: 86400)]), .increased)
        XCTAssertEqual(usage([first, sample(-600, 62, expires: 86401), sample(-60, 61, expires: 86400),
                              sample(0, 69, expires: 86400)]), .measured(from: 50, to: 31))
        XCTAssertEqual(usage([first, sample(0, 69, expires: 604790)]), .reset)
        XCTAssertEqual(usage([sample(-86400, 50, expires: -30), sample(0, 69)]), .reset)
    }

    func testLiveDayRollsIntoHistoryAtSixAndIgnoresFutureSamples() {
        let day = 86400.0
        let opening = sample(-day, 50)
        let overnight = sample(-1, 69)
        let latest = sample(300, 76)
        let samples = [opening, overnight, latest, sample(400, 99)]
        let early = MorningQuota.history(asOf: overnight.time, samples: samples)
        XCTAssertEqual(early.last?.start, six.addingTimeInterval(-day))
        XCTAssertEqual(early.last?.isInProgress, true)
        XCTAssertEqual(early.last?.usage, .measured(from: 50, to: 31))
        let atSix = MorningQuota.history(asOf: six, samples: samples)
        XCTAssertEqual(atSix[5].usage, early.last?.usage)
        XCTAssertEqual(atSix[5].isInProgress, false)
        XCTAssertEqual(atSix[6].usage, .noNewSample)
        let live = MorningQuota.history(asOf: latest.time, samples: samples)
        XCTAssertEqual(live[5], atSix[5])
        XCTAssertEqual(live[6].usage, .measured(from: 31, to: 24))
        XCTAssertEqual(live[6].sample, latest)
    }

    func testLiveResetKeepsLatestBalanceAndSuppressesUsage() {
        let before = sample(-10, 86, expires: 120)
        let after = sample(130, 1, expires: 604920)
        let points = MorningQuota.history(asOf: after.time, samples: [before, after])
        XCTAssertEqual(points.last?.sample, after)
        XCTAssertEqual(points.last?.usage, .reset)
    }

    func testLogBackfillUsesCodexPrimaryAndBothDirectories() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func event(_ time: String, _ id: String, _ used: Int) -> String {
            #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"\#(id)","primary":{"used_percent":\#(used),"window_minutes":10080},"secondary":{"used_percent":1}}}}"#
        }
        let records = [
            ("sessions", [event("2031-01-01T22:01:00Z", "codex", 99)]),
            ("archived_sessions", [event("2031-01-01T21:58:00.123Z", "codex", 27),
                                   event("2031-01-01T21:59:00Z", "other", 1)])
        ]
        for (name, lines) in records {
            let directory = home.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(lines.joined(separator: "\n").utf8).write(to: directory.appendingPathComponent("sample.jsonl"))
        }
        let samples = try QuotaLogReader.samples(since: six.addingTimeInterval(-86400), in: home)
        let url = home.appendingPathComponent("local.sqlite")
        let store = try UsageStore(databaseURL: url)
        try await store.saveQuota(samples)
        try await store.saveQuota(samples)
        let reopened = try UsageStore(databaseURL: url)
        let history = try await reopened.quotaHistory(asOf: six.addingTimeInterval(120))
        XCTAssertEqual(history.last?.sample?.remaining, 1)
        XCTAssertEqual(history.last?.usage, .measured(from: 73, to: 1))
        XCTAssertEqual(history[5].sample.map { Int(($0.time.timeIntervalSince(six) * 1000).rounded()) }, -119877)
    }
}
