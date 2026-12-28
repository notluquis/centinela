import Foundation

// The queries live apart from the transport. `SentryClient` is how a request is made and what
// happens to the answer; this is which questions get asked. They were one file until it crossed
// four hundred lines, which is where reading it stops being free.
extension SentryClient {
        // MARK: - The cheap calls: this is what every cycle asks for

        /// Feeds the count and the sparkline. Measured on 2026-12-27 over 24 hours:
        /// 363 to 456 ms and 1685 B, against 3527 B and about a second for a two-issue list.
        ///
        /// `events-timeseries` and not `events-stats`: the first is in Sentry's published API and
        /// the second is marked experimental in their source. `dataset` is explicit because
        /// leaving it out means `discover`, which Sentry is removing.
        public func errorSeries(window: TimeWindow, interval: String = "1h") async throws -> EventSeries {
            try await get(EventSeries.self, "events-timeseries", [
                .init(name: "statsPeriod", value: window.rawValue),
                .init(name: "interval", value: interval),
                .init(name: "yAxis", value: "count()"),
                .init(name: "dataset", value: "errors"),
                .init(name: "query", value: "event.type:error")
            ] + scope)
        }

        /// 490 ms measured. Returns the monitors' configuration, not their history.
        public func uptimeMonitors() async throws -> [UptimeMonitor] {
            try await get([UptimeMonitor].self, "uptime", [])
        }

        // MARK: - The expensive calls: only when the panel opens

