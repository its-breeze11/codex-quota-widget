import Foundation
import SQLite3

enum UsageStoreError: LocalizedError {
    case open(String)
    case execute(String)

    var errorDescription: String? {
        switch self {
        case .open(let message): return "无法打开本地历史数据库：\(message)"
        case .execute(let message): return "无法更新本地历史数据库：\(message)"
        }
    }
}

actor UsageStore {
    private let databaseURL: URL
    private var database: OpaquePointer?

    init(databaseURL: URL? = nil) throws {
        if let databaseURL {
            self.databaseURL = databaseURL
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            )[0].appendingPathComponent("CodexQuotaWidget", isDirectory: true)
            try FileManager.default.createDirectory(
                at: support,
                withIntermediateDirectories: true
            )
            self.databaseURL = support.appendingPathComponent("usage.sqlite3")
        }

        var pointer: OpaquePointer?
        guard sqlite3_open(self.databaseURL.path, &pointer) == SQLITE_OK else {
            let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "未知错误"
            sqlite3_close(pointer)
            throw UsageStoreError.open(message)
        }
        database = pointer

        let createTableSQL = """
            CREATE TABLE IF NOT EXISTS daily_usage (
                date TEXT PRIMARY KEY NOT NULL,
                tokens INTEGER NOT NULL,
                fetched_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS quota_samples (
                observed REAL PRIMARY KEY NOT NULL,
                remaining INTEGER NOT NULL CHECK(remaining BETWEEN 0 AND 100),
                resets_at INTEGER,
                window_minutes INTEGER
            );
            """
        var errorPointer: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(pointer, createTableSQL, nil, nil, &errorPointer) == SQLITE_OK else {
            let message = errorPointer.map { String(cString: $0) } ?? "未知错误"
            sqlite3_free(errorPointer)
            sqlite3_close(pointer)
            database = nil
            throw UsageStoreError.execute(message)
        }
    }

    deinit {
        sqlite3_close(database)
    }

    func merge(_ buckets: [DailyUsageBucket]) throws {
        guard let database else { throw UsageStoreError.open("数据库未初始化") }
        let sql = """
            INSERT INTO daily_usage(date, tokens, fetched_at)
            VALUES (?, ?, ?)
            ON CONFLICT(date) DO UPDATE SET
                tokens = excluded.tokens,
                fetched_at = excluded.fetched_at;
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }

        guard buckets.allSatisfy(\.isValid) else {
            throw UsageStoreError.execute("每日统计含无效日期或计数")
        }
        guard !buckets.isEmpty else { return }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        try execute("BEGIN IMMEDIATE")
        do {
            for bucket in buckets {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_text(statement, 1, bucket.startDate, -1, transient)
                sqlite3_bind_int64(statement, 2, bucket.tokens)
                sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
                }
            }
            try execute("COMMIT")
        } catch {
            let updateError = error
            // SQLite may already have rolled back (for example RAISE(ROLLBACK)).
            if sqlite3_get_autocommit(database) == 0 {
                do { try execute("ROLLBACK") }
                catch {
                    sqlite3_close_v2(database)
                    self.database = nil
                    throw UsageStoreError.execute("回滚失败，已停止本地归档连接")
                }
            }
            throw updateError
        }
    }

    private func execute(_ sql: String) throws {
        guard let database else { throw UsageStoreError.open("数据库未初始化") }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
        }
    }

    func saveQuota(_ samples: [QuotaSample]) throws {
        guard !samples.isEmpty else { return }
        guard let database else { throw UsageStoreError.open("数据库未初始化") }
        let sql = "INSERT OR IGNORE INTO quota_samples(observed, remaining, resets_at, window_minutes) VALUES (?, ?, ?, ?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        try execute("BEGIN IMMEDIATE")
        do {
            for sample in samples {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_double(statement, 1, sample.time.timeIntervalSince1970)
                sqlite3_bind_int64(statement, 2, Int64(sample.remaining))
                if let reset = sample.reset { sqlite3_bind_int64(statement, 3, Int64(reset.timeIntervalSince1970)) }
                if let minutes = sample.windowMinutes { sqlite3_bind_int64(statement, 4, minutes) }
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
                }
            }
            try execute("COMMIT")
        } catch {
            if sqlite3_get_autocommit(database) == 0 { try execute("ROLLBACK") }
            throw error
        }
    }

    func quotaHistory(asOf now: Date, tokens: [TokenObservation]?, quotaComplete: Bool = true,
                      previous: [MorningQuota] = []) throws -> [MorningQuota] {
        guard let database else { throw UsageStoreError.open("数据库未初始化") }
        let sql = """
            SELECT observed, remaining, resets_at, window_minutes FROM quota_samples
            WHERE observed >= ? OR observed = (SELECT MAX(observed) FROM quota_samples WHERE observed < ?)
            ORDER BY observed
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        let first = MorningQuota.dayStarts(asOf: now)[0].timeIntervalSince1970
        sqlite3_bind_double(statement, 1, first)
        sqlite3_bind_double(statement, 2, first)
        var samples: [QuotaSample] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database))) }
            let time = Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
            let window = RateLimitWindow(usedPercent: 100 - Int(sqlite3_column_int(statement, 1)),
                windowDurationMins: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 3),
                resetsAt: sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2))
            samples.append(QuotaSample(time: time, window: window))
        }
        return MorningQuota.history(asOf: now, samples: samples, tokens: tokens, quotaComplete: quotaComplete, previous: previous)
    }

    func loadAll() throws -> [DailyUsageBucket] {
        guard let database else { throw UsageStoreError.open("数据库未初始化") }
        let sql = "SELECT date, tokens FROM daily_usage ORDER BY date ASC;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }

        var buckets: [DailyUsageBucket] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return buckets }
            guard status == SQLITE_ROW else {
                throw UsageStoreError.execute(String(cString: sqlite3_errmsg(database)))
            }
            guard sqlite3_column_type(statement, 0) == SQLITE_TEXT,
                  sqlite3_column_type(statement, 1) == SQLITE_INTEGER,
                  let dateText = sqlite3_column_text(statement, 0),
                  let date = String(bytes: UnsafeBufferPointer(start: dateText, count: Int(sqlite3_column_bytes(statement, 0))), encoding: .utf8)
            else { throw UsageStoreError.execute("本地历史含无效日记录") }
            let bucket = DailyUsageBucket(startDate: date, tokens: sqlite3_column_int64(statement, 1))
            guard bucket.isValid else { throw UsageStoreError.execute("本地历史含无效日记录") }
            buckets.append(bucket)
        }
    }

}
