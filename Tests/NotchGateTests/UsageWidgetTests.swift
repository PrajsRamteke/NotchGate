import Foundation
import NotchGateKit
import Testing
@testable import NotchGate

@Suite("Usage widget")
struct UsageWidgetTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func statusLine(_ limits: JSONValue?) -> JSONValue {
        var input: [String: JSONValue] = ["model": .object(["display_name": .string("Opus")])]
        if let limits { input["rate_limits"] = limits }
        return .object(input)
    }

    private func window(_ used: Double, resetsIn seconds: Double) -> JSONValue {
        .object([
            "used_percentage": .number(used),
            "resets_at": .number(now.timeIntervalSince1970 + seconds),
        ])
    }

    // MARK: Snapshot

    @Test func readsBothWindowsFromTheStatusLine() throws {
        let input = statusLine(.object([
            "five_hour": window(23.5, resetsIn: 3600),
            "seven_day": window(41.2, resetsIn: 86_400 * 3),
        ]))
        let snapshot = try #require(UsageSnapshot(statusLine: input, now: now))
        #expect(snapshot.fiveHour?.usedPercentage == 23.5)
        #expect(snapshot.fiveHour?.resetsAt == now.addingTimeInterval(3600))
        #expect(snapshot.sevenDay?.usedPercentage == 41.2)
        #expect(snapshot.updatedAt == now)
    }

    @Test func noRateLimitsMeansNoSnapshot() {
        // API-key users, or before the session's first reply: keep the last numbers.
        #expect(UsageSnapshot(statusLine: statusLine(nil), now: now) == nil)
    }

    @Test func aMissingWindowHasReset() throws {
        let input = statusLine(.object(["seven_day": window(10, resetsIn: 600)]))
        let snapshot = try #require(UsageSnapshot(statusLine: input, now: now))
        #expect(snapshot.fiveHour == nil)
        #expect(UsageGauge.fiveHour(snapshot, now: now).resetText == "Fresh window")
    }

    @Test func clampsOutOfRangePercentages() throws {
        let input = statusLine(.object(["five_hour": window(130, resetsIn: 60)]))
        #expect(try #require(UsageSnapshot(statusLine: input, now: now)).fiveHour?.usedPercentage == 100)
    }

    @Test func savesAndLoadsTheSnapshot() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let snapshot = UsageSnapshot(
            fiveHour: .init(usedPercentage: 12, resetsAt: now.addingTimeInterval(100)),
            sevenDay: nil,
            updatedAt: now
        )
        try snapshot.save(to: url)
        #expect(UsageSnapshot.load(from: url) == snapshot)
    }

    // MARK: Gauge

    @Test func gaugeShowsPercentLevelAndCountdown() {
        let gauge = UsageGauge(title: "5-hour limit", window: .init(usedPercentage: 76.4, resetsAt: now.addingTimeInterval(2 * 3600 + 14 * 60)), now: now)
        #expect(gauge.percent == 76)
        #expect(gauge.level == .high)
        #expect(gauge.resetText == "Resets in 2h 14m")
    }

    @Test func aWindowPastItsResetReadsAsFresh() {
        let gauge = UsageGauge(title: "Weekly limit", window: .init(usedPercentage: 95, resetsAt: now.addingTimeInterval(-1)), now: now)
        #expect(gauge.percent == 0)
        #expect(gauge.level == .normal)
        #expect(gauge.resetText == "Fresh window")
    }

    @Test func resetPhrases() {
        #expect(UsageGauge.resetPhrase(until: now.addingTimeInterval(20), now: now) == "Resets in 1m")
        #expect(UsageGauge.resetPhrase(until: now, now: now) == "Resets in under a minute")
        #expect(UsageGauge.resetPhrase(until: now.addingTimeInterval(42 * 60), now: now) == "Resets in 42m")
        #expect(UsageGauge.resetPhrase(until: now.addingTimeInterval(3 * 3600), now: now) == "Resets in 3h")
        #expect(UsageGauge.resetPhrase(until: now.addingTimeInterval(3 * 86_400), now: now).hasPrefix("Resets "))
        #expect(UsageGauge.updatedPhrase(now.addingTimeInterval(-30), now: now) == "Updated just now")
        #expect(UsageGauge.updatedPhrase(now.addingTimeInterval(-4 * 60), now: now) == "Updated 4m ago")
        #expect(UsageGauge.updatedPhrase(now.addingTimeInterval(-2 * 3600), now: now) == "Updated 2h ago")
    }

    // MARK: Probe

    /// Claude Code's answer to `get_usage`, among the other lines it prints.
    private func probeOutput(rateLimits: String) -> String {
        """
        {"type":"system","subtype":"init","session_id":"0b6d","tools":[]}
        not json at all
        {"type":"control_response","response":{"subtype":"success","request_id":"notchgate-usage","response":{"subscription_type":"team","rate_limits_available":true,"rate_limits":\(rateLimits)}}}

        """
    }

    /// The limits as this machine returned them, with their `null` keys.
    private let liveLimits = """
        {"five_hour":{"utilization":6,"resets_at":"2026-11-18T20:40:00.144970+00:00"},\
        "seven_day":{"utilization":22,"resets_at":"2026-11-20T05:00:00.144993+00:00"},\
        "seven_day_opus":null,"seven_day_sonnet":null,"extra_usage":null,\
        "model_scoped":[{"display_name":"Fable","utilization":13,"resets_at":"2026-11-20T05:00:00.145190+00:00"}]}
        """

    /// 2026-11-18 11:06:40 UTC, before every reset in `liveLimits`.
    private let probedAt = Date(timeIntervalSince1970: 1_795_000_000)
    private let weekReset = Date(timeIntervalSince1970: 1_795_150_800)

    @Test func readsMicrosecondResetTimesWithAnOffset() {
        #expect(UsageSnapshot.resetDate("2026-11-20T05:00:00.145190+00:00") == weekReset)
        #expect(UsageSnapshot.resetDate("2026-11-20T10:30:00.145190+05:30") == weekReset)
        #expect(UsageSnapshot.resetDate("2026-11-20T05:00:00+00:00") == weekReset)
        #expect(UsageSnapshot.resetDate("2026-11-20T05:00:00Z") == weekReset)
        #expect(UsageSnapshot.resetDate("soon") == nil)
    }

    @Test func readsThePlanAndModelLimitsFromTheProbe() throws {
        let snapshot = try #require(UsageSnapshot(usageResponse: probeOutput(rateLimits: liveLimits), now: probedAt))
        #expect(snapshot.fiveHour == .init(usedPercentage: 6, resetsAt: weekReset.addingTimeInterval(-116_400)))
        #expect(snapshot.sevenDay == .init(usedPercentage: 22, resetsAt: weekReset))
        #expect(snapshot.models == [.init(name: "Fable", usedPercentage: 13, resetsAt: weekReset)])
        #expect(snapshot.updatedAt == probedAt)
    }

    @Test func nullAndMissingProbeFieldsLeaveGaps() throws {
        // No window yet, a window with no usage, and no `model_scoped` at all.
        let bare = probeOutput(rateLimits: #"{"five_hour":null,"seven_day":{"utilization":0,"resets_at":null}}"#)
        let empty = try #require(UsageSnapshot(usageResponse: bare, now: probedAt))
        #expect(empty.fiveHour == nil)
        #expect(empty.sevenDay == nil)
        #expect(empty.models.isEmpty)
        #expect(UsageGauge.weekly(empty, now: probedAt).resetText == "Fresh window")

        let mixed = probeOutput(rateLimits: """
            {"five_hour":{"utilization":null,"resets_at":"2026-11-18T20:40:00.144970+00:00"},\
            "seven_day":{"utilization":140,"resets_at":"2026-11-20T05:00:00.144993+00:00"},\
            "model_scoped":[{"display_name":"Fable","utilization":null,"resets_at":"2026-11-20T05:00:00.145190+00:00"},\
            {"display_name":"Opus","utilization":4.4,"resets_at":null},{"utilization":9}]}
            """)
        let snapshot = try #require(UsageSnapshot(usageResponse: mixed, now: probedAt))
        #expect(snapshot.fiveHour == nil)
        #expect(snapshot.sevenDay?.usedPercentage == 100)
        // Only a model with a name and a utilization gets a gauge; a reset time is optional.
        #expect(snapshot.models == [.init(name: "Opus", usedPercentage: 4.4, resetsAt: nil)])
        #expect(UsageSnapshot(usageResponse: probeOutput(rateLimits: #"{"model_scoped":[]}"#), now: probedAt)?.models == [])
    }

    @Test func aProbeWithNoPlanLimitsIsNoSnapshot() {
        // API-key, Bedrock and Vertex users.
        #expect(UsageSnapshot(usageResponse: probeOutput(rateLimits: "null"), now: probedAt) == nil)
        let failed = #"{"type":"control_response","response":{"subtype":"error","request_id":"notchgate-usage","error":"Not logged in"}}"#
        #expect(UsageSnapshot(usageResponse: failed, now: probedAt) == nil)
        #expect(UsageSnapshot(usageResponse: #"{"type":"system","subtype":"init"}"#, now: probedAt) == nil)
        #expect(UsageSnapshot(usageResponse: "", now: probedAt) == nil)
    }

    @Test func modelGaugesAreNamedByTheServerAndDroppedOnceReset() throws {
        let snapshot = UsageSnapshot(
            fiveHour: nil, sevenDay: nil,
            models: [
                .init(name: "Fable", usedPercentage: 92.3, resetsAt: now.addingTimeInterval(3 * 3600)),
                .init(name: "Opus", usedPercentage: 80, resetsAt: now.addingTimeInterval(-60)),
                .init(name: "Sonnet", usedPercentage: 12, resetsAt: nil),
            ],
            updatedAt: now
        )
        let gauges = UsageGauge.models(snapshot, now: now)
        #expect(gauges.map(\.title) == ["Fable weekly", "Sonnet weekly"])
        #expect(gauges.first?.percent == 92)
        #expect(gauges.first?.level == .critical)
        #expect(gauges.first?.resetText == "Resets in 3h")
        #expect(gauges.last?.level == .normal)
        #expect(gauges.last?.resetText == "Resets weekly")
        // Nothing is shown stale once the week is over.
        #expect(UsageGauge.models(snapshot, now: now.addingTimeInterval(4 * 3600)).map(\.title) == ["Sonnet weekly"])
    }

    @Test func theNewerOfProbeAndRelayWins() {
        let fable = UsageSnapshot.ModelWindow(name: "Fable", usedPercentage: 13, resetsAt: now.addingTimeInterval(86_400))
        let relay = UsageSnapshot(fiveHour: .init(usedPercentage: 40, resetsAt: now.addingTimeInterval(600)), sevenDay: nil, updatedAt: now)
        let older = UsageSnapshot(fiveHour: .init(usedPercentage: 30, resetsAt: now.addingTimeInterval(600)), sevenDay: nil, models: [fable], updatedAt: now.addingTimeInterval(-60))
        let newer = UsageSnapshot(fiveHour: .init(usedPercentage: 50, resetsAt: now.addingTimeInterval(600)), sevenDay: nil, models: [fable], updatedAt: now.addingTimeInterval(60))

        #expect(UsageSnapshot.merging(relay: relay, probe: nil) == relay)
        #expect(UsageSnapshot.merging(relay: nil, probe: older) == older)
        #expect(UsageSnapshot.merging(relay: relay, probe: newer) == newer)
        // The relay's newer numbers, with the model limits only the probe has.
        let merged = UsageSnapshot.merging(relay: relay, probe: older)
        #expect(merged?.fiveHour?.usedPercentage == 40)
        #expect(merged?.updatedAt == now)
        #expect(merged?.models == [fable])
        #expect(UsageSnapshot.merging(relay: nil, probe: nil) == nil)
    }

    @Test func theRelaysFileNeverHoldsModelLimits() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var snapshot = UsageSnapshot(fiveHour: nil, sevenDay: nil, updatedAt: now)
        try snapshot.save(to: url)
        let plain = try Data(contentsOf: url)
        snapshot.models = [.init(name: "Fable", usedPercentage: 13, resetsAt: nil)]
        try snapshot.save(to: url)
        #expect(try Data(contentsOf: url) == plain)
        #expect(UsageSnapshot.load(from: url)?.models == [])
    }

    // MARK: Monitor

    /// Counts the runs of a stand-in for `claude`; nothing is launched.
    private final class FakeClaude: @unchecked Sendable {
        private let lock = NSLock()
        private var runs = 0
        private var output: String?

        init(output: String?) { self.output = output }

        var runCount: Int { lock.withLock { runs } }
        func answer(_ output: String?) { lock.withLock { self.output = output } }

        var probe: UsageProbe {
            UsageProbe { self.lock.withLock { self.runs += 1; return self.output } }
        }
    }

    @MainActor
    private func monitor(_ claude: FakeClaude, file: URL? = nil) -> UsageMonitor {
        UsageMonitor(
            settings: AppSettings(defaults: UserDefaults(suiteName: "usage-\(UUID())") ?? .standard),
            snapshotURL: file ?? FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID()).json"),
            probe: claude.probe
        )
    }

    @Test @MainActor func probesAtMostOnceEveryThreeMinutes() async {
        let claude = FakeClaude(output: probeOutput(rateLimits: liveLimits))
        let monitor = monitor(claude)

        await monitor.refreshLimits(now: probedAt)?.value
        #expect(claude.runCount == 1)
        #expect(monitor.snapshot?.models.map(\.name) == ["Fable"])

        #expect(monitor.refreshLimits(now: probedAt.addingTimeInterval(60)) == nil)
        #expect(monitor.refreshLimits(now: probedAt.addingTimeInterval(179)) == nil)
        #expect(claude.runCount == 1)

        await monitor.refreshLimits(now: probedAt.addingTimeInterval(180))?.value
        #expect(claude.runCount == 2)
    }

    @Test @MainActor func aFailedProbeCountsTowardsTheThrottleAndKeepsTheLastAnswer() async {
        let claude = FakeClaude(output: probeOutput(rateLimits: liveLimits))
        let monitor = monitor(claude)
        await monitor.refreshLimits(now: probedAt)?.value

        // `claude` missing, timed out, or signed out since.
        claude.answer(nil)
        await monitor.refreshLimits(now: probedAt.addingTimeInterval(200))?.value
        #expect(claude.runCount == 2)
        #expect(monitor.snapshot?.models.map(\.name) == ["Fable"])
        #expect(monitor.refreshLimits(now: probedAt.addingTimeInterval(260)) == nil)
    }

    @Test @MainActor func neverRunsTwoProbesAtOnce() async {
        let claude = FakeClaude(output: probeOutput(rateLimits: liveLimits))
        let monitor = monitor(claude)

        let first = monitor.refreshLimits(now: probedAt)
        // Long past the throttle, but the first hasn't come back.
        #expect(monitor.refreshLimits(now: probedAt.addingTimeInterval(3600)) == nil)
        await first?.value
        #expect(claude.runCount == 1)
    }

    @Test @MainActor func neverProbesWhileOffOrPreviewing() {
        let claude = FakeClaude(output: probeOutput(rateLimits: liveLimits))

        let off = monitor(claude)
        off.settings.usageWidget = false
        #expect(off.refreshLimits(now: probedAt) == nil)

        let previewing = monitor(claude)
        previewing.showPreview(nil)
        #expect(previewing.refreshLimits(now: probedAt) == nil)
        #expect(previewing.snapshot == nil)
        #expect(claude.runCount == 0)
    }

    @Test @MainActor func showsTheProbeUntilTheRelayWritesSomethingNewer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let claude = FakeClaude(output: probeOutput(rateLimits: liveLimits))
        let monitor = monitor(claude, file: url)

        // An old reading from the last session's reply.
        let reset = probedAt.addingTimeInterval(3600)
        try UsageSnapshot(fiveHour: .init(usedPercentage: 2, resetsAt: reset), sevenDay: nil, updatedAt: probedAt.addingTimeInterval(-7200)).save(to: url)
        monitor.reload()
        #expect(monitor.snapshot?.fiveHour?.usedPercentage == 2)
        #expect(monitor.snapshot?.models == [])

        await monitor.refreshLimits(now: probedAt)?.value
        #expect(monitor.snapshot?.fiveHour?.usedPercentage == 6)
        #expect(monitor.snapshot?.sevenDay?.usedPercentage == 22)
        #expect(monitor.snapshot?.updatedAt == probedAt)

        // A session replies: the relay's numbers are the newest, and the Fable limit stays.
        try UsageSnapshot(fiveHour: .init(usedPercentage: 9, resetsAt: reset), sevenDay: nil, updatedAt: probedAt.addingTimeInterval(30)).save(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_795_000_030)], ofItemAtPath: url.path)
        monitor.reload()
        #expect(monitor.snapshot?.fiveHour?.usedPercentage == 9)
        #expect(monitor.snapshot?.sevenDay == nil)
        #expect(monitor.snapshot?.models.map(\.name) == ["Fable"])
    }
}

