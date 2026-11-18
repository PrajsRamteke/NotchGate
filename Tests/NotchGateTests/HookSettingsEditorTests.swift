import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@Suite("HookSettingsEditor")
struct HookSettingsEditorTests {
    private let editor = HookSettingsEditor(hookPath: "/Users/me/.notchgate/bin/notchgate-hook")

    private var existing: JSONValue {
        .object([
            "model": .string("opus"),
            "hooks": .object([
                "Stop": .array([.object(["hooks": .array([.object([
                    "type": .string("command"), "command": .string("python3 other.py"),
                ])])])]),
            ]),
        ])
    }

    @Test func installAddsEveryEventAndKeepsOtherSettings() {
        let installed = editor.installing(into: existing)
        #expect(editor.isInstalled(in: installed))
        #expect(installed["model"] == .string("opus"))
        // The user's own Stop hook survives alongside our two (sync + background).
        #expect(installed["hooks"]?["Stop"]?.arrayValue?.count == 3)
        #expect(installed["hooks"]?["PreToolUse"]?.arrayValue?.first?["matcher"] == .string("*"))
    }

    @Test func registersABackgroundStopHookForTheComposer() throws {
        let stopHooks = try #require(editor.installing(into: existing)["hooks"]?["Stop"]?.arrayValue)
            .flatMap { $0["hooks"]?.arrayValue ?? [] }
        let rewake = try #require(stopHooks.first { $0["asyncRewake"] == .bool(true) })
        #expect(rewake["command"]?.stringValue?.hasSuffix("--rewake") == true)
        #expect(stopHooks.count == 3) // the user's own + our sync + our background
    }

    @Test func installIsIdempotent() {
        let once = editor.installing(into: existing)
        let twice = editor.installing(into: once)
        #expect(once == twice)
        #expect(editor.isCurrent(in: once))
    }

    @Test func detectsOutdatedInstallsForUpgrade() {
        let legacy = existing.setting("hooks", to: .object([
            "PreToolUse": .array([.object([
                "matcher": .string("AskUserQuestion|ExitPlanMode"),
                "hooks": .array([.object(["type": .string("command"), "command": .string("\"/x/notchgate-hook\"")])]),
            ])]),
        ]))
        #expect(editor.hasAnyHook(in: legacy))
        #expect(!editor.isCurrent(in: legacy))
        #expect(!editor.hasAnyHook(in: existing))
    }

    @Test func uninstallRestoresOriginalHooks() {
        let roundTrip = editor.uninstalling(from: editor.installing(into: existing))
        #expect(roundTrip == existing)
        #expect(!editor.isInstalled(in: roundTrip))
    }

    @Test func reportsOnlyForeignPermissionHooks() {
        let foreign = existing.setting("hooks", to: .object([
            "PermissionRequest": .array([.object(["hooks": .array([.object([
                "type": .string("command"), "command": .string("python3 island.py"),
            ])])])]),
        ]))
        #expect(editor.conflictingCommands(in: editor.installing(into: foreign)) == ["python3 island.py"])
        #expect(editor.conflictingCommands(in: editor.installing(into: existing)).isEmpty)
    }

    @Test func installIntoEmptySettings() {
        let installed = editor.installing(into: .object([:]))
        #expect(editor.isInstalled(in: installed))
        #expect(installed["hooks"]?.objectValue?.count == Set(HookSettingsEditor.registrations.map(\.event)).count)
    }
}

@Suite("Claude settings file")
struct ClaudeSettingsFileTests {
    /// A settings file in a folder of its own, deleted when the test's scope ends.
    private final class Folder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("settings-tests-\(UUID().uuidString)")
        var file: ClaudeSettingsFile { ClaudeSettingsFile(url: url.appendingPathComponent("settings.json")) }

        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

        deinit { try? FileManager.default.removeItem(at: url) }

        var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }

        func add(_ name: String, _ text: String = "{}") throws {
            try text.write(to: url.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    private let opus: JSONValue = .object(["model": .string("opus"), "env": .object(["A": .string("1")])])
    private let sonnet: JSONValue = .object(["model": .string("sonnet")])

    @Test func writesAndBacksUpWhatWasThere() throws {
        let folder = try Folder()
        try folder.file.write(opus)
        #expect(folder.names == ["settings.json"]) // nothing to back up the first time
        let before = try Data(contentsOf: folder.file.url)

        try folder.file.write(sonnet)
        #expect(try folder.file.read() == sonnet)
        let backups = folder.file.backups()
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: try #require(backups.first)) == before)
    }

    @Test func writingTheSameSettingsLeavesTheFileAndMakesNoBackup() throws {
        let folder = try Folder()
        try folder.file.write(opus)
        try folder.file.write(opus)
        #expect(folder.names == ["settings.json"])

        // Laid out the way Claude Code writes it: other bytes, same settings.
        let handWritten = #"{ "model": "opus",\#n    "env": {"A": "1"} }"#
        try folder.add("settings.json", handWritten)
        try folder.file.write(opus)
        #expect(try String(contentsOf: folder.file.url, encoding: .utf8) == handWritten)
        #expect(folder.names == ["settings.json"])
    }

    @Test func keepsOnlyTheNewestBackups() throws {
        let folder = try Folder()
        try folder.file.write(opus)
        for stamp in 1...8 { try folder.add("settings.json.notchgate-\(1_700_000_000 + stamp).bak") }
        // None of these is one of its backups.
        let others = [
            "settings.json.pre-notchgate-1700000000.bak", "settings.json.notchgate-.bak", "settings.json.notchgate-12a.bak",
            "settings.json.notchgate-1700000001.bak.old", "settings.json.notchgate-1700000001", "settings.local.json.notchgate-5.bak",
            "other.json.notchgate-1700000001.bak", "notchgate-1700000001.bak", "settings.json.bak",
        ]
        for name in others { try folder.add(name) }

        // Nothing changes, nothing is written, so nothing is tidied.
        try folder.file.write(opus)
        #expect(folder.file.backups().count == 8)

        try folder.file.write(sonnet)
        let kept = folder.file.backups().map(\.lastPathComponent)
        #expect(kept.count == ClaudeSettingsFile.backupsKept)
        // The one this write made, then the four newest of the old ones.
        #expect(Array(kept.dropFirst()) == (5...8).reversed().map { "settings.json.notchgate-\(1_700_000_000 + $0).bak" })
        #expect(try folder.file.read() == sonnet)
        for name in others { #expect(folder.names.contains(name), "\(name)") }
        #expect(folder.names.count == 1 + ClaudeSettingsFile.backupsKept + others.count)
    }
}
