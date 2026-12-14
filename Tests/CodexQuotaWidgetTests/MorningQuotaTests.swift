import Foundation
import XCTest
@testable import CodexQuotaWidget

final class MorningQuotaTests: XCTestCase {
    private let six = ISO8601DateFormatter().date(from: "2031-01-02T06:00:00+08:00")!
    private func sample(_ sec: Double, _ remaining: Int, _ due: Double? = nil) -> QuotaSample {
        QuotaSample(time: six.addingTimeInterval(sec), window: RateLimitWindow(
            usedPercent: 100 - remaining, windowDurationMins: 10080,
            resetsAt: due.map { Int64(six.addingTimeInterval($0).timeIntervalSince1970) }))
    }
    private func token(_ sec: Double, _ amount: Int64?) -> TokenObservation {
        TokenObservation(date: six.addingTimeInterval(sec), tokens: amount)
    }
    private func days(_ samples: [QuotaSample], _ tokens: [TokenObservation]?, at sec: Double = 600) -> [MorningQuota] {
        MorningQuota.history(asOf: six.addingTimeInterval(sec), samples: samples, tokens: tokens)
    }

    func testRollingFullDeadlineKeepsFirstTokensAndCapacityTogether() {
        let entries = [sample(-60, 100, 604740), sample(40, 100, 604840),
                       sample(190, 100, 604990), sample(230, 100, 605010),
                       sample(300, 99, 605020), sample(420, 99, 605020)]
        let idle = days(entries, [], at: 190)[6]
        XCTAssertEqual(idle.segments.count, 1)
        XCTAssertEqual(idle.percent, 0)
        let day = days(entries, [token(210, 3), token(240, 7)])[6]
        XCTAssertEqual(day.segments.map(\.tokens), [10])
        XCTAssertEqual(day.segments.first?.start, six)
        XCTAssertEqual(day.percent, 1)
        XCTAssertEqual(day.segments.first?.capacity, 1000)
    }

    func testRollingDeadlineRetainsNaturalResetBoundary() {
        let entries = [sample(0, 80, 120), sample(90, 70, 120),
                       sample(125, 100, 604920), sample(250, 100, 605050),
                       sample(310, 95, 605080)]
        let day = days(entries, [token(110, 30), token(120, 5), token(290, 10)])[6]
        XCTAssertEqual(day.segments.map(\.tokens), [30, 15])
        XCTAssertEqual(day.segments.map(\.percent), [10, 5])
        XCTAssertEqual(day.segments.first?.end, six.addingTimeInterval(120))
    }

    func testChangedDeadlineNeedsRecoveryBeforeExpiry() {
        let entries = [sample(0, 80, 3000), sample(100, 78, 3030),
                       sample(180, 78, 3040), sample(230, 100, 605020),
                       sample(300, 100, 605100), sample(400, 95, 605100)]
        let day = days(entries, [token(70, 20), token(210, 10), token(350, 40)])[6]
        XCTAssertEqual(day.segments.map(\.tokens), [20, 50])
        XCTAssertEqual(day.segments.map(\.percent), [2, 5])
    }

    func testGapConservesTokensAndIgnoresStaleAndFutureObservations() {
        let entries = [sample(-5, 78, 180), sample(170, 67, 180), sample(190, 67, 180),
                       sample(220, 100, 604995), sample(500, 95, 604995), sample(700, 80, 604995)]
        let result = days(entries, [token(170, 11), token(190, 3), token(220, 7), token(700, 100)])[6]
        XCTAssertEqual(result.percent, 16)
        XCTAssertEqual(result.totalTokens, 21)
        XCTAssertEqual(result.segments.map(\.tokens), [11,10])
        XCTAssertEqual(result.segments.map(\.percent), [11,5])
        XCTAssertEqual(result.segments.map(\.capacity), [100,200])
        XCTAssertEqual(result.segments[0].end, six.addingTimeInterval(170))
        XCTAssertEqual(result.sample?.remaining, 95)
    }

