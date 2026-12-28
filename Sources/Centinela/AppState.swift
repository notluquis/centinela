import AppKit
import CentinelaCore
import Observation
import SwiftUI

/// Every piece of state the UI observes, and the only place that decides WHEN the API is called.
///
/// The split is not cosmetic. `refreshCheap()` runs on every timer tick and asks for the two
/// routes measured as cheap (error series 363 ms / 1685 B, uptime 490 ms). `refreshExpensive()`
/// asks for the issue list (1047 ms / 10.6 KB) and is only called when the panel opens. Sentry's
/// API exposes no ETag on any route, so there is no conditional revalidation to exploit: staying
/// light means asking for little, not asking cheaply.
@MainActor
@Observable
final class AppState {
    static let repository = "notluquis/centinela"

    /// Everything a Sentry session told us, as one value. Signing out is `data = SessionData()`
    /// rather than eighteen assignments somebody has to remember to keep in step.
    var data = SessionData()

    /// Owned here, not by the view that shows it.
    ///
    /// `AboutView` declared it as `@State private var updater = Updater()`, and a `@State`
    /// default is evaluated every time the struct is initialised — which is every pass of
    /// `SettingsView.body`, so on every change of query shape. Each discarded instance had
    /// already run `SPUStandardUpdaterController(startingUpdater: true)`, which schedules a check
    /// and can fire an appcast download. Sparkle's `dealloc` cleans up, so this was waste rather
    /// than a leak, but it was waste on a timer.
    let updater = Updater()

    /// Whether a request is in flight. This one is NOT session data: it describes the app, not
    /// the account, and `forgetSession()` has no business clearing it.
    var loading = false

    /// Persisted: after a restart the panel used to show nothing instead of saying how old the
    /// data on screen is. Not a secret, so `UserDefaults` rather than the Keychain.
    var lastUpdated: Date? {
        didSet {
            UserDefaults.standard.set(lastUpdated?.timeIntervalSince1970 ?? 0, forKey: "lastUpdated")
        }
    }

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var quietTimer: Timer?

    /// Whether the menu bar is inside the quiet hours. Stored, because a view does not redraw
    /// when the clock moves.
    private(set) var quiet = false

    var settings: AppSettings
    let login: LoginController

    // The parameter is optional rather than `= AppSettings()`: default values are evaluated in
    // a non-isolated context, and `AppSettings` is main-actor isolated. With the default inline
    // the compiler rejects the call (`#ActorIsolatedCall`).
    init(settings: AppSettings? = nil) {
        let resolved = settings ?? AppSettings()
        self.settings = resolved
        self.login = LoginController(settings: resolved)
        let saved = UserDefaults.standard.double(forKey: "lastUpdated")
        if saved > 0 { lastUpdated = Date(timeIntervalSince1970: saved) }
        observeSleep()
    }

    deinit {
        // `deinit` does not run on the main actor; the observers are removed without touching
        // anything else on `self`.
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
    }

    private var client: SentryClient? {
        guard let credentials = settings.credentials() else { return nil }
        return SentryClient(
            credentials: credentials,
            projectID: settings.selectedProjectID,
            environment: settings.selectedEnvironment,
            sort: settings.issueSort
        ) { [weak self] notice in
            Task { @MainActor in self?.data.deprecation = notice }
        }
    }

    var installedVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    // MARK: - The cycle

    func start() {
        reschedule()
        Task { await refreshCheap() }
    }

