import SwiftUI
import Testing
@testable import NotchGate

/// The menu gives a section 288 points (give or take rounding); a wider row pushes the
/// whole menu past its edges.
@Suite("Menu layout")
@MainActor
struct MenuLayoutTests {
    private func fits(_ section: some View) -> Bool {
        NSHostingController(rootView: section).sizeThatFits(in: CGSize(width: 288, height: 3000)).width < 289
    }

    @Test func sectionsFitTheMenu() {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "menu-\(UUID())") ?? .standard)
        settings.playSound = true
        #expect(fits(PreferencesSection(settings: settings)))
        #expect(fits(NotchFeaturesSection(settings: settings, onPreview: { _ in })))
        #expect(fits(PermissionsSection(settings: settings, onSetAutoAllow: { _ in })))
        #expect(fits(ShortcutsSection()))
    }

    @Test(arguments: ["en", "mr-Deva"]) func voiceFitsTheMenu(language: String) {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "menu-\(UUID())") ?? .standard)
        settings.voiceEnabled = true
        settings.voiceLanguage = language
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID())")
        let voice = VoiceDictation(settings: settings, models: SpeechModelStore(folder: folder))
        #expect(fits(VoiceSection(settings: settings, voice: voice)))
    }
}
