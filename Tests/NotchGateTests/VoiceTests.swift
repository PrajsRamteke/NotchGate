import AppKit
@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import NotchGate

@Suite("Notch Voice shortcut")
struct VoiceShortcutTests {
    @Test func savesAndLoadsOneOrTwoKeys() {
        let single = VoiceShortcut(keys: [.rightOption])
        #expect(single?.storageValue == "rightOption")
        #expect(VoiceShortcut(storageValue: "rightOption") == single)

        let pair = VoiceShortcut(keys: [.leftOption, .leftControl])
        #expect(pair?.storageValue == "leftControl+leftOption")
        #expect(VoiceShortcut(storageValue: "leftOption+leftControl") == pair)
    }

    @Test func rejectsNoKeysTooManyKeysAndUnknownNames() {
        #expect(VoiceShortcut(keys: []) == nil)
        #expect(VoiceShortcut(keys: [.leftControl, .leftOption, .leftShift]) == nil)
        #expect(VoiceShortcut(storageValue: "") == nil)
        #expect(VoiceShortcut(storageValue: "rightOption+hyper") == nil)
    }

    @Test func showsKeycapsInMacOrder() {
        let shortcut = VoiceShortcut(keys: [.rightCommand, .leftControl])
        #expect(shortcut?.keycaps == ["Left ⌃", "Right ⌘"])
        #expect(shortcut?.spokenName == "Left Control + Right Command")
        #expect(VoiceShortcut(keys: [.function])?.keycaps == ["fn"])
    }

    @Test func tellsLeftFromRightInEventFlags() {
        // Right ⌥ down: the device-independent ⌥ bit plus the right-hand device bit.
        let rightOption = NSEvent.ModifierFlags.option.rawValue | 0x40
        #expect(ModifierKey.held(in: rightOption) == [.rightOption])
        let leftControlAndOption = NSEvent.ModifierFlags([.control, .option]).rawValue | 0x01 | 0x20
        #expect(ModifierKey.held(in: leftControlAndOption) == [.leftControl, .leftOption])
        #expect(ModifierKey.held(in: NSEvent.ModifierFlags.function.rawValue) == [.function])
        #expect(ModifierKey.held(in: 0).isEmpty)
    }

    @Test func onlyFnAloneNeedsTheGlobeKeyWarning() {
        #expect(VoiceShortcut(keys: [.function])?.usesFunctionKeyAlone == true)
        #expect(VoiceShortcut(keys: [.function, .leftControl])?.usesFunctionKeyAlone == false)
        #expect(VoiceShortcut.default.usesFunctionKeyAlone == false)
    }
}

@Suite("Notch Voice hold detection")
struct HoldDetectorTests {
    private var detector = HoldDetector(shortcut: .default)

    @Test mutating func holdingTheKeyAloneStartsAndReleasingEnds() {
        #expect(detector.modifiersChanged(to: [.rightOption]) == .startArmTimer)
        #expect(detector.armTimerFired() == .begin)
        #expect(detector.phase == .active)
        #expect(detector.modifiersChanged(to: []) == .end)
        #expect(detector.phase == .idle)
    }

    @Test mutating func aShortcutLikeOptionArrowNeverStartsDictation() {
        _ = detector.modifiersChanged(to: [.rightOption])
        #expect(detector.keyPressed() == .cancelArmTimer)
        #expect(detector.armTimerFired() == nil)
        #expect(detector.phase == .blocked)
        // Still held: stays blocked. Released: ready again.
        #expect(detector.modifiersChanged(to: [.rightOption]) == nil)
        #expect(detector.modifiersChanged(to: []) == nil)
        #expect(detector.phase == .idle)
        #expect(detector.modifiersChanged(to: [.rightOption]) == .startArmTimer)
    }

    @Test mutating func optionClickNeverStartsDictation() {
        _ = detector.modifiersChanged(to: [.rightOption])
        #expect(detector.mousePressed() == .cancelArmTimer)
        #expect(detector.armTimerFired() == nil)
    }

    @Test mutating func typingWhileListeningThrowsTheRecordingAway() {
        _ = detector.modifiersChanged(to: [.rightOption])
        _ = detector.armTimerFired()
        #expect(detector.keyPressed() == .cancel)
        #expect(detector.modifiersChanged(to: []) == nil)
    }

