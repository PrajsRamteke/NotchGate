import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@Suite("ActivityReducer")
struct ActivityReducerTests {
    private func event(_ event: HookEvent, _ fields: [String: JSONValue] = [:]) -> BridgeRequest {
        var payload = fields
        payload["session_id"] = .string("s1")
        payload["cwd"] = .string("/tmp/shop")
        return BridgeRequest(event: event, payload: .object(payload), origin: ProcessOrigin(claudePID: 9))
    }

    private func run(_ events: [BridgeRequest]) -> SessionActivity? {
        events.reduce([:]) { ActivityReducer.reduce($0, $1) }["s1"]
    }

    @Test func turnLifecycle() throws {
        let session = try #require(run([
            event(.userPromptSubmit, ["prompt": .string("fix the build")]),
            event(.preToolUse, ["tool_name": .string("Bash"), "tool_input": .object(["command": .string("make")])]),
        ]))
        #expect(session.projectName == "shop")
        #expect(session.prompt == "fix the build")
        #expect(session.toolCount == 1)
        guard case .running(let step) = session.phase else {
            Issue.record("expected running")
            return
        }
        #expect(step.summary == "Running make")
        #expect(session.isWorking)

        let done = try #require(run([
            event(.userPromptSubmit), event(.stop, ["last_assistant_message": .string("Fixed")]),
        ]))
        #expect(done.phase == .finished)
        #expect(done.lastMessage == "Fixed")
        #expect(done.turnEndedAt != nil)
    }

    @Test func waitingStates() {
        let permission = run([event(.permissionRequest, ["tool_name": .string("Write"), "tool_input": .object(["file_path": .string("/a/b.txt")])])])
        #expect(permission?.phase == .waiting(reason: "Needs permission · Writing b.txt"))
        let question = run([event(.preToolUse, ["tool_name": .string("AskUserQuestion")])])
        #expect(question?.phase == .waiting(reason: "Asking you a question"))
    }

    @Test func todoWriteBecomesProgress() throws {
        let todos = JSONValue.object(["todos": .array([
            .object(["content": .string("A"), "status": .string("completed")]),
            .object(["content": .string("B"), "status": .string("in_progress"), "activeForm": .string("Doing B")]),
            .object(["content": .string("C"), "status": .string("pending")]),
        ])])
        let progress = try #require(run([event(.preToolUse, ["tool_name": .string("TodoWrite"), "tool_input": todos])])?.progress)
        #expect(progress.completed == 1)
        #expect(progress.total == 3)
        #expect(progress.current == "Doing B")
    }

    @Test func taskToolsTrackProgress() throws {
        let session = try #require(run([
            event(.postToolUse, ["tool_name": .string("TaskCreate"), "tool_input": .object(["subject": .string("Write tests")]),
                                 "tool_response": .object(["task": .object(["id": .string("7")])])]),
            event(.postToolUse, ["tool_name": .string("TaskCreate"), "tool_input": .object(["subject": .string("Ship")])]),
            event(.postToolUse, ["tool_name": .string("TaskUpdate"), "tool_input": .object(["taskId": .string("7"), "status": .string("completed")])]),
        ]))
        #expect(session.tasks.map(\.id) == ["7", "2"])
        #expect(session.progress?.completed == 1)
    }

    @Test func idleNoticeEndsATurnThatNeverStopped() throws {
        let idle: [String: JSONValue] = ["notification_type": .string("idle_prompt")]
        // Esc mid-turn: Claude Code sends no Stop.
        let interrupted = try #require(run([
            event(.userPromptSubmit), event(.preToolUse, ["tool_name": .string("Bash")]), event(.notification, idle),
        ]))
        #expect(interrupted.phase == .idle)
        #expect(interrupted.canDismiss)
        #expect(interrupted.turnEndedAt != nil)
        // "No" to a permission prompt, answered in the terminal.
        let refused = run([event(.permissionRequest, ["tool_name": .string("Bash")]), event(.notification, idle)])
        #expect(refused?.phase == .idle)
    }

    @Test func otherNoticesLeaveTheTurnAlone() throws {
        let working = run([event(.userPromptSubmit), event(.notification, ["notification_type": .string("permission_prompt")])])
        #expect(working?.phase == .thinking)
        // A finished turn keeps its summary when the idle notice arrives a minute later.
        let finished = try #require(run([
            event(.userPromptSubmit), event(.stop, ["last_assistant_message": .string("Fixed")]),
            event(.notification, ["notification_type": .string("idle_prompt")]),
        ]))
        #expect(finished.phase == .finished)
        #expect(finished.lastMessage == "Fixed")
    }

    @Test func sessionEndRemovesSession() {
        #expect(run([event(.userPromptSubmit), event(.sessionEnd)]) == nil)
    }

    @Test func activityEventsNeverBlockClaude() {
        let bash = event(.preToolUse, ["tool_name": .string("Bash")])
        #expect(!bash.expectsReply)
        #expect(event(.preToolUse, ["tool_name": .string("AskUserQuestion")]).expectsReply)
        #expect(!event(.sessionStart).expectsReply)
        #expect(!event(.preCompact).expectsReply)
    }

    @Test func largePayloadsAreTrimmedButInteractiveOnesAreNot() {
        let huge = String(repeating: "x", count: HookPolicy.maxStringLength * 2)
        let write = JSONValue.object(["tool_name": .string("Write"), "tool_input": .object(["content": .string(huge)]),
                                      "tool_response": .string(huge)])
        let trimmed = HookPolicy.sanitize(event: .postToolUse, payload: write)
        #expect(trimmed["tool_response"] == nil)
        #expect((trimmed["tool_input"]?["content"]?.stringValue?.count ?? 0) <= HookPolicy.maxStringLength + 1)

        let plan = JSONValue.object(["tool_name": .string("ExitPlanMode"), "tool_input": .object(["plan": .string(huge)])])
        #expect(HookPolicy.sanitize(event: .preToolUse, payload: plan) == plan)
    }
}

