import Darwin
import Foundation
import NotchGateKit
import Observation

/// Holds the live activity of every Claude Code session for the hover panel.
@MainActor
@Observable
final class ActivityTracker {
    private(set) var sessions: [String: SessionActivity] = [:]

    /// Sessions that ended without a `SessionEnd` (terminal closed, crash)
    /// disappear once they have been quiet this long, unless their Claude
    /// process is known to be running still.
    static let staleAfter: TimeInterval = 6 * 60 * 60
    /// How often a mid-turn session's transcript is checked for an interrupted turn.
    static let interruptionCheckInterval: Duration = .seconds(5)
    /// A session heard from this recently is plainly still going.
    static let quietBeforeInterruptionCheck: TimeInterval = 2

    /// Most relevant first: working, then waiting on you, then most recent.
    var ordered: [SessionActivity] {
        sessions.values.sorted { lhs, rhs in
            if lhs.isWorking != rhs.isWorking { return lhs.isWorking }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    var workingCount: Int { sessions.values.filter(\.isWorking).count }

    /// Sessions the user removed from the panel, with when each was last heard
    /// from. Their events are ignored until the user prompts them again.
    private(set) var dismissed: [String: Date] = [:]
    /// The Claude process of each dismissed session.
    @ObservationIgnored private var dismissedPIDs: [String: Int32] = [:]

    /// Whether a card for the session is still waiting on the user. Set by
    /// whoever owns the request store; such a session never reads as idle.
    @ObservationIgnored var hasPendingRequest: (String) -> Bool = { _ in false }

    /// Paths a running `rm` is about to delete, by `tool_use_id`.
    @ObservationIgnored private var pendingRemovals: [String: [String]] = [:]
    @ObservationIgnored private let fileExists: (String) -> Bool

    /// The project's files as of the last look, per session. Shell commands
    /// change files without saying so; a later look shows what they did.
    @ObservationIgnored private var baselines: [String: WorkingTreeSnapshot] = [:]
    /// The look in progress per session; each waits for the one before it.
    @ObservationIgnored private var scans: [String: Task<Void, Never>] = [:]
    /// The look that hasn't started yet per session, if there is one.
    @ObservationIgnored private var waitingScans: [String: Int] = [:]
    @ObservationIgnored private var scanCount = 0
    @ObservationIgnored private let captureWorkingTree: @Sendable (String) async -> WorkingTreeSnapshot?

    /// When the turn in a transcript (by path) was interrupted, if it was.
    @ObservationIgnored private let interruptedAt: @Sendable (String) async -> Date?
    @ObservationIgnored private var interruptionWatch: Task<Void, Never>?
    /// Each session's transcript as of its last check; an unchanged one isn't read again.
    @ObservationIgnored private var checkedTranscripts: [String: SessionTranscript.Stamp] = [:]

    init(
        fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        captureWorkingTree: @escaping @Sendable (String) async -> WorkingTreeSnapshot? = { await WorkingTreeSnapshot.capture(cwd: $0) },
        interruptedAt: @escaping @Sendable (String) async -> Date? = { path in
            await Task.detached(priority: .utility) { SessionTranscript.interruptedAt(in: URL(fileURLWithPath: path)) }.value
        }
    ) {
        self.fileExists = fileExists
        self.captureWorkingTree = captureWorkingTree
        self.interruptedAt = interruptedAt
    }

    func ingest(_ message: BridgeRequest, now: Date = .now) {
        let id = message.payload["session_id"]?.stringValue
        if let id, dismissed[id] != nil {
            let isCompaction = message.payload["source"]?.stringValue == "compact"
            switch message.event {
            case .userPromptSubmit:
                // The user is back in this session: show it again, starting from here.
                forgetDismissal(of: id)
            case .sessionStart where !isCompaction:
                // Started over (`/clear`, resumed): also the user's doing.
                forgetDismissal(of: id)
            case .sessionEnd:
                forgetDismissal(of: id)
                return
            default:
                dismissed[id] = now
                dismissedPIDs[id] = message.origin.claudePID
                return
            }
        }
        // Claude Code says it's idle, but a card for the session is still up: the card wins.
        if let id, ActivityReducer.isIdleNotice(message.event, message.payload), hasPendingRequest(id) { return }
        sessions = ActivityReducer.reduce(sessions, message, removedPaths: removedPaths(by: message), now: now)
        trackWorkingTree(message)
        watchForInterruptions()
    }

    // MARK: Interrupted turns

    /// Ends the turn of every session whose transcript says it was interrupted.
    ///
    /// No hook reports Esc or a "No" to a permission prompt, so without this
    /// the session would read as working (or waiting) until its next prompt.
    func endInterruptedTurns(now: Date = .now) async {
        checkedTranscripts = checkedTranscripts.filter { sessions[$0.key] != nil }
        for session in sessions.values where mayBeInterrupted(session) {
            guard now.timeIntervalSince(session.updatedAt) >= Self.quietBeforeInterruptionCheck,
                  let path = session.transcriptPath else { continue }
            let stamp = SessionTranscript.stamp(of: URL(fileURLWithPath: path))
            if let stamp, stamp == checkedTranscripts[session.id] { continue }

            let interrupted = await interruptedAt(path)
            // Things may have moved on while the transcript was read.
            guard let current = sessions[session.id], mayBeInterrupted(current) else { continue }
            // A marker from before this turn began is the last turn's: the new
            // prompt just hasn't been written to the transcript yet.
            if let interrupted, interrupted >= current.turnStartedAt ?? .distantPast {
                sessions[session.id]?.endInterruptedTurn(at: interrupted)
            } else {
                checkedTranscripts[session.id] = stamp
            }
        }
    }

    /// Mid-turn, with no card up that it could be waiting on.
    private func mayBeInterrupted(_ session: SessionActivity) -> Bool {
        !session.canDismiss && !hasPendingRequest(session.id)
    }

    /// Keeps checking while any session is mid-turn; costs nothing otherwise.
    private func watchForInterruptions() {
        guard interruptionWatch == nil, sessions.values.contains(where: { !$0.canDismiss }) else { return }
        interruptionWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interruptionCheckInterval)
                guard let self else { return }
                await self.endInterruptedTurns()
                guard self.sessions.values.contains(where: { !$0.canDismiss }) else {
                    self.interruptionWatch = nil
                    return
                }
            }
        }
    }

    /// Waits for the file looks in progress to finish.
    func settleFileChanges() async {
        for scan in Array(scans.values) { await scan.value }
    }

    /// Finds what shell commands changed. A baseline is taken when a turn
    /// starts; after every `Bash` call and at the end of the turn, the files
    /// are looked at again and the difference is what that command did.
    private func trackWorkingTree(_ message: BridgeRequest) {
        let payload = message.payload
        guard let id = payload["session_id"]?.stringValue else { return }
        if message.event == .sessionEnd {
            scans.removeValue(forKey: id)?.cancel()
            waitingScans[id] = nil
            baselines[id] = nil
            return
        }
        guard let cwd = sessions[id]?.cwd, !cwd.isEmpty else { return }
        let isBash = payload["tool_name"]?.stringValue == "Bash"
        switch message.event {
        case .sessionStart where payload["source"]?.stringValue != "compact":
            // Starting over: a look still running belongs to the old session.
            scans[id]?.cancel()
            waitingScans[id] = nil
            scan(id, cwd: cwd, recordChanges: false)
        case .userPromptSubmit:
            scan(id, cwd: cwd, recordChanges: false)
        case .preToolUse where isBash && baselines[id] == nil:
            scan(id, cwd: cwd, recordChanges: false)
        case .postToolUse where isBash, .stop:
            scan(id, cwd: cwd, recordChanges: true)
        default:
            break
        }
    }

    /// A look is a full `git status`, which is heavy in a big repository, so
    /// at most one waits behind the one running: it hasn't started, so it
    /// will see whatever a later request would have.
    private func scan(_ id: String, cwd: String, recordChanges: Bool) {
        guard waitingScans[id] == nil else { return }
        scanCount += 1
        let ticket = scanCount
        waitingScans[id] = ticket
        let previous = scans[id]
        let capture = captureWorkingTree
        scans[id] = Task {
            await previous?.value
            if waitingScans[id] == ticket { waitingScans[id] = nil }
            guard !Task.isCancelled else { return }
            let snapshot = await capture(cwd)
            guard !Task.isCancelled, let snapshot, sessions[id] != nil else { return }
            if recordChanges, let baseline = baselines[id] {
                for change in snapshot.changes(since: baseline, exists: fileExists) {
                    sessions[id]?.fileChanges.record(change.kind, path: change.path)
                }
            }
            baselines[id] = snapshot
        }
    }

    /// Removes a stopped session from the panel; Claude keeps running. It comes
    /// back when the user sends it a prompt or starts it over.
    /// - Returns: `false` (and keeps it) while the session is mid-turn.
    @discardableResult
    func dismiss(_ id: String, now: Date = .now) -> Bool {
        guard let session = sessions[id], session.canDismiss else { return false }
        sessions[id] = nil
        dismissed[id] = now
        dismissedPIDs[id] = session.claudePID
        return true
    }

    private func forgetDismissal(of id: String) {
        dismissed[id] = nil
        dismissedPIDs[id] = nil
    }

    /// Hooks don't say what a shell command deleted, so look: note which of
    /// the files an `rm` names exist before it runs, and which are gone after.
    private func removedPaths(by message: BridgeRequest) -> [String] {
        let payload = message.payload
        guard payload["tool_name"]?.stringValue == "Bash",
              let id = payload["tool_use_id"]?.stringValue else { return [] }
        switch message.event {
        case .preToolUse:
            let command = payload["tool_input"]?["command"]?.stringValue ?? ""
            let cwd = payload["cwd"]?.stringValue ?? ""
            let existing = RemovalCommand.paths(in: command, cwd: cwd).filter(fileExists)
            guard !existing.isEmpty else { return [] }
            // A failed command never reports back; don't let those pile up.
            if pendingRemovals.count >= 64 { pendingRemovals.removeAll() }
            pendingRemovals[id] = existing
            return []
        case .postToolUse:
            return (pendingRemovals.removeValue(forKey: id) ?? []).filter { !fileExists($0) }
        default:
            return []
        }
    }

    /// Drops sessions whose Claude process is gone, and ones that went stale
    /// with no process to ask. A session whose process is still running stays
    /// however long it sits idle: it's open in a terminal, not over.
    func prune(now: Date = .now) {
        for id in dismissed.filter({ !isCurrent(pid: dismissedPIDs[$0.key] ?? 0, lastHeard: $0.value, now: now) }).keys {
            forgetDismissal(of: id)
        }
        sessions = sessions.filter { _, session in
            isCurrent(pid: session.claudePID, lastHeard: session.updatedAt, now: now)
        }
        Task { await endInterruptedTurns(now: now) }
    }

    /// Whether a session last heard from at `lastHeard` is still around.
    private func isCurrent(pid: Int32, lastHeard: Date, now: Date) -> Bool {
        switch ProcessInspector.liveness(of: pid, runningSince: lastHeard) {
        case .running: return true
        case .gone: return false
        case .unknown: return now.timeIntervalSince(lastHeard) < Self.staleAfter
        }
    }

    /// Seeds sample sessions for previews and snapshots.
    func load(_ samples: [SessionActivity]) {
        sessions = Dictionary(uniqueKeysWithValues: samples.map { ($0.id, $0) })
    }
}
