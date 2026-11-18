import Foundation
import Testing
@testable import NotchGate

@Suite("Session transcript")
struct SessionTranscriptTests {
    private func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func prompt(_ text: String, uuid: String) -> Data {
        line(["type": "user", "uuid": uuid, "message": ["role": "user", "content": text]])
    }

    private func reply(_ blocks: [[String: Any]], uuid: String) -> Data {
        line(["type": "assistant", "uuid": uuid, "message": ["role": "assistant", "content": blocks]])
    }

    @Test func keepsPromptsAndRepliesButNotToolTraffic() {
        let messages = SessionTranscript.parse([
            prompt("what is the current branch", uuid: "u1"),
            reply([["type": "thinking", "thinking": "hmm"]], uuid: "a1"),
            reply([["type": "tool_use", "id": "t1", "name": "Bash", "input": [:]]], uuid: "a2"),
            line(["type": "user", "uuid": "r1", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t1", "content": "main"],
            ]]]),
            reply([["type": "text", "text": "You're on `main`."]], uuid: "a3"),
        ])

        #expect(messages == [
            ConversationMessage(id: "u1", role: .user, text: "what is the current branch"),
            ConversationMessage(id: "a3", role: .claude, text: "You're on `main`."),
        ])
    }

    @Test func joinsClaudesTextAcrossToolCallsIntoOneReply() {
        let messages = SessionTranscript.parse([
            prompt("fix it", uuid: "u1"),
            reply([["type": "text", "text": "Looking at the code."]], uuid: "a1"),
            reply([["type": "tool_use", "id": "t1", "name": "Read", "input": [:]]], uuid: "a2"),
            reply([["type": "text", "text": "Fixed."]], uuid: "a3"),
        ])

        #expect(messages.count == 2)
        #expect(messages[1] == ConversationMessage(id: "a1", role: .claude, text: "Looking at the code.\n\nFixed."))
    }

    @Test func skipsGeneratedUserEntriesAndSubagents() {
        let messages = SessionTranscript.parse([
            prompt("<command-name>/model</command-name>", uuid: "c1"),
            prompt("[Request interrupted by user]", uuid: "i1"),
            line(["type": "user", "uuid": "m1", "isMeta": true, "message": ["role": "user", "content": "meta"]]),
            line(["type": "assistant", "uuid": "s1", "isSidechain": true, "message": [
                "role": "assistant", "content": [["type": "text", "text": "subagent"]],
            ]]),
            prompt("real question", uuid: "u1"),
        ])

        #expect(messages.map(\.id) == ["u1"])
    }

    @Test func findsTheTranscriptByIdWhenNoPathWasReported() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("-tmp-shop")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("abc.jsonl")
        try (String(decoding: prompt("hello", uuid: "u1"), as: UTF8.self) + "\n").write(to: file, atomically: true, encoding: .utf8)

        let found = SessionTranscript.url(sessionID: "abc", reportedPath: nil, root: root)
        #expect(found?.standardizedFileURL == file.standardizedFileURL)
        #expect(found.flatMap(SessionTranscript.messages(in:))?.map(\.text) == ["hello"])
        #expect(SessionTranscript.url(sessionID: "missing", reportedPath: nil, root: root) == nil)
    }

    @Test func widensTheReadWhenToolOutputCrowdsOutTheConversation() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("wide-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let bulk = String(repeating: "x", count: 200_000)
        var text = String(decoding: prompt("early question", uuid: "u1"), as: UTF8.self) + "\n"
        for n in 0..<30 {
            text += String(decoding: line(["type": "user", "uuid": "r\(n)", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t", "content": bulk],
            ]]]), as: UTF8.self) + "\n"
        }
        try text.write(to: file, atomically: true, encoding: .utf8)

        #expect(SessionTranscript.messages(in: file)?.map(\.text) == ["early question"])
    }

    // MARK: Following

    private func text(_ lines: [Data]) -> Data {
        Data(lines.map { String(decoding: $0, as: UTF8.self) + "\n" }.joined().utf8)
    }

    private func append(_ data: Data, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.close()
    }

    @Test func aLaterPassReadsOnlyWhatWasAdded() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("follow-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = text([prompt("fix it", uuid: "u1"), reply([["type": "text", "text": "Looking."]], uuid: "a1")])
        try first.write(to: file)

        var follower = SessionTranscript.Follower()
        #expect(follower.update(from: file)?.map(\.text) == ["fix it", "Looking."])

        // Scribble over what was already read, in place: a pass that went back to it would lose it.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(repeating: UInt8(ascii: "x"), count: first.count - 1))
        try handle.close()
        try append(text([
            reply([["type": "tool_use", "id": "t1", "name": "Read", "input": [:]]], uuid: "a2"),
            reply([["type": "text", "text": "Fixed."]], uuid: "a3"),
            prompt("thanks", uuid: "u2"),
        ]), to: file)

        #expect(follower.update(from: file) == [
            ConversationMessage(id: "u1", role: .user, text: "fix it"),
            ConversationMessage(id: "a1", role: .claude, text: "Looking.\n\nFixed."),
            ConversationMessage(id: "u2", role: .user, text: "thanks"),
        ])
    }

    @Test func followingGivesTheSameMessagesAsAFreshRead() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("same-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data().write(to: file)
        var follower = SessionTranscript.Follower()
        for turn in 0..<4 {
            try append(text([
                prompt("question \(turn) about \"tool_use_id\"", uuid: "u\(turn)"),
                reply([["type": "thinking", "thinking": "hmm"]], uuid: "t\(turn)"),
                reply([["type": "text", "text": "part one"]], uuid: "a\(turn)"),
                line(["type": "user", "uuid": "r\(turn)", "message": ["role": "user", "content": [
                    ["type": "tool_result", "tool_use_id": "t", "content": "\"type\":\"user\""],
                ]]]),
                reply([["type": "text", "text": "part two"]], uuid: "b\(turn)"),
                prompt("[Request interrupted by user]", uuid: "i\(turn)"),
            ]), to: file)
            let followed = follower.update(from: file)
            #expect(followed == SessionTranscript.messages(in: file))
            #expect(followed?.count == (turn + 1) * 2)
        }
    }

    @Test func aLineStillBeingWrittenIsReadOnceItIsWhole() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("partial-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let second = String(decoding: prompt("second", uuid: "u2"), as: UTF8.self)
        try (text([prompt("first", uuid: "u1")]) + Data(second.prefix(20).utf8)).write(to: file)

        var follower = SessionTranscript.Follower()
        #expect(follower.update(from: file)?.map(\.text) == ["first"])
        try append(Data(second.dropFirst(20).utf8), to: file)
        // Whole now, though its newline hasn't landed; counted once when it does.
        #expect(follower.update(from: file)?.map(\.text) == ["first", "second"])
        try append(Data("\n".utf8), to: file)
        #expect(follower.update(from: file)?.map(\.text) == ["first", "second"])
    }

    @Test func startsOverWhenTheTranscriptIsReplacedOrShrinks() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("replaced-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try text([prompt("old one", uuid: "u1"), prompt("old two", uuid: "u2")]).write(to: file)
        var follower = SessionTranscript.Follower()
        #expect(follower.update(from: file)?.count == 2)

        // Replaced by a longer file (written aside and moved into place).
        try text([prompt("new one", uuid: "n1"), prompt("new two", uuid: "n2"), prompt("new three", uuid: "n3")])
            .write(to: file, options: .atomic)
        #expect(follower.update(from: file)?.map(\.text) == ["new one", "new two", "new three"])

        // Cut short in place.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: text([prompt("after", uuid: "s1")]))
        try handle.close()
        #expect(follower.update(from: file)?.map(\.text) == ["after"])
    }

    // MARK: Interrupted turns

    private func entry(_ type: String, _ content: Any, at seconds: TimeInterval, extra: [String: Any] = [:]) -> Data {
        var object: [String: Any] = [
            "type": type, "uuid": UUID().uuidString,
            "timestamp": Date(timeIntervalSince1970: seconds).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
            "message": ["role": type, "content": content],
        ]
        object.merge(extra) { $1 }
        return line(object)
    }

    private func interruption(_ text: String = "[Request interrupted by user]", at seconds: TimeInterval) -> Data {
        entry("user", [["type": "text", "text": text]], at: seconds)
    }

    @Test func aConversationThatEndsWithTheMarkerWasInterrupted() {
        let rejected = entry("user", [["type": "tool_result", "tool_use_id": "t1", "content": "rejected"]], at: 110)
        let lines = [
            entry("user", "fix it", at: 100),
            entry("assistant", [["type": "tool_use", "id": "t1", "name": "Bash", "input": [:]]], at: 105),
            rejected,
            interruption("[Request interrupted by user for tool use]", at: 111),
        ]
        #expect(SessionTranscript.interruptedAt(inTail: lines) == Date(timeIntervalSince1970: 111))
        // Bookkeeping, command output and subagent lines after it change nothing.
        let after = [
            line(["type": "file-history-snapshot", "snapshot": ["note": "\"type\":\"user\""]]),
            line(["type": "system", "subtype": "turn_duration"]),
            entry("user", "<local-command-stdout>Set model</local-command-stdout>", at: 120),
            entry("user", "note to self", at: 121, extra: ["isMeta": true]),
            entry("assistant", [["type": "text", "text": "subagent"]], at: 122, extra: ["isSidechain": true]),
        ]
        #expect(SessionTranscript.interruptedAt(inTail: lines + after) == Date(timeIntervalSince1970: 111))
    }

    @Test func anythingClaudeOrTheUserDidAfterTheMarkerMeansItMovedOn() {
        let interrupted = [entry("user", "fix it", at: 100), interruption(at: 110)]
        #expect(SessionTranscript.interruptedAt(inTail: interrupted) != nil)
        #expect(SessionTranscript.interruptedAt(inTail: interrupted + [entry("user", "try again", at: 120)]) == nil)
        #expect(SessionTranscript.interruptedAt(inTail: interrupted + [
            entry("assistant", [["type": "thinking", "thinking": "hmm"]], at: 121),
        ]) == nil)
        #expect(SessionTranscript.interruptedAt(inTail: interrupted + [
            entry("user", [["type": "tool_result", "tool_use_id": "t1", "content": "ok"]], at: 122),
        ]) == nil)
        #expect(SessionTranscript.interruptedAt(inTail: [entry("user", "fix it", at: 100)]) == nil)
        #expect(SessionTranscript.interruptedAt(inTail: []) == nil)
    }

    @Test func readsAnInterruptionFromTheEndOfATranscript() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("interrupted-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let bulk = String(repeating: "x", count: SessionTranscript.endingBytes)
        try text([
            entry("user", [["type": "tool_result", "tool_use_id": "t1", "content": bulk]], at: 100),
            interruption(at: 110),
            line(["type": "last-prompt", "lastPrompt": "fix it"]),
        ]).write(to: file)
        #expect(SessionTranscript.interruptedAt(in: file) == Date(timeIntervalSince1970: 110))
        #expect(SessionTranscript.interruptedAt(in: file.appendingPathExtension("missing")) == nil)
    }

    @Test func stampChangesWhenTheTranscriptGrows() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("stamp-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try "a\n".write(to: file, atomically: true, encoding: .utf8)
        let before = SessionTranscript.stamp(of: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("b\n".utf8))
        try handle.close()

        #expect(before != nil)
        #expect(SessionTranscript.stamp(of: file) != before)
        #expect(SessionTranscript.stamp(of: file.appendingPathExtension("missing")) == nil)
    }
}
