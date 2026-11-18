import Foundation
import Testing
@testable import NotchGate

@Suite("Updates")
struct UpdateTests {
    @Test func parsesCompareResponseNewestFirst() {
        let json: [String: Any] = [
            "status": "ahead", "ahead_by": 2,
            "commits": [
                ["sha": "1111111aaaa", "commit": ["message": "Older change\n\nDetails"]],
                ["sha": "2222222bbbb", "commit": ["message": "Newest change"]],
            ],
        ]
        let info = UpdateSource.info(fromCompare: json, installedSHA: "0000000")
        #expect(info.aheadBy == 2)
        #expect(info.latestSHA == "2222222bbbb")
        #expect(info.commits.map(\.title) == ["Newest change", "Older change"])
        #expect(info.commits.first?.shortSHA == "2222222")
    }

    @Test func upToDateWhenNothingIsAhead() {
        let info = UpdateSource.info(fromCompare: ["status": "identical", "ahead_by": 0, "commits": []], installedSHA: "abc")
        #expect(info.aheadBy == 0)
        #expect(info.latestSHA == "abc")
    }

    @Test @MainActor func relaunchOnTheSameCommitReportsTheUpdateDidNotApply() throws {
        let defaults = try #require(UserDefaults(suiteName: "updates-\(UUID())"))
        let settings = AppSettings(defaults: defaults)
        settings.checkForUpdates = false
        defaults.set("1111111aaaa", forKey: UpdateChecker.updateStartedFromKey)

        let checker = UpdateChecker(settings: settings, bundle: try appBundle(commit: "1111111aaaa"), defaults: defaults)
        checker.start()
        guard case .failed(let message) = checker.state else {
            Issue.record("expected a failure, got \(checker.state)")
            return
        }
        #expect(message.contains("1111111"))
        #expect(defaults.string(forKey: UpdateChecker.updateStartedFromKey) == nil)
    }

    @Test @MainActor func relaunchOnANewCommitIsQuiet() throws {
        let defaults = try #require(UserDefaults(suiteName: "updates-\(UUID())"))
        let settings = AppSettings(defaults: defaults)
        settings.checkForUpdates = false
        defaults.set("1111111aaaa", forKey: UpdateChecker.updateStartedFromKey)

        let checker = UpdateChecker(settings: settings, bundle: try appBundle(commit: "2222222bbbb"), defaults: defaults)
        checker.start()
        #expect(checker.state == .idle)
        #expect(defaults.string(forKey: UpdateChecker.updateStartedFromKey) == nil)
    }

    /// `NotchGate --setup`, run by the installer before the app relaunches, builds the
    /// checker too. It must not use up the marker the real launch is about to read.
    @Test @MainActor func aHeadlessRunLeavesTheUpdateMarkerForTheApp() throws {
        let defaults = try #require(UserDefaults(suiteName: "updates-\(UUID())"))
        defaults.set("1111111aaaa", forKey: UpdateChecker.updateStartedFromKey)

        let headless = UpdateChecker(settings: AppSettings(defaults: defaults), bundle: try appBundle(commit: "1111111aaaa"), defaults: defaults)
        #expect(headless.state == .idle)
        #expect(defaults.string(forKey: UpdateChecker.updateStartedFromKey) == "1111111aaaa")
    }

    @Test func anInAppUpdateSkipsFirstInstallSetupAndInstallerOverrides() {
        let environment = Updater.installerEnvironment(inherited: [
            "HOME": "/Users/me", "PATH": "/custom/bin",
            "NOTCHGATE_RELEASE_URL": "https://example.com/fork", "NOTCHGATE_UPDATE": "0",
        ])
        #expect(environment["NOTCHGATE_UPDATE"] == "1")
        #expect(environment["NOTCHGATE_RELEASE_URL"] == nil)
        #expect(environment["HOME"] == "/Users/me")
        #expect(environment["PATH"]?.hasPrefix("/opt/homebrew/bin:") == true)
    }

    /// A throwaway `NotchGate.app` whose Info.plist records `commit`, like `Scripts/bundle.sh` writes.
    private func appBundle(commit: String) throws -> Bundle {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())/NotchGate.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "test.notchgate.\(UUID())", "NotchGateCommit": commit]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        return try #require(Bundle(url: app))
    }

    @Test @MainActor func devBuildsDontCheckForUpdates() {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "updates-\(UUID())") ?? .standard)
        let checker = UpdateChecker(settings: settings, bundle: .main) // swift test runs outside an .app
        #expect(checker.state == .unsupported)
        #expect(checker.installedCommit == nil)
    }

    @Test @MainActor func devBuildsDontCheckWhenTheMenuOpens() {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "updates-\(UUID())") ?? .standard)
        let checker = UpdateChecker(settings: settings, bundle: .main)
        checker.checkOnMenuOpen()
        #expect(checker.state == .unsupported)
    }

    @Test func openingTheMenuRechecksAtMostEveryTwoMinutes() {
        let now = Date()
        #expect(UpdateChecker.isDueOnMenuOpen(lastCheckedAt: nil, now: now))
        #expect(!UpdateChecker.isDueOnMenuOpen(lastCheckedAt: now.addingTimeInterval(-60), now: now))
        #expect(!UpdateChecker.isDueOnMenuOpen(lastCheckedAt: now.addingTimeInterval(-110), now: now))
        #expect(UpdateChecker.isDueOnMenuOpen(lastCheckedAt: now.addingTimeInterval(-2 * 60), now: now))
    }
}