    func testMultipleExactResetsCanExceedOneHundred() {
        let entries = [sample(0, 90, 100),sample(70, 10, 101),
                       sample(110, 100, 604900),sample(180, 60, 604900),
                       sample(220, 100, 605000),sample(500, 90, 605000)]
        let result = days(entries, [token(60,400),token(100,200),token(220,50)])[6]
        XCTAssertEqual(result.percent, 130)
        XCTAssertEqual(result.segments.compactMap(\.percent), [80,40,10])
        XCTAssertEqual(result.segments.compactMap(\.tokens), [400,200,50])
        XCTAssertEqual(result.segments.filter { $0.cycle == nil }.count, 0)
        XCTAssertEqual(result.segments.first?.capacity, 500)
    }

    func testSixOClockRollsOverAndBoundaryTokenBelongsToNewDay() {
        let events = [sample(-86400, 50),sample(-1, 31), sample(300, 24)]
        let totals = [token(-1, 150),token(0, 7)]
        let previous = days(events, totals, at: -1)
        let current = days(events, totals)
        XCTAssertEqual(previous.count, 7)
        XCTAssertEqual(previous[6].start, six.addingTimeInterval(-86400))
        XCTAssertEqual(previous[6].percent, 19)
        XCTAssertEqual(current[5].percent, 19)
        XCTAssertEqual(current[5].totalTokens, 150)
        XCTAssertEqual(current[6].start, six)
        XCTAssertEqual(current[6].percent, 7)
        XCTAssertEqual(current[6].totalTokens, 7)
        XCTAssertEqual(current[6].isInProgress, true)
    }

    func testResetAtDayStartNeverTransfersNewCycleUsageToYesterday() {
        let events = [sample(-86400,40,0),sample(-60,30,0),sample(15,96,604800), sample(240,90,604800)]
        let result = days(events,[token(-70,40),token(0,30),token(200,20)])
        XCTAssertEqual(result[5].percent,10)
        XCTAssertEqual(result[5].totalTokens,40)
        XCTAssertEqual(result[6].percent,10)
        XCTAssertEqual(result[6].segments.compactMap(\.tokens),[50])
    }

    func testEmptyUnknownAndZeroDropAreDistinct() {
        XCTAssertEqual(days([],[])[5].empty,true)
        XCTAssertEqual(days([],[])[5].percent,0)
        XCTAssertNil(days([],nil)[5].totalTokens)
        XCTAssertNil(days([],nil)[5].percent)
        let noQuota = days([], [token(10,50)])[6]
        XCTAssertEqual(noQuota.totalTokens,50)
        XCTAssertNil(noQuota.percent)
        let flat = days([sample(0,90),sample(100,90)],[token(10,50)])[6]
        XCTAssertEqual(flat.percent,0)
        XCTAssertEqual(flat.totalTokens,50)
        XCTAssertNil(flat.segments.first?.capacity)
        let invalid = days([sample(0,90),sample(100,80)],[token(10,nil)])[6]
        XCTAssertEqual(invalid.percent,10)
        XCTAssertNil(invalid.totalTokens)
        XCTAssertNil(invalid.segments.first?.capacity)
    }

    func testMissingOpeningAndTransientDeadlineDoNotInventFullReset() {
        let partial = days([sample(100,90),sample(200,80)],[token(110,50)])[6]
        XCTAssertEqual(partial.percent,10)
        XCTAssertEqual(partial.partial,true)
        XCTAssertEqual(partial.segments.last?.capacity,500)
        let deadlineJitter = days([sample(0,90,1000), sample(90,89,1001), sample(110,100,604900),
                                   sample(120,88,1000),sample(200,80,1000)], [token(150,50)])[6]
        XCTAssertEqual(deadlineJitter.percent,10)
        XCTAssertEqual(deadlineJitter.segments.count,1)
        XCTAssertEqual(deadlineJitter.segments[0].capacity,500)
    }

