@preconcurrency import AVFoundation
import Foundation

/// One dictation: audio goes in while the key is held, text comes out on release. The live
/// words come from tinyasr's stream; the text that's typed, from its more accurate pass over
/// the whole recording.
final class DictationSession: @unchecked Sendable {
    private let model: TinyASRModel
    private let language: String
    private let audio = RecordedAudio()
    /// Where tinyasr runs, one call at a time, away from the audio thread.
    private let queue = DispatchQueue(label: "app.notchgate.dictation", qos: .userInitiated)
    private let onLiveText: (@Sendable (String) -> Void)?
    /// Used only on `queue`.
    private var stream: TinyASRStream?

    private let lock = NSLock()
    private var isStreaming: Bool
    private var isCancelled = false

    /// With `onLiveText`, reports everything heard so far each time it changes.
    init(model: TinyASRModel, language: String, onLiveText: (@Sendable (String) -> Void)? = nil) {
        self.model = model
        self.language = language
        self.onLiveText = onLiveText
        isStreaming = onLiveText != nil
    }

    /// Called on the audio thread with each microphone buffer.
    func append(_ buffer: AVAudioPCMBuffer) {
        let samples = audio.append(buffer)
        guard !samples.isEmpty, lock.withLock({ isStreaming }) else { return }
        queue.async { [self] in
            // Let go meanwhile: the live words have done their job.
            guard lock.withLock({ isStreaming }) else { return }
            do {
                let stream = try self.stream ?? TinyASRStream(model: model, language: language)
                self.stream = stream
                if let text = stream.push(samples) { onLiveText?(text) }
            } catch {
                lock.withLock { isStreaming = false }
                Log.voice.error("No live words: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// No more audio: the final text.
    func finish() async throws -> String {
        lock.withLock { isStreaming = false }
        let samples = audio.finish()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                stream = nil
                continuation.resume(with: Result {
                    try TinyASRRecording.transcribe(samples, model: model, language: language) {
                        lock.withLock { isCancelled }
                    }
                })
            }
        }
    }

    /// Drops the recording.
    func cancel() {
        lock.withLock {
            isStreaming = false
            isCancelled = true
        }
    }
}

/// The microphone audio of one dictation at 16 kHz mono, as tinyasr hears it. Appended on
/// the audio thread.
final class RecordedAudio: @unchecked Sendable {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private let converter = BufferConverter(to: RecordedAudio.format)
    private let lock = NSLock()
    private var recorded: [Float] = []

    /// Keeps `buffer`, and returns it converted.
    func append(_ buffer: AVAudioPCMBuffer) -> [Float] {
        lock.withLock { keep(converter.convert(buffer)) }
    }

    /// The whole recording, with the last moment the converter was still holding.
    func finish() -> [Float] {
        lock.withLock {
            _ = keep(converter.flush())
            return recorded
        }
    }

    private func keep(_ converted: AVAudioPCMBuffer?) -> [Float] {
        guard let converted, let channel = converted.floatChannelData?[0] else { return [] }
        let new = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        recorded += new
        return new
    }
}

/// Converts microphone buffers (often 48 kHz stereo float) to the recognizer's format.
/// Not thread-safe.
final class BufferConverter: @unchecked Sendable {
    private let format: AVAudioFormat
    private var converter: AVAudioConverter?

    init(to format: AVAudioFormat) {
        self.format = format
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        // The device changed mid-dictation: what the old converter still holds is under 0.1 s.
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
            // Mixes every input channel, rather than keeping the first one.
            converter?.downmix = true
        }
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        let source = OneShotBuffer(buffer)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            guard let next = source.take() else {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputStatus.pointee = .haveData
            return next
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }

    /// The end of the audio: resampling works in blocks, so the converter holds back up to
    /// 0.1 s, the end of the last word.
    func flush() -> AVAudioPCMBuffer? {
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else { return nil }
        self.converter = nil
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }
}

/// Hands the converter its input buffer once, then reports "no more for now".
private final class OneShotBuffer: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

