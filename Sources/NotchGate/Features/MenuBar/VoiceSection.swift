import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Notch Voice settings: the switch, the permissions it needs, the hold-to-talk key,
/// and the language to listen for.
struct VoiceSection: View {
    @Bindable var settings: AppSettings
    let voice: VoiceDictation

    var body: some View {
        SettingsGroup {
            SettingRow(
                title: "Notch Voice",
                info: "Hold your shortcut in any app, say what you want, and let go: your words are typed where the cursor is.\n\nSpeech is recognized on this Mac by **tinyasr**, a free open-source model, so your audio never leaves it. Press ▶ to see where the pill appears.",
                isOn: Binding(get: { settings.voiceEnabled }, set: { [voice] in voice.setEnabled($0) })
            ) {
                PreviewButton(help: "Preview Notch Voice") { [voice] in voice.preview() }
            }

            if settings.voiceEnabled {
                VStack(alignment: .leading, spacing: 0) {
                    if !VoiceDictation.isUnbundled {
                        ForEach(voice.missingPermissions, id: \.self) { pane in
                            PermissionRow(pane: pane, permissions: voice.permissions) { [voice] in voice.request(pane) }
                        }
                    }
                    HStack(spacing: 8) {
                        SettingLabel(
                            title: "Hold to talk",
                            info: "The key, or two keys, you hold while speaking. Click, then press and release the keys you want; Esc keeps the current one.\n\nLeft and right count as different keys, so Right ⌥ leaves Left ⌥ free for shortcuts."
                        )
                        Spacer(minLength: 8)
                        ShortcutRecorderButton(voice: voice)
                    }
                    .settingRowPadding(isIndented: true)
                    languageRow
                    statusRow
                    ForEach(voice.unusedModels) { UnusedModelRow(voice: voice, model: $0) }
                    if let last = voice.lastTranscript {
                        LastTranscriptRow(text: last) { [voice] in voice.copyLastTranscript() }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.snappy(duration: 0.25), value: settings.voiceEnabled)
        .animation(.snappy(duration: 0.25), value: voice.missingPermissions)
        .animation(.snappy(duration: 0.25), value: voice.unusedModels)
        .onAppear(perform: menuOpened)
        .background(WindowKeyObserver(onBecomeKey: menuOpened))
    }

    private func menuOpened() {
        voice.refreshPermissions()
        voice.refreshModels()
    }

    private var languageRow: some View {
        HStack(spacing: 8) {
            SettingLabel(
                title: "Language",
                info: "The language you speak. Picking one downloads its speech model once (about 32–40 MB, related languages share one).\n\n**Hindi and Hinglish** keeps many English words in English letters.\n\nThe models are [tinyasr](\(SpeechModel.page.absoluteString)): free and open source (Apache 2.0), from Hugging Face."
            )
            Spacer(minLength: 8)
            Picker("Language", selection: Binding(
                get: { voice.language.id },
                set: { [voice] id in VoiceLanguage.withID(id).map(voice.setLanguage) }
            )) {
                ForEach(VoiceLanguage.all) { Text($0.title).tag($0.id) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
            // Not `fixedSize`: the button is as wide as the longest language, wider than the menu has room for.
        }
        .settingRowPadding(isIndented: true)
    }

    @ViewBuilder
    private var statusRow: some View {
        let status = self.status
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            SettingStatus(status.text, tone: status.tone, isIndented: true)
            if canRetry {
                Spacer(minLength: 4)
                Button("Try again") { voice.retryModel() }
                    .controlSize(.mini)
                    .padding(.bottom, 7)
            }
        }
        .padding(.top, 6)
    }

    private var canRetry: Bool {
        if case .failed(let error) = voice.readiness { return error.canRetry }
        return switchFailure != nil
    }

    /// Why the newly picked language's pack didn't download, while the last one still types.
    private var switchFailure: String? {
        guard let next = voice.switchingTo, case .failed(let reason) = voice.models.state(of: next.model) else { return nil }
        return reason
    }

    private var status: (text: String, tone: SettingStatus.Tone) {
        switch voice.readiness {
        case .off:
            return ("", .normal)
        case .needsPermissions:
            return ("Allow the access above to start.", .warning)
        case .preparing(let progress):
            if let progress { return (downloading(voice.language, progress), .normal) }
            return ("Getting the speech model ready…", .normal)
        case .failed(let error):
            return (error.detail, .error)
        case .ready:
            if let next = voice.switchingTo {
                let current = voice.typingLanguage?.title ?? "The last language"
                if let switchFailure { return ("\(next.title) didn't download: \(switchFailure) \(current) still types.", .error) }
                if case .downloading(let progress) = voice.models.state(of: next.model) {
                    return ("\(downloading(next, progress)) \(current) types until then.", .normal)
                }
                return ("Loading \(next.title)…", .normal)
            }
            if settings.voiceShortcut.usesFunctionKeyAlone {
                return ("Set System Settings → Keyboard → “Press 🌐 key to” → Do Nothing, or fn also opens its own menu.", .warning)
            }
            return ("Ready: hold \(settings.voiceShortcut.spokenName) in any app and speak.", .normal)
        }
    }
}

private func downloading(_ language: VoiceLanguage, _ progress: Double) -> String {
    "Downloading \(language.title) (\(UnusedModelRow.megabytes(language.model.downloadSize)))… \(Int(progress * 100))%."
}

extension VoiceSection {
    var summary: String {
        settings.voiceEnabled ? "Hold \(settings.voiceShortcut.keycaps.joined(separator: " + "))" : "Off"
    }
}

// MARK: Speech models

/// A downloaded pack no language in use needs, with a button to free its space.
private struct UnusedModelRow: View {
    let voice: VoiceDictation
    let model: SpeechModel
    @State private var confirmingRemoval = false

    var body: some View {
        HStack(spacing: 6) {
            Text("Also downloaded: \(model.name)")
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            // Two clicks, so one stray click doesn't throw away a download.
            if confirmingRemoval {
                Button("Remove") { voice.removeModel(model) }
                    .controlSize(.mini)
                    .tint(Theme.Palette.danger)
                    .task {
                        try? await Task.sleep(for: .seconds(3))
                        confirmingRemoval = false
                    }
            } else {
                Button { confirmingRemoval = true } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Remove \(model.name) from this Mac (\(Self.megabytes(model.downloadSize)))")
            }
        }
        .font(.caption)
        .padding(.leading, 14)
        .padding(.bottom, 7)
    }

    static func megabytes(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }
}

// MARK: Permissions

private struct PermissionRow: View {
    let pane: VoicePermissions.Pane
    let permissions: VoicePermissions
    let onAllow: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.Palette.warning)
            SettingLabel(title: title, info: info)
            Spacer(minLength: 8)
            Button(isFirstAsk ? "Allow" : "Open Settings", action: onAllow)
                .controlSize(.small)
        }
        .settingRowPadding(isIndented: true)
    }

    private var title: String {
        switch pane {
        case .microphone: return "Microphone"
        case .accessibility: return "Accessibility"
        }
    }

    private var info: String {
        switch pane {
        case .microphone:
            return "So Notch Voice can hear you while you hold the key. Nothing is recorded otherwise."
        case .accessibility:
            return "So \(VoicePermissions.appName) can notice your shortcut in other apps and type the words where your cursor is.\n\n**Allow** adds it to System Settings' Accessibility list: switch it on there. If it's on but this still shows, macOS has forgotten it after an update: remove it with − and press **Allow** again."
        }
    }

    private var isFirstAsk: Bool {
        switch pane {
        case .microphone: return permissions.microphone == .notAsked
        case .accessibility: return true
        }
    }
}

// MARK: Shortcut

/// Shows the shortcut as keycaps; click it, then press and release new keys.
private struct ShortcutRecorderButton: View {
    let voice: VoiceDictation
    @State private var recorder = ShortcutRecorder()
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Button {
                if recorder.isRecording {
                    recorder.cancel()
                } else {
                    voice.isRecordingShortcut = true
                    recorder.begin { [voice] shortcut in
                        if let shortcut { voice.setShortcut(shortcut) }
                        voice.isRecordingShortcut = false
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    if recorder.isRecording, recorder.held.isEmpty {
                        Text("Press keys…")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Theme.Palette.clay)
                            .padding(.horizontal, 4)
                            .frame(minHeight: 18)
                    } else {
                        ForEach(keycaps, id: \.self) { MenuKeycap($0) }
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isHovered || recorder.isRecording ? 0.06 : 0))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(recorder.isRecording ? Theme.Palette.clay : Color.primary.opacity(0.12), lineWidth: recorder.isRecording ? 1 : 0.5)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(recorder.isRecording ? "Press and release the keys, or Esc to keep the current one" : "Change the hold-to-talk key")
            .accessibilityLabel("Hold-to-talk key: \(voice.settings.voiceShortcut.spokenName)")

            if let message = recorder.message {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(Theme.Palette.warning)
            }
        }
        .animation(.snappy(duration: 0.2), value: recorder.isRecording)
        // Collapsed or switched off mid-recording: stop, or the shortcut stays paused.
        .onDisappear { recorder.cancel() }
    }

