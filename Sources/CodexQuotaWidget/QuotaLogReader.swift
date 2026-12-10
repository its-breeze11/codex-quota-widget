import Foundation

typealias TokenObservation = LocalTodayUsageReader.ResponseUsage

/// The index contains accounting fields only. An archive rename or rewrite
/// replaces a file's contribution; complete plain JSONL files resume at EOF.
actor QuotaLogReader {
    struct Result {
        let tokens: [TokenObservation]
        let samples: [QuotaSample]
    }

    private struct Header: Decodable {
        let timestamp: String?
        let type: String
    }
    private struct Event: Decodable {
        let payload: Payload
        struct Payload: Decodable {
            let type: String
            let rate_limits: Limits?
            let info: Info?
        }
        struct Info: Decodable { let total_token_usage: ResponseEvent.Usage? }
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

    private struct FileIndex {
        var inode: UInt64 = 0
        var size: UInt64 = 0
        var modified = Date.distantPast
        var terminated = false
        var responses: [String: TokenObservation] = [:]
        var invalid: [TokenObservation] = []
        var samples: [QuotaSample] = []
        var legacyCounts: [Date] = []
    }
    private var cache: [URL: FileIndex] = [:]
    private let decoder = JSONDecoder()
    private let whole = ISO8601DateFormatter()
    private let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter
    }()

    func read(since start: Date, in home: URL) throws -> Result {
        let active = home.appendingPathComponent("sessions")
        let archive = home.appendingPathComponent("archived_sessions")
        guard [active, archive].contains(where: { FileManager.default.fileExists(atPath: $0.path) })
        else { throw CocoaError(.fileReadNoSuchFile) }
        let files = try LocalTodayUsageReader.rolloutFiles(in: active, archivedDirectory: archive, includeCompressed: true)
        let visible = Set(files)
        cache = cache.filter { visible.contains($0.key) }
        for file in files {
            try autoreleasepool { try update(file, archive: archive) }
        }
        var responses: [String: TokenObservation] = [:]
        var tokens: [TokenObservation] = []
        var samples: [QuotaSample] = []
        var predecessor: QuotaSample?
        for index in cache.values {
            for (id, event) in index.responses {
                responses[id] = responses[id]?.merging(event) ?? event
            }
            tokens += index.invalid.filter { $0.date >= start }
            if index.responses.isEmpty {
                tokens += index.legacyCounts.filter { $0 >= start }.map { TokenObservation(date: $0, tokens: nil) }
            }
            for sample in index.samples {
                if sample.time >= start { samples.append(sample) }
                else if sample.time > (predecessor?.time ?? .distantPast) { predecessor = sample }
            }
        }
        if let predecessor { samples.append(predecessor) }
        tokens += responses.values.filter { $0.date >= start }
        return Result(tokens: tokens, samples: samples)
    }

    private func update(_ file: URL, archive: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let date = attrs[.modificationDate] as? Date ?? .distantPast
        let previous = cache[file]
        if let previous, previous.inode == inode, previous.modified == date, previous.size == size { return }
        let handle = try LocalTodayUsageReader.openRollout(file, archivedDirectory: archive)
        defer { try? handle.close() }
        var index = FileIndex()
        if let previous, file.pathExtension == "jsonl", previous.inode == inode,
           previous.terminated, previous.size < size {
            index = previous
            try handle.seek(toOffset: index.size)
        }
        let byteCount = file.pathExtension == "jsonl" ? size - index.size : nil
        try Self.withStream(file, handle) { stream in
            try LocalTodayUsageReader.readLines(from: stream, maximumLineBytes: 8 * 1024 * 1024, byteCount: byteCount, canSkip: { prefix in
                guard let type = LocalTodayUsageReader.knownRootType(prefix) else { return false }
                if type == "event_msg" { return Self.isOtherEvent(prefix) }
                return type != "token_usage_record"
            }) { line in consume(line, into: &index) }
        }
        index.inode = inode
        index.modified = date
        index.size = size
        index.terminated = false
        if file.pathExtension == "jsonl", size > 0 {
            try handle.seek(toOffset: size - 1)
            index.terminated = try handle.read(upToCount: 1)?.first == 10
        }
        cache[file] = index
    }

    private func consume(_ line: Data, into index: inout FileIndex) {
        guard let header = try? decoder.decode(Header.self, from: line),
              header.type == "token_usage_record" || header.type == "event_msg",
              let timestamp = header.timestamp else { return }
        if header.type == "token_usage_record" {
            guard let date = fractional.date(from: timestamp) ?? whole.date(from: timestamp) else { return }
            let payload = try? decoder.decode(ResponseEvent.self, from: line).payload
            let response = TokenObservation(date: date, tokens: payload?.count)
            guard let id = payload?.id, !id.isEmpty else {
                index.invalid.append(TokenObservation(date: date, tokens: nil))
                return
            }
            index.responses[id] = index.responses[id]?.merging(response) ?? response
        } else if let event = try? decoder.decode(Event.self, from: line).payload, event.type == "token_count",
                  let date = fractional.date(from: timestamp) ?? whole.date(from: timestamp) {
            if event.info?.total_token_usage?.totalTokens != nil { index.legacyCounts.append(date) }
            guard let limits = event.rate_limits, limits.limit_id == nil || limits.limit_id == "codex",
                  let w = limits.primary, (0...100).contains(w.used_percent) else { return }
            let window = RateLimitWindow(usedPercent: w.used_percent, windowDurationMins: w.window_minutes, resetsAt: w.resets_at)
            index.samples.append(QuotaSample(time: date, window: window))
        }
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
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        do {
            try read(pipe.fileHandleForReading)
        } catch {
            try? pipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            finished.wait()
            throw error
        }
        finished.wait()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }
}
