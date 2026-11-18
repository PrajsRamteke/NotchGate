import Darwin
import Foundation
import NotchGateKit

/// One message in a session's conversation, as the notch shows it.
struct ConversationMessage: Identifiable, Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case user, claude
    }

    let id: String
    let role: Role
    var text: String
}

/// Reads a session's conversation out of its Claude Code transcript: what the
/// person typed and what Claude wrote back, without tool calls, tool output or
/// thinking. Runs off the main thread.
enum SessionTranscript {
    /// Bytes read from the end of a transcript; older messages are left out.
    static let tailBytes = 4 * 1024 * 1024
    /// Messages kept, newest last.
    static let maxMessages = 200

    /// The session's transcript: the path its hooks reported, or else found
    /// by its id under `~/.claude/projects`.
    static func url(
        sessionID: String,
        reportedPath: String?,
        root: URL = SessionHistory.projectsDirectory,
        fileManager: FileManager = .default
    ) -> URL? {
        if let reportedPath, !reportedPath.isEmpty, fileManager.fileExists(atPath: reportedPath) {
            return URL(fileURLWithPath: reportedPath)
        }
        guard !sessionID.isEmpty,
              let projects = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        else { return nil }
        let name = sessionID + ".jsonl"
        return projects.lazy
            .map { $0.appendingPathComponent(name) }
            .first { fileManager.fileExists(atPath: $0.path) }
    }

    /// Most bytes ever read from the end of a transcript.
    static let maxTailBytes = 64 * 1024 * 1024
    /// Fewer messages than this in the tail means tool output crowded them out.
    private static let enoughMessages = 20

    /// Size and modification time of a transcript, to tell cheaply whether it
    /// changed since it was last read.
    struct Stamp: Equatable, Sendable {
        let size: UInt64
        let modified: Date
    }

