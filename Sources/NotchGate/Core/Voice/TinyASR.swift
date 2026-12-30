import Foundation
import TinyASR
import zlib

/// A loaded tinyasr language pack (https://github.com/dkaraush/tinyasr), whose library is
/// built into NotchGate (`Vendor/TinyASR.xcframework`). Read-only once loaded, so several
/// dictations can use it from different threads.
final class TinyASRModel: @unchecked Sendable {
    fileprivate let pointer: OpaquePointer

    /// Loads the pack in `folder`. Takes a fraction of a second; call it off the main thread.
    init(folder: URL) throws {
        let recognizer = try Self.gunzip(folder.appendingPathComponent(SpeechModel.recognizerFile))
        let speechDetector = try Self.gunzip(folder.appendingPathComponent(SpeechModel.speechDetectorFile))
        var reason = [CChar](repeating: 0, count: 512)
        // The library copies what it needs out of both.
        let loaded = recognizer.withUnsafeBytes { recognizer in
            speechDetector.withUnsafeBytes { speechDetector in
                tinyasr_load(
                    recognizer.bindMemory(to: UInt8.self).baseAddress, recognizer.count,
                    speechDetector.bindMemory(to: UInt8.self).baseAddress, speechDetector.count,
                    &reason, reason.count
                )
            }
        }
        guard let loaded else { throw VoiceError.modelLoadFailed(Self.string(reason)) }
        pointer = loaded
        tinyasr_set_threads(loaded, Self.threads)
    }

    deinit { tinyasr_free(pointer) }

    /// The fast cores, up to the four tinyasr was measured to gain from.
    private static let threads: UInt32 = {
        for name in ["hw.perflevel0.physicalcpu", "hw.physicalcpu"] {
            var count: Int32 = 0
            var size = MemoryLayout<Int32>.size
            if sysctlbyname(name, &count, &size, nil, 0) == 0, count > 0 { return UInt32(min(count, 4)) }
        }
        return 1
    }()

    /// A .gz file's contents.
    static func gunzip(_ url: URL) throws -> Data {
        guard let file = gzopen(url.path, "rb") else {
            throw VoiceError.modelLoadFailed("\(url.lastPathComponent) couldn't be opened")
        }
        defer { gzclose(file) }
        gzbuffer(file, 1 << 18)
        var contents = Data()
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = gzread(file, &chunk, UInt32(chunk.count))
            if count == 0 { break }
            guard count > 0 else { throw VoiceError.modelLoadFailed("\(url.lastPathComponent) is damaged") }
            contents.append(contentsOf: chunk.prefix(Int(count)))
        }
        // A file cut short reads to its end without an error; only the state tells.
        var status: Int32 = Z_OK
        _ = gzerror(file, &status)
        guard status == Z_OK, !contents.isEmpty else { throw VoiceError.modelLoadFailed("\(url.lastPathComponent) is damaged") }
        return contents
    }

    fileprivate static func string(_ characters: [CChar]) -> String {
        characters.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}

/// tinyasr's streaming recognizer: words as you speak, revised as more is heard.
/// Not thread-safe.
final class TinyASRStream {
    private let model: TinyASRModel
    private let session: OpaquePointer
    private var transcript = LiveTranscript()

    init(model: TinyASRModel, language: String) throws {
        var reason = [CChar](repeating: 0, count: 512)
        guard let session = tinyasr_session_new(model.pointer, language, nil, 0, 0, &reason, reason.count) else {
            throw VoiceError.recognitionFailed(TinyASRModel.string(reason))
        }
        self.model = model
        self.session = session
    }

    deinit { tinyasr_session_free(session) }

    /// Hears more 16 kHz mono audio: everything heard so far, or nil if that hasn't changed.
    func push(_ samples: [Float]) -> String? {
        guard let reply = tinyasr_session_push(session, samples, samples.count),
              let events = try? JSONDecoder().decode([LiveTranscript.Event].self, from: Data(String(cString: reply).utf8))
        else { return nil }
        let before = transcript.text
        transcript.apply(events)
        return transcript.text == before ? nil : transcript.text
    }
}

/// tinyasr's full pass over a finished recording, more accurate than the live words.
enum TinyASRRecording {
    /// Five seconds of audio at a time, so a dictation given up on stops soon.
    private static let chunk = 5 * 16_000

    static func transcribe(
        _ samples: [Float], model: TinyASRModel, language: String, isCancelled: () -> Bool = { false }
    ) throws -> String {
        guard !samples.isEmpty else { return "" }
        var reason = [CChar](repeating: 0, count: 512)
        guard let file = tinyasr_file_new(model.pointer, language, 0, &reason, reason.count) else {
            throw VoiceError.recognitionFailed(TinyASRModel.string(reason))
        }
        defer { tinyasr_file_free(file) }

        var words: [RecognizedWord] = []
        func drain() throws {
            while !isCancelled(), let reply = tinyasr_file_next(file) {
                words += try JSONDecoder().decode([RecognizedWord].self, from: Data(String(cString: reply).utf8))
            }
        }
        for start in stride(from: 0, to: samples.count, by: chunk) {
            if isCancelled() { throw CancellationError() }
            let count = min(chunk, samples.count - start)
            samples.withUnsafeBufferPointer { tinyasr_file_push(file, $0.baseAddress! + start, count) }
            try drain()
        }
        tinyasr_file_finish(file)
        try drain()
        if isCancelled() { throw CancellationError() }
        return finished(RecognizedWord.joined(words))
    }

    /// Without the "..." tinyasr ends on when it thinks the speaker broke off: letting go of
    /// the key is how a dictation ends, mid-sentence or not.
    static func finished(_ text: String) -> String {
        var text = text
        while text.hasSuffix("...") || text.hasSuffix("…") { text.removeLast(text.hasSuffix("…") ? 1 : 3) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A word in tinyasr's replies.
struct RecognizedWord: Decodable, Equatable, Sendable {
    let text: String
    /// Written without a space before it (Chinese characters, Khmer syllables).
    var join: Bool?

    static func joined(_ words: [RecognizedWord]) -> String {
        words.reduce(into: "") { text, word in
            if !text.isEmpty, word.join != true { text += " " }
            text += word.text
        }
    }
}

/// What the stream has heard so far: the words it has settled on, plus its current guess
/// at the ones since (which it keeps revising).
struct LiveTranscript: Equatable, Sendable {
    /// One of the changes a push of audio brings.
    struct Event: Decodable, Sendable {
        let type: String
        var words: [RecognizedWord]?
        var open: [RecognizedWord]?
        var tail: [RecognizedWord]?
    }

    private var settled: [RecognizedWord] = []
    private var guess: [RecognizedWord] = []

    mutating func apply(_ events: [Event]) {
        for event in events {
            switch event.type {
            case "commit":
                settled += event.words ?? []
                guess = []
            case "partial":
                guess = (event.open ?? []) + (event.tail ?? [])
            default:
                break
            }
        }
    }

    var text: String { RecognizedWord.joined(settled + guess) }
}
