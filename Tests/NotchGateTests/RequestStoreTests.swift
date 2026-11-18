import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@Suite("RequestStore")
@MainActor
struct RequestStoreTests {
    private final class Recorder: DecisionResponder, @unchecked Sendable {
        var decisions: [BridgeDecision] = []
        func send(_ decision: BridgeDecision) { decisions.append(decision) }
    }

    private func permission(_ command: String, session: String = "s1") -> ClaudeRequest {
        ClaudeRequest(
            id: UUID(),
            event: .permissionRequest,
            session: SessionInfo(id: session, cwd: "/tmp", claudePID: 1),
            kind: .permission(ToolPermission(
                toolName: "Bash",
                input: .object(["command": .string(command)]),
                suggestions: []
            ))
        )
    }

    @Test func toolThatAlreadyRanDismissesOnlyItsOwnCard() {
        let store = RequestStore()
        let answered = Recorder()
        let other = Recorder()
        store.enqueue(permission("git status"), responder: answered)
        store.enqueue(permission("npm test"), responder: other)

        store.dismissCompletedTool(sessionID: "s1", toolName: "Bash", input: .object(["command": .string("git status")]))

        #expect(store.pendingCount == 1)
        #expect(answered.decisions == [.passthrough])
        #expect(other.decisions.isEmpty)
    }

    private func alert(_ tool: String = "Bash", session: String = "s1") -> Notice {
        Notice(session: SessionInfo(id: session, cwd: "/tmp", claudePID: 1), title: "Waiting", message: nil,
               tone: .attention, waitingOn: .init(toolName: tool, input: .object(["command": .string("git push")])))
    }

    @Test func alertStaysUntilItsToolFinishes() {
        let store = RequestStore()
        var alerted: [Notice] = []
        store.onAlert = { alerted.append($0) }
        store.post(alert())
        #expect(alerted.count == 1)
        #expect(store.isAlerting(for: "s1"))

        // A passing notice never covers it.
        store.post(Notice(session: SessionInfo(id: "s2", cwd: "/tmp", claudePID: 2), title: "Done", message: nil, tone: .done))
        #expect(store.notice?.blocksClaude == true)

        store.dismissCompletedTool(sessionID: "s1", toolName: "Bash", input: .object(["command": .string("ls")]))
        #expect(store.notice != nil)
        store.dismissCompletedTool(sessionID: "s1", toolName: "Bash", input: .object(["command": .string("git push")]))
        #expect(store.notice == nil)
    }

    @Test func eachBlockedSessionKeepsItsOwnAlert() {
        let store = RequestStore()
        var alerted: [Notice] = []
        store.onAlert = { alerted.append($0) }
        let first = alert(session: "s1")
        let second = alert(session: "s2")
        store.post(first)
        store.post(second)

        // The newest shows; the older one is still waiting behind it.
        #expect(alerted == [first, second])
        #expect(store.notice == second)
        #expect(store.isAlerting(for: "s1"))
        #expect(store.isAlerting(for: "s2"))
        #expect(store.waitingCount == 2)

        // Answering the newer session brings the older alert back.
        store.dismissCompletedTool(sessionID: "s2", toolName: "Bash", input: .object(["command": .string("git push")]))
        #expect(store.notice == first)
        #expect(!store.isAlerting(for: "s2"))
        #expect(alerted.count == 2)

        store.clearSession("s1")
        #expect(store.notice == nil)
        #expect(store.waitingCount == 0)
    }

    @Test func alertHiddenBehindANewerOneEndsWithItsOwnSession() {
        let store = RequestStore()
        let first = alert(session: "s1")
        let second = alert(session: "s2")
        store.post(first)
        store.post(second)

        // The hidden session's tool finishes: only its alert goes.
        store.dismissCompletedTool(sessionID: "s1", toolName: "Bash", input: .object(["command": .string("git push")]))
        #expect(store.notice == second)
        #expect(!store.isAlerting(for: "s1"))

        store.post(first)
        store.clearSession("s2")
        #expect(store.notice == first)
        #expect(!store.isAlerting(for: "s2"))
    }

    @Test func dismissingAnAlertShowsTheNextOneStillWaiting() {
        let store = RequestStore()
        let first = alert(session: "s1")
        let second = alert(session: "s2")
        store.post(first)
        store.post(second)

        store.dismissNotice()
        #expect(store.notice == first)
        #expect(!store.isAlerting(for: "s2"))

        // A dismissal aimed at a notice that is gone leaves the one on screen.
        store.dismissNotice(second.id)
        #expect(store.notice == first)
        store.dismissNotice(first.id)
        #expect(store.notice == nil)
    }