    static func stamp(of url: URL, fileManager: FileManager = .default) -> Stamp? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Stamp(size: size, modified: modified)
    }

    /// The conversation in a transcript, or `nil` if it can't be read.
    static func messages(in url: URL) -> [ConversationMessage]? {
        var follower = Follower()
        return follower.update(from: url)
    }

    /// Prompts and Claude's replies, in order. Claude's text between tool
    /// calls reads as one reply, so consecutive pieces are joined.
    static func parse<S: Sequence>(_ lines: S) -> [ConversationMessage] where S.Element == Data {
        var conversation = Conversation()
        for (index, line) in lines.enumerated() {
            line.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                conversation.append(base, count: raw.count, name: index)
            }
        }
        return conversation.messages
    }

    /// How Claude Code marks a turn that was cut short; never something typed.
    static let interruptionPrefix = "[Request interrupted"

    // MARK: Following a transcript

    /// Reads one transcript as it grows: the tail first, then only the bytes
    /// added since the last pass. Starts over if the file shrinks or is replaced.
    struct Follower: Sendable {
        private var conversation = Conversation()
        /// The file the offsets below belong to.
        private var fileID: UInt64?
        /// The bytes read so far. `end` is always the start of a line, and
        /// `start` is once the tail's first line break has been found.
        private var start = 0
        private var end = 0
        /// Reading began partway through a line, which is skipped.
        private var isMidLine = false
        /// How much of the tail it took to find a conversation. Kept when the
        /// file is replaced, so a fresh read starts there instead of widening again.
        private var window = SessionTranscript.tailBytes

        /// The conversation as of now, or `nil` if the transcript can't be read.
        mutating func update(from url: URL) -> [ConversationMessage]? {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
            let size = Int(info.st_size)

            if fileID != UInt64(info.st_ino) || size < end {
                fileID = UInt64(info.st_ino)
                conversation = Conversation()
                start = max(0, size - window)
                end = start
                isMidLine = start > 0
            }
            guard let unread = Self.read(handle, end..<size) else { return nil }
            let unfinished = append(unread)

            // Big tool results can fill the tail with nothing to show, so widen it
            // until there's a conversation or the whole file has been read.
            while start > 0, conversation.messages.count < SessionTranscript.enoughMessages,
                  window < SessionTranscript.maxTailBytes {
                let earlier = max(0, start - window * 3)
                window *= 4
                guard let chunk = Self.read(handle, earlier..<start) else { return nil }
                // Shorter than asked for: the file changed underneath; the next pass starts over.
                guard chunk.count == start - earlier else { break }
                prepend(chunk, at: earlier)
            }

            // A last line without its newline is still being written. It's shown
            // if it already reads as a whole entry, and read again next time.
            guard !unfinished.isEmpty else { return conversation.messages }
            var preview = conversation
            unfinished.withUnsafeBytes { preview.append(linesIn: $0, 0..<$0.count, at: end) }
            return preview.messages
        }

        /// Reads the whole lines of `unread`, which begins at `end`.
        /// - Returns: what follows the last line break, when it could still be an entry.
        private mutating func append(_ unread: Data) -> Data {
            unread.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var lower = 0
                if isMidLine {
                    guard let lineBreak = Self.firstNewline(in: raw) else { return Data() }
                    lower = lineBreak + 1
                    if start == end { start += lower }
                    isMidLine = false
                }
                let complete = (lower..<raw.count).last { raw[$0] == SessionTranscript.newline }.map { $0 + 1 } ?? lower
                conversation.append(linesIn: raw, lower..<complete, at: end)
                defer { end += complete }
                let rest = raw.count - complete
                guard rest > 0, rest <= SessionHistory.maxLineBytes, let base = raw.baseAddress else { return Data() }
                return Data(bytes: base + complete, count: rest)
            }
        }

        /// Reads the lines of `chunk`, which begins at `offset` and ends at
        /// `start`, and puts them in front of what's already been read.
        private mutating func prepend(_ chunk: Data, at offset: Int) {
            chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var lower = 0
                if offset > 0 {
                    // Begins mid-line; a line that runs all the way to `start` adds nothing yet.
                    guard let lineBreak = Self.firstNewline(in: raw) else { return }
                    lower = lineBreak + 1
                }
                var earlier = Conversation()
                earlier.append(linesIn: raw, lower..<raw.count, at: offset)
                earlier.append(contentsOf: conversation)
                conversation = earlier
                start = offset + lower
            }
        }

        /// Read, not mapped: Claude Code sometimes cuts the end off a live
        /// transcript, and touching a mapped page past the new end would crash.
        private static func read(_ handle: FileHandle, _ range: Range<Int>) -> Data? {
            guard !range.isEmpty else { return Data() }
            guard (try? handle.seek(toOffset: UInt64(range.lowerBound))) != nil else { return nil }
            return (try? handle.read(upToCount: range.count)) ?? Data()
        }

        private static func firstNewline(in raw: UnsafeRawBufferPointer) -> Int? {
            guard let base = raw.baseAddress else { return nil }
            return memchr(base, Int32(SessionTranscript.newline), raw.count).map { base.distance(to: UnsafeRawPointer($0)) }
        }
    }

    /// Prompts and replies gathered line by line.
    private struct Conversation: Sendable {
        private(set) var messages: [ConversationMessage] = []

        /// Every line of `raw[range]`, which starts on a line boundary.
        /// - Parameter offset: where `raw` begins in the transcript.
        mutating func append(linesIn raw: UnsafeRawBufferPointer, _ range: Range<Int>, at offset: Int) {
            guard let base = raw.baseAddress else { return }
            var lineStart = range.lowerBound
            while lineStart < range.upperBound {
                let lineEnd = memchr(base + lineStart, Int32(SessionTranscript.newline), range.upperBound - lineStart)
                    .map { base.distance(to: UnsafeRawPointer($0)) } ?? range.upperBound
                if lineEnd > lineStart { append(base + lineStart, count: lineEnd - lineStart, name: offset + lineStart) }
                lineStart = lineEnd + 1
            }
        }

        /// - Parameter name: tells this line from the others, for an entry that has no `uuid`.
        mutating func append(_ bytes: UnsafeRawPointer, count: Int, name: Int) {
            guard count <= SessionHistory.maxLineBytes, SessionTranscript.mayHoldMessage(bytes, count: count),
                  let entry = try? JSONDecoder().decode(JSONValue.self, from: Data(bytes: bytes, count: count)),
                  entry["isSidechain"]?.boolValue != true else { return }
            let id = entry["uuid"]?.stringValue ?? "line-\(name)"
            switch entry["type"]?.stringValue {
            case "user":
                guard let prompt = SessionHistory.promptText(entry),
                      !prompt.hasPrefix(SessionTranscript.interruptionPrefix) else { return }
                add(ConversationMessage(id: id, role: .user, text: prompt))
            case "assistant":
                guard let text = SessionTranscript.replyText(entry) else { return }
                add(ConversationMessage(id: id, role: .claude, text: text))
            default:
                return
            }
        }

        /// Adds a later stretch of the same transcript.
        mutating func append(contentsOf later: Conversation) {
            for message in later.messages { add(message) }
        }

        private mutating func add(_ message: ConversationMessage) {
            if message.role == .claude, let last = messages.last, last.role == .claude {
                messages[messages.count - 1].text += "\n\n" + message.text
            } else {
                messages.append(message)
            }
            if messages.count > SessionTranscript.maxMessages {
                messages.removeFirst(messages.count - SessionTranscript.maxMessages)
            }
        }
    }

    private static let newline = UInt8(ascii: "\n")
    private static let userMarker = Array(#""type":"user""#.utf8)
    private static let assistantMarker = Array(#""type":"assistant""#.utf8)
    private static let textMarker = Array(#""type":"text""#.utf8)
    /// User lines carrying tool output, never something typed.
    private static let toolResultMarker = Array(#""tool_use_id""#.utf8)

    private static func contains(_ marker: [UInt8], in bytes: UnsafeRawPointer, count: Int) -> Bool {
        marker.withUnsafeBytes { memmem(bytes, count, $0.baseAddress, marker.count) != nil }
    }

    /// Whether a line is worth decoding. Most of a transcript is tool calls
    /// and their output, which a look at the raw bytes (`memmem`) rules out.
    /// A marker can also sit inside a message, so the decoded entry still decides.
    private static func mayHoldMessage(_ bytes: UnsafeRawPointer, count: Int) -> Bool {
        let isUser = contains(userMarker, in: bytes, count: count)
        if contains(assistantMarker, in: bytes, count: count) {
            // A reply with no text block is thinking or a tool call.
            return isUser || contains(textMarker, in: bytes, count: count)
        }
        return isUser && !contains(toolResultMarker, in: bytes, count: count)
    }

    // MARK: Interrupted turns

    /// Bytes read from the end of a transcript to see how its latest turn ended.
    static let endingBytes = 256 * 1024

    /// When the transcript's latest turn was interrupted, or `nil` if it
    /// wasn't (or the transcript can't be read).
    static func interruptedAt(in url: URL) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(endingBytes) ? size - UInt64(endingBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        return interruptedAt(inTail: SessionHistory.lines(in: data, startsMidLine: start > 0, endsMidLine: false))
    }

    /// Pressing Esc mid-turn, or answering "No" to a permission prompt, ends
    /// the turn without a `Stop` hook. Claude Code writes
    /// `[Request interrupted by user…]` as a user entry instead, so a
    /// conversation that ends with one was cut short then. Bookkeeping lines
    /// and command output may follow it; a prompt, a reply or a tool result
    /// after it means Claude has moved on.
    static func interruptedAt(inTail lines: [Data]) -> Date? {
        let decoder = JSONDecoder()
        for line in lines.reversed() {
            let isEntry = line.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                guard let base = raw.baseAddress else { return false }
                return contains(userMarker, in: base, count: raw.count) || contains(assistantMarker, in: base, count: raw.count)
            }
            guard isEntry, let entry = try? decoder.decode(JSONValue.self, from: line),
                  entry["isSidechain"]?.boolValue != true else { continue }
            switch entry["type"]?.stringValue {
            case "assistant":
                return nil
            case "user":
                let content = entry["message"]?["content"]?.arrayValue ?? []
                if content.contains(where: { $0["type"]?.stringValue == "tool_result" }) { return nil }
                guard let text = SessionHistory.promptText(entry) else { continue }
                guard text.hasPrefix(interruptionPrefix + " by user") else { return nil }
                return entry["timestamp"]?.stringValue.flatMap(TranscriptUsage.date)
            default:
                continue
            }
        }
        return nil
    }

    /// The text blocks of one assistant entry, if it has any.
    private static func replyText(_ entry: JSONValue) -> String? {
        let text = (entry["message"]?["content"]?.arrayValue ?? [])
            .filter { $0["type"]?.stringValue == "text" }
            .compactMap { $0["text"]?.stringValue }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
