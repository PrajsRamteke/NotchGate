@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import NotchGate

@Suite("Speech model catalog")
struct SpeechModelCatalogTests {
    @Test func everyDownloadIsPinnedToACommitAndChecksummed() {
        for model in SpeechModel.catalog {
            for file in model.files {
                #expect(file.url.scheme == "https")
                #expect(file.url.host == "huggingface.co")
                // resolve/<40-hex commit>/…, so the checksums can't go stale.
                #expect(file.url.path.contains(/\/resolve\/[0-9a-f]{40}\//))
                #expect(file.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil)
            }
            #expect(model.files.map(\.path) == [SpeechModel.recognizerFile, SpeechModel.speechDetectorFile])
            #expect((30_000_000...42_000_000).contains(model.downloadSize))
        }
    }

    @Test func everyLanguageIsOfferedOnce() {
        #expect(Set(SpeechModel.catalog.map(\.id)).count == SpeechModel.catalog.count)
        #expect(Set(VoiceLanguage.all.map(\.id)).count == VoiceLanguage.all.count)
        #expect(Set(VoiceLanguage.all.map(\.title)).count == VoiceLanguage.all.count)
        for language in VoiceLanguage.all { #expect(language.model.languages.contains(language)) }
    }
}

@Suite("Notch Voice language")
struct VoiceLanguageTests {
    @Test func startsWithTheMacsLanguage() {
        func resolved(_ mac: String) -> String { VoiceLanguage.resolve("", current: Locale(identifier: mac)).id }
        #expect(resolved("en_IN") == "en")
        #expect(resolved("hi_IN") == "hi")
        #expect(resolved("fr_CA") == "fr")
        #expect(resolved("zh_CN") == "zh-Hans")
        #expect(resolved("zh_TW") == "zh-Hant")
        #expect(resolved("nb_NO") == "no-Bokmål")
        #expect(resolved("uz_UZ") == "uz-Latn")
        // Not one tinyasr hears: English.
        #expect(resolved("cy_GB") == "en")
    }

    @Test func aChoiceBeatsTheMacsLanguage() {
        #expect(VoiceLanguage.resolve("mr", current: Locale(identifier: "en_US")).id == "mr")
        #expect(VoiceLanguage.resolve("nope", current: Locale(identifier: "de_DE")).id == "de")
    }

    @Test func choicesFromEarlierVersionsCarryOver() {
        #expect(VoiceLanguage.migrated(language: "en-IN", model: "apple", modelLanguages: [:]) == "en")
        #expect(VoiceLanguage.migrated(language: "", model: nil, modelLanguages: [:]) == "")
        #expect(VoiceLanguage.migrated(language: "en-GB", model: "shruti", modelLanguages: [:]) == "hi")
        #expect(VoiceLanguage.migrated(language: "", model: "shruti", modelLanguages: ["shruti": "en"]) == "en")
        #expect(VoiceLanguage.migrated(language: "", model: "whistle", modelLanguages: ["whistle": "de"]) == "de")
        #expect(VoiceLanguage.migrated(language: "zh-Hant", model: nil, modelLanguages: [:]) == "zh-Hant")
    }

    @MainActor
    @Test func carryingOverHappensOnce() throws {
        let defaults = try #require(UserDefaults(suiteName: "voice-migration-\(UUID())"))
        defaults.set("shruti", forKey: "voiceModel")
        #expect(AppSettings(defaults: defaults).voiceLanguage == "hi")
        #expect(defaults.object(forKey: "voiceModel") == nil)
        let settings = AppSettings(defaults: defaults)
        #expect(settings.voiceLanguage == "hi")
        settings.voiceLanguage = "en"
        #expect(AppSettings(defaults: defaults).voiceLanguage == "en")
    }
}

@Suite("Speech model downloads")
@MainActor
struct SpeechModelStoreTests {
    private let english = VoiceLanguage.english.model
    private let store = SpeechModelStore(
        folder: FileManager.default.temporaryDirectory.appendingPathComponent("speech-models-\(UUID())", isDirectory: true)
    )

