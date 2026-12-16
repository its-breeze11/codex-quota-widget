import Combine
import Foundation

@MainActor
final class DashboardViewModel: ObservableObject {
    private enum ArchiveRefreshScope {
        case recent(days: Int)
        case all

        var recentDays: Int? {
            switch self {
            case .recent(let days): return days
            case .all: return nil
            }
        }

        var reportsStatus: Bool {
            if case .all = self { return true }
            return false
        }
    }

    @Published private(set) var snapshot: DashboardSnapshot?
    @Published private(set) var history: [DailyUsageBucket] = []
    @Published private(set) var morningHistory: [MorningQuota] = []
    @Published private(set) var morningHistoryNote: String?
    private let quotaLogs = QuotaLogReader()
    @Published private(set) var todayLocalTokens: Int64?
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var archiveVerificationStatus: ArchiveVerificationStatus = .idle
    @Published private(set) var latestArchivedDate: String?
    @Published private(set) var historyWarning: String?
    @Published var isCLIInstallPromptVisible = false
    @Published var isCLILoginPromptVisible = false
    @Published var isNodeInstallPromptVisible = false
    @Published private(set) var isInstallingCLI = false

    private let client: CodexAppServerClient
    private let usageStore: UsageStore?
    private let logHome: URL
    private let readSnapshot: @MainActor () async throws -> DashboardSnapshot
    private let checkLogin: (@MainActor () async -> Bool)?
    private var refreshLoop: Task<Void, Never>?
    private var loginWatchTask: Task<Void, Never>?
    private var hasPromptedForCLIInstallation = false
    private var hasPromptedForCLILogin = false

    init(client: CodexAppServerClient = CodexAppServerClient(), databaseURL: URL? = nil,
         logHome: URL? = nil, readSnapshot: (@MainActor () async throws -> DashboardSnapshot)? = nil) {
        self.client = client
        self.logHome = logHome ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        if let readSnapshot {
            self.readSnapshot = readSnapshot
            checkLogin = nil
        } else {
            self.readSnapshot = { try await client.fetchSnapshot() }
            checkLogin = { await client.isLoggedIn() }
        }
        do {
            usageStore = try UsageStore(databaseURL: databaseURL)
        } catch {
            usageStore = nil
            errorMessage = error.localizedDescription
        }
    }

    deinit {
        refreshLoop?.cancel()
        loginWatchTask?.cancel()
    }

    var primaryRemainingPercent: Int? {
        snapshot?.rateLimits.primaryRemainingPercent
    }

    var isStale: Bool { snapshot != nil && errorMessage != nil }

    var level: QuotaLevel { QuotaLevel(primaryRemainingPercent) }

    var statusTitle: String {
        "Codex \(level.text)" + (isStale ? " · 旧" : "")
    }

