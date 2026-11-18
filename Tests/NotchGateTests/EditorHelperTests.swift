import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@Suite("Editor helper")
@MainActor
struct EditorHelperTests {
    /// Unix socket paths are capped at 104 bytes; keep the folder short.
    private func editorsDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: "/tmp/ng-ed-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func throwingDelivery(in directory: URL) async -> PromptDeliveryError? {
        do {
            try await EditorBridgeTyper.deliver(.init(type: "send", pids: [1]), editor: "Cursor", in: directory, replyTimeout: 1)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Connected windows

    @Test func onlySocketsOfRunningWindowsCountAsConnected() throws {
        let directory = try editorsDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // macOS process IDs stop below 100000, so the second one can't be running.
        for name in ["\(getpid()).sock", "99999999.sock", "leftover.sock", "\(getpid()).txt"] {
            FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: nil)
        }

        #expect(EditorBridgeTyper.liveSockets(in: directory).map(\.lastPathComponent) == ["\(getpid()).sock"])
    }

    @Test func aBusyWindowKeepsItsSocket() async throws {
        let directory = try editorsDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Listening but never answering, like an extension host that is busy.
        let socket = directory.appendingPathComponent("\(getpid()).sock")
        let listener = try UnixSocket.listen(at: socket)
        defer { listener.close() }

        #expect(await throwingDelivery(in: directory) != nil)
        #expect(FileManager.default.fileExists(atPath: socket.path))
    }

    @Test func aSocketNothingListensOnIsRemoved() async throws {
        let directory = try editorsDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("\(getpid()).sock")
        try UnixSocket.listen(at: socket).close()
        #expect(FileManager.default.fileExists(atPath: socket.path))

        #expect(await throwingDelivery(in: directory) != nil)
        #expect(!FileManager.default.fileExists(atPath: socket.path))
    }

    // MARK: Upgrading with the app

    private let folder = EditorHelperInstaller.extensionID

    @Test func anOlderHelperIsUpgraded() {
        #expect(EditorHelperInstaller.needsUpgrade(extensionFolders: ["\(folder)-1.0.1"], to: "1.0.2"))
        #expect(EditorHelperInstaller.needsUpgrade(extensionFolders: ["\(folder)-1.0.1-universal"], to: "1.0.2"))
        #expect(EditorHelperInstaller.needsUpgrade(extensionFolders: ["\(folder)-1.0.9"], to: "1.0.10"))
    }

    @Test func aCurrentOrMissingHelperIsLeftAlone() {
        #expect(!EditorHelperInstaller.needsUpgrade(extensionFolders: ["\(folder)-1.0.2"], to: "1.0.2"))
        #expect(!EditorHelperInstaller.needsUpgrade(extensionFolders: ["\(folder)-1.0.1", "\(folder)-1.0.2"], to: "1.0.2"))
        #expect(!EditorHelperInstaller.needsUpgrade(extensionFolders: ["\(folder)-1.1.0"], to: "1.0.2"))
        // Not installed (never, or removed by the user): an app update must not bring it back.
        #expect(!EditorHelperInstaller.needsUpgrade(extensionFolders: [], to: "1.0.2"))
        #expect(!EditorHelperInstaller.needsUpgrade(extensionFolders: ["eamodio.gitlens-17.11.1"], to: "1.0.2"))
    }

    @Test func aHelperTheEditorHasMarkedUninstalledIsNotInstalled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("extensions-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("\(folder)-1.0.1"), withIntermediateDirectories: true)
        let editor = EditorHelperInstaller.Editor(name: "Cursor", cli: "/usr/bin/true", extensionsDirectory: directory)
        #expect(EditorHelperInstaller.extensionFolders(in: editor) == ["\(folder)-1.0.1"])

        // Uninstalling in the editor lists the folder here and deletes it later.
        try Data(#"{"\#(folder)-1.0.1":true}"#.utf8).write(to: directory.appendingPathComponent(".obsolete"))
        #expect(EditorHelperInstaller.extensionFolders(in: editor).isEmpty)
    }

    /// The app only reinstalls the helper when its version is newer than the installed one,
    /// so a change to EditorExtension/ reaches users only with a version bump in both places.
    @Test func theBundledVersionMatchesTheExtensionManifest() throws {
        let manifest = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("EditorExtension/package.json")
        let package = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        #expect(package["version"] as? String == EditorHelperInstaller.bundledVersion)
    }
}
