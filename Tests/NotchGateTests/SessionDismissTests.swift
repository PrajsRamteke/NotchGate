import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@MainActor
@Suite("Dismissing a session")
struct SessionDismissTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(
        _ event: HookEvent, session: String = "s1", pid: Int32 = 0, _ fields: [String: JSONValue] = [:]
    ) -> BridgeRequest {
        var payload = fields
        payload["session_id"] = .string(session)
        payload["cwd"] = .string("/tmp/shop")
        return BridgeRequest(event: event, payload: .object(payload), origin: ProcessOrigin(claudePID: pid))
    }

    /// Sessions that ran a turn and stopped, so they can be dismissed.
    private func tracker(with sessions: [String]) -> ActivityTracker {
        let tracker = ActivityTracker(fileExists: { _ in false })
        for id in sessions {
            tracker.ingest(event(.userPromptSubmit, session: id), now: now)
            tracker.ingest(event(.stop, session: id), now: now)
        }
        return tracker
    }

    @Test func onlyStoppedSessionsCanBeDismissed() {
        let tracker = ActivityTracker(fileExists: { _ in false })
        let bash: [String: JSONValue] = ["tool_name": .string("Bash"), "tool_input": .object([:])]
        let steps: [(BridgeRequest, Bool)] = [
            (event(.sessionStart), true),                                   // idle
            (event(.userPromptSubmit), false),                              // thinking
            (event(.preToolUse, bash), false),                              // running a tool
            (event(.permissionRequest, bash), false),                       // waiting on the user
            (event(.preCompact), false),                                    // compacting
            (event(.stop), true),                                           // finished
        ]
        for (step, dismissible) in steps {
            tracker.ingest(step, now: now)
            #expect(tracker.sessions["s1"]?.canDismiss == dismissible, "after \(step.event)")
        }
    }

    @Test func refusesToDismissAWorkingSession() {
        let tracker = ActivityTracker(fileExists: { _ in false })
        tracker.ingest(event(.userPromptSubmit), now: now)
        #expect(!tracker.dismiss("s1", now: now))
        #expect(tracker.sessions["s1"] != nil)
        #expect(tracker.dismissed.isEmpty)
        #expect(!tracker.dismiss("unknown", now: now))
    }

    @Test func removesOnlyThatSession() {
        let tracker = tracker(with: ["s1", "s2"])
        tracker.dismiss("s1", now: now)
        #expect(tracker.sessions.keys.sorted() == ["s2"])
        #expect(tracker.dismissed.keys.contains("s1"))
    }

    @Test func staysHiddenWhileClaudeKeepsWorking() {
        let tracker = tracker(with: ["s1"])
        tracker.dismiss("s1", now: now)
        tracker.ingest(event(.preToolUse, ["tool_name": .string("Bash"), "tool_input": .object([:])]), now: now)
        tracker.ingest(event(.stop), now: now)
        tracker.ingest(event(.sessionStart, ["source": .string("compact")]), now: now)
        #expect(tracker.sessions["s1"] == nil)
    }

    @Test func comesBackWhenPromptedAgain() throws {
        let tracker = tracker(with: ["s1"])
        tracker.dismiss("s1", now: now)
        tracker.ingest(event(.userPromptSubmit, ["prompt": .string("one more thing")]), now: now)
        let session = try #require(tracker.sessions["s1"])
        #expect(session.prompt == "one more thing")
        #expect(tracker.dismissed["s1"] == nil)
    }

    @Test func comesBackWhenStartedOver() {
        let tracker = tracker(with: ["s1"])
        tracker.dismiss("s1", now: now)
        tracker.ingest(event(.sessionStart, ["source": .string("clear")]), now: now)
        #expect(tracker.sessions["s1"] != nil)
    }

    @Test func endingTheSessionForgetsTheDismissal() {
        let tracker = tracker(with: ["s1"])
        tracker.dismiss("s1", now: now)
        tracker.ingest(event(.sessionEnd), now: now)
        #expect(tracker.dismissed.isEmpty)
        #expect(tracker.sessions.isEmpty)
    }

    @Test func pruneForgetsLongQuietDismissals() {
        let tracker = tracker(with: ["s1"])
        tracker.dismiss("s1", now: now)
        tracker.prune(now: now.addingTimeInterval(ActivityTracker.staleAfter + 1))
        #expect(tracker.dismissed.isEmpty)
    }

    @Test func aSessionWithNoProcessToAskStillTimesOut() {
        let tracker = tracker(with: ["s1"])
        tracker.prune(now: now.addingTimeInterval(ActivityTracker.staleAfter - 1))
        #expect(tracker.sessions["s1"] != nil)
        tracker.prune(now: now.addingTimeInterval(ActivityTracker.staleAfter + 1))
        #expect(tracker.sessions.isEmpty)
    }

    @Test func aSessionWhoseClaudeIsStillRunningOutlivesTheTimeout() {
        // This test process stands in for a Claude left open in a terminal.
        let heard = Date()
        let tracker = ActivityTracker(fileExists: { _ in false })
        for id in ["open", "hidden"] {
            tracker.ingest(event(.userPromptSubmit, session: id, pid: getpid()), now: heard)
            tracker.ingest(event(.stop, session: id, pid: getpid()), now: heard)
        }
        tracker.dismiss("hidden", now: heard)

        tracker.prune(now: heard.addingTimeInterval(ActivityTracker.staleAfter * 4))
        #expect(tracker.sessions["open"] != nil)
        // Still dismissed too, so the Resume widget doesn't offer a session that's open.
        #expect(tracker.dismissed["hidden"] != nil)
    }

    @Test func aSessionWhoseClaudeIsGoneIsDroppedAtOnce() throws {
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try finished.run()
        finished.waitUntilExit()
        let tracker = ActivityTracker(fileExists: { _ in false })
        for id in ["closed", "hidden"] {
            tracker.ingest(event(.userPromptSubmit, session: id, pid: finished.processIdentifier), now: now)
            tracker.ingest(event(.stop, session: id, pid: finished.processIdentifier), now: now)
        }
        tracker.dismiss("hidden", now: now)

        tracker.prune(now: now.addingTimeInterval(1))
        #expect(tracker.sessions.isEmpty)
        #expect(tracker.dismissed.isEmpty)
    }

    @Test func aReusedProcessIdDoesNotKeepASessionAround() {
        // Last heard from before this process existed: its id belonged to another process then.
        let heard = Date(timeIntervalSince1970: 1_000_000_000)
        let tracker = ActivityTracker(fileExists: { _ in false })
        tracker.ingest(event(.userPromptSubmit, pid: getpid()), now: heard)
        tracker.prune(now: heard.addingTimeInterval(60))
        #expect(tracker.sessions.isEmpty)
    }

    @Test func viewModelReleasesTheSessionsCardsAndQueuedPrompt() {
        let store = RequestStore()
        let tracker = tracker(with: ["demo-docs"])
        let model = IslandViewModel(
            store: store,
            settings: AppSettings(defaults: UserDefaults(suiteName: "dismiss-\(UUID().uuidString)")!),
            activity: tracker
        )
        // A leftover card (answered in the terminal, hook still open) and a queued prompt.
        store.enqueue(DemoRequests.make(.permission, sessionID: "demo-docs"), responder: DemoResponder())
        store.sendPrompt("later", to: "demo-docs")
        #expect(store.queuedPrompts["demo-docs"] != nil)

        model.dismissSession("demo-docs")
        #expect(store.pendingRequest(for: "demo-docs") == nil)
        #expect(store.queuedPrompts["demo-docs"] == nil)
        #expect(tracker.sessions["demo-docs"] == nil)
    }

    @Test func viewModelLeavesAWorkingSessionAlone() {
        let store = RequestStore()
        let tracker = ActivityTracker(fileExists: { _ in false })
        tracker.ingest(event(.userPromptSubmit, session: "busy"), now: now)
        let model = IslandViewModel(
            store: store,
            settings: AppSettings(defaults: UserDefaults(suiteName: "dismiss-\(UUID().uuidString)")!),
            activity: tracker
        )
        store.sendPrompt("next", to: "busy")

        model.dismissSession("busy")
        #expect(tracker.sessions["busy"] != nil)
        #expect(store.queuedPrompts["busy"] == "next")
    }
}
