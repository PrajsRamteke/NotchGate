import Foundation
import Observation

/// Knows whether a newer NotchGate is on GitHub and drives the update.
@MainActor
@Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(checkedAt: Date)
        case available(UpdateInfo)
        case updating
        case failed(String)
        /// Development builds (`swift run`) and builds without a recorded commit.
        case unsupported
    }

    static let checkInterval: Duration = .seconds(6 * 60 * 60)
    static let launchDelay: Duration = .seconds(20)
    /// Opening the menu re-asks GitHub at most this often (its API allows 60 calls an hour).
    /// Kept short: a release lands a few minutes after a push, and a check made in that gap
    /// would otherwise keep saying "up to date" for a long while.
    nonisolated static let menuRecheckInterval: TimeInterval = 2 * 60

    private(set) var state: State = .idle
    /// The last update we found; kept while re-checking so the banner doesn't flicker.
    private(set) var available: UpdateInfo?

    /// Commit this build was made from (written by `Scripts/bundle.sh`).
    let installedCommit: String?

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var schedule: Task<Void, Never>?
    /// When GitHub last answered (or failed to), for throttling menu-open checks.
    @ObservationIgnored private var lastCheckedAt: Date?

    /// Commit we were on when an update started; checked on the next launch.
    static let updateStartedFromKey = "update.startedFromCommit"

    init(settings: AppSettings, bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        self.settings = settings
        self.defaults = defaults
        let commit = bundle.object(forInfoDictionaryKey: "NotchGateCommit") as? String
        let isAppBundle = bundle.bundleURL.pathExtension == "app"
        installedCommit = (isAppBundle && commit != nil && commit != "unknown") ? commit : nil
        if installedCommit == nil { state = .unsupported }
    }

    var shortInstalledCommit: String? { installedCommit.map { String($0.prefix(7)) } }
    var isUpdateAvailable: Bool { available != nil }

    /// Checks shortly after launch, then periodically while enabled.
    func start() {
        reportUnappliedUpdate()
        guard installedCommit != nil else { return }
        schedule?.cancel()
        schedule = Task { [weak self] in
            try? await Task.sleep(for: Self.launchDelay)
            while !Task.isCancelled {
                if self?.settings.checkForUpdates == true { await self?.check(userInitiated: false) }
                try? await Task.sleep(for: Self.checkInterval)
            }
        }
    }

    /// Relaunched after an update but still on the same commit: the installer put the
    /// old build back. Say so, instead of quietly offering the same update again.
    /// Only the real app launch asks (from `start`): a headless `NotchGate --setup`
    /// run by the installer must leave the marker for the app that follows it.
    private func reportUnappliedUpdate() {
        guard let startedFrom = defaults.string(forKey: Self.updateStartedFromKey) else { return }
        defaults.removeObject(forKey: Self.updateStartedFromKey)
        if let installedCommit, startedFrom == installedCommit {
            state = .failed("The update ran, but NotchGate is still on \(installedCommit.prefix(7)). See the log for details.")
        }
    }

    /// Opening the menu checks quietly in the background; the menu shows
    /// straight away and the banner appears if GitHub has something newer.
    func checkOnMenuOpen(now: Date = .now) {
        guard installedCommit != nil, Self.isDueOnMenuOpen(lastCheckedAt: lastCheckedAt, now: now) else { return }
        Task { await check(userInitiated: false) }
    }

    /// Never checked, or the last check is older than `menuRecheckInterval`.
    nonisolated static func isDueOnMenuOpen(lastCheckedAt: Date?, now: Date) -> Bool {
        guard let lastCheckedAt else { return true }
        return now.timeIntervalSince(lastCheckedAt) >= menuRecheckInterval
    }

    func check(userInitiated: Bool = true) async {
        guard let installedCommit, state != .updating, state != .checking else { return }
        // Keep a failure on screen until the user acts on it; background checks would replace it.
        if !userInitiated, case .failed = state { return }
        state = .checking
        defer { lastCheckedAt = .now }
        do {
            let info = try await UpdateSource.compare(installedSHA: installedCommit)
            available = info.aheadBy > 0 ? info : nil
            state = available.map(State.available) ?? .upToDate(checkedAt: .now)
        } catch let failure as UpdateSource.Failure {
            // Background checks fail quietly; only a manual check reports problems.
            state = userInitiated ? .failed(failure.localizedDescription) : (available.map(State.available) ?? .idle)
        } catch {
            state = userInitiated ? .failed(error.localizedDescription) : .idle
        }
    }

    /// Shows an update without asking GitHub (previews and snapshots).
    func showPreview(_ info: UpdateInfo, updating: Bool = false) {
        available = info
        state = updating ? .updating : .available(info)
    }

    /// Builds and installs the latest version, then relaunches NotchGate.
    func update() async {
        guard state != .updating else { return }
        if let problem = await Updater.preflight() {
            state = .failed(problem)
            return
        }
        state = .updating
        defaults.set(installedCommit, forKey: Self.updateStartedFromKey)
        do {
            try Updater.start { [weak self] status in
                // Still alive after a successful install means the installer couldn't quit us; restart ourselves.
                if status == 0 {
                    Updater.relaunch()
                } else {
                    self?.defaults.removeObject(forKey: Self.updateStartedFromKey)
                    self?.state = .failed("The update failed (exit \(status)). See the log for details.")
                }
            }
        } catch {
            defaults.removeObject(forKey: Self.updateStartedFromKey)
            state = .failed("Couldn't start the update: \(error.localizedDescription)")
        }
    }
}
