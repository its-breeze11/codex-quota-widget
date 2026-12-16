import XCTest
@testable import CodexQuotaWidget

final class ModelTests: XCTestCase {
    func testRateLimitDecodingAndRemainingPercent() throws {
        let data = #"""
        {
          "rateLimits": {
            "limitId": "codex",
            "limitName": null,
            "primary": {
              "usedPercent": 21,
              "windowDurationMins": 10080,
              "resetsAt": 1784512349
            },
            "secondary": null,
            "credits": { "hasCredits": false, "unlimited": false, "balance": "0" },
            "individualLimit": null,
            "planType": "prolite",
            "rateLimitReachedType": null
          },
          "rateLimitsByLimitId": null,
          "rateLimitResetCredits": {
            "availableCount": 3,
            "credits": []
          }
        }
        """#.data(using: .utf8)!

        let response = try JSONDecoder().decode(RateLimitsResponse.self, from: data)
        XCTAssertEqual(response.rateLimits.primary?.remainingPercent, 79)
        XCTAssertEqual(response.rateLimitResetCredits?.availableCount, 3)
        XCTAssertEqual(response.orderedBuckets.map(\.id), ["codex"])
        XCTAssertEqual(response.primaryDisplayBuckets.map(\.id), ["codex"])
    }

    func testTokenUsageDecoding() throws {
        let data = #"""
        {
          "summary": {
            "lifetimeTokens": 1000,
            "peakDailyTokens": 500,
            "longestRunningTurnSec": 100,
            "currentStreakDays": 4,
            "longestStreakDays": 9
          },
          "dailyUsageBuckets": [
            { "startDate": "2026-07-12", "tokens": 4083954 }
          ]
        }
        """#.data(using: .utf8)!

        let response = try JSONDecoder().decode(TokenUsageResponse.self, from: data)
        XCTAssertEqual(response.dailyUsageBuckets?.first?.tokens, 4_083_954)
        XCTAssertEqual(response.summary.currentStreakDays, 4)
        XCTAssertEqual(Int64(4_083_954).millionTokenCount, "4.08M")
        XCTAssertEqual(Int64(3_321_751_708).millionTokenCount, "3322M")
    }

    func testMillionTokenNumberForFloatingBall() {
        XCTAssertEqual(Int64(0).millionTokenNumber, "0.00")
        XCTAssertEqual(Int64(3_280_000).millionTokenNumber, "3.28")
        XCTAssertEqual(Int64(10_000_000).millionTokenNumber, "10.0")
        XCTAssertEqual(Int64(32_800_000).millionTokenNumber, "32.8")
        XCTAssertEqual(Int64(100_000_000).millionTokenNumber, "100")
        XCTAssertEqual(Int64(328_000_000).millionTokenNumber, "328")
    }

    func testDailyUsageUsesUTCDayKeys() {
        XCTAssertEqual(
            DailyUsageBucket.utcDayKey(for: Date(timeIntervalSince1970: 0)),
            "1970-01-01"
        )
    }

    func testResetCountdownFormatterUsesMinuteGranularityWithSpaces() {
        let now = Date(timeIntervalSince1970: 1_000_000)

        XCTAssertEqual(
            ResetCountdownFormatter.string(
                resetDate: now.addingTimeInterval(2 * 86_400 + 3 * 3_600 + 14 * 60),
                now: now
            ),
            "2 天 3 时 14 分后重置"
        )
        XCTAssertEqual(
            ResetCountdownFormatter.string(
                resetDate: now.addingTimeInterval(3 * 3_600 + 14 * 60),
                now: now
            ),
            "3 时 14 分后重置"
        )
        XCTAssertEqual(
            ResetCountdownFormatter.string(resetDate: now.addingTimeInterval(14 * 60), now: now),
            "14 分后重置"
        )
        // 不足 1 分钟按 1 分钟显示，已到/超过重置时间显示"重置中"。
        XCTAssertEqual(
            ResetCountdownFormatter.string(resetDate: now.addingTimeInterval(30), now: now),
            "1 分后重置"
        )
        XCTAssertEqual(
            ResetCountdownFormatter.string(resetDate: now, now: now),
            "重置中"
        )
        XCTAssertEqual(
            ResetCountdownFormatter.string(resetDate: now.addingTimeInterval(-100), now: now),
            "重置中"
        )
    }

    func testResetMomentIsFormattedToSecondsInBeijingTime() {
        // 固定东八区，与系统时区无关：1789824917 -> 2026-09-19 21:35:17（UTC+8）。
        let date = Date(timeIntervalSince1970: 1_789_824_917)
        XCTAssertEqual(date.beijingDateTime, "2026-09-19 21:35:17")
        XCTAssertEqual(date.beijingDateTime.count, 19)
    }

    func testRollingUsageWindowsUseTheSameDatesAndTotalsAsTheDashboard() {
        let history = [
            DailyUsageBucket(startDate: "2026-06-17", tokens: 17),
            DailyUsageBucket(startDate: "2026-07-09", tokens: 9),
            DailyUsageBucket(startDate: "2026-07-10", tokens: 10),
            DailyUsageBucket(startDate: "2026-07-11", tokens: 11),
            DailyUsageBucket(startDate: "2026-07-13", tokens: 13),
            DailyUsageBucket(startDate: "2026-07-16", tokens: 16)
        ]

        let sevenDay = UsageRollingWindow.calculate(days: 7, from: history)
        XCTAssertEqual(sevenDay.startDate, "2026-07-10")
        XCTAssertEqual(sevenDay.endDate, "2026-07-16")
        XCTAssertEqual(sevenDay.buckets.map(\.startDate), ["2026-07-10", "2026-07-11", "2026-07-13", "2026-07-16"])
        XCTAssertEqual(sevenDay.totalTokens, 50)

        let thirtyDay = UsageRollingWindow.calculate(days: 30, from: history)
        XCTAssertEqual(thirtyDay.startDate, "2026-06-17")
        XCTAssertEqual(thirtyDay.endDate, "2026-07-16")
        XCTAssertEqual(thirtyDay.buckets.map(\.startDate), history.map(\.startDate))
        XCTAssertEqual(thirtyDay.totalTokens, 76)
    }

    func testSparseHistoryKeepsGapsOutOfLinesAndHover() throws {
        let history = [
            DailyUsageBucket(startDate: "2024-02-28", tokens: 31),
            DailyUsageBucket(startDate: "2024-02-29", tokens: 0),
            DailyUsageBucket(startDate: "2024-03-03", tokens: 23),
            DailyUsageBucket(startDate: "2024-03-05", tokens: 42)
        ]
        let plot = UsageHistoryPlot(history)
        XCTAssertEqual(plot.points.map(\.segment), [1, 1, 2, 3])
        XCTAssertEqual(plot.points.map(\.isolated), [false, false, true, true])
        let last = try XCTUnwrap(history[1].date)
        XCTAssertEqual(plot.bucket(at: last)?.tokens, 0)
        XCTAssertEqual(plot.bucket(at: last.addingTimeInterval(-UsageHistoryPlot.halfDay)), history[1])
        XCTAssertEqual(plot.bucket(at: last.addingTimeInterval(UsageHistoryPlot.halfDay - 1)), history[1])
        XCTAssertNil(plot.bucket(at: last.addingTimeInterval(UsageHistoryPlot.halfDay)))
        XCTAssertNil(plot.bucket(at: try XCTUnwrap(DailyUsageBucket.utcDate(for: "2024-03-02"))))
        XCTAssertNil(UsageHistoryPlot([]).bucket(at: last))
        XCTAssertEqual(plot.bucket(at: try XCTUnwrap(history.last?.date)), history.last)
    }

    func testWindowSummaryIdentifiesObservedDaysWithoutChangingTotals() {
        let history = [DailyUsageBucket(startDate: "2026-12-31", tokens: 12),
                       DailyUsageBucket(startDate: "2027-01-01", tokens: 0)]
        let partial = UsageRollingWindow.calculate(days: 7, from: history)
        XCTAssertEqual(partial.displayedTotal, 12)
        XCTAssertEqual(partial.summaryLabel, "7d · 已记 2 天")
        XCTAssertEqual(UsageRollingWindow.calculate(days: 2, from: history).summaryLabel, "2d 消耗")
        XCTAssertNil(UsageRollingWindow.calculate(days: 7, from: []).displayedTotal)
        XCTAssertEqual(UsageHistoryPlot(history).points.map(\.segment), [1, 1])
    }

    func testArchivePolicyUsesOnlyLiveCurrentDayAndFindsRepairs() throws {
        let archive = [
            DailyUsageBucket(startDate: "2026-07-11", tokens: 10),
            DailyUsageBucket(startDate: "2026-07-13", tokens: 999)
        ]
        let codexHistory = [
            DailyUsageBucket(startDate: "2026-07-11", tokens: 11),
            DailyUsageBucket(startDate: "2026-07-12", tokens: 12),
            DailyUsageBucket(startDate: "2026-07-13", tokens: 13)
        ]

        XCTAssertEqual(
            try UsageArchivePolicy.repairBuckets(
                archive: archive,
                codexHistory: codexHistory,
                currentDay: "2026-07-13"
            ).map(\.startDate),
            ["2026-07-11", "2026-07-12"]
        )
        XCTAssertEqual(
            UsageArchivePolicy.displayedHistory(
                archive: archive,
                codexHistory: codexHistory,
                currentDay: "2026-07-13"
            ),
            [
                DailyUsageBucket(startDate: "2026-07-11", tokens: 10),
                DailyUsageBucket(startDate: "2026-07-13", tokens: 13)
            ]
        )
    }

    @MainActor
    func testPanelStartsCollapsedSoExpandingTheBallHidesTheChart() {
        let presentation = PanelPresentation()

        // 初始为悬浮球，且图表默认收起。
        XCTAssertEqual(presentation.mode, .ball)
        XCTAssertFalse(presentation.isChartVisible)
        XCTAssertFalse(presentation.isExpanded)

        // 悬浮球展开后进入面板态，图表仍保持折叠，">>" 才会展开图表。
        presentation.mode = .panel
        XCTAssertTrue(presentation.isExpanded)
        XCTAssertFalse(presentation.isChartVisible)
    }

    func testArchivePolicyLimitsAutomaticRepairToSevenCompletedDays() throws {
        let codexHistory = (12...19).map {
            DailyUsageBucket(startDate: "2026-07-\($0)", tokens: Int64($0))
        }
        let archive = codexHistory.map { bucket in
            DailyUsageBucket(startDate: bucket.startDate, tokens: bucket.tokens + 1)
        }

        XCTAssertEqual(
            try UsageArchivePolicy.completedBuckets(
                from: codexHistory,
                currentDay: "2026-07-20",
                recentDays: 7
            ).map(\.startDate),
            ["2026-07-13", "2026-07-14", "2026-07-15", "2026-07-16", "2026-07-17", "2026-07-18", "2026-07-19"]
        )
        XCTAssertEqual(
            try UsageArchivePolicy.repairBuckets(
                archive: archive,
                codexHistory: codexHistory,
                currentDay: "2026-07-20",
                recentDays: 7
            ).map(\.startDate),
            ["2026-07-13", "2026-07-14", "2026-07-15", "2026-07-16", "2026-07-17", "2026-07-18", "2026-07-19"]
        )
    }

    func testSameDayArchiveRowsAreCountedOnce() throws {
        let day = DailyUsageBucket(startDate: "2031-01-01", tokens: 10)
        let completed = try UsageArchivePolicy.completedBuckets(
            from: [day, day], currentDay: "2031-01-02")
        XCTAssertEqual(completed, [day])
        let repairs = try UsageArchivePolicy.repairBuckets(
            archive: [], codexHistory: [day, day], currentDay: "2031-01-02")
        XCTAssertEqual(repairs, [day])
    }

    func testArchiveConflictDoesNotToggleStoredValueAcrossVerifications() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try UsageStore(databaseURL: folder.appendingPathComponent("fixture.sqlite"))
        let day = DailyUsageBucket(startDate: "2031-01-01", tokens: 10)
        let other = DailyUsageBucket(startDate: day.startDate, tokens: 20)
        try await store.merge([day])
        var values: [Int64] = []
        var rejected = 0
        for _ in 0..<3 {
            let prior = try await store.loadAll()
            do {
                let repairs = try UsageArchivePolicy.repairBuckets(
                    archive: prior, codexHistory: [day, other], currentDay: "2031-01-02")
                try await store.merge(repairs)
            } catch {
                rejected += 1
            }
            let next = try await store.loadAll()
            values += next.map(\.tokens)
        }
        XCTAssertEqual(values, [10, 10, 10])
        XCTAssertEqual(rejected, 3)

        let newer = DailyUsageBucket(startDate: "2031-01-31", tokens: 0)
        let recent = try UsageArchivePolicy.repairBuckets(
            archive: [day], codexHistory: [day, other, newer], currentDay: "2031-02-01", recentDays: 7)
        XCTAssertEqual(recent, [newer])
    }

    func testDirectArchiveMergeCannotWritePartOfAConflictingBatch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try UsageStore(databaseURL: folder.appendingPathComponent("fixture.sqlite"))
        let day = DailyUsageBucket(startDate: "2031-01-01", tokens: 10)
        try await store.merge([day, day])
        do {
            try await store.merge([DailyUsageBucket(startDate: "2031-01-02", tokens: 5), day,
                                   DailyUsageBucket(startDate: day.startDate, tokens: 20)])
            XCTFail("A conflicting day must reject the complete batch")
        } catch {}
        let history = try await store.loadAll()
        XCTAssertEqual(history, [day])
    }

    func testRemainingScaleNeverInvertsAndUnknownHasNoFill() {
        for remaining in 0...100 {
            let level = QuotaLevel(remaining)
            XCTAssertEqual(level.fraction, CGFloat(remaining) / 100)
            XCTAssertEqual(level.text, "\(remaining)%")
        }
        XCTAssertEqual(QuotaLevel(nil).fraction, 0)
        XCTAssertEqual(QuotaLevel(nil).text, "--")
        XCTAssertEqual(QuotaLevel(Int.min).text, "0%")
        XCTAssertEqual(QuotaLevel(Int.max).text, "100%")
    }

    func testEmptyDetailAndLiveSourceMatchTheSnapshot() {
        let live = DailyUsageBucket(startDate: "2001-01-01", tokens: 0)
        XCTAssertTrue(live.sourceDescription(snapshotDay: live.startDate).contains("本机"))
        XCTAssertTrue(live.sourceDescription(snapshotDay: "2001-01-02").contains("Codex"))
        XCTAssertNil(UsageRollingWindow.calculate(days: 7, from: []).displayedTotal)
        XCTAssertEqual(UsageRollingWindow.calculate(days: 7, from: [live]).displayedTotal, 0)
        XCTAssertThrowsError(try UsageArchivePolicy.completedBuckets(
            from: [live], currentDay: "2001-01-02", recentDays: 0))
    }

    @MainActor
    private func waitForRefresh(_ model: DashboardViewModel) async throws {
        for _ in 0..<500 {
            if !model.isRefreshing { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Synthetic refresh stalled")
    }

    @MainActor
    func testOnlyOneFullCheckWaitsForRefreshAndConflictsPreserveFreshQuota() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = try XCTUnwrap(DailyUsageBucket.utcDate(for: "2031-01-30"))
        let day = DailyUsageBucket(startDate: "2031-01-01", tokens: 10)
        var rows: [DailyUsageBucket]? = [day, day]
        var calls = 0
        let client = CodexAppServerClient(executableURL: URL(fileURLWithPath: "/usr/bin/false"))
        let model = DashboardViewModel(client: client, databaseURL: home.appendingPathComponent("fixture.sqlite"),
                                       logHome: home) {
            calls += 1
            let limits = #"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":\#(calls)}}}"#
            return DashboardSnapshot(
                rateLimits: try JSONDecoder().decode(RateLimitsResponse.self, from: Data(limits.utf8)),
                usage: TokenUsageResponse(summary: try JSONDecoder().decode(
                    AccountTokenUsageSummary.self, from: Data("{}".utf8)), dailyUsageBuckets: rows),
                fetchedAt: now, quotaSampledAt: now, usageRequestedAt: now
            )
        }
        model.refresh()
        model.verifyArchive()
        model.verifyArchive()
        XCTAssertTrue(model.isRefreshing)
        XCTAssertEqual(model.archiveVerificationStatus, .queued)
        try await waitForRefresh(model)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(model.archiveVerificationStatus, .completed(checkedDays: 1, repairedDays: 1))
        XCTAssertEqual(model.history, [day])
        XCTAssertEqual(model.primaryRemainingPercent, 98)

        rows = [day, DailyUsageBucket(startDate: day.startDate, tokens: 20)]
        model.verifyArchive()
        model.verifyArchive()
        XCTAssertEqual(model.archiveVerificationStatus, .verifying)
        try await waitForRefresh(model)
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(model.history, [day])
        XCTAssertEqual(model.primaryRemainingPercent, 97)
        XCTAssertNotNil(model.historyWarning)
        XCTAssertFalse(model.isStale)
        guard case .failed = model.archiveVerificationStatus else { return XCTFail("Expected conflict") }
        rows = nil
        model.verifyArchive()
        try await waitForRefresh(model)
        guard case .failed = model.archiveVerificationStatus else { return XCTFail("Missing daily data") }
        XCTAssertEqual(model.history, [day])

        rows = []
        model.verifyArchive()
        try await waitForRefresh(model)
        XCTAssertEqual(model.archiveVerificationStatus, .completed(checkedDays: 0, repairedDays: 0))
        XCTAssertNil(model.historyWarning)
        XCTAssertEqual(model.history, [day])
    }

    @MainActor
    func testExplicitRetryCanRequestConsentWithoutStartingInstallation() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let client = CodexAppServerClient(installationOperation: { XCTFail("No consent") })
        let model = DashboardViewModel(client: client, databaseURL: home.appendingPathComponent("fixture.sqlite"),
                                       logHome: home) { throw CodexClientError.executableNotFound }
        model.start()
        try await waitForRefresh(model)
        XCTAssertTrue(model.isCLIInstallPromptVisible)
        model.isCLIInstallPromptVisible = false
        model.refresh()
        try await waitForRefresh(model)
        XCTAssertTrue(model.isCLIInstallPromptVisible)
        XCTAssertFalse(model.isInstallingCLI)
    }

    func testSmallPositiveUsageDoesNotReadAsZero() {
        XCTAssertNotEqual(Int64(17).millionTokenCount, Int64(0).millionTokenCount)
        XCTAssertNotEqual(Int64(17).millionTokenNumber, Int64(0).millionTokenNumber)
    }

    @MainActor
    func testFetchAcrossMidnightCannotFinalizeLiveBucket() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = try FakeCLIFixture("exit 9")
        let midnight = try XCTUnwrap(DailyUsageBucket.utcDate(for: "2031-01-02"))
        let row = DailyUsageBucket(startDate: "2031-01-01", tokens: 10)
        let before = midnight.addingTimeInterval(-1)
        var requested = before
        let model = DashboardViewModel(client: fixture.client(), databaseURL: folder.appendingPathComponent("trial.sqlite"),
                                       logHome: folder) {
            let data = Data(#"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":12}}}"#.utf8)
            return DashboardSnapshot(
                rateLimits: try JSONDecoder().decode(RateLimitsResponse.self, from: data),
                usage: TokenUsageResponse(summary: try JSONDecoder().decode(
                    AccountTokenUsageSummary.self, from: Data("{}".utf8)), dailyUsageBuckets: [row]),
                fetchedAt: midnight.addingTimeInterval(1), quotaSampledAt: midnight.addingTimeInterval(1),
                usageRequestedAt: requested)
        }
        model.verifyArchive()
        try await waitForRefresh(model)
        XCTAssertNil(model.latestArchivedDate)
        XCTAssertTrue(model.history.isEmpty)
        XCTAssertEqual(model.primaryRemainingPercent,88)
        XCTAssertNotNil(model.historyWarning)
        requested = midnight
        model.verifyArchive()
        try await waitForRefresh(model)
        XCTAssertEqual(model.history, [row])
        XCTAssertNil(model.historyWarning)
        XCTAssertEqual(model.archiveVerificationStatus, .completed(checkedDays: 1, repairedDays: 1))
    }

    @MainActor
    func testInjectedOfflineReadDoesNotProbeAnyCLI() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = try FakeCLIFixture("exit 9")
        let model = DashboardViewModel(client: fixture.client(), databaseURL: folder.appendingPathComponent("trial.sqlite"),
                                       logHome: folder) { throw CodexClientError.requestTimedOut }
        model.refresh()
        try await waitForRefresh(model)
        XCTAssertTrue(fixture.processIDs.isEmpty)
        XCTAssertFalse(model.isCLILoginPromptVisible)
        XCTAssertNotNil(model.errorMessage)
    }

    @MainActor
    func testUnreadableCompressedHistoryDoesNotBlockOrErasePlainDay() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let record = #"{"timestamp":"2031-01-02T00:01:00Z","type":"token_usage_record","payload":{"response_id":"a","usage":{"total_tokens":17}}}"#
        try Data(record.utf8).write(to: dir.appendingPathComponent("day.jsonl"))
        let compressed = dir.appendingPathComponent("old.jsonl.zst")
        try Data("not a compressed archive".utf8).write(to: compressed)
        let now = try XCTUnwrap(DailyUsageBucket.utcDate(for: "2031-01-02")).addingTimeInterval(7200)
        let fixture = try FakeCLIFixture("exit 9")
        let model = DashboardViewModel(client: fixture.client(), databaseURL: home.appendingPathComponent("fixture.sqlite"),
                                       logHome: home) {
            let limits = #"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":22}}}"#
            return DashboardSnapshot(
                rateLimits: try JSONDecoder().decode(RateLimitsResponse.self, from: Data(limits.utf8)),
                usage: TokenUsageResponse(summary: try JSONDecoder().decode(
                    AccountTokenUsageSummary.self, from: Data("{}".utf8)), dailyUsageBuckets: []),
                fetchedAt: now, quotaSampledAt: now, usageRequestedAt: now
            )
        }
        model.refresh()
        try await waitForRefresh(model)
        XCTAssertEqual(model.primaryRemainingPercent, 78)
        XCTAssertEqual(model.todayLocalTokens, 17)
        XCTAssertEqual(model.history.last?.tokens, 17)
        XCTAssertNotNil(model.morningHistoryNote)
        XCTAssertNil(model.morningHistory.last?.totalTokens)
        try FileManager.default.removeItem(at: compressed)
        model.refresh()
        try await waitForRefresh(model)
        XCTAssertNil(model.morningHistoryNote)
        XCTAssertEqual(model.morningHistory.last?.totalTokens, 17)
        XCTAssertTrue(fixture.processIDs.isEmpty)
    }

    func testNewCheckFailureDoesNotHideBehindOldHistoryWarning() {
        let status = ArchiveVerificationStatus.failed("读取超时")
        let text = status.feedback(historyWarning: "旧记录冲突")
        XCTAssertTrue(text?.contains("读取超时") == true)
        XCTAssertTrue(text?.contains("旧记录冲突") == true)
    }
}