    func reschedule() {
        timer?.invalidate()
        let every = settings.intervalSeconds
        let fresh = Timer(timeInterval: every, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshCheap() }
        }
        // Generous tolerance: it lets the system coalesce this wake-up with others instead of
        // pulling the CPU out of idle just for us. In an app that polls every few minutes,
        // second-level precision buys nothing and costs battery.
        fresh.tolerance = every * 0.2
        RunLoop.main.add(fresh, forMode: .common)
        timer = fresh
    }

    /// Settles whether it is quiet now, and comes back when that changes. The cycle calls it too:
    /// after sleep or a clock change the timer below can be late, and that catches it up.
    func updateQuiet() {
        quiet = settings.quietHours.contains(.now)
        quietTimer?.invalidate()
        guard let next = settings.quietHours.nextChange(after: .now) else { return }
        let fresh = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.updateQuiet() }
        }
        RunLoop.main.add(fresh, forMode: .common)
        quietTimer = fresh
    }

    /// On sleep the timer stops, and on wake it refreshes immediately. Without this, `Timer`
    /// coalesces the missed fire and goes off on wake anyway, but with pre-sleep data on screen
    /// until the following cycle.
    private func observeSleep() {
        let center = NSWorkspace.shared.notificationCenter
        let onSleep = center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.asleep = true
                self?.timer?.invalidate()
            }
        }
        let onWake = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.asleep = false
                self?.reschedule()
                await self?.refreshCheap()
            }
        }
        observers.append(contentsOf: [onSleep, onWake])
    }

    // MARK: - Requests

    func refreshCheap() async {
        guard !asleep else { return }
        updateQuiet()
        // Before asking for anything: if the OAuth token is about to expire, renew it. This
        // lives here rather than on its own timer because what matters is having a live token
        // right when it is about to be used, not having tried while the machine was asleep.
        if let refreshFailure = await login.refreshIfNeeded() {
            data.lastError = refreshFailure
        }
        // Not a plain `return`: leaving early without clearing is what kept a signed-out menu
        // bar counting the previous account's errors.
        guard let client else { forgetSession(); return }
        // Sentry's own `Retry-After`, honoured. It used to be read out of the header, put in an
        // error, printed as "Retrying in 30s" and then ignored: nothing retried and nothing
        // waited, so the app carried on asking on its own schedule, which is what that header
        // exists to stop.
        //
        // AFTER the guard above, not before it. Placed first, signing out while Sentry had the
        // app silenced would return before anything was cleared, and the menu bar would keep
        // counting the previous account's errors — which is the bug that guard was added for.
        guard !settings.isRateLimited else { return }
        loading = true
        defer { loading = false }
        do {
            // Cron monitors join the cheap cycle because a failing cron belongs in the menu bar
            // next to an outage, not behind a click. 349 ms measured, and it runs alongside the
            // other two rather than after them.
            let window = settings.window
            async let series = refusable { try await client.errorSeries(window: window) }
            async let monitors = refusable { try await client.uptimeMonitors() }
            async let crons = refusable { try await client.cronMonitors() }
            // The issue list behind the menu-bar number, when it is not the plain event count.
            // Read the metric once so the fetch and the store below cannot disagree if it is
            // changed mid-flight. `nil` when the metric rides the series, which the sparkline
            // already needs — that case adds no request.
            let metric = settings.badgeMetric
            async let badge = refusable { try await self.badgeIssues(for: metric, using: client) }
            // Each on its own: awaited as a group, a refused series kept the monitors from being
            // stored, and the icon that turns red for an outage stopped moving without saying so.
            var refused: SentryError?
            if let fresh = try await series.value(orNote: &refused) { data.series = fresh }
            if let fresh = try await monitors.value(orNote: &refused) { data.monitors = fresh }
            if let fresh = try await crons.value(orNote: &refused) { data.crons = fresh }
            if case .some(.some(let list)) = try await badge.value(orNote: &refused) { store(list, for: metric) }
            if let refused {
                note(refused)
            } else {
                data.lastError = nil
                lastUpdated = .now
            }
        } catch {
            note(error)
        }
    }

    /// The issue list whose length is the menu-bar number, or `nil` when the number is the
    /// error-event count. Non-mutating so it can run in the cheap cycle's `async let` group.
    private func badgeIssues(for metric: BadgeMetric, using client: SentryClient) async throws -> [SentryIssue]? {
        switch metric {
        case .errorEvents: nil
        case .unresolved: try await client.unresolvedIssues(window: settings.window, limit: settings.maxIssues)
        case .assignedToMe: try await client.assignedIssues(window: settings.window, limit: settings.maxIssues)
        case .new: try await client.newIssues(window: settings.window, limit: settings.maxIssues)
        case .escalating: try await client.escalatingIssues(window: settings.window, limit: settings.maxIssues)
        case .regressed: try await client.regressedIssues(window: settings.window, limit: settings.maxIssues)
        }
    }

    /// Files the fetched list into the same slot the panel reads, so the number the bar shows and
    /// the list the panel opens to are the one fetch, not two that can drift.
    private func store(_ list: [SentryIssue], for metric: BadgeMetric) {
        switch metric {
        case .errorEvents: break
        case .unresolved: data.issues = list
        case .assignedToMe: data.assigned = list
        case .new: data.new = list
        case .escalating: data.escalating = list
        case .regressed: data.regressed = list
        }
    }

    func refreshExpensive() async {
        guard !settings.isRateLimited, let client else { return }
        loading = true
        defer { loading = false }
        do {
            async let issues = client.unresolvedIssues(window: settings.window, limit: settings.maxIssues)
            let hasUser = settings.tokenHasUser
            async let assigned = refusable { hasUser ? try await client.assignedIssues() : [] }
            async let new = refusable { try await client.newIssues() }
            async let escalating = refusable { try await client.escalatingIssues() }
            async let regressed = refusable { try await client.regressedIssues() }
            async let releases = client.latestReleases()
            async let crashFree = client.crashFreeRate(window: settings.window)
            async let byProject = client.errorsByProject(window: settings.window)
            data.issues = try await issues
            // A search Sentry refuses costs its own list and nothing else, and it is still
            // reported below. When Sentry retired `is:for_review` its 400 aborted everything after
            // it: releases, crash-free, performance and every other filter came out empty.
            var refused: SentryError?
            if let fresh = try await assigned.value(orNote: &refused) { data.assigned = fresh }
            if let fresh = try await new.value(orNote: &refused) { data.new = fresh }
            if let fresh = try await escalating.value(orNote: &refused) { data.escalating = fresh }
            if let fresh = try await regressed.value(orNote: &refused) { data.regressed = fresh }
            // Releases, crash-free and the per-project breakdown are tolerant on purpose: a
            // surprise in any one of them must not abort the rest. A release whose project id
            // arrived as a number once threw a `typeMismatch` here and, because it was `try await`
            // in this group, blanked the crash-free rate and the project breakdown along with it.
            data.releases = (try? await releases) ?? []
            data.crashFree = try? await crashFree
            data.errorsByProject = (try? await byProject) ?? []

            // The extra status filters and the two schema-only routes go in their own step rather
            // than the `async let` group above: a failure in any of them must not take down the
            // lists that do work.
            data.resolved = (try? await client.resolvedIssues(window: settings.window, limit: settings.maxIssues)) ?? []
            data.archived = (try? await client.archivedIssues(window: settings.window, limit: settings.maxIssues)) ?? []
            data.allIssues = (try? await client.allIssues(window: settings.window, limit: settings.maxIssues)) ?? []
            data.transactions = (try? await client.slowestTransactions(window: settings.window)) ?? []
            // Only when a single project is selected: the threshold is a per-project setting and
            // there is no organization-wide one to ask for.
            if let slug = settings.selectedProjectID.flatMap({ id in
                data.errorsByProject.first { $0.projectID == id }?.slug
            }) {
                data.transactionThreshold = (try? await client.transactionThreshold(projectSlug: slug)) ?? 300
            }
            data.replays = (try? await client.replays(window: settings.window)) ?? []
            // Most organizations record no replays, and then there is nothing to count.
            data.replayCounts = data.replays.isEmpty ? [:] : (try? await client.replayCounts(
                issueIDs: Set(data.everyIssue.map(\.id)).sorted(), window: settings.window
            )) ?? [:]
            data.feedback = (try? await client.userFeedback()) ?? []
            if let refused { note(refused) } else { data.lastError = nil }
        } catch {
            note(error)
        }
    }

    /// What Sentry finds for `text`, or `nil` when it could not be asked. The reason goes to the
    /// panel's notice, so an outage does not read as "nothing matches".
    func search(_ text: String, in filter: IssueFilter) async -> [SentryIssue]? {
        guard !settings.isRateLimited, let client else { return nil }
        do {
            return try await client.search(text, in: filter, limit: settings.maxIssues)
        } catch {
            // Typing another letter cancels the search before it. That is not a failure.
            if !Task.isCancelled { note(error) }
            return nil
        }
    }

    func replayPage(_ replay: Replay) -> URL? {
        settings.credentials().map { replay.page(on: $0.host, organization: $0.organization) }
    }

    func checkTokenPower() async {
        guard let client else { return }
        data.tokenTooPowerful = await !client.tokenLooksReadOnly()
    }

    // MARK: - What gets drawn up top

    /// Drops everything that belonged to the session that just ended.
    ///
    /// Without this, signing out left the last numbers on screen forever: `refreshCheap` bailed
    /// out at `guard let client` before touching anything, so the menu bar kept showing 539
    /// errors above a panel that said "Not configured yet". The data is not stale, it belongs to
    /// an account the app no longer has.
    ///
    /// Every field is listed by hand. That is the weak part: a field added later and not added
    /// here comes back to haunt the next sign-out, and `AppState` lives in the app target, which
    /// the suite cannot reach because it needs AppKit. Keep this next to the declarations.
    /// Drops everything that belonged to the session that just ended.
    ///
    /// One assignment, because `SessionData` is one value. It used to be eighteen by hand, which
    /// is how the menu bar ended up counting 539 errors from an account the app no longer
    /// reached, above a panel that already said "Not configured yet".
    ///
    /// `lastUpdated` is separate on purpose: it is persisted so the panel can say how old the
    /// data on screen is after a restart, and it is not part of a value whose job is to be
    /// thrown away.
    func forgetSession() {
        data = SessionData()
        lastUpdated = nil
    }

    /// Records what went wrong, and — when Sentry asked for silence — for how long.
    ///
    /// One place rather than one per `catch`, so a second call site cannot quietly forget the
    /// second half. Forgetting it is what this replaces.
    private func note(_ error: Error) {
        data.lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if case SentryError.rateLimited(let wait) = error {
            // No header means Sentry did not say for how long. A minute is this project's guess
            // and is marked as one; the alternative is asking again at once, which is the
            // behaviour being fixed.
            settings.askAgainAfter = Date().addingTimeInterval(wait ?? 60)
        } else {
            settings.askAgainAfter = nil
        }
    }

    var totalErrors: Int { data.series.total }

    /// The number the menu bar and the panel header show, following `settings.badgeMetric`. For
    /// the issue metrics it is the length of a list capped at `maxIssues`, so it reads "how many,
    /// up to the limit you set" — the same cap the panel's list already has.
    var badgeValue: Int {
        switch settings.badgeMetric {
        case .errorEvents: data.series.total
        case .unresolved: data.issues.count
        case .assignedToMe: data.assigned.count
        case .new: data.new.count
        case .escalating: data.escalating.count
        case .regressed: data.regressed.count
        }
    }

    /// The singular noun for the header.
    var badgeNoun: String { settings.badgeMetric.noun }

    /// `true` when the badge is an issue count that has hit its limit, so the real number may be
    /// higher than what was fetched. The list is fetched with `limit: maxIssues`, so a length that
    /// reaches it means "at least this many" — shown as "N+" rather than a number that lies.
    var badgeAtCap: Bool {
        guard settings.badgeMetric != .errorEvents else { return false }
        return badgeValue >= settings.maxIssues
    }

    /// The header line: the count, a "+" when it saturated the limit, and the noun pluralized. The
    /// nouns are built so a bare "s" pluralizes them (`badgeNoun`).
    var badgeHeadline: String {
        let plus = badgeAtCap ? "+" : ""
        let noun = badgeValue == 1 ? badgeNoun : badgeNoun + "s"
        return "\(badgeValue)\(plus) \(noun)"
    }

    var hasOutage: Bool { data.monitors.contains { $0.isActive && !$0.isHealthy } }

    /// Loaded once so Settings can offer the filter only when there is more than one to pick.
    func loadEnvironments() async {
        guard let client else { return }
        data.environments = (try? await client.environments()) ?? []
    }
}
