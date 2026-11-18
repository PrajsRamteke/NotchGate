import Foundation
import NotchGateKit
import Observation

/// Composition root: owns every long-lived service and wires them together.
@MainActor
@Observable
final class AppCoordinator {
    let settings = AppSettings()
    let store = RequestStore()
    let installer = HookInstaller()
    let editorHelper = EditorHelperInstaller()
    let updates: UpdateChecker
    let activity = ActivityTracker()
    let island: IslandViewModel
    let voice: VoiceDictation

    private(set) var serverError: String?

    @ObservationIgnored private var server: BridgeServer?
    @ObservationIgnored private var window: NotchWindowController?
    @ObservationIgnored private var hotKeys: HotKeyCenter?

    init() {
        let updates = UpdateChecker(settings: settings)
        self.updates = updates
        island = IslandViewModel(store: store, settings: settings, activity: activity, updates: updates)
        voice = VoiceDictation(settings: settings)
    }

    func start() {
        store.onQueueChange = { [weak self] change in
            self?.island.handle(change)
            self?.syncHotKeys()
        }
        store.onAlert = { [weak self] notice in self?.island.handleAlert(notice) }
        hotKeys = HotKeyCenter { [weak self] action in self?.island.perform(action) }

        startServer()
        installer.upgradeIfNeeded()
        updates.start()
        island.water.start()
        island.nowPlaying.start()
        island.usage.start()
        island.session.start()
        voice.start()
        ImageIntake.purgeOld()
        SessionMonitor.purgeOld()

        let window = NotchWindowController(viewModel: island)
        window.show()
        self.window = window
    }

    /// Hands every waiting hook back to the terminal so no session hangs.
    func stop() {
        store.releaseAll()
        server?.stop()
        hotKeys?.unregister()
        island.water.stop()
        island.nowPlaying.stop()
        island.usage.stop()
        island.session.stop()
        voice.stop()
        window?.tearDown()
    }

    /// Injects a sample request so the UI can be previewed without Claude.
    func preview(_ sample: DemoRequests.Sample) {
        store.enqueue(DemoRequests.make(sample), responder: DemoResponder())
    }

    // MARK: Private

    private func startServer() {
        let server = BridgeServer(
            onMessage: { [weak self] message, responder in self?.handle(message, responder: responder) },
            onDisconnect: { [weak self] id in self?.store.cancel(id) }
        )
        do {
            try server.start()
            self.server = server
            serverError = nil
        } catch {
            serverError = String(describing: error)
            Log.bridge.error("Bridge failed to start: \(String(describing: error), privacy: .public)")
        }
    }

    private func handle(_ message: BridgeRequest, responder: DecisionResponder) {
        activity.ingest(message)
        let router = RequestRouter(options: settings.routerOptions)
        let route = router.route(message)
        if RequestRouter.clearsSessionFirst(message.event) {
            store.clearSession(message.payload["session_id"]?.stringValue ?? "", keepingComposer: true)
        }
        switch route {
        case .present(let request):
            if case .completion = request.kind {
                if let prompt = store.takeQueuedPrompt(for: request.session.id) {
                    return responder.send(.continueSession(prompt: prompt))
                }
                return store.enqueue(request, responder: responder, parked: !settings.replyFromNotch)
            }
            store.enqueue(request, responder: responder)
        case .notice(let notice), .attention(let notice):
            store.post(notice)
            if message.event == .stop, store.notice == notice { island.handleFinishedNotice() }
            if message.expectsReply { responder.send(.passthrough) }
        case .attentionIfUnseen(let notice):
            if !store.isAlerting(for: notice.session.id) { store.post(notice) }
            if message.expectsReply { responder.send(.passthrough) }
        case .clearSession(let sessionID):
            store.clearSession(sessionID)
        case .toolCompleted(let sessionID, let toolName, let input):
            store.dismissCompletedTool(sessionID: sessionID, toolName: toolName, input: input)
        case .autoRespond(let decision):
            responder.send(decision)
        case .ignore:
            if message.expectsReply { responder.send(.passthrough) }
        }
    }

    /// Global shortcuts are only claimed while something is waiting, so
    /// NotchGate never shadows other apps' shortcuts when idle.
    private func syncHotKeys() {
        if store.hasPending { hotKeys?.register() } else { hotKeys?.unregister() }
    }
}
