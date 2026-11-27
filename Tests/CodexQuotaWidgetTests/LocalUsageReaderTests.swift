import XCTest

@testable import CodexQuotaWidget

final class LocalUsageReaderTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    func testCumulativeDeltasResetAndDuplicateEvents() throws {
        try file(
            "a.jsonl",
            [
                event("2031-01-01T23:59:00Z", 100), event("2031-01-02T00:01:00Z", 150),
                event("2031-01-02T00:02:00Z", 5), event("2031-01-02T00:03:00Z", 5),
                event("2031-01-02T00:04:00Z", 8),
            ])
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 58)
    }
    func testArchiveMoveCountsEachRolloutSegmentOnceInBothWindows() throws {
        let active = root.appendingPathComponent("sessions")
        let archive = root.appendingPathComponent("archived_sessions")
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2031-01-02T10:00:00Z"))
        let segment = "rollout-2031-01-01T23-59-00-00000000-0000-4000-8000-000000000001"
        let activePath = "sessions/2031/01/01/"
        try FileManager.default.createDirectory(atPath: root.appendingPathComponent(activePath).path,
                                                withIntermediateDirectories: true)
        let meta = #"{"type":"session_meta","payload":{"id":"synthetic-session"}}"#
        try file(activePath + segment + ".jsonl", [meta, event("2031-01-01T23:59:00Z", 10)])
        try file(activePath + segment + "_1.jsonl", [meta, event("2031-01-02T00:01:00Z", 7)])

        func check(_ beijing: Int64, _ utc: Int64) {
            let totals = LocalTodayUsageReader.usage(asOf: date, in: active, archivedDirectory: archive)
            XCTAssertEqual(totals.beijing, beijing)
            XCTAssertEqual(totals.utc, utc)
        }
        check(17, 7) // Archive directory does not yet exist.
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let source = root.appendingPathComponent(activePath + segment + ".jsonl")
        let target = archive.appendingPathComponent(segment + ".jsonl")
        try FileManager.default.copyItem(at: source, to: target)
        check(17, 7)
        try file("archived_sessions/" + segment + ".jsonl",
                 [meta, event("2031-01-01T23:59:00Z", 10), event("2031-01-02T00:02:00Z", 14)])
        check(21, 11) // Prefer the complete copy when both names are visible.
        try FileManager.default.removeItem(at: source)
        check(21, 11)
        try FileManager.default.moveItem(at: root.appendingPathComponent(activePath + segment + "_1.jsonl"),
                                         to: archive.appendingPathComponent(segment + "_1.jsonl"))
        check(21, 11)
    }

    func testBeijingMidnightAndUTCMidnightProduceSeparateTotals() throws {
        let records = [
            event("2031-01-01T15:59:59Z", 100),
            event("2031-01-02T00:00:00+08:00", 105),
            event("2031-01-02T07:59:59+08:00", 112),
        ]
        let clock = ISO8601DateFormatter()
        try file("a.jsonl", records)
        let early = LocalTodayUsageReader.usage(asOf: try XCTUnwrap(clock.date(from: "2031-01-02T07:59:59+08:00")), in: root)
        XCTAssertEqual(early.beijing, 12)
        XCTAssertEqual(early.utc, 112)

        let boundary = try XCTUnwrap(clock.date(from: "2031-01-02T08:00:00+08:00"))
        let noUTCEvent = LocalTodayUsageReader.usage(asOf: boundary, in: root)
        XCTAssertEqual(noUTCEvent.beijing, 12)
        XCTAssertNil(noUTCEvent.utc)

        try file("a.jsonl", records + [event("2031-01-02T00:00:00Z", 115)])
        let morning = LocalTodayUsageReader.usage(asOf: boundary, in: root)
        XCTAssertEqual(morning.beijing, 15)
        XCTAssertEqual(morning.utc, 3)
    }

    func testForkFirstCountExcludesParentAndKeepsCumulativeBaseline() throws {
        let fork = #"{"type":"session_meta","payload":{"forked_from_id":"parent"}}"#
        let records = [
            event("2031-01-02T00:00:00Z", 103, last: 3),
            event("2031-01-02T00:01:00Z", 103, last: 3),
            event("2031-01-02T00:02:00Z", 108),
            event("2031-01-02T00:03:00Z", 2),
        ]
        try file("a.jsonl", [fork] + records)
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 10)
        for header in [#"{"type":"session_meta","payload":{}}"#,
                       #"{"type":"session_meta","payload":{"forked_from_id":""}}"#,
                       #"{"type":"response_item","payload":{"forked_from_id":"parent"}}"#] {
            try file("a.jsonl", [header] + records)
            XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 110)
        }
    }

    func testForkWithUnusableFirstIncrementOnlyAffectsItsOwnDay() throws {
        let fork = #"{"type":"session_meta","payload":{"forked_from_id":"parent"}}"#
        for last: Int64? in [nil, -1, 101] {
            try file("a.jsonl", [fork, event("2031-01-01T23:59:00Z", 100, last: last),
                                 event("2031-01-02T00:01:00Z", 107, last: 1)])
            XCTAssertNil(LocalTodayUsageReader.usage(for: "2031-01-01", in: root))
            XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 7)
        }
    }

    func testOversizedSessionMetadataCanConfirmForkBeforeDiscardingTail() throws {
        let text = String(repeating: "x", count: 3000)
        let header = #"{"type":"session_meta","payload":{"forked_from_id":"parent","padding":"\#(text)"}}"#
        try file("a.jsonl", [header, event("2031-01-02T00:00:00Z", 100, last: 0)])
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root, maximumLineBytes: 512), 0)
    }

    func testOffsetTimestampsAreAssignedToUTCDate() throws {
        try file(
            "a.jsonl",
            [
                event("2031-01-01T22:00:00Z", 100), event("2031-01-02T00:30:00+01:00", 110),
                event("2031-01-01T23:45:00-01:00", 130),
            ])
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 20)
    }
    func testFractionalTimestampsAndFinalLineWithoutNewline() throws {
        try file(
            "a.jsonl",
            [event("2031-01-02T00:01:00.123Z", 1), event("2031-01-02T00:02:00.123456Z", 3)],
            newline: false)
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 3)
    }
    func testMalformedNegativeAndNonTokenEventsDoNotInventZero() throws {
        try file(
            "a.jsonl",
            [
                "{broken", event("2031-01-02BAD", 99), event("2031-01-02T00:00:00Z", Int64.min),
                #"{"type":"response_item","payload":{"text":"synthetic-only"}}"#,
            ])
        XCTAssertNil(LocalTodayUsageReader.usage(for: "2031-01-02", in: root))
        try file("b.jsonl", [event("2031-01-02T00:02:00Z", 0)])
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 0)
    }
    func testSymlinkHiddenAndOtherExtensionsAreIgnored() throws {
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try file("outside/foreign.jsonl", [event("2031-01-02T00:00:00Z", 99)])
        let scan = root.appendingPathComponent("scan")
        try FileManager.default.createDirectory(at: scan, withIntermediateDirectories: true)
        try file("scan/owned.jsonl", [event("2031-01-02T00:00:00Z", 4)])
        try file("scan/other.txt", [event("2031-01-02T00:00:00Z", 8)])
        try file("scan/.hidden.jsonl", [event("2031-01-02T00:00:00Z", 8)])
        try FileManager.default.createSymbolicLink(
            at: scan.appendingPathComponent("link.jsonl"),
            withDestinationURL: outside.appendingPathComponent("foreign.jsonl"))
        try FileManager.default.createSymbolicLink(
            at: scan.appendingPathComponent("directory-link"), withDestinationURL: outside)
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: scan), 4)
    }
    func testOverflowWithinAndAcrossFilesReturnsUnavailable() throws {
        try file(
            "a.jsonl",
            [
                event("2031-01-02T00:00:00Z", Int64.max), event("2031-01-02T00:01:00Z", 0),
                event("2031-01-02T00:02:00Z", 1),
            ])
        XCTAssertNil(LocalTodayUsageReader.usage(for: "2031-01-02", in: root))
        try file("a.jsonl", [event("2031-01-02T00:00:00Z", Int64.max)])
        try file("b.jsonl", [event("2031-01-02T00:00:00Z", 1)])
        XCTAssertNil(LocalTodayUsageReader.usage(for: "2031-01-02", in: root))
    }
    func testMissingEmptyAndInvalidDayAreUnavailable() throws {
        XCTAssertNil(
            LocalTodayUsageReader.usage(
                for: "2031-01-02", in: root.appendingPathComponent("absent")))
        XCTAssertNil(LocalTodayUsageReader.usage(for: "2031-01-02", in: root))
        try file("a.jsonl", [event("2031-01-02T00:00:00Z", 3)])
        for invalid in ["", "2031-01-0", "2031-02-30"] {
            XCTAssertNil(LocalTodayUsageReader.usage(for: invalid, in: root))
        }
    }
    func testLargeSyntheticNonMetricLineDoesNotPersistOrLoseNextCounter() throws {
        let text = String(repeating: "synthetic-content-", count: 140_000)
        let data = try JSONSerialization.data(withJSONObject: [
            "type": "response_item", "payload": ["text": text],
        ])
        try file(
            "a.jsonl", [String(decoding: data, as: UTF8.self), event("2031-01-02T00:01:00Z", 6)])
        let url = root.appendingPathComponent("a.jsonl")
        let before = try Data(contentsOf: url)
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 6)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["a.jsonl"])
    }
    func testOversizedNonTokenRecordsPreserveBaselineAndResumeAfterNewline() throws {
        let padding = String(repeating: "x", count: 150_000)
        let compacted = #"{"ordinal":1,"type":"compacted","payload":{"text":"\#(padding)"}}"#
        let message = #"{"type":"event_msg","payload":{"type":"agent_message","text":"\#(padding)"}}"#
        try file("a.jsonl", [
            event("2031-01-01T23:59:00Z", 100), compacted, message,
            event("2031-01-02T00:01:00Z", 108), compacted,
        ], newline: false)
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root, maximumLineBytes: 512), 8)
    }

    func testOversizedPossibleTokenRecordCannotBeClassifiedByNestedOrQuotedType() throws {
        let padding = String(repeating: "x", count: 2_000)
        let headers = [
            #"{"payload":{"extra":{"type":"compacted"}},"type":"event_msg","padding":""#,
            #"{"note":"\"type\":\"compacted\"","padding":""#,
            #"{"type":"event_msg","payload":{"type":"token_count"},"padding":""#,
        ]
        for header in headers {
            try file("a.jsonl", [event("2031-01-02T00:01:00Z", 8), header + padding + #""}"#])
            XCTAssertNil(LocalTodayUsageReader.usage(for: "2031-01-02", in: root, maximumLineBytes: 512))
        }
    }

    func testUnreadableRegularFileMakesWholeScanUnavailableAndRecovers() throws {
        try file("a.jsonl", [event("2031-01-02T00:00:00Z", 10)])
        try file("b.jsonl", [event("2031-01-02T00:00:00Z", 20)])
        let first = root.appendingPathComponent("a.jsonl")
        let second = root.appendingPathComponent("b.jsonl")
        let firstBytes = try Data(contentsOf: first)
        let secondBytes = try Data(contentsOf: second)
        let originalPermissions = try FileManager.default.attributesOfItem(atPath: first.path)[.posixPermissions]
        defer {
            if let originalPermissions {
                try? FileManager.default.setAttributes([.posixPermissions: originalPermissions], ofItemAtPath: first.path)
            }
        }
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 30)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: first.path)
        XCTAssertThrowsError(try FileHandle(forReadingFrom: first), "fixture must deny a regular-file open")
        XCTAssertNil(LocalTodayUsageReader.usage(for: "2031-01-02", in: root),
                     "an unreadable source must not be silently omitted from the total")
        try FileManager.default.setAttributes([.posixPermissions: originalPermissions!], ofItemAtPath: first.path)
        XCTAssertEqual(LocalTodayUsageReader.usage(for: "2031-01-02", in: root), 30)
        XCTAssertEqual(try Data(contentsOf: first), firstBytes)
        XCTAssertEqual(try Data(contentsOf: second), secondBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["a.jsonl", "b.jsonl"])
    }

    private func event(_ timestamp: String, _ count: Int64, last: Int64? = nil) -> String {
        var info = ["total_token_usage": ["total_tokens": count]]
        if let last { info["last_token_usage"] = ["total_tokens": last] }
        let object: [String: Any] = [
            "timestamp": timestamp, "type": "event_msg",
            "payload": [
                "type": "token_count", "info": info,
            ],
        ]
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func file(_ name: String, _ lines: [String], newline: Bool = true) throws {
        try Data((lines.joined(separator: "\n") + (newline ? "\n" : "")).utf8).write(
            to: root.appendingPathComponent(name))
    }
}
