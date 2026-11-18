import Foundation
import NotchGateKit

/// Asks Claude Code for the plan limits directly, with the `get_usage`
/// request of its stream-json control protocol. Unlike the status line, the
/// answer has the per-model weekly limits, and it doesn't wait for a session
/// to reply.
///
/// No prompt is sent and no tokens are used, but every run starts `claude`
/// and calls Anthropic's usage endpoint, so `UsageMonitor` decides how often.
struct UsageProbe: Sendable {
    /// Runs the request and returns what Claude Code printed, or `nil` when it
    /// couldn't be run. Tests pass their own.
    let output: @Sendable () async -> String?

    /// The limits as of `now`; `nil` when Claude Code couldn't be asked or has none to give.
    func snapshot(now: Date) async -> UsageSnapshot? {
        guard let output = await output() else { return nil }
        return UsageSnapshot(usageResponse: output, now: now)
    }
}

// MARK: - Running Claude Code

extension UsageProbe {
    static let request = #"{"type":"control_request","request_id":"notchgate-usage","request":{"subtype":"get_usage","skip_behaviors":true}}"#

    static let arguments = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--no-session-persistence", "--strict-mcp-config", "--disable-slash-commands",
        // Or the probe runs the user's SessionStart hooks, NotchGate's among
        // them, and a session nobody started shows in the notch. Not `--bare`:
        // that skips the keychain, and with it the plan.
        "--settings", #"{"disableAllHooks":true}"#,
    ]

    /// It answers in a second or two; this is for a `claude` that hangs.
    static let timeout: TimeInterval = 20

    /// Starts `claude`, hands it the request and closes its input, which is its cue to exit.
    static let live = UsageProbe {
        guard let claude = locateClaude() else {
            Log.app.info("Usage probe skipped: claude not found")
            return nil
        }
        do {
            // Through `sh` only to start in a folder with no project settings to load.
            let output = try await CommandRunner.run(
                "/bin/sh",
                ["-c", #"cd "$1" && shift && exec "$@""#, "sh", FileManager.default.temporaryDirectory.path, claude] + arguments,
                stdin: request + "\n",
                environment: ["PATH": searchPath(for: claude)],
                timeout: timeout
            )
            guard output.succeeded else {
                Log.app.error("Usage probe failed (\(output.status)): \(output.stderr.prefix(200), privacy: .public)")
                return nil
            }
            return output.stdout
        } catch {
            Log.app.error("Usage probe failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// GUI apps don't inherit the shell's PATH, so look where Claude Code installs itself.
    static func locateClaude(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        let installs = [".local/bin", ".claude/local"].map { home.appendingPathComponent($0).path }
        let inherited = ProcessInfo.processInfo.environment["PATH"].map { [$0] } ?? []
        return CommandRunner.locate("claude", searchPath: (installs + inherited).joined(separator: ":"))
    }

    /// An npm-installed `claude` is a node script: its own folder (where nvm
    /// puts node too) and Homebrew's have to be on the child's PATH.
    static func searchPath(for claude: String, inherited: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
        var directories = [URL(fileURLWithPath: claude).deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin"]
        directories += (inherited ?? "").split(separator: ":").map(String.init)
        directories += ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return directories.filter { seen.insert($0).inserted }.joined(separator: ":")
    }
}

// MARK: - Reading the answer

extension UsageSnapshot {
    /// Reads the answer to `get_usage` out of Claude Code's stream-json output,
    /// one JSON object a line; the other lines are system events.
    ///
    /// - Returns: `nil` when no line is a successful answer, or the answer has
    ///   no `rate_limits` (API-key, Bedrock and Vertex users).
    init?(usageResponse output: String, now: Date) {
        let decoder = JSONDecoder()
        let limits = output.split(whereSeparator: \.isNewline).lazy
            .compactMap { try? decoder.decode(JSONValue.self, from: Data($0.utf8)) }
            .filter { $0["type"]?.stringValue == "control_response" && $0["response"]?["subtype"]?.stringValue == "success" }
            .compactMap { $0["response"]?["response"]?["rate_limits"] }
            .first { $0.objectValue != nil }
        guard let limits else { return nil }
        self.init(
            fiveHour: Self.probedWindow(limits["five_hour"]),
            sevenDay: Self.probedWindow(limits["seven_day"]),
            models: (limits["model_scoped"]?.arrayValue ?? []).compactMap(Self.probedModel),
            updatedAt: now
        )
    }

    /// A window with no usage yet has a `null` reset time, and reads as fresh like a missing one.
    private static func probedWindow(_ value: JSONValue?) -> Window? {
        guard let used = value?["utilization"]?.doubleValue,
              let resets = value?["resets_at"]?.stringValue.flatMap(resetDate) else { return nil }
        return Window(usedPercentage: min(max(used, 0), 100), resetsAt: resets)
    }

    private static func probedModel(_ value: JSONValue) -> ModelWindow? {
        guard let name = value["display_name"]?.stringValue, !name.isEmpty,
              let used = value["utilization"]?.doubleValue else { return nil }
        return ModelWindow(
            name: name,
            usedPercentage: min(max(used, 0), 100),
            resetsAt: value["resets_at"]?.stringValue.flatMap(resetDate)
        )
    }

    /// Parses `2026-11-20T05:00:00.145190+00:00`. The server writes
    /// microseconds, which Foundation's parsers disagree about, so the
    /// fraction is dropped first; nobody needs a reset time to the millisecond.
    static func resetDate(_ text: String) -> Date? {
        ISO8601DateFormatter().date(from: text.replacing(#/\.\d+/#, with: ""))
    }
}
