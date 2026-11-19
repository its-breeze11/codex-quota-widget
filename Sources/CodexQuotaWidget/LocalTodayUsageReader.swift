import Foundation

/// Reads only timestamp and aggregate token counters from local Codex session logs.
/// This is deliberately separate from account history: it represents the current UTC
/// day on this machine and is replaced by Codex's archived value after the day closes.
enum LocalTodayUsageReader {
    static func usage(for day: String) async -> Int64? {
        await Task.detached(priority: .utility) {
            readUsage(for: day)
        }.value
    }

    private static func readUsage(for day: String) -> Int64? {
        let sessionsDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
        return usage(for: day, in: sessionsDirectory)
    }

    /// Explicit source for isolated callers; the application keeps its default source.
    static func usage(
        for day: String, in sessionsDirectory: URL, maximumLineBytes: Int = 8 * 1024 * 1024
    ) -> Int64? {
        guard maximumLineBytes > 0 else { return nil }
        guard DailyUsageBucket.utcDate(for: day) != nil else { return nil }
        guard let enumerator = FileManager.default.enumerator(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var total: Int64 = 0
        var foundTokenEvent = false

        for case let fileURL as URL in enumerator {
            guard
                fileURL.pathExtension == "jsonl",
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                values.isRegularFile == true,
                values.isSymbolicLink != true
            else {
                continue
            }
            do {
                let fileUsage = try readUsage(from: fileURL, for: day, maximumLineBytes: maximumLineBytes)
                let (next, overflow) = total.addingReportingOverflow(fileUsage.total)
                guard !overflow else { return nil }
                total = next
                foundTokenEvent = foundTokenEvent || fileUsage.foundTokenEvent
            } catch {
                return nil
            }
        }

        return foundTokenEvent ? total : nil
    }

    /// Session records can contain prompt and response text. Read them in small
    /// chunks and decode only token-count events; raw session content is never
    /// retained beyond the current line or written by this widget.
    private enum ReadError: Error { case counterOverflow, lineTooLarge }

    private static func readUsage(
        from fileURL: URL, for day: String, maximumLineBytes: Int
    ) throws -> (total: Int64, foundTokenEvent: Bool) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var buffer = Data()
        var skippingLine = false
        var total: Int64 = 0
        var foundTokenEvent = false
        var previousCumulativeTotal: Int64?

        let fractionalTimestamp = ISO8601DateFormatter()
        fractionalTimestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeTimestamp = ISO8601DateFormatter()
        wholeTimestamp.formatOptions = [.withInternetDateTime]

        func consume(_ line: Data) throws {
            guard
                let event = try? JSONDecoder().decode(TokenCountEvent.self, from: line),
                event.type == "event_msg",
                event.payload?.type == "token_count",
                let timestamp = event.timestamp,
                let date = fractionalTimestamp.date(from: timestamp) ?? wholeTimestamp.date(from: timestamp),
                let cumulativeTotal = event.payload?.info?.totalTokenUsage?.totalTokens,
                cumulativeTotal >= 0
            else {
                return
            }

            if DailyUsageBucket.utcDayKey(for: date) == day {
                let delta = previousCumulativeTotal.map {
                    cumulativeTotal >= $0 ? cumulativeTotal - $0 : cumulativeTotal
                } ?? cumulativeTotal
                let (next, overflow) = total.addingReportingOverflow(delta)
                guard !overflow else { throw ReadError.counterOverflow }
                total = next
                foundTokenEvent = true
            }
            previousCumulativeTotal = cumulativeTotal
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
                        guard isNonTokenRecordHeader(buffer) else { throw ReadError.lineTooLarge }
                        buffer.removeAll()
                        skippingLine = true
                    }
                }
                guard let newline else { break }
                if !buffer.isEmpty { try consume(buffer) }
                buffer.removeAll(keepingCapacity: true)
                skippingLine = false
                start = chunk.index(after: newline)
            }
        }
        if !buffer.isEmpty { try consume(buffer) }

        return (total, foundTokenEvent)
    }

    /// Codex writes the discriminators near the start of the JSONL envelope.
    /// Close a bounded prefix as a JSON object to verify the actual key path.
    /// A nested or quoted "type" in arbitrary content cannot classify the record.
    private static func isNonTokenRecordHeader(_ line: Data) -> Bool {
        let header = line.prefix(4096)
        let decoder = JSONDecoder()
        for boundary in header.indices where header[boundary] == 0x2C || header[boundary] == 0x7D {
            var candidate = Data(header[..<boundary])
            // Close the root, or close payload followed by the root.
            for _ in 0..<2 {
                candidate.append(0x7D)
                guard let event = try? decoder.decode(TokenCountEvent.self, from: candidate),
                      let type = event.type, !type.isEmpty else { continue }
                if type != "event_msg" { return true }
                if let subtype = event.payload?.type, !subtype.isEmpty {
                    return subtype != "token_count"
                }
            }
        }
        return false
    }
}

private struct TokenCountEvent: Decodable {
    let timestamp: String?
    let type: String?
    let payload: Payload?

    struct Payload: Decodable {
        let type: String?
        let info: Info?
    }

    struct Info: Decodable {
        let totalTokenUsage: TokenUsage?

        enum CodingKeys: String, CodingKey {
            case totalTokenUsage = "total_token_usage"
        }
    }

    struct TokenUsage: Decodable {
        let totalTokens: Int64?

        enum CodingKeys: String, CodingKey {
            case totalTokens = "total_tokens"
        }
    }
}