@Suite("Status line relay settings")
struct StatusLineSettingsEditorTests {
    private let editor = StatusLineSettingsEditor(hookPath: "/Users/me/.notchgate/bin/notchgate-hook")

    private var withOwnStatusLine: JSONValue {
        .object([
            "model": .string("opus"),
            "statusLine": .object([
                "type": .string("command"),
                "command": .string("~/.claude/statusline.sh"),
                "padding": .number(2),
            ]),
        ])
    }

    @Test func installWithoutAStatusLineAddsTheRelay() {
        let (settings, original) = editor.installing(into: .object(["model": .string("opus")]), keeping: nil)
        #expect(editor.isInstalled(in: settings))
        #expect(original == nil)
        #expect(settings["statusLine"]?["type"] == .string("command"))
        #expect(settings["statusLine"]?["command"] == .string(editor.command))
        #expect(settings["model"] == .string("opus"))
    }

    @Test func installKeepsTheUsersStatusLineAndItsOptions() {
        let (settings, original) = editor.installing(into: withOwnStatusLine, keeping: nil)
        #expect(original?["command"] == .string("~/.claude/statusline.sh"))
        #expect(settings["statusLine"]?["command"] == .string(editor.command))
        #expect(settings["statusLine"]?["padding"] == .number(2))
    }

