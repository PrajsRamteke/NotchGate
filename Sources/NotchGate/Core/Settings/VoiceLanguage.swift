import Foundation

/// A language Notch Voice can listen for. tinyasr hears one language per dictation, so
/// this is the one choice to make; its pack (see `SpeechModel`) downloads by itself.
struct VoiceLanguage: Identifiable, Equatable, Sendable {
    /// The code the model file names, e.g. "en" or "zh-Hant".
    let id: String
    let title: String
    /// The pack that hears it.
    let modelID: String

    /// Not chosen yet: follows the Mac's language.
    static let automatic = ""

    /// Every language, by title.
    static let all: [VoiceLanguage] = SpeechModel.catalog.flatMap(\.languages)
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

    static let english = withID("en")!

    static func withID(_ id: String) -> VoiceLanguage? {
        all.first { $0.id == id }
    }

    var model: SpeechModel { SpeechModel.withID(modelID)! }

    /// The language for a saved choice; for automatic (or an unknown one), the Mac's own
    /// language, else English.
    static func resolve(_ id: String, current: Locale = .current) -> VoiceLanguage {
        withID(id) ?? matching(current) ?? english
    }

    private static func matching(_ locale: Locale) -> VoiceLanguage? {
        let language = Locale.Language(identifier: locale.language.maximalIdentifier)
        guard let code = language.languageCode?.identifier else { return nil }
        switch code {
        case "nb", "no": return withID("no-Bokmål")
        case "nn": return withID("no-Nynorsk")
        default: break
        }
        // The script matters where the model writes two, e.g. zh-Hant.
        if let script = language.script?.identifier, let exact = withID("\(code)-\(script)"), withID(code) == nil { return exact }
        return withID(code)
    }

    /// The language to start with for someone who used an earlier NotchGate, which had
    /// Apple's recognizer (accents such as "en-IN"), Whistle and Shruti.
    static func migrated(language: String, model: String?, modelLanguages: [String: String]) -> String {
        switch model {
        case "shruti":
            return modelLanguages["shruti"] == "en" ? "en" : "hi"
        case "whistle":
            // Detecting the language by itself (no choice saved) isn't offered any more.
            return modelLanguages["whistle"] ?? automatic
        default:
            // Apple's accents were all English.
            return language.hasPrefix("en-") ? "en" : language
        }
    }
}