    @Test mutating func addingAnotherModifierIsAShortcutNotDictation() {
        _ = detector.modifiersChanged(to: [.rightOption])
        #expect(detector.modifiersChanged(to: [.rightOption, .leftShift]) == .cancelArmTimer)
        #expect(detector.phase == .blocked)
        // Letting go of only the extra key doesn't re-arm.
        #expect(detector.modifiersChanged(to: [.rightOption]) == nil)
    }

    @Test mutating func theOtherSideDoesNothing() {
        #expect(detector.modifiersChanged(to: [.leftOption]) == nil)
        #expect(detector.phase == .idle)
    }

    @Test mutating func clickingTheMouseWhileListeningKeepsListening() {
        _ = detector.modifiersChanged(to: [.rightOption])
        _ = detector.armTimerFired()
        #expect(detector.mousePressed() == nil)
        #expect(detector.phase == .active)
    }

    @Test func twoKeyShortcutsArmOnceBothAreDown() {
        var detector = HoldDetector(shortcut: VoiceShortcut(keys: [.leftControl, .leftOption])!)
        #expect(detector.modifiersChanged(to: [.leftControl]) == nil)
        #expect(detector.modifiersChanged(to: [.leftControl, .leftOption]) == .startArmTimer)
        #expect(detector.armTimerFired() == .begin)
        // Letting go of either key finishes.
        #expect(detector.modifiersChanged(to: [.leftOption]) == .end)
    }
}

@Suite("Notch Voice key monitor")
@MainActor
struct VoiceKeyMonitorTests {
    /// Right ⌥ going down, as the monitors deliver it.
    private func rightOptionDown() throws -> NSEvent {
        let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 61, keyDown: true))
        down.type = .flagsChanged
        down.flags = CGEventFlags(rawValue: UInt64(NSEvent.ModifierFlags.option.rawValue | 0x40))
        let event = try #require(NSEvent(cgEvent: down))
        try #require(ModifierKey.held(in: event.modifierFlags.rawValue) == [.rightOption])
        return event
    }

    /// Whether listening began: the arm delay is 180 ms, so a few times that is "never".
    private func began(_ heard: Heard, within polls: Int) async throws -> Bool {
        for _ in 0..<polls where heard.events.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        return heard.events == [.begin]
    }

    /// The last dictation is typed while the key is already down for the next one.
    @Test func aHoldStillArmingSurvivesNotchGatesOwnPaste() async throws {
        let heard = Heard()
        let monitor = VoiceKeyMonitor(shortcut: .default) { heard.events.append($0) }
        monitor.handle(try rightOptionDown())
        let paste = try #require(TextInserter.pasteKey(isDown: true))
        #expect(paste.flags.contains(.maskCommand))
        monitor.handle(try #require(NSEvent(cgEvent: paste)))
        #expect(try await began(heard, within: 60))
    }

    @Test func aKeyTheUserPressesStillMakesItAShortcut() async throws {
        let heard = Heard()
        let monitor = VoiceKeyMonitor(shortcut: .default) { heard.events.append($0) }
        monitor.handle(try rightOptionDown())
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true))
        let typed = try #require(NSEvent(cgEvent: key))
        #expect(!TextInserter.isOwnPaste(typed))
        monitor.handle(typed)
        #expect(try await !began(heard, within: 12))
    }

    @MainActor
    private final class Heard {
        var events: [VoiceKeyMonitor.Event] = []
    }
}

