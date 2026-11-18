import Foundation

/// Identifies the Claude session a prompt is for.
struct PromptTarget: Equatable, Sendable {
    let sessionID: String
    let claudePID: Int32
    let projectName: String

    /// Sample sessions from the menu's Preview buttons and README screenshots.
    var isPreview: Bool { sessionID.hasPrefix("demo") }
}

/// Finds each session's terminal (cached per Claude process) and types
/// prompts into it.
@MainActor
final class PromptDispatcher {
    private var hosts: [Int32: TerminalHost] = [:]

    /// The terminal hosting a Claude process. Cheap after the first lookup.
    func host(for claudePID: Int32) -> TerminalHost {
        if let cached = hosts[claudePID] { return cached }
        let host = TerminalHostDetector.detect(claudePID: claudePID)
        hosts[claudePID] = host
        return host
    }

    /// Presses Return in the session's terminal, for a prompt that was typed but not submitted.
    func pressReturn(into target: PromptTarget) async throws(PromptDeliveryError) {
        guard ProcessInspector.isAlive(target.claudePID) else { throw .sessionEnded }
        guard ProcessInspector.receivesTyping(target.claudePID) else { throw .notInForeground }
        try await TerminalTyper.pressReturn(into: host(for: target.claudePID))
    }

    /// Validates, then types the prompt (and any image paths) and presses Return.
    /// - Returns: the terminal it was typed into.
    func type(_ text: String, images: [URL] = [], into target: PromptTarget) async throws(PromptDeliveryError) -> TerminalHost {
        let payload = try PromptPayload(text, images: images)
        guard ProcessInspector.isAlive(target.claudePID) else {
            hosts[target.claudePID] = nil
            throw .sessionEnded
        }
        // Suspended with Ctrl+Z, the terminal is the shell's: it would run the prompt as a command.
        guard ProcessInspector.receivesTyping(target.claudePID) else { throw .notInForeground }
        let host = host(for: target.claudePID)
        do {
            try await TerminalTyper.type(payload, into: host)
        } catch {
            Log.app.error("Prompt delivery to \(host.displayName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        Log.app.info("Typed a prompt into \(host.displayName, privacy: .public)")
        return host
    }
}