    @Test func reinstallingKeepsTheSavedOriginal() {
        let first = editor.installing(into: withOwnStatusLine, keeping: nil)
        let second = editor.installing(into: first.settings, keeping: first.original)
        #expect(second.settings == first.settings)
        #expect(second.original == first.original)
    }

    @Test func uninstallRestoresTheUsersCommand() {
        let installed = editor.installing(into: withOwnStatusLine, keeping: nil)
        #expect(editor.uninstalling(from: installed.settings, original: installed.original) == withOwnStatusLine)
    }

    @Test func uninstallRemovesTheRelayWhenThereWasNoStatusLine() {
        let bare: JSONValue = .object(["model": .string("opus")])
        let installed = editor.installing(into: bare, keeping: nil)
        #expect(editor.uninstalling(from: installed.settings, original: nil) == bare)
    }

    @Test func uninstallLeavesAReplacedStatusLineAlone() {
        // The user set a new status line while the widget was on.
        #expect(editor.uninstalling(from: withOwnStatusLine, original: nil) == withOwnStatusLine)
    }

    @Test func installerRoundTripsThroughFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("statusline-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // A stand-in hook binary, so nothing is copied from the app bundle.
        let hook = directory.appendingPathComponent("notchgate-hook")
        FileManager.default.createFile(atPath: hook.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        let settingsFile = ClaudeSettingsFile(url: directory.appendingPathComponent("settings.json"))
        try settingsFile.write(withOwnStatusLine)

        let installer = StatusLineInstaller(
            settingsFile: settingsFile,
            binary: HookBinary(installedURL: hook),
            originalURL: directory.appendingPathComponent("statusline-original.json")
        )
        try installer.install()
        #expect(installer.isInstalled)
        #expect(FileManager.default.fileExists(atPath: installer.originalURL.path))

        try installer.uninstall()
        #expect(!installer.isInstalled)
        #expect(try settingsFile.read() == withOwnStatusLine)
        #expect(!FileManager.default.fileExists(atPath: installer.originalURL.path))
    }
}