@Suite("Notch Voice settings")
@MainActor
struct VoiceSettingsTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "voice-\(UUID())") ?? .standard
    }

    @Test func isOffUntilSwitchedOn() {
        let settings = AppSettings(defaults: makeDefaults())
        #expect(!settings.voiceEnabled)
        #expect(settings.voiceShortcut == .default)
        #expect(settings.voiceLanguage == VoiceLanguage.automatic)
    }

    @Test func remembersTheChosenShortcut() {
        let defaults = makeDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.voiceShortcut = VoiceShortcut(keys: [.leftControl, .leftOption])!
        settings.voiceLanguage = "en-IN"
        #expect(AppSettings(defaults: defaults).voiceShortcut.storageValue == "leftControl+leftOption")
        #expect(AppSettings(defaults: defaults).voiceLanguage == "en-IN")
    }

    @Test func aDamagedSavedShortcutFallsBackToTheDefault() {
        let defaults = makeDefaults()
        defaults.set("banana", forKey: "voiceShortcut")
        #expect(AppSettings(defaults: defaults).voiceShortcut == .default)
    }

    @Test func automaticLanguageFollowsTheMacsEnglish() {
        #expect(VoiceLanguage.locale(for: "", current: Locale(identifier: "en_IN")).identifier == "en-IN")
        #expect(VoiceLanguage.locale(for: "", current: Locale(identifier: "en_GB")).identifier == "en-GB")
        // Not English: US English.
        #expect(VoiceLanguage.locale(for: "", current: Locale(identifier: "fr_FR")).identifier == "en-US")
        #expect(VoiceLanguage.locale(for: "en-AU").identifier == "en-AU")
    }

    @Test func aNewDictationIsIdleAndOff() {
        let voice = VoiceDictation(settings: AppSettings(defaults: makeDefaults()))
        #expect(voice.phase == .idle)
        #expect(voice.readiness == .off)
        #expect(voice.levels.count == VoiceDictation.waveformBars)
    }
}

@Suite("Notch Voice dictation")
@MainActor
struct VoiceDictationTests {
    private func makeVoice() -> VoiceDictation {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID())", isDirectory: true)
        let settings = AppSettings(defaults: UserDefaults(suiteName: "voice-\(UUID())") ?? .standard)
        return VoiceDictation(settings: settings, models: SpeechModelStore(folder: folder))
    }

    /// Work that carries on whatever happens to the task waiting for it, as the recognizers' does.
    private static func stall(_ time: Duration) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int(time.components.seconds * 1000))) {
                continuation.resume()
            }
        }
    }

    @Test func aStalledRecognizerTimesOutWithoutBeingWaitedFor() async {
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: VoiceError.timedOut) {
            try await VoiceDictation.withTimeout(.milliseconds(100)) {
                await Self.stall(.seconds(4))
                return "too late"
            }
        }
        #expect(clock.now - start < .seconds(2))
    }

    @Test func aRecognizerThatFinishesInTimeIsHeard() async throws {
        #expect(try await VoiceDictation.withTimeout(.seconds(30)) { "in time" } == "in time")
        await #expect(throws: VoiceError.notReady) {
            try await VoiceDictation.withTimeout(.seconds(30)) { () async throws -> String in throw VoiceError.notReady }
        }
    }

    @Test func givingUpTheWaitLeavesAStalledRecognizerBehind() async {
        let clock = ContinuousClock()
        let waiting = Task {
            try await VoiceDictation.withTimeout(.seconds(30)) {
                await Self.stall(.seconds(4))
                return "too late"
            }
        }
        try? await Task.sleep(for: .milliseconds(100))
        let start = clock.now
        waiting.cancel()
        let result = await waiting.result
        #expect(clock.now - start < .seconds(2))
        #expect(throws: CancellationError.self) { try result.get() }
    }

    /// The settings preview's pretend transcription, or a real one that stalled.
    @Test func switchingOffMidTranscriptionReturnsToIdle() {
        let voice = makeVoice()
        voice.showPreview(.transcribing)
        voice.setEnabled(false)
        #expect(voice.phase == .idle)
    }

    @Test func switchingOffUnpausesTheShortcut() {
        let voice = makeVoice()
        voice.isRecordingShortcut = true
        voice.setEnabled(false)
        #expect(!voice.isRecordingShortcut)
    }

    @Test func anAbandonedShortcutRecordingReportsBack() {
        let recorder = ShortcutRecorder()
        var finished: [VoiceShortcut?] = []
        recorder.begin { finished.append($0) }
        #expect(recorder.isRecording)
        recorder.cancel()
        #expect(!recorder.isRecording)
        #expect(finished == [nil])
    }
}

@Suite("Notch Voice typing")
@MainActor
struct TextInserterPlanTests {
    @Test func typesIntoTextFieldsAndRestoresTheClipboard() {
        #expect(TextInserter.plan(trusted: true, focus: .text, secureInput: false) == .paste(restoreClipboard: true))
    }