    func testTwoResetGapsAssignEachResponseToItsFollowingCycle() {
        let entries = [sample(0,90,5000), sample(100,80,5000),
                       sample(200,100,604950), sample(300,70,604950),
                       sample(400,100,605150), sample(500,80,605150)]
        let day = days(entries, [token(100,10), token(101,15), token(200,20),
                                 token(300,25), token(301,30), token(450,50)])[6]
        XCTAssertEqual(day.segments.map(\.tokens), [10,60,80])
        XCTAssertEqual(day.segments.map(\.percent), [10,30,20])
        XCTAssertEqual(day.segments.map(\.capacity), [100,200,400])
        XCTAssertEqual(day.totalTokens,150)
    }

    func testGapSpanningSixPreservesEachTokenDay() {
        let entries = [sample(-200,80,5000), sample(-30,70,5000),
                       sample(20,100,604810), sample(100,90,604810)]
        let result = days(entries, [token(-30,10),token(-20,5),token(0,7),token(20,8)])
        XCTAssertEqual(result[5].segments.map(\.tokens),[10,5])
        XCTAssertEqual(result[5].segments.compactMap(\.cycle),[0,1])
        XCTAssertEqual(result[6].segments.map(\.tokens),[15])
        XCTAssertEqual(result[6].percent,10)
        XCTAssertEqual(result[6].segments[0].capacity,150)
    }

    func testMissingTokensReuseOnlyTheSameCycleEstimate() {
        let entries = [sample(-86400,90,5000),sample(-10,80,5000),sample(150,70,5000),
                       sample(300,100,605000),sample(400,90,605000)]
        let result = days(entries, [token(-40,50),token(100,nil),token(350,nil)])
        XCTAssertEqual(result[6].segments.map(\.capacity),[500,nil])
        XCTAssertEqual(result[6].segments.map(\.carriedCapacity),[true,false])
        let next = MorningQuota.history(asOf:six.addingTimeInterval(610), samples:entries,
                                        tokens:nil, quotaComplete:false, previous:result)
        XCTAssertEqual(next[6].segments.map(\.capacity),[500,nil])
        XCTAssertEqual(next[6].segments[0].carriedCapacity,true)
    }

    func testIncrementalRolloutsArchiveReplayAndStore() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let active = home.appendingPathComponent("sessions"), archive = home.appendingPathComponent("archived_sessions")
        for dir in [active,archive] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let file = active.appendingPathComponent("one.jsonl")
        func record(_ stamp: String, _ id: String, _ n: Int) -> String {
            #"{"timestamp":"\#(stamp)","type":"token_usage_record","payload":{"response_id":"\#(id)","usage":{"total_tokens":\#(n)}}}"# + "\n"
        }
        let today = "2031-01-01T22:01:00Z", prior = "2031-01-01T21:59:00Z"
        let obs = #"{"timestamp":"2031-01-01T21:59:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":9}}}}"#
        try Data((obs+"\n"+record(prior,"replay",100)+record(today,"A",25)).utf8).write(to:file)
        let reader = QuotaLogReader()
        let initial = try await reader.read(since:six,in:home)
        XCTAssertEqual(initial.tokens.compactMap(\.tokens),[25])
        let h = try FileHandle(forWritingTo:file)
        try h.seekToEnd()
        try h.write(contentsOf: Data(record(today,"B",5).utf8))
        try h.close()
        try Data(record(today,"replay",100).utf8).write(to:archive.appendingPathComponent("two.jsonl"))
        let next = try await reader.read(since:six,in:home)
        XCTAssertEqual(next.tokens.compactMap(\.tokens).sorted(),[5,25])
        try FileManager.default.moveItem(at: file,to:archive.appendingPathComponent("one.jsonl"))
        let replay = try await reader.read(since:six,in:home)
        let store = try UsageStore(databaseURL:home.appendingPathComponent("local.sqlite"))
        try await store.saveQuota(replay.samples)
        let history = try await store.quotaHistory(asOf:six.addingTimeInterval(300),tokens:replay.tokens)
        XCTAssertEqual(history.last?.totalTokens,30)
        XCTAssertEqual(history.last?.sample?.remaining,91)
    }
}
