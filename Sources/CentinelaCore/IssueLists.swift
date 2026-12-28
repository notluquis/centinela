import Foundation

/// Which issues to show. All of them are the same route with a different search query.
public enum IssueFilter: String, CaseIterable, Identifiable, Sendable {
    case unresolved
    case assignedToMe
    case new
    case escalating
    case regressed
    case resolved
    case archived
    case all

    public var id: Self { self }

    public var label: String {
        switch self {
        case .unresolved: "Unresolved"
        case .assignedToMe: "Assigned to me"
        case .new: "New"
        case .escalating: "Escalating"
        case .regressed: "Regressed"
        case .resolved: "Resolved"
        case .archived: "Archived"
        case .all: "All"
        }
    }

    /// The Sentry search behind the filter. Here once, so a list and a search inside that list
    /// cannot end up asking for different things.
    var query: String {
        switch self {
        case .unresolved: "is:unresolved"
        case .assignedToMe: "is:unresolved assigned:me"
        case .new: "is:unresolved is:new"
        case .escalating: "is:unresolved is:escalating"
        case .regressed: "is:unresolved is:regressed"
        case .resolved: "is:resolved"
        // Sentry renamed "ignored" to "archived".
        case .archived: "is:archived"
        // The route defaults to `is:unresolved` when the query is left out, so "all" is an
        // explicit empty one.
        case .all: ""
        }
    }
}

/// The order of the issue lists. The raw values are Sentry's, and Sentry does the sorting: the
/// lists are cut at a limit, so sorting what arrived would put the busiest of the *latest*
/// fifteen on top and call it the busiest.
public enum IssueSort: String, CaseIterable, Sendable {
    case lastSeen = "date"
    case firstSeen = "new"
    case events = "freq"
    case users = "user"

    public var label: String {
        switch self {
        case .lastSeen: "Last seen"
        case .firstSeen: "First seen"
        case .events: "Events"
        case .users: "People"
        }
    }
}

extension SentryClient {
    /// Issues whose title holds `text`, inside `filter`, or the one issue `text` is the id of.
    ///
    /// It asks Sentry rather than filtering the rows on screen, which are only the first few of
    /// each list: "nothing found" has to mean that there is nothing.
    public func search(_ text: String, in filter: IssueFilter, limit: Int = 15) async throws -> [SentryIssue] {
        // An id names one issue whatever its state, so the filter does not apply to it. Sentry
        // falls back to a plain text search when the id does not exist, hence the comparison.
        if text.wholeMatch(of: #/[A-Za-z0-9_-]+-[A-Za-z0-9]+/#) != nil {
            let found = try await issues(
                matching: text, window: .fourteenDays, limit: 1, extra: [.init(name: "shortIdLookup", value: "1")]
            )
            if let issue = found.first, issue.shortId.caseInsensitiveCompare(text) == .orderedSame { return [issue] }
        }
        return try await issues(
            matching: [filter.query, Self.titled(text)].filter { !$0.isEmpty }.joined(separator: " "),
            window: .fourteenDays, limit: limit
        )
    }

    /// The `title` field, and not the bare text: that one only looks at the message, so pasting a
    /// title whole ("TypeError: x is undefined") found nothing, measured on 2026-12-28. Unquoted it
    /// is worse, a 400: to Sentry it is a filter on a field called `TypeError`.
    static func titled(_ text: String) -> String {
        let literal = ["\\", "\"", "*"].reduce(text) { $0.replacing($1, with: "\\" + $1) }
        return "title:\"*\(literal)*\""
    }

    /// How many replays each of these issues has, by issue id. Issues with none may be missing.
    ///
    /// `data_source` is explicit for the reason `dataset` is in `errorSeries`: left out it means
    /// `discover`, which Sentry is removing.
    public func replayCounts(issueIDs: [String], window: TimeWindow) async throws -> [String: Int] {
        guard !issueIDs.isEmpty else { return [:] }
        return try await get([String: Int].self, "replay-count", [
            .init(name: "query", value: "issue.id:[\(issueIDs.joined(separator: ","))]"),
            .init(name: "data_source", value: "errors"),
            .init(name: "statsPeriod", value: window.rawValue)
        ] + scope)
    }
}