    func start() {
        guard refreshLoop == nil else { return }
        request(.recent(days: 7))
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { return }
                self?.request(.recent(days: 7))
            }
        }
    }

    func refresh() {
        guard !isRefreshing, !isInstallingCLI else { return }
        if snapshot == nil {
            // A declined setup can be requested again only by the user.
            hasPromptedForCLIInstallation = false
            hasPromptedForCLILogin = false
        }
        request(.recent(days: 7))
    }

    func verifyArchive() {
        request(.all)
    }

    private func request(_ scope: ArchiveRefreshScope) {
        guard !isInstallingCLI else { return }
        if isRefreshing {
            // A seven-day refresh cannot satisfy an explicit full check.
            // One pending check suffices even for repeated taps.
            if scope.reportsStatus && !archiveVerificationStatus.inProgress {
                archiveVerificationStatus = .queued
            }
            return
        }
        isRefreshing = true
        if scope.reportsStatus { archiveVerificationStatus = .verifying }
        Task { [weak self] in
            guard let self else { return }
            defer { self.isRefreshing = false }
            await self.load(scope)
            if self.archiveVerificationStatus == .queued {
                self.archiveVerificationStatus = .verifying
                await self.load(.all)
            }
        }
    }

    func installCLI() {
        guard !isInstallingCLI else { return }
        // Claim the operation on the main actor before enqueuing its task.
        // Two requests in the same turn must not start two npm installations.
        isInstallingCLI = true
        errorMessage = nil
        Task { [weak self] in
            guard let self else { return }
            defer { self.isInstallingCLI = false }

            do {
                try await self.client.installCLI()
                self.isCLILoginPromptVisible = true
            } catch {
                if case CodexClientError.npmNotFound = error {
                    self.isNodeInstallPromptVisible = true
                } else {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func beginCLILogin() {
        guard !isInstallingCLI else { return }
        do {
            try client.openLoginInTerminal()
            errorMessage = "已打开 Codex 登录。完成网页授权后，组件会自动启用。"
            watchForLogin()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func openNodeDownload() {
        CodexAppServerClient.openNodeDownloadPage()
        errorMessage = "已打开 Node.js 下载页。安装完成后回到这里点击刷新，可重新确认安装 Codex CLI。"
    }

    private func watchForLogin() {
        loginWatchTask?.cancel()
        loginWatchTask = Task { [weak self] in
            for _ in 0..<100 {
                guard !Task.isCancelled else { return }
                if await self?.client.isLoggedIn() == true {
                    self?.request(.recent(days: 7))
                    return
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func updateMorningHistory(_ snapshot: DashboardSnapshot, cached: QuotaLogReader.Result?) async {
        guard let usageStore else { morningHistoryNote = "本地额度记录不可用"; return }
        let now = snapshot.quotaSampledAt
        let starts = MorningQuota.dayStarts(asOf: now)
        do {
            if let window = snapshot.rateLimits.primaryDisplayBuckets.first?.primary {
                try await usageStore.saveQuota([QuotaSample(time: snapshot.quotaSampledAt, window: window)])
            }
            if morningHistory.isEmpty {
                morningHistory = try await usageStore.quotaHistory(asOf: now, tokens: nil, quotaComplete: false)
                morningHistoryNote = "正在核对本机 Token 记录…"
            }
            let log: QuotaLogReader.Result?
            if let cached { log = cached }
            else { log = try? await quotaLogs.read(since: starts[0], in: logHome) }
            if let log { try await usageStore.saveQuota(log.samples) }
            morningHistory = try await usageStore.quotaHistory(asOf: now, tokens: log?.tokens, quotaComplete: log != nil, previous: morningHistory)
            morningHistoryNote = log == nil ? "日志读取不完整，Token 用量未知" : nil
        } catch {
            morningHistoryNote = "本地额度记录读写失败"
        }
    }

    private func updateUsage(_ newSnapshot: DashboardSnapshot, scope: ArchiveRefreshScope,
                             cached: LocalTodayUsageReader.DailyTotals?) async -> ArchiveVerificationStatus {
        let currentDay = DailyUsageBucket.utcDayKey(for: newSnapshot.fetchedAt)
        let local: LocalTodayUsageReader.DailyTotals
        if let cached { local = cached }
        else { local = await LocalTodayUsageReader.usage(asOf: newSnapshot.fetchedAt, home: logHome) }
        // A prior live point must never become an archived value on UTC rollover.
        let lastDay = snapshot.map { DailyUsageBucket.utcDayKey(for: $0.fetchedAt) }
        var archived = history.filter { $0.startDate != lastDay && $0.startDate < currentDay }
        let outcome: ArchiveVerificationStatus
        do {
            if let usageStore { archived = try await usageStore.loadAll() }
            guard DailyUsageBucket.utcDayKey(for: newSnapshot.usageRequestedAt) == currentDay else {
                throw UsageArchivePolicy.Failure.dayChanged
            }
            guard let rows = newSnapshot.usage.dailyUsageBuckets else {
                throw UsageArchivePolicy.Failure.missingHistory
            }
            guard let usageStore else {
                archived = try UsageArchivePolicy.completedBuckets(from: rows, currentDay: currentDay)
                throw UsageArchivePolicy.Failure.noStore
            }
            let repairs = try UsageArchivePolicy.repairBuckets(
                archive: archived, codexHistory: rows, currentDay: currentDay,
                recentDays: scope.recentDays
            )
            if !repairs.isEmpty {
                try await usageStore.merge(repairs)
                archived = try await usageStore.loadAll()
            }
            if scope.reportsStatus {
                let checked = try UsageArchivePolicy.completedBuckets(from: rows, currentDay: currentDay)
                outcome = .completed(checkedDays: checked.count, repairedDays: repairs.count)
            } else {
                outcome = .idle
            }
            historyWarning = nil
        } catch {
            // Keep successfully read history and the new quota independently.
            let reason = (error as? UsageArchivePolicy.Failure)?.errorDescription ?? "本地归档读写失败"
            historyWarning = reason
            outcome = .failed(reason)
        }
        latestArchivedDate = usageStore == nil ? nil : archived.filter { $0.startDate < currentDay }.map(\.startDate).max()
        let live = local.utc.map { [DailyUsageBucket(startDate: currentDay, tokens: $0)] } ?? []
        history = UsageArchivePolicy.displayedHistory(archive: archived, codexHistory: live, currentDay: currentDay)
        todayLocalTokens = local.beijing
        return outcome
    }

    private func load(_ archiveRefresh: ArchiveRefreshScope) async {
        do {
            let newSnapshot = try await readSnapshot()
            let current = try? await quotaLogs.current(
                asOf: newSnapshot.fetchedAt, since: MorningQuota.dayStarts(asOf: newSnapshot.quotaSampledAt)[0],
                in: logHome
            )
            let result = await updateUsage(newSnapshot, scope: archiveRefresh, cached: current?.totals)
            snapshot = newSnapshot
            lastUpdated = newSnapshot.fetchedAt
            errorMessage = nil
            await updateMorningHistory(newSnapshot, cached: current?.completeHistory)
            if archiveRefresh.reportsStatus { archiveVerificationStatus = result }
        } catch {
            if case CodexClientError.executableNotFound = error, snapshot == nil {
                errorMessage = nil
                if !hasPromptedForCLIInstallation {
                    hasPromptedForCLIInstallation = true
                    isCLIInstallPromptVisible = true
                }
            } else if snapshot == nil, !hasPromptedForCLILogin, let checkLogin, !(await checkLogin()) {
                // The executable may already be present but have no valid
                // ChatGPT/Codex session (for example, after the user logged
                // out in the CLI). Route this through the same explicit
                // authorization flow instead of showing a generic server error.
                errorMessage = nil
                hasPromptedForCLILogin = true
                isCLILoginPromptVisible = true
            } else {
                errorMessage = snapshot == nil
                    ? error.localizedDescription
                    : "暂时无法刷新，仍展示上次成功数据。"
            }
            if archiveRefresh.reportsStatus {
                archiveVerificationStatus = .failed(error.localizedDescription)
            }
        }
    }
}