    @Test func typesEvenWhenTheAppHidesItsField() {
        // Cursor, VS Code and other Electron apps often report nothing or a plain group.
        #expect(TextInserter.plan(trusted: true, focus: .other, secureInput: false) == .paste(restoreClipboard: false))
        #expect(TextInserter.plan(trusted: true, focus: .none, secureInput: false) == .paste(restoreClipboard: false))
    }

    @Test func neverTypesIntoPasswordFields() {
        #expect(TextInserter.plan(trusted: true, focus: .secure, secureInput: true) == .copy(.secureInput))
        #expect(TextInserter.plan(trusted: true, focus: .other, secureInput: true) == .copy(.secureInput))
        // A real text field while another app holds secure input is still typed into.
        #expect(TextInserter.plan(trusted: true, focus: .text, secureInput: true) == .paste(restoreClipboard: true))
    }

    @Test func withoutAccessibilityTheWordsAreCopied() {
        #expect(TextInserter.plan(trusted: false, focus: .text, secureInput: false) == .copy(.accessibilityOff))
    }

    /// A clipboard of the test's own, holding `text`.
    private func makeClipboard(holding text: String) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard
    }

    private func settles(_ pasteboard: NSPasteboard, on text: String) async throws -> Bool {
        for _ in 0..<40 where pasteboard.string(forType: .string) != text { try await Task.sleep(for: .milliseconds(50)) }
        return pasteboard.string(forType: .string) == text
    }

    @Test func theClipboardComesBackAfterAPaste() async throws {
        let pasteboard = makeClipboard(holding: "the user's own")
        defer { pasteboard.releaseGlobally() }
        let clipboard = ClipboardLoan(pasteboard: pasteboard, restoreDelay: .milliseconds(100))
        clipboard.put("a dictation", restoring: true)
        // Straight away, for ⌘V to read: nothing waits for the clipboard to come back.
        #expect(pasteboard.string(forType: .string) == "a dictation")
        #expect(try await settles(pasteboard, on: "the user's own"))
    }

    @Test func aSecondPasteBeforeTheClipboardIsBackStillRestoresTheUsersOwn() async throws {
        let pasteboard = makeClipboard(holding: "the user's own")
        defer { pasteboard.releaseGlobally() }
        let clipboard = ClipboardLoan(pasteboard: pasteboard, restoreDelay: .milliseconds(200))
        clipboard.put("first dictation", restoring: true)
        clipboard.put("second dictation", restoring: true)
        #expect(pasteboard.string(forType: .string) == "second dictation")
        #expect(try await settles(pasteboard, on: "the user's own"))
        // And it stays: the first paste's restore doesn't fire late with something else.
        try await Task.sleep(for: .milliseconds(400))
        #expect(pasteboard.string(forType: .string) == "the user's own")
    }

    /// Two dictations a moment apart: the first must be read before the second replaces it.
    @Test func theNextPasteWaitsUntilTheLastOneWasRead() async throws {
        let pasteboard = makeClipboard(holding: "the user's own")
        defer { pasteboard.releaseGlobally() }
        let clipboard = ClipboardLoan(pasteboard: pasteboard, restoreDelay: .milliseconds(300))
        let clock = ContinuousClock()
        var start = clock.now
        await clipboard.waitUntilRead()
        #expect(clock.now - start < .milliseconds(150))

        clipboard.put("a dictation", restoring: true)
        start = clock.now
        await clipboard.waitUntilRead()
        #expect(clock.now - start >= .milliseconds(250))
        start = clock.now
        await clipboard.waitUntilRead()
        #expect(clock.now - start < .milliseconds(150))
    }

    @Test func somethingCopiedMeanwhileIsNeverUndone() async throws {
        let pasteboard = makeClipboard(holding: "the user's own")
        defer { pasteboard.releaseGlobally() }
        let clipboard = ClipboardLoan(pasteboard: pasteboard, restoreDelay: .milliseconds(100))
        clipboard.put("a dictation", restoring: true)
        pasteboard.clearContents()
        pasteboard.setString("copied since", forType: .string)
        try await Task.sleep(for: .milliseconds(400))
        #expect(pasteboard.string(forType: .string) == "copied since")
        // The next dictation saves that, not what was there before the first.
        clipboard.put("next dictation", restoring: true)
        #expect(try await settles(pasteboard, on: "copied since"))
    }

    @Test func wordsLeftOnTheClipboardStayThere() async throws {
        let pasteboard = makeClipboard(holding: "the user's own")
        defer { pasteboard.releaseGlobally() }
        let clipboard = ClipboardLoan(pasteboard: pasteboard, restoreDelay: .milliseconds(100))
        clipboard.put("a dictation", restoring: false)
        try await Task.sleep(for: .milliseconds(400))
        #expect(pasteboard.string(forType: .string) == "a dictation")
    }

    @Test func notchGatesOwnPasteIsToldFromTheUsersKeys() throws {
        for isDown in [true, false] {
            let paste = try #require(TextInserter.pasteKey(isDown: isDown))
            #expect(TextInserter.isOwnPaste(try #require(NSEvent(cgEvent: paste))))
        }
        // The same key from the keyboard carries no mark.
        let typed = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true))
        typed.flags = .maskCommand
        #expect(!TextInserter.isOwnPaste(try #require(NSEvent(cgEvent: typed))))
    }
}