    private var keycaps: [String] {
        if recorder.isRecording, let live = VoiceShortcut(keys: recorder.held) { return live.keycaps }
        if recorder.isRecording { return recorder.held.sorted().map(\.keycap) }
        return voice.settings.voiceShortcut.keycaps
    }
}

/// Captures a new hold-to-talk shortcut: the modifier keys held together, saved when
/// they're all released. Only NotchGate's own window sees these keys.
@MainActor
@Observable
final class ShortcutRecorder {
    private(set) var isRecording = false
    /// The keys down right now.
    private(set) var held: Set<ModifierKey> = []
    /// Why the last attempt didn't count.
    private(set) var message: String?

    @ObservationIgnored private var peak: Set<ModifierKey> = []
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var onFinish: ((VoiceShortcut?) -> Void)?

    func begin(onFinish: @escaping (VoiceShortcut?) -> Void) {
        guard !isRecording else { return }
        isRecording = true
        held = []
        peak = []
        message = nil
        self.onFinish = onFinish
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            let swallow = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return swallow ? nil : event
        }
        // The menu may close mid-recording; give up rather than wait forever.
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.finish(nil)
        }
    }

    func cancel() {
        finish(nil)
    }

    /// Returns whether to swallow the event: key presses never reach the menu while recording.
    private func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown:
            if event.keyCode == UInt16(kVK_Escape) {
                finish(nil)
            } else {
                message = "Use modifier keys: ⌃ ⌥ ⇧ ⌘ or fn"
                peak = []
            }
            return true
        case .flagsChanged:
            held = ModifierKey.held(in: event.modifierFlags.rawValue)
            peak.formUnion(held)
            if held.isEmpty, !peak.isEmpty {
                if let shortcut = VoiceShortcut(keys: peak) {
                    finish(shortcut)
                } else {
                    message = "Use one or two keys"
                    peak = []
                }
            }
            return false
        default:
            return false
        }
    }

    private func finish(_ shortcut: VoiceShortcut?) {
        guard isRecording else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timeout?.cancel()
        isRecording = false
        held = []
        if shortcut != nil { message = nil }
        let onFinish = self.onFinish
        self.onFinish = nil
        onFinish?(shortcut)
    }
}

private struct LastTranscriptRow: View {
    let text: String
    let onCopy: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 6) {
            Text("Last: ").foregroundStyle(.tertiary) + Text(text).foregroundStyle(.secondary)
            Spacer(minLength: 6)
            Button {
                onCopy()
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(copied ? Theme.Palette.success : Color.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy the last dictation")
        }
        .font(.caption)
        .lineLimit(1)
        .truncationMode(.tail)
        .padding(.leading, 14)
        .padding(.bottom, 7)
    }
}
