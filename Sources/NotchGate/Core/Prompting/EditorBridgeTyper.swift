import Foundation
import NotchGateKit

/// Types into a VS Code-family integrated terminal (Cursor, VS Code, Windsurf,
/// VSCodium) through the NotchGate Bridge extension.
///
/// Every editor window running the extension listens on its own socket in
/// `editors/`. We ask each in turn; the window owning a terminal whose shell
/// is an ancestor of the Claude process types the text and answers `ok`.
enum EditorBridgeTyper {
    static var directory: URL { BridgeLocation.supportDirectory.appendingPathComponent("editors", isDirectory: true) }

    struct Request: Encodable {
        let type: String
        let pids: [Int32]
        var text: String = ""
        var submit = true
        var submitDelayMs = 150
    }

    struct Response: Decodable {
        let ok: Bool
        let error: String?
        let message: String?
    }

    /// Editor windows with the extension active right now.
    static var connectedSockets: [URL] { liveSockets(in: directory) }

    /// The `<extension-host-pid>.sock` files whose process is still running. A killed
    /// extension host leaves its socket behind; that is not a connected window.
    static func liveSockets(in directory: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { file in
            guard file.pathExtension == "sock", let pid = pid_t(file.deletingPathExtension().lastPathComponent), pid > 0 else { return false }
            // EPERM: running, just not ours to signal.
            return kill(pid, 0) == 0 || errno == EPERM
        }
    }

    static func type(_ payload: PromptPayload, editor: String, processIDs: [Int32]) async throws(PromptDeliveryError) {
        let request = Request(type: "send", pids: processIDs, text: payload.typedText,
                              submitDelayMs: payload.submitDelayMilliseconds)
        try await deliver(request, editor: editor)
    }

    /// Presses Return alone. An empty `send` does that (older helpers refuse it as a bad request).
    static func pressReturn(editor: String, processIDs: [Int32]) async throws(PromptDeliveryError) {
        try await deliver(Request(type: "send", pids: processIDs), editor: editor)
    }

    static func deliver(_ request: Request, editor: String, in directory: URL = directory, replyTimeout: Int = 3) async throws(PromptDeliveryError) {
        let sockets = liveSockets(in: directory)
        guard !sockets.isEmpty else { throw .editorHelperMissing(editor) }

        var reachedAnyWindow = false
        for socket in sockets {
            switch await exchange(request, with: socket, replyTimeout: replyTimeout) {
            case .reply(let response) where response.ok:
                return
            case .reply(let response):
                reachedAnyWindow = true
                if response.error != "no-terminal" {
                    throw .commandFailed(response.message ?? response.error ?? "\(editor) refused the text")
                }
            case .unreachable:
                try? FileManager.default.removeItem(at: socket) // Stale: that window is gone.
            case .noReply:
                break // A busy window is still there; its socket stays for the next prompt.
            }
        }
        throw reachedAnyWindow ? .targetNotFound("terminal in \(editor)") : .editorHelperMissing(editor)
    }

    /// Whether some editor window can see a terminal for these processes (no typing).
    static func canReach(processIDs: [Int32]) async -> Bool {
        for socket in connectedSockets {
            if case .reply(let response) = await exchange(Request(type: "find", pids: processIDs), with: socket), response.ok { return true }
        }
        return false
    }

    private enum Exchange {
        case reply(Response)
        /// Nothing listens on the socket any more.
        case unreachable
        /// Connected, but no answer in time (the extension host is busy).
        case noReply
    }

    /// One request/response over a window's socket.
    private static func exchange(_ request: Request, with socket: URL, replyTimeout: Int = 3) async -> Exchange {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let connection = try? UnixSocket.connect(to: socket) else {
                    return continuation.resume(returning: .unreachable)
                }
                defer { connection.close() }
                connection.setReceiveTimeout(seconds: replyTimeout)
                guard (try? connection.sendFrame(request)) != nil,
                      let response = try? connection.receiveFrame(Response.self) else {
                    return continuation.resume(returning: .noReply)
                }
                continuation.resume(returning: .reply(response))
            }
        }
    }
}