@Suite("Notch Voice audio")
struct VoiceAudioTests {
    /// macOS calls the microphone tap on an audio thread. A tap closure isolated to the
    /// main actor traps there (SIGTRAP), so this runs the real tap through an offline engine.
    @MainActor
    @Test func theMicrophoneTapRunsOnTheAudioThread() async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)

        let received = Counter()
        let capture = AudioCapture(
            onBuffer: { _ in received.add(buffers: 1) },
            onLevels: { levels in received.add(levels: levels.count) },
            onInterrupted: {}
        )
        capture.installTap(on: engine.mainMixerNode, format: nil)
        try engine.start()
        defer { engine.stop() }

        let tone = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        tone.frameLength = 48_000
        for index in 0..<Int(tone.frameLength) { tone.floatChannelData![0][index] = 0.2 * sin(Float(index) / 8) }
        player.scheduleBuffer(tone, completionHandler: nil)
        player.play()
        let output = try #require(AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096))
        for _ in 0..<12 { _ = try engine.renderOffline(4096, to: output) }

        // Tap buffers arrive asynchronously from the audio thread.
        for _ in 0..<40 where received.buffers == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(received.buffers > 0)
        #expect(received.levels > 0)
    }

    @Test func loudnessStaysBetweenZeroAndOne() {
        #expect(AudioCapture.normalized(rms: 0) == 0)
        #expect(AudioCapture.normalized(rms: 0.000_01) == 0)
        #expect(AudioCapture.normalized(rms: 1) == 1)
        let quiet = AudioCapture.normalized(rms: 0.005)
        let loud = AudioCapture.normalized(rms: 0.1)
        #expect(quiet > 0 && quiet < loud && loud < 1)
    }

    @Test func liveTextKeepsSettledPhrasesAndTheLatestGuess() {
        var live = LiveTranscript()
        live.apply("Can you", isFinal: false)
        live.apply("Can you refactor this", isFinal: false)
        #expect(live.text == "Can you refactor this")
        live.apply("Can you refactor this function?", isFinal: true)
        #expect(live.text == "Can you refactor this function?")
        // The next phrase's guesses come without the settled one, often with a leading space.
        live.apply(" then add", isFinal: false)
        #expect(live.text == "Can you refactor this function? then add")
        live.apply(" then add a test", isFinal: false)
        #expect(live.text == "Can you refactor this function? then add a test")
    }

    @Test func joinsRecognizedSegmentsWithSingleSpaces() {
        guard #available(macOS 26, *) else { return }
        #expect(AnalyzerSession.joined(["Can you refactor", "  this function?", "Thanks. "]) == "Can you refactor this function? Thanks.")
        #expect(AnalyzerSession.joined([]) == "")
    }
}

/// Counts calls from any thread.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var buffersSeen = 0
    private var levelsSeen = 0

    var buffers: Int { lock.withLock { buffersSeen } }
    var levels: Int { lock.withLock { levelsSeen } }

    func add(buffers: Int = 0, levels: Int = 0) {
        lock.withLock {
            buffersSeen += buffers
            levelsSeen += levels
        }
    }
}
