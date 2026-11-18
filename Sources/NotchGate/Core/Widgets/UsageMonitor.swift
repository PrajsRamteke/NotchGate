import Foundation
import NotchGateKit
import Observation

/// Backs the Usage widget: keeps the status line relay installed while the
/// widget is on, and picks up the plan limits it saves.
///
/// Claude Code reports the 5-hour and weekly limits to the status line, only
/// for Pro and Max plans, so those are as fresh as the last reply in any
/// session. The per-model weekly limits aren't in the status line; for those
/// the monitor asks Claude Code itself (`UsageProbe`) when the app starts and
/// each time the card is shown, at most every `probeInterval`, never on a timer.
@MainActor
@Observable
final class UsageMonitor {
    /// What the card shows: the relay's reading and the probe's, whichever is newer.
    private(set) var snapshot: UsageSnapshot?
    /// Why the relay couldn't be installed, shown in the menu bar.
    private(set) var setupError: String?
    /// Showing sample numbers (snapshots); nothing is installed or read.
    private(set) var isPreviewing = false

    let settings: AppSettings

    @ObservationIgnored private let installer: StatusLineInstaller
    @ObservationIgnored private let snapshotURL: URL
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var lastModified: Date?
    /// The relay's file as last read.
    @ObservationIgnored private var relayed: UsageSnapshot?
    @ObservationIgnored private let probe: UsageProbe
    /// The probe's last answer. Never written to the relay's file, which the
    /// relay rewrites on every status line update.
    @ObservationIgnored private var probed: UsageSnapshot?
    @ObservationIgnored private var lastProbe: Date?
    @ObservationIgnored private var probing: Task<Void, Never>?

    /// The relay writes a file; checking its date is cheap.
    static let pollInterval: Duration = .seconds(5)
    /// A probe starts `claude` and calls an endpoint that rate-limits; ones
    /// closer together than this are skipped.
    static let probeInterval: TimeInterval = 3 * 60

    init(
        settings: AppSettings,
        installer: StatusLineInstaller = StatusLineInstaller(),
        snapshotURL: URL = BridgeLocation.usageURL,
        probe: UsageProbe = .live
    ) {
        self.settings = settings
        self.installer = installer
        self.snapshotURL = snapshotURL
        self.probe = probe
    }

    var isEnabled: Bool { settings.usageWidget || isPreviewing }

    func start() {
        guard isEnabled else { return }
        installRelay()
        startPolling()
        refreshLimits()
    }

    /// Stops watching; the relay stays so the numbers keep coming while the app is closed.
    func stop() {
        poller?.cancel()
        poller = nil
    }

