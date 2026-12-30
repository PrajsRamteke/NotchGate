import AppKit
import Observation

/// Notch Voice: hold the shortcut in any app, speak, let go, and the words are typed
/// where the cursor is. tinyasr listens on this Mac (see `TinyASRModel`), so audio never
/// leaves it; picking a language downloads its pack once (see `SpeechModel`). Its text is
/// typed as is, with no account or API key involved.
@MainActor
@Observable
final class VoiceDictation {
    /// What the pill at the bottom of the screen shows.
    enum Phase: Equatable {
        case idle
        case listening(since: Date)
        case transcribing
        case inserted(words: Int)
        case copied(TextInserter.CopyReason)
        case nothingHeard
        case failed(VoiceError)
    }

    /// Whether holding the shortcut will work, for the settings.
    enum Readiness: Equatable {
        case off
        case needsPermissions
        case preparing(progress: Double?)
        case ready
        case failed(VoiceError)
    }

    /// The model that types.
    enum ModelState: Equatable {
        case unloaded
        /// Downloading or loading the chosen language's pack.
        case loading
        case ready
        case failed(VoiceError)
    }

    static let waveformBars = 28
    /// A press shorter than this was a tap, not dictation.
    static let minimumHold: TimeInterval = 0.3
    static let maximumHold: Duration = .seconds(180)
    static let transcribeTimeout: Duration = .seconds(20)

    let settings: AppSettings
    let permissions: VoicePermissions
    /// The downloaded language packs.
    let models: SpeechModelStore

    private(set) var phase: Phase = .idle
    private(set) var model: ModelState = .unloaded
    /// The language typed in right now; the chosen one takes over once its pack is here.
    private(set) var typingLanguage: VoiceLanguage?
    /// Loudness history for the waveform, oldest first.
    private(set) var levels = Array(repeating: Float(0), count: waveformBars)
    /// The words heard so far, shown in the pill while you talk.
    private(set) var liveText = ""
    private(set) var lastTranscript: String?

    @ObservationIgnored private var recognizer: TinyASRModel?
    @ObservationIgnored private var monitor: VoiceKeyMonitor!
    @ObservationIgnored private var overlay: VoiceOverlayController!
    @ObservationIgnored private var capture: AudioCapture?
    @ObservationIgnored private var session: DictationSession?
    @ObservationIgnored private var restartsLeft = 0
    /// Opened System Settings → Accessibility after a dictation couldn't be typed.
    @ObservationIgnored private var showedAccessibilitySettings = false
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var permissionWatch: Task<Void, Never>?
    @ObservationIgnored private var finishTask: Task<Void, Never>?
    @ObservationIgnored private var limitTask: Task<Void, Never>?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    init(settings: AppSettings, permissions: VoicePermissions = VoicePermissions(), models: SpeechModelStore = SpeechModelStore()) {
        self.settings = settings
        self.permissions = permissions
        self.models = models
        monitor = VoiceKeyMonitor(shortcut: settings.voiceShortcut) { [weak self] event in self?.handle(event) }
        overlay = VoiceOverlayController(dictation: self)
    }

    var readiness: Readiness {
        guard settings.voiceEnabled else { return .off }
        if Self.isUnbundled { return .failed(.unbundled) }
        if case .failed(let error) = model { return .failed(error) }
        if !missingPermissions.isEmpty { return .needsPermissions }
        switch model {
        case .ready: return .ready
        case .loading:
            if case .downloading(let progress) = models.state(of: language.model) { return .preparing(progress: progress) }
            return .preparing(progress: nil)
        case .unloaded, .failed: return .preparing(progress: nil)
        }
    }

    /// The permissions still to grant, in the order to ask for them.
    var missingPermissions: [VoicePermissions.Pane] {
        var missing: [VoicePermissions.Pane] = []
        if permissions.microphone != .granted { missing.append(.microphone) }
        if !permissions.accessibility { missing.append(.accessibility) }
        return missing
    }

    // MARK: Lifecycle

    func start() {
        models.removeRetiredModels()
        if settings.voiceEnabled { activate(asking: false) }
    }

    func stop() {
        deactivate()
    }

    /// The settings switch. Turning it on asks for whatever permission is missing.
    func setEnabled(_ enabled: Bool) {
        settings.voiceEnabled = enabled
        if enabled { activate(asking: true) } else { deactivate() }
    }

