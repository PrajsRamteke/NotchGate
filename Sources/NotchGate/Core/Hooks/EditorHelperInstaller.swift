import Foundation
import Observation

/// Installs the NotchGate Bridge extension into VS Code-family editors so the
/// notch can type prompts into their integrated terminals.
@MainActor
@Observable
final class EditorHelperInstaller {
    struct Editor: Identifiable, Equatable {
        let name: String
        let cli: String
        let extensionsDirectory: URL
        var id: String { name }
    }

    static let extensionID = "notchgate.notchgate-bridge"
    /// The helper this build ships: `version` in EditorExtension/package.json (a test keeps them in step).
    static let bundledVersion = "1.0.2"

    private(set) var editors: [Editor] = []
    private(set) var installed: Set<String> = []
    private(set) var isInstalling = false
    private(set) var lastError: String?

    /// Editor windows currently running the extension.
    var connectedWindows: Int { EditorBridgeTyper.connectedSockets.count }

    init() { refresh() }

    func refresh() {
        editors = Self.discoverEditors()
        installed = Set(editors.filter(Self.isInstalled).map(\.name))
    }

    /// Updates the extension where an older one is installed, so its fixes arrive
    /// with the app. Never installs where the user hasn't opted in (or has removed it).
    func upgradeIfNeeded() async {
        refresh()
        let outdated = editors.filter { Self.needsUpgrade(extensionFolders: Self.extensionFolders(in: $0)) }
        // Dev builds ship no package; nothing to hand over.
        guard !outdated.isEmpty, Self.bundledVSIX != nil else { return }
        Log.hooks.info("Upgrading the editor helper to \(Self.bundledVersion, privacy: .public)")
        _ = await install(into: outdated)
    }

    /// Installs (or updates) the extension in every editor found.
    @discardableResult
    func install() async -> [String: Bool] {
        refresh()
        return await install(into: editors)
    }

    private func install(into editors: [Editor]) async -> [String: Bool] {
        guard let vsix = Self.bundledVSIX else {
            lastError = "The editor helper package is missing from this build."
            return [:]
        }
        isInstalling = true
        lastError = nil
        defer { isInstalling = false; refresh() }

        var results: [String: Bool] = [:]
        for editor in editors {
            do {
                let output = try await CommandRunner.run(
                    editor.cli, ["--install-extension", vsix.path, "--force"], timeout: 120
                )
                results[editor.name] = output.succeeded
                if !output.succeeded { lastError = "\(editor.name): \(output.stderr.trimmed(or: "install failed"))" }
            } catch {
                results[editor.name] = false
                lastError = "\(editor.name): \(error.localizedDescription)"
            }
        }
        return results
    }

    // MARK: Discovery

    private static let knownEditors: [(name: String, app: String, cli: String, extensions: String)] = [
        ("Cursor", "Cursor.app", "cursor", ".cursor/extensions"),
        ("VS Code", "Visual Studio Code.app", "code", ".vscode/extensions"),
        ("VS Code Insiders", "Visual Studio Code - Insiders.app", "code-insiders", ".vscode-insiders/extensions"),
        ("Windsurf", "Windsurf.app", "windsurf", ".windsurf/extensions"),
        ("VSCodium", "VSCodium.app", "codium", ".vscode-oss/extensions"),
    ]

    private static func discoverEditors() -> [Editor] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        return knownEditors.compactMap { known in
            let cli = roots
                .map { $0.appendingPathComponent(known.app).appendingPathComponent("Contents/Resources/app/bin/\(known.cli)").path }
                .first { FileManager.default.isExecutableFile(atPath: $0) }
            return cli.map { Editor(name: known.name, cli: $0, extensionsDirectory: home.appendingPathComponent(known.extensions)) }
        }
    }

    private static func isInstalled(_ editor: Editor) -> Bool {
        !extensionFolders(in: editor).isEmpty
    }

    /// The helper's folders (`notchgate.notchgate-bridge-1.0.1`) in an editor's extensions
    /// directory, without those the editor has marked as uninstalled but not yet deleted.
    static func extensionFolders(in editor: Editor) -> [String] {
        let directory = editor.extensionsDirectory
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let obsolete = (try? Data(contentsOf: directory.appendingPathComponent(".obsolete")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        return entries.filter { $0.hasPrefix(extensionID + "-") && obsolete[$0] as? Bool != true }
    }

    /// True when the helper is installed and every copy is older than `version`.
    static func needsUpgrade(extensionFolders: [String], to version: String = bundledVersion) -> Bool {
        let installed = extensionFolders
            .filter { $0.hasPrefix(extensionID + "-") }
            .map { String($0.dropFirst(extensionID.count + 1).prefix { $0.isNumber || $0 == "." }) }
        return !installed.isEmpty && installed.allSatisfy { $0.compare(version, options: .numeric) == .orderedAscending }
    }

    /// Shipped in `NotchGate.app/Contents/Resources`, or next to a dev build.
    private static var bundledVSIX: URL? {
        let candidates = [
            Bundle.main.url(forResource: "notchgate-bridge", withExtension: "vsix"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("notchgate-bridge.vsix"),
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