    func setEnabled(_ enabled: Bool) {
        settings.usageWidget = enabled
        if enabled {
            installRelay()
            startPolling()
        } else {
            stop()
            setupError = nil
            do {
                try installer.removeIfUnused(settings)
            } catch {
                Log.hooks.error("Status line restore failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Shows `sample` (`nil`: the waiting state) without touching settings or the status line.
    func showPreview(_ sample: UsageSnapshot?) {
        isPreviewing = true
        snapshot = sample
    }

    /// Reads the snapshot again if the relay has written a new one.
    func reload() {
        let modified = (try? FileManager.default.attributesOfItem(atPath: snapshotURL.path))?[.modificationDate] as? Date
        guard modified != lastModified || relayed == nil else { return }
        lastModified = modified
        relayed = UsageSnapshot.load(from: snapshotURL)
        merge()
    }

    /// Asks Claude Code for the limits, the per-model ones included, unless
    /// that happened in the last few minutes or is happening now. Quiet when
    /// it fails: the card keeps what it has.
    ///
    /// - Returns: The probe it started, for tests to wait on; `nil` when it started none.
    @discardableResult
    func refreshLimits(now: Date = Date()) -> Task<Void, Never>? {
        guard settings.usageWidget, !isPreviewing, probing == nil else { return nil }
        if let lastProbe, now.timeIntervalSince(lastProbe) < Self.probeInterval { return nil }
        lastProbe = now

        let task = Task { [weak self, probe] in
            let answer = await probe.snapshot(now: now)
            guard let self else { return }
            probing = nil
            // No answer (no `claude`, no plan, a timeout): keep the last one.
            guard let answer else { return }
            probed = answer
            merge()
        }
        probing = task
        return task
    }

    // MARK: Private

    private func merge() {
        let merged = UsageSnapshot.merging(relay: relayed, probe: probed)
        if merged != snapshot { snapshot = merged }
    }

    private func installRelay() {
        do {
            try installer.install()
            setupError = nil
        } catch {
            setupError = error.localizedDescription
            Log.hooks.error("Status line relay install failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startPolling() {
        reload()
        guard poller == nil else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                self?.reload()
            }
        }
    }
}

extension UsageSnapshot {
    /// The relay's reading and the probe's as one: the newer one's 5-hour and
    /// weekly limits, and the probe's per-model limits either way, since only
    /// the probe has them.
    static func merging(relay: UsageSnapshot?, probe: UsageSnapshot?) -> UsageSnapshot? {
        guard let probe else { return relay }
        guard var merged = relay, merged.updatedAt > probe.updatedAt else { return probe }
        merged.models = probe.models
        return merged
    }
}

/// One limit as the widget shows it: rounded percentage, severity and a
/// short reset phrase.
struct UsageGauge: Equatable {
    enum Level: Equatable {
        case normal, high, critical
    }

    let title: String
    let percent: Int
    let fraction: Double
    let level: Level
    let resetText: String

    init(title: String, window: UsageSnapshot.Window?, now: Date) {
        // Claude Code drops a window once it resets; a stale snapshot may still have it.
        guard let window, !window.hasReset(at: now) else {
            self.init(title: title, usedPercentage: 0, resetText: "Fresh window")
            return
        }
        self.init(
            title: title,
            usedPercentage: window.usedPercentage,
            resetText: Self.resetPhrase(until: window.resetsAt, now: now)
        )
    }

    private init(title: String, usedPercentage: Double, resetText: String) {
        self.title = title
        percent = Int(usedPercentage.rounded())
        fraction = usedPercentage / 100
        level = usedPercentage >= 90 ? .critical : usedPercentage >= 75 ? .high : .normal
        self.resetText = resetText
    }

    static func fiveHour(_ snapshot: UsageSnapshot, now: Date) -> UsageGauge {
        UsageGauge(title: "5-hour limit", window: snapshot.fiveHour, now: now)
    }

    static func weekly(_ snapshot: UsageSnapshot, now: Date) -> UsageGauge {
        UsageGauge(title: "Weekly limit", window: snapshot.sevenDay, now: now)
    }

    /// One gauge per per-model weekly limit, e.g. "Fable weekly". A window
    /// past its reset is left out: unlike the two plan limits, nothing says
    /// the model still has a limit of its own.
    static func models(_ snapshot: UsageSnapshot, now: Date) -> [UsageGauge] {
        snapshot.models.filter { !$0.hasReset(at: now) }.map { model in
            guard let resetsAt = model.resetsAt else {
                return UsageGauge(title: "\(model.name) weekly", usedPercentage: model.usedPercentage, resetText: "Resets weekly")
            }
            return UsageGauge(
                title: "\(model.name) weekly",
                window: .init(usedPercentage: model.usedPercentage, resetsAt: resetsAt),
                now: now
            )
        }
    }

    /// "Resets in 42m", "Resets in 3h 12m", or "Resets Tue 9:00 AM" when it's a day or more away.
    static func resetPhrase(until reset: Date, now: Date) -> String {
        let minutes = Int((reset.timeIntervalSince(now) / 60).rounded(.up))
        switch minutes {
        case ..<1: return "Resets in under a minute"
        case ..<60: return "Resets in \(minutes)m"
        case ..<(24 * 60):
            let hours = minutes / 60, rest = minutes % 60
            return rest == 0 ? "Resets in \(hours)h" : "Resets in \(hours)h \(rest)m"
        default:
            return "Resets \(reset.formatted(.dateTime.weekday(.abbreviated).hour().minute()))"
        }
    }

    /// "Updated just now", "Updated 4m ago", "Updated 2h ago", "Updated 3d ago".
    static func updatedPhrase(_ updated: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(updated) / 60)
        switch minutes {
        case ..<1: return "Updated just now"
        case ..<60: return "Updated \(minutes)m ago"
        case ..<(24 * 60): return "Updated \(minutes / 60)h ago"
        default: return "Updated \(minutes / (24 * 60))d ago"
        }
    }
}
