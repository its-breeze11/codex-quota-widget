import Foundation

/// Reads session fork metadata, timestamps and aggregate token counters from local Codex logs.
/// One scan supplies both the Beijing daily readout and the UTC history point.
enum LocalTodayUsageReader {
    typealias DailyTotals = (beijing: Int64?, utc: Int64?)

    static func usage(asOf date: Date) async -> DailyTotals {
        await Task.detached(priority: .utility) {
            let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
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
                var beijing = DayTotal(containing: date, timeZone: TimeZone(secondsFromGMT: 8 * 3600)!)
                var utc = DayTotal(containing: date, timeZone: TimeZone(secondsFromGMT: 0)!)
                for file in files {
                    let handle = try openRollout(file, archivedDirectory: archivedDirectory)
                    defer { try? handle.close() }
                    try readUsage(from: handle, maximumLineBytes: maximumLineBytes, beijing: &beijing, utc: &utc)
                }
                return (beijing.value, utc.value)
            } catch let error as CocoaError where attempt == 0 && error.isMissingRollout {
                continue
            } catch {
                return (nil, nil)
            }
        }
        return (nil, nil)
    }

    private static func rolloutFiles(in active: URL, archivedDirectory: URL?) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var files: [String: (url: URL, size: Int)] = [:]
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

            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                let values: URLResourceValues
                do {
                    values = try url.resourceValues(forKeys: keys)
                } catch let error as CocoaError where error.isMissingRollout && directory == active && archivedDirectory != nil {
                    // A concurrent archive rename is picked up by the second enumeration.
                    continue
                }
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                // Codex preserves the rollout filename on archive. Its segment suffix
                // distinguishes separate logs that share the same session ID.
                let name = url.lastPathComponent
                let size = values.fileSize ?? 0
                if let existing = files[name], existing.size >= size { continue }
                files[name] = (url, size)
            }
            if let enumerationError { throw enumerationError }
        }
        return files.values.map(\.url)
    }

    private static func openRollout(_ file: URL, archivedDirectory: URL?) throws -> FileHandle {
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

    private static func readUsage(
        from handle: FileHandle, maximumLineBytes: Int, beijing: inout DayTotal, utc: inout DayTotal
    ) throws {
        var buffer = Data()
        var skippingLine = false
        var previousCumulativeTotal: Int64?
        var isFork = false

        let fractionalTimestamp = ISO8601DateFormatter()
        fractionalTimestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeTimestamp = ISO8601DateFormatter()
        wholeTimestamp.formatOptions = [.withInternetDateTime]

        func consume(_ line: Data) {
            guard let event = try? JSONDecoder().decode(TokenCountEvent.self, from: line) else { return }
            if event.identifiesFork {
                isFork = true
                return
            }
            guard
                event.type == "event_msg",
                event.payload?.type == "token_count",
                let timestamp = event.timestamp,
                let date = fractionalTimestamp.date(from: timestamp) ?? wholeTimestamp.date(from: timestamp),
                let cumulativeTotal = event.payload?.info?.totalTokenUsage?.totalTokens,
                cumulativeTotal >= 0
            else {
                return
            }

            defer { previousCumulativeTotal = cumulativeTotal }
            let inBeijingDay = beijing.range.contains(date)
            let inUTCDay = utc.range.contains(date)
            guard inBeijingDay || inUTCDay else { return }

            let delta: Int64?
            if let previousCumulativeTotal {
                delta = cumulativeTotal >= previousCumulativeTotal ? cumulativeTotal - previousCumulativeTotal : cumulativeTotal
            } else if isFork {
                // The first cumulative value includes usage inherited from the parent.
                delta = event.payload?.info?.lastTokenUsage?.totalTokens.flatMap {
                    (0...cumulativeTotal).contains($0) ? $0 : nil
                }
            } else {
                delta = cumulativeTotal
            }
            if inBeijingDay { beijing.add(delta) }
            if inUTCDay { utc.add(delta) }
        }

        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            guard !chunk.isEmpty else { break }
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 0x0A)
                let end = newline ?? chunk.endIndex
                if !skippingLine {
                    let fragment = chunk[start..<end]
                    let available = maximumLineBytes - buffer.count
                    buffer.append(contentsOf: fragment.prefix(available))
                    if fragment.count > available {
                        guard let header = nonTokenRecordHeader(buffer) else { throw ReadError.lineTooLarge }
                        if header.identifiesFork { isFork = true }
                        buffer.removeAll()
                        skippingLine = true
                    }
                }
                guard let newline else { break }
                if !buffer.isEmpty { consume(buffer) }
                buffer.removeAll(keepingCapacity: true)
                skippingLine = false
                start = chunk.index(after: newline)
            }
        }
        if !buffer.isEmpty { consume(buffer) }
    }

    /// Codex writes the discriminators near the start of the JSONL envelope.
    /// Close a bounded prefix as a JSON object to verify the actual key path.
    /// A nested or quoted "type" in arbitrary content cannot classify the record.
    private static func nonTokenRecordHeader(_ line: Data) -> TokenCountEvent? {
        let header = line.prefix(4096)
        let decoder = JSONDecoder()
        var sessionHeader: TokenCountEvent?
        for boundary in header.indices where header[boundary] == 0x2C || header[boundary] == 0x7D {
            var candidate = Data(header[..<boundary])
            // Close the root, or close payload followed by the root.
            for _ in 0..<2 {
                candidate.append(0x7D)
                guard let event = try? decoder.decode(TokenCountEvent.self, from: candidate),
                      let type = event.type, !type.isEmpty else { continue }
                if type == "session_meta" {
                    // Fork metadata affects the first counter. Keep looking through the prefix.
                    if event.identifiesFork { return event }
                    sessionHeader = event
                    continue
                }
                if type != "event_msg" { return event }
                if let subtype = event.payload?.type, !subtype.isEmpty {
                    return subtype == "token_count" ? nil : event
                }
            }
        }
        return sessionHeader
    }
}

private extension CocoaError {
    var isMissingRollout: Bool { code == .fileNoSuchFile || code == .fileReadNoSuchFile }
}

private struct TokenCountEvent: Decodable {
    let timestamp: String?
    let type: String?
    let payload: Payload?

    var identifiesFork: Bool {
        type == "session_meta" && payload?.forkedFromID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    struct Payload: Decodable {
        let type: String?
        let info: Info?
        let forkedFromID: String?

        enum CodingKeys: String, CodingKey {
            case type, info
            case forkedFromID = "forked_from_id"
        }
    }

    struct Info: Decodable {
        let totalTokenUsage: TokenUsage?
        let lastTokenUsage: TokenUsage?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            totalTokenUsage = try fields.decodeIfPresent(TokenUsage.self, forKey: .totalTokenUsage)
            // An unusable last count matters only for a fork's first event on the requested day.
            lastTokenUsage = try? fields.decode(TokenUsage.self, forKey: .lastTokenUsage)
        }

        enum CodingKeys: String, CodingKey {
            case totalTokenUsage = "total_token_usage"
            case lastTokenUsage = "last_token_usage"
        }
    }

    struct TokenUsage: Decodable {
        let totalTokens: Int64?

        enum CodingKeys: String, CodingKey {
            case totalTokens = "total_tokens"
        }
    }
}
