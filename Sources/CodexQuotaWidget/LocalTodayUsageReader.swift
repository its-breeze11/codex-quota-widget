import Foundation

/// Counts each response once across all local rollout files.
/// One scan supplies both the Beijing daily readout and the UTC history point.
enum LocalTodayUsageReader {
    typealias DailyTotals = (beijing: Int64?, utc: Int64?)

    static func usage(
        asOf date: Date,
        home: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    ) async -> DailyTotals {
        await Task.detached(priority: .utility) {
            return usage(asOf: date, in: home.appendingPathComponent("sessions"),
                         archivedDirectory: home.appendingPathComponent("archived_sessions"))
        }.value
    }

    /// UTC history lookup for a specific day.
    static func usage(
        for day: String, in sessionsDirectory: URL, maximumLineBytes: Int = 8 * 1024 * 1024
    ) -> Int64? {
        guard let date = DailyUsageBucket.utcDate(for: day) else { return nil }
        return usage(asOf: date, in: sessionsDirectory, maximumLineBytes: maximumLineBytes).utc
    }

    private struct DayTotal {
        let range: Range<Date>
        private var sum: Int64? = 0
        private var found = false

        init(containing date: Date, timeZone: TimeZone) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let start = calendar.startOfDay(for: date)
            // Both accounting zones have fixed offsets and 24-hour days.
            range = start..<start.addingTimeInterval(86_400)
        }

        var value: Int64? { found ? sum : nil }

