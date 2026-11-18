import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@Suite("Island stays open while engaged")
@MainActor
struct IslandBehaviorTests {
    private func makeModel() -> IslandViewModel {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "island-\(UUID())") ?? .standard)
        return IslandViewModel(store: RequestStore(), settings: settings, activity: ActivityTracker())
    }

    private func permission() -> ClaudeRequest {
        ClaudeRequest(
            id: UUID(), event: .permissionRequest,
            session: SessionInfo(id: "s1", cwd: "/tmp/app", claudePID: 1),
            kind: .permission(ToolPermission(toolName: "Bash", input: .object([:]), suggestions: []))
        )
    }

    @Test func minimizingWhileHoveredKeepsTheIslandOpen() {
        let model = makeModel()
        model.store.enqueue(permission(), responder: DemoResponder())
        model.setHovering(true)

        model.collapse()

        #expect(model.presentation == .expanded)
        #expect(model.isRequestMinimized)
        #expect(model.isShowingActivity)

        model.expand()
        #expect(!model.isRequestMinimized)
    }

    @Test func alertThatClaudeIsBlockedOpensTheNotchWithoutHover() {
        let model = makeModel()
        model.store.onAlert = model.handleAlert
        let session = SessionInfo(id: "s1", cwd: "/tmp/app", claudePID: 1)

        model.store.post(Notice(session: session, title: "Done", message: nil, tone: .done))
        #expect(model.presentation == .peek)

        model.store.post(Notice(session: session, title: "Waiting", message: nil, tone: .attention,
                                waitingOn: .init(toolName: "AskUserQuestion")))
        #expect(model.presentation == .expanded)

        model.collapse()
        #expect(model.presentation == .peek)
    }

    private func alert(session: String = "s2") -> Notice {
        Notice(session: SessionInfo(id: session, cwd: "/tmp/api", claudePID: 2), title: "Waiting", message: nil,
               tone: .attention, waitingOn: .init(toolName: "Edit"))
    }

    private func composer() -> ClaudeRequest {
        ClaudeRequest(id: UUID(), event: .stopRewake, session: SessionInfo(id: "s1", cwd: "/tmp/app", claudePID: 1),
                      kind: .completion(CompletionPrompt(summary: "Done")))
    }

    /// As the coordinator wires the store to the island.
    private func makeWiredModel() -> IslandViewModel {
        let model = makeModel()
        model.store.onQueueChange = model.handle
        model.store.onAlert = model.handleAlert
        return model
    }

    @Test func alertBehindABlockingCardIsCountedAndShowsOnceTheCardIsAnswered() {
        let model = makeWiredModel()
        let card = permission()
        model.store.enqueue(card, responder: DemoResponder())

        model.store.post(alert())

        // The card Claude is blocked on stays; the badge says something else waits.
        #expect(model.store.current == card)
        #expect(model.store.pendingCount == 1)
        #expect(model.store.waitingCount == 2)

        model.respond(.allow())
        #expect(model.store.current == nil)
        #expect(model.store.notice?.blocksClaude == true)
        #expect(model.presentation == .expanded)
        #expect(!model.isShowingActivity)
    }

    @Test func alertParksAClaudeIsDoneCardSoItShows() {
        let model = makeWiredModel()
        let done = composer()
        model.store.enqueue(done, responder: DemoResponder())
        // Hovering or typing in the card must not keep the alert hidden.
        model.setHovering(true)
        model.beginComposing()

        model.store.post(alert())

        #expect(model.store.current == nil)
        #expect(model.store.isParked(done.id))
        #expect(model.store.composer(for: "s1") == done)
        #expect(!model.isComposing)
        model.setHovering(false)
        #expect(model.presentation == .expanded)
        #expect(!model.isShowingActivity)
    }

    @Test func alertParksClaudeIsDoneCardsButNotTheBlockingCardBehindThem() {
        let model = makeWiredModel()
        let card = permission()
        model.store.enqueue(composer(), responder: DemoResponder())
        model.store.enqueue(card, responder: DemoResponder())

        model.store.post(alert())

        #expect(model.store.current == card)
        #expect(model.store.waitingCount == 2)
    }

    @Test func claudeIsDoneCardQueuedBehindABlockingCardDoesNotCoverTheAlertLater() {
        let model = makeWiredModel()
        model.store.enqueue(permission(), responder: DemoResponder())
        let done = composer()
        model.store.enqueue(done, responder: DemoResponder())

        model.store.post(alert())
        model.respond(.allow())

        #expect(model.store.current == nil)
        #expect(model.store.composer(for: "s1") == done)
        #expect(model.store.notice?.blocksClaude == true)
        #expect(model.presentation == .expanded)
    }

    @Test func claudeIsDoneCardNeverCoversAWaitingAlert() {
        let model = makeWiredModel()
        model.store.post(alert())
        model.collapse()

        let done = composer()
        model.store.enqueue(done, responder: DemoResponder())

        #expect(model.store.current == nil)
        #expect(model.store.composer(for: "s1") == done)
        #expect(model.store.notice?.blocksClaude == true)
        // Still minimized, as the user left it.
        #expect(model.presentation == .peek)
    }

    @Test func minimizedRequestBecomesAPeekOnceTheCursorLeaves() {
        let model = makeModel()
        model.store.enqueue(permission(), responder: DemoResponder())
        model.setHovering(true)
        model.collapse()
        model.setHovering(false)
        #expect(model.presentation == .peek)
    }

    @Test func answeringACardWhileHoveredShowsActivityInsteadOfClosing() {
        let model = makeModel()
        model.store.enqueue(permission(), responder: DemoResponder())
        model.setHovering(true)

        model.respond(.allow())

        #expect(model.presentation == .expanded)
        #expect(model.isShowingActivity)
    }

    @Test func toggleShortcutAlternatesCardAndMinimized() {
        let model = makeModel()
        model.store.enqueue(permission(), responder: DemoResponder())
        model.setHovering(true)
        model.toggle()
        #expect(model.isRequestMinimized)
        model.toggle()
        #expect(!model.isRequestMinimized)
    }
}