    private func makeVoice(_ language: String) -> VoiceDictation {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "voice-models-\(UUID())") ?? .standard)
        settings.voiceLanguage = language
        return VoiceDictation(settings: settings, models: store)
    }

    /// Files of the published sizes (sparse, so nothing is really written).
    private func fakeDownload(_ model: SpeechModel) throws {
        for file in model.files {
            let url = store.folder(for: model).appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.size))
            try handle.close()
        }
        store.refresh()
    }

    @Test func aWrongSizeIsNotADownload() throws {
        defer { try? FileManager.default.removeItem(at: store.folder) }
        try fakeDownload(english)
        #expect(store.isDownloaded(english))
        let handle = try FileHandle(forWritingTo: store.folder(for: english).appendingPathComponent(SpeechModel.recognizerFile))
        try handle.truncate(atOffset: 10)
        try handle.close()
        store.refresh()
        #expect(!store.isDownloaded(english))
    }

    @Test func onlyRetiredModelsAreCleanedUp() throws {
        defer { try? FileManager.default.removeItem(at: store.folder) }
        try fakeDownload(english)
        for id in ["whistle", "shruti", "underdog-bark-3.0"] {
            try FileManager.default.createDirectory(at: store.folder.appendingPathComponent(id), withIntermediateDirectories: true)
        }
        store.removeRetiredModels()
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.folder.path) == [english.id])
        #expect(store.isDownloaded(english))
    }

    @Test func onlyAPackNotInUseCanBeRemoved() throws {
        defer { try? FileManager.default.removeItem(at: store.folder) }
        let french = VoiceLanguage.resolve("fr").model
        try fakeDownload(english)
        try fakeDownload(french)
        // Russian is in English's pack.
        let voice = makeVoice("ru")
        #expect(voice.unusedModels == [french])
        voice.removeModel(english)
        #expect(store.isDownloaded(english))
        voice.removeModel(french)
        #expect(!store.isDownloaded(french))
        #expect(!FileManager.default.fileExists(atPath: store.folder(for: french).path))
        #expect(voice.unusedModels.isEmpty)
    }

    @Test func checksumsAreSHA256() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sha-\(UUID())")
        try Data("abc".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try await SpeechModelStore.sha256(of: url) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}

@Suite("tinyasr")
struct TinyASRTests {
    private func events(_ json: String) throws -> [LiveTranscript.Event] {
        try JSONDecoder().decode([LiveTranscript.Event].self, from: Data(json.utf8))
    }

    @Test func liveTextKeepsSettledWordsAndTheLatestGuess() throws {
        var live = LiveTranscript()
        live.apply(try events(#"[{"type":"partial","open":[{"text":"Can","start":0,"end":1}],"tail":[{"text":"you","start":1,"end":2}]}]"#))
        #expect(live.text == "Can you")
        live.apply(try events(#"[{"type":"eou","at":3.1,"p":0.93},{"type":"commit","words":[{"text":"Can"},{"text":"you?"}]},{"type":"partial","open":[],"tail":[]}]"#))
        #expect(live.text == "Can you?")
        live.apply(try events(#"[{"type":"partial","open":[],"tail":[{"text":"Then"}]}]"#))
        #expect(live.text == "Can you? Then")
    }

    @Test func wordsJoinWithoutSpacesWhereTheLanguageHasNone() {
        #expect(RecognizedWord.joined([.init(text: "你"), .init(text: "好", join: true), .init(text: "OK")]) == "你好 OK")
        #expect(RecognizedWord.joined([]) == "")
    }

    @Test func lettingGoMidSentenceLeavesNoDots() {
        #expect(TinyASRRecording.finished("I want to...") == "I want to")
        #expect(TinyASRRecording.finished("मैं…") == "मैं")
        #expect(TinyASRRecording.finished("Wait... what?") == "Wait... what?")
        #expect(TinyASRRecording.finished("Done.") == "Done.")
    }

    @Test func readsGzipAndReportsDamage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gz-\(UUID()).gz")
        defer { try? FileManager.default.removeItem(at: url) }
        // printf 'hello hello hello' | gzip -n
        let archive = try #require(Data(base64Encoded: "H4sIAAAAAAAAA8tIzcnJV8hAkACAiPnlEQAAAA=="))
        try archive.write(to: url)
        #expect(try TinyASRModel.gunzip(url) == Data("hello hello hello".utf8))
        try archive.prefix(20).write(to: url)
        #expect(throws: VoiceError.self) { try TinyASRModel.gunzip(url) }
        #expect(throws: VoiceError.self) { try TinyASRModel.gunzip(url.appendingPathExtension("missing")) }
    }

    @Test func aFileThatIsntAModelIsAnErrorNotACrash() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pack-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = try #require(Data(base64Encoded: "H4sIAAAAAAAAA8tIzcnJV8hAkACAiPnlEQAAAA=="))
        for name in [SpeechModel.recognizerFile, SpeechModel.speechDetectorFile] {
            try archive.write(to: folder.appendingPathComponent(name))
        }
        #expect(throws: VoiceError.self) { try TinyASRModel(folder: folder) }
    }

    @Test func recordsAt16kHzMonoMixingEveryChannel() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        buffer.frameLength = 48_000
        // Only the right channel carries sound.
        for index in 0..<48_000 { buffer.floatChannelData![1][index] = 0.5 * sin(Float(index) / 30) }
        let audio = RecordedAudio()
        let heard = audio.append(buffer)
        let recorded = audio.finish()
        #expect(Array(recorded.prefix(heard.count)) == heard)
        // Nothing lost at the end, where the last word is.
        #expect(abs(recorded.count - 16_000) < 32)
        #expect((recorded.suffix(200).map(abs).max() ?? 0) > 0.1)
    }
}