        mutating func add(_ delta: Int64?) {
            found = true
            guard let delta, let current = sum else { sum = nil; return }
            let (next, overflow) = current.addingReportingOverflow(delta)
            sum = overflow ? nil : next
        }
    }

    struct Totals {
        private var beijing: DayTotal
        private var utc: DayTotal

        init(asOf date: Date) {
            beijing = DayTotal(containing: date, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!)
            utc = DayTotal(containing: date, timeZone: TimeZone(secondsFromGMT: 0)!)
        }

        mutating func add(_ response: ResponseUsage) {
            if beijing.range.contains(response.date) { beijing.add(response.tokens) }
            if utc.range.contains(response.date) { utc.add(response.tokens) }
        }

        var value: DailyTotals { (beijing.value, utc.value) }
    }

    static func usage(
        asOf date: Date, in sessionsDirectory: URL, archivedDirectory: URL? = nil,
        maximumLineBytes: Int = 8 * 1024 * 1024
    ) -> DailyTotals {
        guard maximumLineBytes > 0 else { return (nil, nil) }
        // A rollout can move after enumeration but before open. Retry with fresh
        // totals so previously processed files are never added a second time.
        for attempt in 0..<2 {
            do {
                let files = try rolloutFiles(in: sessionsDirectory, archivedDirectory: archivedDirectory)
                var totals = Totals(asOf: date)
                var responses: [String: ResponseUsage] = [:]
                for file in files {
                    let handle = try openRollout(file, archivedDirectory: archivedDirectory)
                    defer { try? handle.close() }
                    try readUsage(from: handle, maximumLineBytes: maximumLineBytes) { date, id, tokens in
                        guard let id, !id.isEmpty else {
                            totals.add(ResponseUsage(date: date, tokens: nil))
                            return
                        }
                        let event = ResponseUsage(date: date, tokens: tokens)
                        responses[id] = responses[id]?.merging(event) ?? event
                    }
                }
                for response in responses.values { totals.add(response) }
                return totals.value
            } catch let error as CocoaError where attempt == 0 && error.isMissingRollout {
                continue
            } catch {
                return (nil, nil)
            }
        }
        return (nil, nil)
    }

    static func rolloutFiles(in active: URL, archivedDirectory: URL?, includeCompressed: Bool = false) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        var files: [URL] = []
        // Enumerate active first: files archived during discovery are then visible in the archive.
        for directory in [active, archivedDirectory].compactMap({ $0 }) {
            do {
                let root = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard root.isSymbolicLink != true, root.isDirectory == true else { continue }
            } catch CocoaError.fileReadNoSuchFile {
                continue // Either directory can be absent on a fresh installation.
            }
            var enumerationError: Error?
            guard let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
                errorHandler: { _, error in enumerationError = error; return false }
            ) else { throw CocoaError(.fileReadUnknown) }

            for case let url as URL in enumerator where url.pathExtension == "jsonl" || (includeCompressed && url.lastPathComponent.hasSuffix(".jsonl.zst")) {
                let values: URLResourceValues
                do {
                    values = try url.resourceValues(forKeys: keys)
                } catch let error as CocoaError where error.isMissingRollout && directory == active && archivedDirectory != nil {
                    // A concurrent archive rename is picked up by the second enumeration.
                    continue
                }
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                files.append(url)
            }
            if let enumerationError { throw enumerationError }
        }
        return files
    }

    static func openRollout(_ file: URL, archivedDirectory: URL?) throws -> FileHandle {
        do {
            return try FileHandle(forReadingFrom: file)
        } catch let error as CocoaError where error.isMissingRollout {
            guard let archivedDirectory,
                  try archivedDirectory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true
            else { throw error }
            let moved = archivedDirectory.appendingPathComponent(file.lastPathComponent)
            let values = try moved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw error }
            return try FileHandle(forReadingFrom: moved)
        }
    }

    /// Session records can contain prompt and response text. Read them in small
    /// chunks and decode only fields used for accounting; raw session content is never
    /// retained beyond the current line or written by this widget.
    private enum ReadError: Error { case lineTooLarge }

    struct ResponseUsage: Equatable {
        let date: Date
        let tokens: Int64?

        func merging(_ other: Self) -> Self {
            Self(date: min(date, other.date), tokens: tokens == other.tokens ? tokens : nil)
        }
    }

    private static func readUsage(
        from handle: FileHandle, maximumLineBytes: Int,
        record: (Date, String?, Int64?) -> Void
    ) throws {
        let decoder = JSONDecoder()

        let fractionalTimestamp = ISO8601DateFormatter()
        fractionalTimestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeTimestamp = ISO8601DateFormatter()
        wholeTimestamp.formatOptions = [.withInternetDateTime]

        func consume(_ line: Data) {
            guard let header = try? decoder.decode(EventHeader.self, from: line),
                  header.type == "token_usage_record", let timestamp = header.timestamp,
                  let date = fractionalTimestamp.date(from: timestamp) ?? wholeTimestamp.date(from: timestamp)
            else { return }

            let payload = try? decoder.decode(ResponseEvent.self, from: line).payload
            record(date, payload?.id, payload?.count)
        }

        try readLines(from: handle, maximumLineBytes: maximumLineBytes, canSkip: {
            knownRootType($0).map { $0 != "token_usage_record" } ?? false
        }, consume: consume)
    }

    static func readLines(from handle: FileHandle, maximumLineBytes: Int, byteCount: UInt64? = nil,
                          canSkip: (Data) -> Bool, consume: (Data) -> Void) throws {
        var buffer = Data()
        var skippingLine = false
        var remaining = byteCount
        while remaining != 0 {
            let amount = Int(min(remaining ?? 65536, 65536))
            let chunk = try handle.read(upToCount: amount) ?? Data()
            if chunk.isEmpty {
                if remaining != nil { throw CocoaError(.fileReadCorruptFile) }
                break
            }
            if let count = remaining { remaining = count - UInt64(chunk.count) }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 0x0A)
                let end = newline ?? chunk.endIndex
                if !skippingLine {
                    let fragment = chunk[start..<end]
                    let available = maximumLineBytes - buffer.count
                    buffer.append(contentsOf: fragment.prefix(available))
                    if fragment.count > available {
                        guard canSkip(buffer) else { throw ReadError.lineTooLarge }
                        buffer.removeAll()
                        skippingLine = true
                    }
                }
                guard let newline else { break }
                if !buffer.isEmpty { autoreleasepool { consume(buffer) } }
                buffer.removeAll(keepingCapacity: true)
                skippingLine = false
                start = chunk.index(after: newline)
            }
        }
        if !buffer.isEmpty { autoreleasepool { consume(buffer) } }
    }

    /// Verify the root discriminator before discarding the tail of an oversized line.
    static func knownRootType(_ line: Data) -> String? {
        let prefix = line.prefix(4096)
        let decoder = JSONDecoder()
        for end in prefix.indices where prefix[end] == 0x2C || prefix[end] == 0x7D {
            var candidate = Data(prefix[..<end])
            candidate.append(0x7D)
            if let header = try? decoder.decode(EventHeader.self, from: candidate), !header.type.isEmpty {
                return header.type
            }
        }
        return nil
    }
}

private extension CocoaError {
    var isMissingRollout: Bool { code == .fileNoSuchFile || code == .fileReadNoSuchFile }
}

private struct EventHeader: Decodable {
    let type: String
    let timestamp: String?
}

struct ResponseEvent: Decodable {
    let payload: Payload

    struct Payload: Decodable {
        let responseID: String?
        let usage: Usage?
        var id: String? { responseID?.trimmingCharacters(in: .whitespacesAndNewlines) }
        var count: Int64? { usage?.totalTokens.flatMap { $0 >= 0 ? $0 : nil } }

        enum CodingKeys: String, CodingKey {
            case responseID = "response_id"
            case usage
        }
    }

    struct Usage: Decodable {
        let totalTokens: Int64?
        enum CodingKeys: String, CodingKey {
            case totalTokens = "total_tokens"
        }
    }
}
