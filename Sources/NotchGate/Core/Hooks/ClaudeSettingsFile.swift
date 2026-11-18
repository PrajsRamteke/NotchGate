import Foundation
import NotchGateKit

/// Reads and writes Claude Code's `~/.claude/settings.json`. Every write that
/// changes it is preceded by a timestamped backup next to it; the newest few
/// backups are kept.
struct ClaudeSettingsFile {
    var url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/settings.json")

    /// Backups left next to the settings file; older ones are deleted.
    static let backupsKept = 5

    private var fileManager: FileManager { .default }

    func read() throws -> JSONValue {
        guard fileManager.fileExists(atPath: url.path) else { return .object([:]) }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { return .object([:]) }
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    func write(_ settings: JSONValue) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings)

        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: url.path) {
            // Nothing would change (a reinstall after an update, say): no write,
            // so no backup either. Claude Code lays the file out its own way,
            // so the same settings count, not only the same bytes.
            if let current = try? Data(contentsOf: url),
               current == data || (try? JSONDecoder().decode(JSONValue.self, from: current)) == settings { return }
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = url.appendingPathExtension("notchgate-\(stamp).bak")
            // Two writes in the same second (hooks, then the status line) share one backup.
            if !fileManager.fileExists(atPath: backup.path) {
                try fileManager.copyItem(at: url, to: backup)
            }
        }
        try data.write(to: url, options: .atomic)
        removeOldBackups()
    }

    /// This file's backups (`<name>.notchgate-<digits>.bak`, nothing else), newest first.
    ///
    /// The copy from before NotchGate was first set up
    /// (`<name>.pre-notchgate-….bak`) is not one of these, and is never deleted.
    func backups() -> [URL] {
        let prefix = url.lastPathComponent + ".notchgate-"
        let suffix = ".bak"
        let names = (try? fileManager.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return names
            .compactMap { name -> (name: String, stamp: UInt64)? in
                guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
                let digits = name.dropFirst(prefix.count).dropLast(suffix.count)
                guard digits.allSatisfy({ $0.isASCII && $0.isNumber }), let stamp = UInt64(digits) else { return nil }
                return (name, stamp)
            }
            .sorted { $0.stamp > $1.stamp }
            .map { url.deletingLastPathComponent().appendingPathComponent($0.name) }
    }

    /// Keeps the newest `backupsKept` backups. Failing to delete one is no
    /// reason to fail the write that just succeeded.
    private func removeOldBackups() {
        for backup in backups().dropFirst(Self.backupsKept) {
            try? fileManager.removeItem(at: backup)
        }
    }
}

/// The `notchgate-hook` binary Claude Code runs, copied to a stable path so
/// settings keep working when the app moves or updates.
struct HookBinary {
    var installedURL: URL = BridgeLocation.installedHookURL

    private var fileManager: FileManager { .default }

    /// The hook ships next to the app executable (both in `swift build`
    /// output and in `NotchGate.app/Contents/MacOS`).
    static var bundledURL: URL? {
        Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("notchgate-hook")
    }

    var isPresent: Bool { fileManager.isExecutableFile(atPath: installedURL.path) }

    /// True when the installed copy matches the one shipped with this app.
    var isCurrent: Bool {
        guard let source = Self.bundledURL, fileManager.fileExists(atPath: source.path) else { return true }
        return fileManager.contentsEqual(atPath: source.path, andPath: installedURL.path)
    }

    func install() throws {
        guard let source = Self.bundledURL, fileManager.fileExists(atPath: source.path) else {
            throw InstallError.hookBinaryMissing
        }
        try fileManager.createDirectory(at: installedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: installedURL.path) {
            try fileManager.removeItem(at: installedURL)
        }
        try fileManager.copyItem(at: source, to: installedURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installedURL.path)
    }

    func installIfNeeded() throws {
        if !isPresent || !isCurrent { try install() }
    }

    enum InstallError: LocalizedError {
        case hookBinaryMissing

        var errorDescription: String? {
            "The notchgate-hook binary was not found next to the app."
        }
    }
}