    func setShortcut(_ shortcut: VoiceShortcut) {
        settings.voiceShortcut = shortcut
        monitor.shortcut = shortcut
    }

    // MARK: Language

    /// The language to listen for.
    var language: VoiceLanguage { VoiceLanguage.resolve(settings.voiceLanguage) }

    /// The chosen language, while its pack is still on its way and another one types.
    var switchingTo: VoiceLanguage? {
        guard model == .ready, let typingLanguage, typingLanguage != language else { return nil }
        return language
    }

    /// Listens for `language` from now on, downloading its pack if it isn't here yet.
    func setLanguage(_ language: VoiceLanguage) {
        settings.voiceLanguage = language.id
        if settings.voiceEnabled { prepareModel() }
    }

    /// Downloaded packs other than the chosen language's, which can be removed.
    var unusedModels: [SpeechModel] {
        SpeechModel.catalog.filter { models.isDownloaded($0) && $0 != language.model && $0 != typingLanguage?.model }
    }

    func removeModel(_ model: SpeechModel) {
        guard unusedModels.contains(model) else { return }
        models.remove(model)
    }

    /// Re-reads which packs are on disk (the settings call this when they open).
    func refreshModels() {
        models.refresh()
    }

    /// While the settings record a new shortcut, holding keys mustn't start dictation.
    var isRecordingShortcut: Bool {
        get { monitor.isPaused }
        set { monitor.isPaused = newValue }
    }

    /// Re-reads permissions (the settings call this when they open).
    func refreshPermissions() {
        let hadAccessibility = permissions.accessibility
        permissions.refresh()
        // A global monitor added before Accessibility was granted never hears anything.
        if settings.voiceEnabled, permissions.accessibility, !hadAccessibility { monitor.restart() }
    }

    func request(_ pane: VoicePermissions.Pane) {
        switch pane {
        case .microphone: Task { await permissions.requestMicrophone() }
        case .accessibility: permissions.requestAccessibility()
        }
    }

    /// After a pack didn't download or load, try again. One that didn't load is downloaded afresh.
    func retryModel() {
        if case .failed(.modelLoadFailed) = model { models.remove(language.model) }
        prepareModel()
    }

    private func activate(asking: Bool) {
        guard !Self.isUnbundled else { return }
        overlay.prepare()
        refreshPermissions()
        monitor.start()
        if model != .ready || typingLanguage != language { prepareModel() }
        watchPermissions()
        if asking { Task { await askForMissingPermissions() } }
    }

    private func deactivate() {
        cancelListening()
        monitor.stop()
        // The settings may have gone away mid-recording, with nobody left to un-pause the keys.
        monitor.isPaused = false
        prepareTask?.cancel()
        permissionWatch?.cancel()
        previewTask?.cancel()
        previewTask = nil
        finishTask?.cancel()
        finishTask = nil
        // A transcription cut short (a real one, or the preview's pretend one) has nobody
        // left to end it.
        if phase == .transcribing { show(.idle) }
        if model == .loading { model = .unloaded }
    }

    /// One macOS prompt at a time: the microphone first, then Accessibility.
    private func askForMissingPermissions() async {
        if permissions.microphone == .notAsked { await permissions.requestMicrophone() }
        if !permissions.accessibility { permissions.requestAccessibility() }
    }

    /// Readies the chosen language: downloads its pack if needed, then loads it. Until then,
    /// the language in use (if any) keeps typing.
    private func prepareModel() {
        prepareTask?.cancel()
        let language = self.language
        let pack = language.model
        if recognizer == nil { model = .loading }

        guard models.isDownloaded(pack) else {
            models.download(pack) { [weak self] succeeded in
                // Another language may have been picked, or Notch Voice switched off, meanwhile.
                guard let self, self.settings.voiceEnabled, self.language.model == pack else { return }
                if succeeded { return self.prepareModel() }
                guard case .failed(let reason) = self.models.state(of: pack), self.recognizer == nil else { return }
                self.model = .failed(.modelDownloadFailed(reason))
            }
            return
        }

        // The pack in memory may hear this language too.
        if let recognizer, typingLanguage?.model == pack { return adopt(recognizer, for: language) }
        let folder = models.folder(for: pack)
        prepareTask = Task { [weak self] in
            do {
                let loaded = try await Task.detached(priority: .userInitiated) { try TinyASRModel(folder: folder) }.value
                guard !Task.isCancelled else { return }
                self?.adopt(loaded, for: language)
            } catch {
                guard !Task.isCancelled, let self else { return }
                let failure = error as? VoiceError ?? .modelLoadFailed(error.localizedDescription)
                self.recognizer = nil
                self.typingLanguage = nil
                self.model = .failed(failure)
                Log.voice.error("Voice model failed: \(failure.detail, privacy: .public)")
            }
        }
    }