@MainActor
@Suite("Interrupted turns")
struct InterruptedTurnTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    /// Long enough after the last event for the transcript to be looked at.
    private var later: Date { now.addingTimeInterval(60) }

    private func event(_ event: HookEvent, _ fields: [String: JSONValue] = [:]) -> BridgeRequest {
        var payload = fields
        payload["session_id"] = .string("s1")
        payload["cwd"] = .string("/tmp/shop")
        payload["transcript_path"] = .string("/tmp/shop/missing-\(UUID().uuidString).jsonl")
        return BridgeRequest(event: event, payload: .object(payload), origin: ProcessOrigin(claudePID: 0))
    }

    /// A tracker whose transcripts all say the turn was interrupted at `interruptedAt`.
    private func tracker(interruptedAt: Date?, looks: Looks = Looks()) -> ActivityTracker {
        ActivityTracker(fileExists: { _ in false }, captureWorkingTree: { _ in nil }, interruptedAt: { _ in
            await looks.count()
            return interruptedAt
        })
    }

    @Test func aTranscriptThatEndsInterruptedEndsTheTurn() async {
        let interruptedAt = now.addingTimeInterval(30)
        let tracker = tracker(interruptedAt: interruptedAt)
        tracker.ingest(event(.userPromptSubmit), now: now)
        tracker.ingest(event(.preToolUse, ["tool_name": .string("Bash")]), now: now)
        #expect(tracker.workingCount == 1)

        await tracker.endInterruptedTurns(now: later)
        #expect(tracker.sessions["s1"]?.phase == .idle)
        #expect(tracker.sessions["s1"]?.turnEndedAt == interruptedAt)
        #expect(tracker.workingCount == 0)
    }

    @Test func aTurnThatWasNotInterruptedKeepsGoing() async {
        let tracker = tracker(interruptedAt: nil)
        tracker.ingest(event(.userPromptSubmit), now: now)
        await tracker.endInterruptedTurns(now: later)
        #expect(tracker.sessions["s1"]?.phase == .thinking)
    }

    @Test func anInterruptionFromBeforeThisTurnIsNotThisTurns() async {
        // The last turn was interrupted; the new prompt isn't in the transcript yet.
        let tracker = tracker(interruptedAt: now.addingTimeInterval(-30))
        tracker.ingest(event(.userPromptSubmit), now: now)
        await tracker.endInterruptedTurns(now: later)
        #expect(tracker.sessions["s1"]?.phase == .thinking)
    }

    @Test func aSessionStillSendingEventsIsNotLookedAt() async {
        let looks = Looks()
        let tracker = tracker(interruptedAt: now, looks: looks)
        tracker.ingest(event(.userPromptSubmit), now: now)
        await tracker.endInterruptedTurns(now: now.addingTimeInterval(0.5))
        #expect(await looks.taken == 0)
        // Nor is one that isn't mid-turn.
        tracker.ingest(event(.stop), now: now)
        await tracker.endInterruptedTurns(now: later)
        #expect(await looks.taken == 0)
        #expect(tracker.sessions["s1"]?.phase == .finished)
    }

    @Test func aSessionWithACardStillUpNeverReadsAsIdle() async {
        let tracker = tracker(interruptedAt: now.addingTimeInterval(30))
        var cardIsUp = true
        tracker.hasPendingRequest = { _ in cardIsUp }
        tracker.ingest(event(.permissionRequest, ["tool_name": .string("Bash")]), now: now)

        tracker.ingest(event(.notification, ["notification_type": .string("idle_prompt")]), now: now)
        await tracker.endInterruptedTurns(now: later)
        #expect(tracker.sessions["s1"]?.canDismiss == false)

        // Once the card is gone, the transcript is believed.
        cardIsUp = false
        await tracker.endInterruptedTurns(now: later)
        #expect(tracker.sessions["s1"]?.phase == .idle)
    }

    @Test func theNotchsOwnCardsCountAsPending() {
        let store = RequestStore()
        let tracker = tracker(interruptedAt: nil)
        _ = ComposerController(store: store, activity: tracker)
        #expect(!tracker.hasPendingRequest("s1"))
        store.enqueue(ClaudeRequest(
            id: UUID(), event: .permissionRequest,
            session: SessionInfo(id: "s1", cwd: "/tmp", claudePID: 0),
            kind: .permission(ToolPermission(toolName: "Bash", input: .object([:]), suggestions: []))
        ), responder: DemoResponder())
        #expect(tracker.hasPendingRequest("s1"))
        #expect(!tracker.hasPendingRequest("s2"))
    }
}

private actor Looks {
    private(set) var taken = 0

    func count() { taken += 1 }
}