        /// 1047 ms and 10.6 KB measured: the most expensive route in the API. That is why it is not
        /// in the periodic cycle: it is fetched when someone opens the panel and wants to read.
        public func unresolvedIssues(window: TimeWindow, limit: Int = 15) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.unresolved.query, window: window, limit: limit)
        }

        /// Issues created in the last seven days, by Sentry's definition of "new".
        public func newIssues(window: TimeWindow = .fourteenDays, limit: Int = 10) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.new.query, window: window, limit: limit)
        }

        /// Open issues assigned to whoever the token belongs to.
        ///
        /// Only ask with a token that belongs to a person (`AppSettings.tokenHasUser`). With an
        /// organization token Sentry resolves `me` to a user that does not exist and answers an
        /// empty list with a 200, which reads as "nothing is yours".
        public func assignedIssues(window: TimeWindow = .fourteenDays, limit: Int = 10) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.assignedToMe.query, window: window, limit: limit)
        }

        /// Issues Sentry itself flagged as getting worse. They come back with `substatus: escalating`.
        public func escalatingIssues(
        window: TimeWindow = .fourteenDays, limit: Int = 10
    ) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.escalating.query, window: window, limit: limit)
        }

        /// Issues that came back after being marked resolved (`substatus: regressed`).
        public func regressedIssues(window: TimeWindow = .fourteenDays, limit: Int = 10) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.regressed.query, window: window, limit: limit)
        }

        /// Issues someone has marked resolved. `is:resolved` is documented alongside `is:unresolved`.
        public func resolvedIssues(window: TimeWindow = .fourteenDays, limit: Int = 10) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.resolved.query, window: window, limit: limit)
        }

        /// Archived (ignored) issues. Sentry renamed "ignored" to "archived"; the token is
        /// `is:archived`.
        public func archivedIssues(window: TimeWindow = .fourteenDays, limit: Int = 10) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.archived.query, window: window, limit: limit)
        }

        /// Every issue regardless of status. The endpoint defaults to `is:unresolved` when the
        /// query is omitted, so "all" is an explicit EMPTY query — `query=` returns resolved and
        /// archived issues too.
        public func allIssues(window: TimeWindow = .fourteenDays, limit: Int = 10) async throws -> [SentryIssue] {
            try await issues(matching: IssueFilter.all.query, window: window, limit: limit)
        }

        /// The issue lists differ only in the search query, so they share one call. Adding another
        /// is a line, and none of them can forget the order or the project and environment filter.
        func issues(
            matching query: String, window: TimeWindow, limit: Int, extra: [URLQueryItem] = []
        ) async throws -> [SentryIssue] {
            try await get([SentryIssue].self, "issues", [
                .init(name: "query", value: query),
                .init(name: "statsPeriod", value: window.rawValue),
                .init(name: "sort", value: sort.rawValue),
                .init(name: "limit", value: String(limit))
            ] + extra + scope)
        }

        public func latestReleases(limit: Int = 5) async throws -> [Release] {
            try await get([Release].self, "releases", [.init(name: "per_page", value: String(limit))])
        }

        public func projects() async throws -> [Project] {
            try await get([Project].self, "projects", [])
        }

        /// Crash-free session rate for the window, as a fraction (1.0 means no crashes).
        ///
        /// `nil` rather than 0 when the organization sends no session data at all: an app with no
        /// release health configured is not an app that crashes constantly, and showing 0% would say
        /// exactly that.
        public func crashFreeRate(window: TimeWindow) async throws -> Double? {
            let data = try await get("sessions", [
                .init(name: "field", value: "crash_free_rate(session)"),
                .init(name: "statsPeriod", value: window.rawValue)
            ] + scope)
            guard
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let groups = root["groups"] as? [[String: Any]],
                let totals = groups.first?["totals"] as? [String: Any],
                let rate = totals["crash_free_rate(session)"] as? NSNumber
            else { return nil }
            return rate.doubleValue
        }

        /// Cron monitors. See `CronMonitor`: the shape comes from Sentry's published schema, not from
        /// a response, because there are none to look at yet.
        public func cronMonitors() async throws -> [CronMonitor] {
            try await get([CronMonitor].self, "monitors", [])
        }

        /// Errors per project for the window, joined against the project list so the result carries
        /// slugs rather than opaque numbers.
        public func errorsByProject(window: TimeWindow) async throws -> [ProjectErrorCount] {
            async let statsData = get("stats_v2", [
                .init(name: "field", value: "sum(quantity)"),
                .init(name: "groupBy", value: "project"),
                .init(name: "statsPeriod", value: window.rawValue),
                .init(name: "category", value: "error")
            ])
            async let projectList = projects()
            return try await ProjectErrorCount.from(statsJSON: statsData, projects: projectList)
        }

        /// The slowest transactions in the window, by 95th percentile span duration.
        ///
        /// Measured against a real organization: 5 rows in 501 ms, topped by an outbound Microsoft
        /// Graph call at 1170 ms p95 over 150 samples. This is the only route here whose response
        /// keys are decided by the request, so `field=` and the parsing in `TransactionStat` have to
        /// agree; there is a test that they do.
        public func slowestTransactions(window: TimeWindow, limit: Int = 8) async throws -> [TransactionStat] {
            let data = try await get("events", [
                .init(name: "field", value: "transaction"),
                .init(name: "field", value: TransactionStat.countField),
                .init(name: "field", value: TransactionStat.p95Field),
                .init(name: "statsPeriod", value: window.rawValue),
                .init(name: "dataset", value: "spans"),
                .init(name: "sort", value: "-" + TransactionStat.p95Field),
                .init(name: "per_page", value: String(limit))
            ] + scope)
            return try TransactionStat.from(json: data)
        }

        /// Sentry's own duration threshold for a project, in milliseconds.
        ///
        /// Measured: `bioalergia-api` answers `{"threshold":"300","metric":"duration"}`. Using this
        /// instead of a number of our own means the line between "fine" and "slow" is the one the
        /// organization already agreed on, and it moves when they move it.
        ///
        /// The value arrives as a **string**, like `issue.count` does.
        public func transactionThreshold(projectSlug: String) async throws -> Double? {
            let path = "api/0/projects/\(credentials.organization)/\(projectSlug)/transaction-threshold/configure/"
            let data = try await getAtPath(path, [])
            guard
                let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let raw = root["threshold"] as? String,
                let value = Double(raw)
            else { return nil }
            return value
        }

        /// Session replays. See `Replay`: shape from the published schema, none to look at yet.
        public func replays(window: TimeWindow, limit: Int = 10) async throws -> [Replay] {
            struct Envelope: Decodable { let data: [Replay] }
            let data = try await get("replays", [
                .init(name: "statsPeriod", value: window.rawValue),
                .init(name: "per_page", value: String(limit))
            ] + scope)
            return try decode(Envelope.self, data, path: "replays").data
        }

        /// User feedback. See `UserFeedback`: shape from the published schema, none to look at yet.
        public func userFeedback(limit: Int = 10) async throws -> [UserFeedback] {
            try await get([UserFeedback].self, "user-feedback", [
                .init(name: "per_page", value: String(limit))
            ])
        }

        /// The environments that have data. Used to offer a filter only when there is more than one.
        public func environments() async throws -> [String] {
            struct Environment: Decodable { let name: String }
            return try await get([Environment].self, "environments", []).map(\.name)
        }

        /// The organizations this token can reach. Does NOT hang off an organization, hence
        /// `getAtPath`.
        ///
        /// It exists to close a hole in sign-in: the device flow hands back a token and nothing
        /// else. Without this, someone signed in successfully and the app kept saying "not
        /// configured", because `organization` was still empty and no layer reported an error.
        public func organizations() async throws -> [Organization] {
            let data = try await getAtPath("api/0/organizations/", [])
            return try decode([Organization].self, data, path: "organizations")
        }

        // MARK: - Token hygiene

        /// A read-only token CANNOT read the organization's audit log. If this call returns 200 the
        /// token carries write permissions and the widget is running with more power than it needs,
        /// which the UI then says out loud.
        ///
        /// It exists because the first token used here was `sentry-cli`'s — the same one that
        /// uploads sourcemaps and publishes releases — and it read the audit log just fine.
        public func tokenLooksReadOnly() async -> Bool {
            do {
                _ = try await get("audit-logs", [.init(name: "per_page", value: "1")])
                return false
            } catch SentryError.forbidden, SentryError.http(404, _, _) {
                return true
            } catch {
                // A network failure says nothing about the token: no accusations without evidence.
                return true
            }
        }
}
