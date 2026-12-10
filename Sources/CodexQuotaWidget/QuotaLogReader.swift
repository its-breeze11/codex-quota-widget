import Foundation

/// Backfills quota observations around the visible cutoffs, including the
/// predecessor of the first day. Prompts and response content are never retained.
enum QuotaLogReader {
    private struct Event: Decodable {
        let type: String
        let timestamp: String
        let payload: Payload
        struct Payload: Decodable {
            let type: String
            let rate_limits: Limits?
        }
        struct Limits: Decodable {
            let limit_id: String?
            let primary: Window?
        }
        struct Window: Decodable {
            let used_percent: Int
            let resets_at: Int64?
            let window_minutes: Int64?
        }
    }

    static func samples(since firstCutoff: Date, in home: URL) throws -> [QuotaSample] {
        let archived = home.appendingPathComponent("archived_sessions")
        let files = try LocalTodayUsageReader.rolloutFiles(in: home.appendingPathComponent("sessions"),
                                                           archivedDirectory: archived, includeCompressed: true)
        // Standard rollout files are appended chronologically. After finding a
        // predecessor, older unmodified archives cannot contribute a later sample.
        let dated = try files.map { url in
            (url, try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantFuture)
        }.sorted { $0.1 > $1.1 }
        let decoder = JSONDecoder()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions.insert(.withFractionalSeconds)
        let whole = ISO8601DateFormatter()
        let discriminator = Data("\"rate_limits\"".utf8)
        var predecessor: QuotaSample?
        var recent: [QuotaSample] = []
        for (file, modified) in dated {
            if let predecessor, modified < predecessor.time { break }
            let input = try LocalTodayUsageReader.openRollout(file, archivedDirectory: archived)
            defer { try? input.close() }
            try withStream(file, input) { stream in
                try LocalTodayUsageReader.readLines(from: stream, maximumLineBytes: 8 * 1024 * 1024,
                    canSkip: { prefix in
                        guard let type = LocalTodayUsageReader.knownRootType(prefix) else { return false }
                        if type != "event_msg" { return true }
                        // Confirm the nested event discriminator before discarding a long message.
                        return isOtherEvent(prefix)
                    }) { line in
                    guard line.range(of: discriminator) != nil,
                          let event = try? decoder.decode(Event.self, from: line),
                          event.type == "event_msg", event.payload.type == "token_count",
                          let limits = event.payload.rate_limits, limits.limit_id == nil || limits.limit_id == "codex",
                          let w = limits.primary, (0...100).contains(w.used_percent),
                          let time = fractional.date(from: event.timestamp) ?? whole.date(from: event.timestamp)
                    else { return }
                    let window = RateLimitWindow(usedPercent: w.used_percent, windowDurationMins: w.window_minutes, resetsAt: w.resets_at)
                    let sample = QuotaSample(time: time, window: window)
                    if time > firstCutoff { recent.append(sample) }
                    else if predecessor == nil || time > predecessor!.time { predecessor = sample }
                }
            }
        }
        if let predecessor { recent.append(predecessor) }
        return recent
    }

    private static func isOtherEvent(_ data: Data) -> Bool {
        struct Envelope: Decodable {
            struct Payload: Decodable { let type: String }
            let payload: Payload
        }
        let head = data.prefix(4096)
        for i in head.indices where head[i] == 44 || head[i] == 125 {
            var candidate = Data(head[..<i])
            candidate.append(contentsOf: [125, 125])
            if let e = try? JSONDecoder().decode(Envelope.self, from: candidate) {
                return e.payload.type != "token_count"
            }
        }
        return false
    }

    private static func withStream(_ file: URL, _ input: FileHandle,
                                   read: (FileHandle) throws -> Void) throws {
        guard file.pathExtension == "zst" else { return try read(input) }
        let paths = ["/usr/bin/zstd", "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw CocoaError(.executableNotLoadable)
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-dc"]
        process.standardInput = input
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            try? pipe.fileHandleForReading.close()
            if process.isRunning { process.waitUntilExit() }
        }
        try read(pipe.fileHandleForReading)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
}