    @Test func sessionAlertingAgainReplacesItsOwnAlertOnly() {
        let store = RequestStore()
        let other = alert(session: "s2")
        store.post(alert("Edit", session: "s1"))
        store.post(other)
        let newer = alert("Bash", session: "s1")
        store.post(newer)

        #expect(store.notice == newer)
        #expect(store.waitingCount == 2)
        store.clearSession("s1")
        #expect(store.notice == other)
    }

    @Test func passingNoticeShowsAgainOnceNoAlertIsWaiting() {
        let store = RequestStore()
        let done = Notice(session: SessionInfo(id: "s3", cwd: "/tmp", claudePID: 3), title: "Done", message: nil, tone: .done)
        store.post(alert(session: "s1"))
        store.post(alert(session: "s2"))
        store.post(done)
        #expect(store.notice?.blocksClaude == true)

        store.dismissNotice()
        store.post(done)
        #expect(store.notice?.blocksClaude == true)

        store.dismissNotice()
        #expect(store.notice == nil)
        store.post(done)
        #expect(store.notice == done)
        store.clearSession("s3")
        #expect(store.notice == nil)
    }

    @Test func returningToTheSessionClearsItsAlert() {
        let store = RequestStore()
        store.post(alert())
        store.clearSession("s1")
        #expect(store.notice == nil)
        #expect(!store.isAlerting(for: "s1"))
    }

    @Test func otherSessionsAreUntouched() {
        let store = RequestStore()
        store.enqueue(permission("git status", session: "s2"), responder: Recorder())
        store.dismissCompletedTool(sessionID: "s1", toolName: "Bash", input: .object(["command": .string("git status")]))
        #expect(store.pendingCount == 1)
    }

    private func composer(_ session: String = "s1") -> ClaudeRequest {
        ClaudeRequest(id: UUID(), event: .stopRewake, session: SessionInfo(id: session, cwd: "/tmp", claudePID: 1),
                      kind: .completion(CompletionPrompt(summary: nil)))
    }

    @Test func promptGoesStraightToAWaitingSession() {
        let store = RequestStore()
        let hook = Recorder()
        store.enqueue(composer(), responder: hook)
        #expect(store.sendPrompt("ship it", to: "s1") == .sent)
        #expect(hook.decisions == [.continueSession(prompt: "ship it")])
        #expect(!store.hasPending)
    }

    @Test func promptForABusySessionIsQueued() {
        let store = RequestStore()
        #expect(store.sendPrompt("next", to: "s1") == .queued)
        #expect(store.queuedPrompts["s1"] == "next")
        #expect(store.takeQueuedPrompt(for: "s1") == "next")
        #expect(store.queuedPrompts.isEmpty)
    }

    @Test func parkedComposerFreesTheIslandButStaysReachable() throws {
        let store = RequestStore()
        let request = composer()
        store.enqueue(request, responder: Recorder())
        store.park(request.id)
        #expect(store.current == nil)
        #expect(try #require(store.composer(for: "s1")).id == request.id)
    }

    /// Hotkeys follow `hasPending`, so parking has to announce itself — but
    /// not as an add or a removal, which would replay their sounds.
    @Test func parkingAnnouncesItselfOnce() {
        let store = RequestStore()
        let request = composer()
        store.enqueue(request, responder: Recorder())
        var parkedIDs: [UUID] = []
        var others = 0
        store.onQueueChange = { change in
            if case .parked(let parked) = change { parkedIDs.append(parked.id) } else { others += 1 }
            // What the coordinator reads when it resyncs the hotkeys.
            #expect(!store.hasPending)
        }

        store.park(request.id)
        store.park(request.id)
        store.park(UUID())

        #expect(parkedIDs == [request.id])
        #expect(others == 0)
    }

    @Test func newerComposerReplacesOlderOneAndStopKeepsIt() {
        let store = RequestStore()
        let old = Recorder()
        store.enqueue(composer(), responder: old)
        store.enqueue(composer(), responder: Recorder())
        #expect(old.decisions == [.passthrough])
        store.clearSession("s1", keepingComposer: true)
        #expect(store.composer(for: "s1") != nil)
    }

    @Test func clearingASessionReleasesItsHooks() {
        let store = RequestStore()
        let recorder = Recorder()
        store.enqueue(permission("ls"), responder: recorder)
        store.clearSession("s1")
        #expect(!store.hasPending)
        #expect(recorder.decisions == [.passthrough])
    }
}
