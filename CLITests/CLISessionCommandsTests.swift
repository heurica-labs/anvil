import XCTest
@testable import AnvilCore

/// /rewind and /search: the rules over real temp files and real session JSON. No terminal is involved.
final class CLISessionCommandsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("anvil-session-cmds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Two requests over real files. Request 1 (at t0) changed a.txt from A0 to A1. Request 2 (ten minutes later)
    /// changed a.txt from A1 to A2 and created b.txt. The files on disk now hold the state after request 2.
    private func twoRequests(in dir: URL, historyIndexes: Bool = true) throws -> (session: Session, a: String, b: String) {
        let a = dir.appendingPathComponent("a.txt").path
        let b = dir.appendingPathComponent("b.txt").path
        try "A2".write(toFile: a, atomically: true, encoding: .utf8)
        try "B".write(toFile: b, atomically: true, encoding: .utf8)
        var s = Session(projectPath: dir.path)
        s.items = [
            ChatItem(kind: .user, text: "first request", date: t0, historyIndex: historyIndexes ? 0 : nil),
            ChatItem(kind: .assistant, text: "done one", date: t0.addingTimeInterval(30), final: true),
            ChatItem(kind: .user, text: "second request", date: t0.addingTimeInterval(600), historyIndex: historyIndexes ? 2 : nil),
            ChatItem(kind: .assistant, text: "done two", date: t0.addingTimeInterval(630), final: true),
        ]
        s.messages = [.user("first request"), .assistant("done one"), .user("second request"), .assistant("done two")]
        s.checkpoints = [
            Checkpoint(created: t0.addingTimeInterval(1), label: "first",
                       files: [FileSnapshot(path: a, original: "A0")]),
            Checkpoint(created: t0.addingTimeInterval(601), label: "second",
                       files: [FileSnapshot(path: a, original: "A1"), FileSnapshot(path: b, original: nil)]),
        ]
        return (s, a, b)
    }

    // MARK: /rewind: requests and the plan

    func testRequestsAreNumberedNewestFirstWithTheirFileCounts() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (s, _, _) = try twoRequests(in: dir)
        let reqs = SessionRewind.requests(in: s)
        XCTAssertEqual(reqs.map(\.number), [1, 2])
        XCTAssertEqual(reqs.map(\.text), ["second request", "first request"])
        XCTAssertEqual(reqs.map(\.files), [2, 1])   // request 2 touched a and b; request 1 only a
    }

    func testListLinesShowTheRequestsAndTheHint() {
        let reqs = [
            SessionRewind.Request(number: 1, itemIndex: 2, text: "fix the login bug", date: t0, files: 3),
            SessionRewind.Request(number: 2, itemIndex: 0, text: "add tests", date: t0, files: 0),
        ]
        let lines = SessionRewind.listLines(reqs, when: { _ in "2m ago" })
        XCTAssertEqual(lines[0], "1  fix the login bug   (2m ago, 3 files changed)")
        XCTAssertEqual(lines[1], "2  add tests   (2m ago, no files changed)")
        XCTAssertEqual(lines.last, "Rewind with /rewind N")
    }

    func testPlanForRequestCoversEveryNewerCheckpoint() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (s, a, b) = try twoRequests(in: dir)
        let newest = try XCTUnwrap(SessionRewind.plan(in: s, number: 1))
        XCTAssertEqual(newest.itemIndex, 2)
        XCTAssertEqual(newest.requests, 1)
        XCTAssertEqual(newest.files, [a, b].sorted())
        let oldest = try XCTUnwrap(SessionRewind.plan(in: s, number: 2))
        XCTAssertEqual(oldest.itemIndex, 0)
        XCTAssertEqual(oldest.requests, 2)
        XCTAssertEqual(oldest.files, [a, b].sorted())
        XCTAssertNil(SessionRewind.plan(in: s, number: 3))
    }

    func testConfirmationQuestionNamesRequestsAndFiles() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (s, _, _) = try twoRequests(in: dir)
        let plan = try XCTUnwrap(SessionRewind.plan(in: s, number: 2))
        XCTAssertEqual(SessionRewind.question(plan), "Rewind 2 requests and restore 2 files? [y/N]")
        XCTAssertEqual(SessionRewind.count(1, "file"), "1 file")
    }

    // MARK: /rewind: applying it

    func testRewindToNewestRequestRestoresOnlyItsFilesAndCutsTheConversation() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var (s, a, b) = try twoRequests(in: dir)
        let plan = try XCTUnwrap(SessionRewind.plan(in: s, number: 1))
        let outcome = try SessionRewind.apply(&s, plan: plan)

        XCTAssertTrue(outcome.conversationCut)
        XCTAssertEqual(try String(contentsOfFile: a, encoding: .utf8), "A1")   // request 1's end state
        XCTAssertFalse(FileManager.default.fileExists(atPath: b))              // created by request 2
        XCTAssertEqual(s.items.map(\.text), ["first request", "done one"])
        XCTAssertEqual(s.messages.count, 2)
        XCTAssertEqual(s.checkpoints.map(\.restored), [false, true])
    }

    func testRewindToOldestRequestRestoresEveryChangeAndEmptiesTheConversation() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var (s, a, b) = try twoRequests(in: dir)
        let plan = try XCTUnwrap(SessionRewind.plan(in: s, number: 2))
        let outcome = try SessionRewind.apply(&s, plan: plan)

        XCTAssertTrue(outcome.conversationCut)
        XCTAssertEqual(try String(contentsOfFile: a, encoding: .utf8), "A0")   // the original content
        XCTAssertFalse(FileManager.default.fileExists(atPath: b))
        XCTAssertEqual(Set(outcome.restored), [a, b])
        XCTAssertTrue(s.items.isEmpty)
        XCTAssertTrue(s.messages.isEmpty)
    }

    func testWithoutAHistoryPositionOnlyFilesAreRestored() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var (s, a, _) = try twoRequests(in: dir, historyIndexes: false)
        let plan = try XCTUnwrap(SessionRewind.plan(in: s, number: 1))
        let outcome = try SessionRewind.apply(&s, plan: plan)

        XCTAssertFalse(outcome.conversationCut)
        XCTAssertEqual(try String(contentsOfFile: a, encoding: .utf8), "A1")
        XCTAssertEqual(s.items.count, 4)       // the transcript is left alone
        XCTAssertEqual(s.messages.count, 4)    // and so is the conversation
    }

    func testCompactionAfterTheRequestAlsoRestoresFilesOnly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var (s, a, _) = try twoRequests(in: dir)
        s.compactedAt = t0.addingTimeInterval(700)   // compacted after request 2 started
        let plan = try XCTUnwrap(SessionRewind.plan(in: s, number: 1))
        let outcome = try SessionRewind.apply(&s, plan: plan)

        XCTAssertFalse(outcome.conversationCut)
        XCTAssertEqual(try String(contentsOfFile: a, encoding: .utf8), "A1")
        XCTAssertEqual(s.messages.count, 4)
    }

    func testRefusedWhileTheAgentRuns() {
        XCTAssertNotNil(SessionRewind.blockedReason(running: true))
        XCTAssertNil(SessionRewind.blockedReason(running: false))
        XCTAssertFalse(InteractiveCommands.runningCommands.contains("rewind"))
        XCTAssertFalse(InteractiveCommands.runningCommands.contains("search"))
    }

    // MARK: /search

    /// A session file as the session store writes it.
    private func sessionData(title: String, text: String, updated: Date, id: UUID = UUID()) throws -> Data {
        var s = Session(projectPath: "/tmp/project")
        s.id = id
        s.title = title
        s.updated = updated
        s.items = [ChatItem(kind: .user, text: text, date: updated)]
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(s)
    }

    func testSearchMatchesTitlesAndMessagesCaseInsensitively() throws {
        let old = t0
        let files = [
            try sessionData(title: "Fix the login bug", text: "why does it fail", updated: old),
            try sessionData(title: "Refactor parser", text: "Please CHECK the LOGIN flow", updated: old.addingTimeInterval(60)),
            try sessionData(title: "Unrelated", text: "nothing here", updated: old.addingTimeInterval(120)),
        ]
        let hits = SessionSearch.hits("login", among: files)
        XCTAssertEqual(hits.map(\.title), ["Refactor parser", "Fix the login bug"])   // newest first
        XCTAssertEqual(hits[0].match, "LOGIN")          // the match keeps the text's own case
        XCTAssertEqual(hits[1].match, "login")          // a title match is found too
    }

    func testSearchReturnsNothingForBlankOrNoMatch() throws {
        let files = [try sessionData(title: "Anything", text: "text", updated: t0)]
        XCTAssertEqual(SessionSearch.hits("   ", among: files), [])
        XCTAssertEqual(SessionSearch.hits("missing", among: files), [])
    }

    func testSearchCapsAtTwentyNewestFirst() throws {
        var files: [Data] = []
        for i in 0..<25 {
            files.append(try sessionData(title: "session \(i)", text: "needle \(i)", updated: t0.addingTimeInterval(Double(i) * 60)))
        }
        let hits = SessionSearch.hits("needle", among: files)
        XCTAssertEqual(hits.count, SessionSearch.limit)
        XCTAssertEqual(SessionSearch.limit, 20)
        XCTAssertEqual(hits.first?.title, "session 24")
        XCTAssertEqual(hits.last?.title, "session 5")
    }

    func testSnippetAroundTheFirstMatchWithEllipses() {
        let text = String(repeating: "word ", count: 40) + "needle" + " and then some more words after it" + String(repeating: " filler", count: 20)
        let s = SessionSearch.snippet(in: text, query: "NEEDLE")
        XCTAssertEqual(s?.match, "needle")
        XCTAssertTrue(s?.before.hasPrefix("…") ?? false)
        XCTAssertTrue(s?.after.hasSuffix("…") ?? false)
        XCTAssertLessThanOrEqual(s?.before.count ?? 0, 41)
        XCTAssertNil(SessionSearch.snippet(in: "no match here", query: "needle"))
    }

    func testSnippetCollapsesWhitespace() {
        let s = SessionSearch.snippet(in: "first line\n\nsecond   needle", query: "needle")
        XCTAssertEqual(s?.before, "first line second ")
    }

    func testSearchLinesHaveIDTitleSnippetAndResumeHint() throws {
        let id = UUID()
        let files = [try sessionData(title: "Fix the login bug", text: "why does the login fail", updated: t0, id: id)]
        let hits = SessionSearch.hits("login", among: files)
        let lines = SessionSearch.lines(hits, when: { _ in "1h ago" }, width: 200).map { Ansi.stripped($0) }
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix(String(id.uuidString.lowercased().prefix(8))))
        XCTAssertTrue(lines[0].contains("Fix the login bug"))
        XCTAssertTrue(lines[0].contains("1h ago"))
        XCTAssertTrue(lines[0].contains("login"))
        XCTAssertTrue(lines[1].hasPrefix("Resume with /resume ID"))
    }

    func testSearchReadsTheSessionFolder() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try sessionData(title: "Deploy notes", text: "push to staging", updated: t0)
            .write(to: dir.appendingPathComponent("one.json"))
        try sessionData(title: "Other", text: "unrelated", updated: t0)
            .write(to: dir.appendingPathComponent("two.json"))
        try Data("not json".utf8).write(to: dir.appendingPathComponent("broken.json"))
        let hits = SessionSearch.search("STAGING", in: dir)
        XCTAssertEqual(hits.map(\.title), ["Deploy notes"])
    }

    func testSearchOverManySessionsStaysQuick() throws {
        let files = try (0..<300).map { i in
            try sessionData(title: "session \(i)", text: i % 50 == 0 ? "needle" : "plain text \(i)", updated: t0.addingTimeInterval(Double(i)))
        }
        XCTAssertEqual(SessionSearch.hits("needle", among: files).count, 6)
    }

    // MARK: Help and completion

    func testHelpListsRewindAndSearch() {
        let help = InteractiveCommands.helpText(project: nil)
        XCTAssertTrue(help.contains("/rewind"))
        XCTAssertTrue(help.contains("/search"))
    }

    func testCompletionOffersRewindAndResume() {
        let out = InteractiveCommands.completions(text: "/re", cursor: 3, project: nil, files: [])
        XCTAssertEqual(Set(out), ["/rewind ", "/resume "])
    }
}