    private func adopt(_ recognizer: TinyASRModel, for language: VoiceLanguage) {
        self.recognizer = recognizer
        typingLanguage = language
        model = .ready
        Log.voice.info("Voice ready: \(language.title, privacy: .public)")
    }

    /// Notices permissions granted (or revoked) in System Settings while NotchGate runs.
    private func watchPermissions() {
        permissionWatch?.cancel()
        permissionWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.settings.voiceEnabled else { return }
                self.refreshPermissions()
                let wait: Duration = self.missingPermissions.isEmpty ? .seconds(5) : .seconds(1)
                try? await Task.sleep(for: wait)
            }
        }
    }

    // MARK: Dictation

    private func handle(_ event: VoiceKeyMonitor.Event) {
        switch event {
        case .begin: beginListening()
        case .end: endListening()
        case .cancel: cancelListening()
        }
    }

    private var isBusy: Bool {
        switch phase {
        case .listening, .transcribing: return true
        default: return false
        }
    }

    private func beginListening() {
        // A real hold always wins over the ▶ preview.
        if let previewTask {
            previewTask.cancel()
            self.previewTask = nil
            phase = .idle
        }
        guard settings.voiceEnabled, !isBusy else { return }
        permissions.refresh()
        if permissions.microphone != .granted { return show(.failed(.microphoneDenied)) }
        if case .failed(let error) = model {
            // Perhaps the Mac was offline: have another go for next time.
            if error.canRetry { retryModel() }
            return show(.failed(error))
        }
        guard model == .ready, let recognizer, let typingLanguage else { return show(.failed(.notReady)) }

        do {
            let session = DictationSession(model: recognizer, language: typingLanguage.id) { [weak self] text in
                Task { @MainActor in self?.showLive(text) }
            }
            self.session = session
            levels = Array(repeating: 0, count: Self.waveformBars)
            liveText = ""
            restartsLeft = 2
            try startCapture(into: session)
            show(.listening(since: Date()))
            limitTask = Task { [weak self] in
                try? await Task.sleep(for: Self.maximumHold)
                guard !Task.isCancelled else { return }
                self?.endListening()
            }
        } catch {
            session?.cancel()
            session = nil
            show(.failed(error as? VoiceError ?? .microphoneFailed(error.localizedDescription)))
        }
    }

    private func startCapture(into session: DictationSession) throws {
        let capture = AudioCapture(
            onBuffer: { buffer in session.append(buffer) },
            onLevels: { [weak self] levels in
                Task { @MainActor in self?.push(levels) }
            },
            onInterrupted: { [weak self] in
                Task { @MainActor in self?.captureInterrupted() }
            }
        )
        try capture.start()
        self.capture = capture
    }

    private func endListening() {
        guard case .listening(let since) = phase, let session else { return }
        limitTask?.cancel()
        capture?.stop()
        capture = nil
        self.session = nil
        if Date().timeIntervalSince(since) < Self.minimumHold {
            session.cancel()
            return show(.idle)
        }

        show(.transcribing)
        // The whole recording is read on release: allow for long ones.
        let limit = Self.transcribeTimeout + .seconds(Date().timeIntervalSince(since) / 2)
        finishTask = Task { [weak self] in
            do {
                let text = try await Self.withTimeout(limit) { try await session.finish() }
                guard !Task.isCancelled else { return }
                await self?.deliver(text)
            } catch {
                let failure = error as? VoiceError ?? .recognitionFailed(error.localizedDescription)
                // A recognizer left behind (it stalled, or Notch Voice was switched off) is told to stop.
                if Task.isCancelled || failure == .timedOut { session.cancel() }
                guard !Task.isCancelled else { return }
                Log.voice.error("Transcription failed: \(failure.detail, privacy: .public)")
                self?.show(.failed(failure))
            }
        }
    }

    private func cancelListening() {
        guard case .listening = phase else { return }
        limitTask?.cancel()
        capture?.stop()
        capture = nil
        session?.cancel()
        session = nil
        show(.idle)
    }

    /// The input device changed mid-dictation (Bluetooth headsets do this as they switch
    /// to their microphone): carry on with the new device, or keep what was said so far.
    private func captureInterrupted() {
        guard case .listening = phase, let session else { return }
        capture?.stop()
        capture = nil
        if restartsLeft > 0 {
            restartsLeft -= 1
            do {
                try startCapture(into: session)
                return
            } catch {
                Log.voice.error("Microphone restart failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        endListening()
    }

    private func deliver(_ transcript: String) async {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return show(.nothingHeard) }

        lastTranscript = text
        // Two dictations a moment apart: the first one's app reads the clipboard before
        // the second goes on it. No wait at all otherwise.
        await TextInserter.waitForLastPaste()
        guard !Task.isCancelled else { return }
        switch TextInserter.insert(text) {
        case .pasted:
            show(.inserted(words: text.split(whereSeparator: \.isWhitespace).count))
        case .copied(let reason):
            show(.copied(reason))
            guard reason == .accessibilityOff else { break }
            // The words couldn't be typed: take the user to the switch once, so the next one is.
            permissions.refresh()
            if !showedAccessibilitySettings {
                showedAccessibilitySettings = true
                VoicePermissions.openSettings(.accessibility)
            }
        }
    }

    private func showLive(_ text: String) {
        guard case .listening = phase else { return }
        liveText = text
    }

    private func push(_ newLevels: [Float]) {
        guard case .listening = phase, !newLevels.isEmpty else { return }
        levels = Array((levels + newLevels).suffix(Self.waveformBars))
    }

    private func show(_ next: Phase) {
        dismissTask?.cancel()
        phase = next
        overlay.update()
        let linger: Duration? = switch next {
        case .inserted: .milliseconds(1100)
        case .copied: .milliseconds(2800)
        case .nothingHeard: .milliseconds(1600)
        case .failed: .milliseconds(3400)
        case .idle, .listening, .transcribing: nil
        }
        guard let linger else { return }
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled, let self else { return }
            self.phase = .idle
            self.overlay.update()
        }
    }

    // MARK: Previews

    /// The ▶ button: plays a pretend dictation so you can see the pill and where it sits.
    func preview() {
        guard !isBusy else { return }
        overlay.prepare()
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            guard let self else { return }
            self.levels = Array(repeating: 0, count: Self.waveformBars)
            self.liveText = ""
            self.show(.listening(since: Date()))
            let words = "Can you refactor this function so it returns early".split(separator: " ")
            for step in 0..<48 {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, case .listening = self.phase else { return }
                let speech = 0.35 + 0.3 * sin(Double(step) / 2.3) + Double.random(in: -0.15...0.25)
                self.levels = Array((self.levels + [Float(max(0.05, min(1, speech)))]).suffix(Self.waveformBars))
                if step % 5 == 4 {
                    self.liveText = words.prefix(step / 5 + 1).joined(separator: " ")
                }
            }
            self.show(.transcribing)
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, self.phase == .transcribing else { return }
            self.show(.inserted(words: 12))
        }
    }

    /// Puts the pill in a given state, for snapshots.
    func showPreview(_ phase: Phase, levels: [Float]? = nil, liveText: String = "") {
        if let levels { self.levels = levels }
        self.liveText = liveText
        self.phase = phase
    }

    func copyLastTranscript() {
        guard let lastTranscript else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastTranscript, forType: .string)
    }

    // MARK: Helpers

    /// Run via `swift run` there's no app bundle, and macOS refuses the microphone to it.
    static var isUnbundled: Bool { Bundle.main.bundleIdentifier == nil }

    /// What `work` returns, or `VoiceError.timedOut` once `limit` has passed. Whichever
    /// loses is left behind, not waited for: a recognizer that has stalled can't be made
    /// to stop, and a task group would wait for it for ever.
    static func withTimeout<T: Sendable>(
        _ limit: Duration, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let (outcome, finish) = AsyncThrowingStream<T, Error>.makeStream()
        let worker = Task {
            do {
                finish.yield(try await work())
                finish.finish()
            } catch {
                finish.finish(throwing: error)
            }
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { finish.finish(throwing: VoiceError.timedOut) }
        }
        defer {
            worker.cancel()
            timer.cancel()
        }
        for try await result in outcome { return result }
        // The stream only ends empty when the caller was cancelled.
        throw CancellationError()
    }
}
