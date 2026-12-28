import Foundation

public enum SentryError: LocalizedError, Sendable {
    case missingCredentials
    case unauthorized
    case forbidden(String)
    case rateLimited(retryAfter: TimeInterval?)
    /// The route and Sentry's own explanation travel with the code. "Sentry answered 400." was
    /// true and useless: a dozen routes are asked and it named none of them.
    case http(Int, path: String, detail: String?)
    case unexpectedResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials:
            "No token yet. Open Settings and sign in, or paste a read-only token."
        case .unauthorized:
            "Sentry rejected the token (401). It may have been revoked or expired."
        case .forbidden(let detail):
            "The token is not allowed to do this: \(detail)"
        case .rateLimited(let wait):
            // It used to say "Retrying in 30s", and nothing retried. The header was read, put in
            // the error, printed, and ignored. Now the cycle honours it and this says what will
            // happen rather than what sounded reassuring.
            wait.map { "Sentry rate-limited this. Not asking again for \(Int($0))s." }
                ?? "Sentry rate-limited this."
        case .http(let code, let path, let detail):
            "Sentry answered \(code) for `\(path.split(separator: "/").last ?? "?")`"
                + (detail.map { ": \($0)" } ?? ".")
        case .unexpectedResponse(let what):
            "Unexpected response from Sentry: \(what)"
        }
    }
}

/// Runs one request so that Sentry refusing it does not take down the ones asked alongside it.
///
/// Only `.http` becomes a value. A 401, a 429 or no network is about every request and not this
/// one, so it still throws and stops the refresh.
public func refusable<T: Sendable>(
    _ request: @Sendable () async throws -> T
) async throws -> Result<T, SentryError> {
    do {
        return .success(try await request())
    } catch let error as SentryError {
        guard case .http = error else { throw error }
        return .failure(error)
    }
}

extension Result where Failure == SentryError {
    /// The value, or `nil` after keeping the first refusal so that somebody reports it.
    public func value(orNote refused: inout SentryError?) -> Success? {
        switch self {
        case .success(let value): return value
        case .failure(let error):
            refused = refused ?? error
            return nil
        }
    }
}

public struct Credentials: Sendable, Equatable {
    public var token: String
    public var organization: String
    public var host: URL

    public init(token: String, organization: String, host: URL = URL(string: "https://sentry.io")!) {
        self.token = token
        self.organization = organization
        self.host = host
    }
}

/// Sentry is about to retire a route we use.
///
/// Sentry publishes a deprecation policy: once a route starts its countdown, its responses
/// carry `X-Sentry-Deprecation-Date` and, when a successor exists,
/// `X-Sentry-Replacement-Endpoint`. Ignoring those headers is how an app finds out about a
/// change on the day it stops working, with an error that never mentions deprecation.
///
/// The headers can be about a parameter and not the route: in December 2026 `events-stats` carried
/// them only for requests that used a legacy dataset, which includes leaving `dataset` out.
public struct DeprecationNotice: Sendable, Equatable {
    public let path: String
    public let date: String
    public let replacement: String?
}

public struct SentryClient: Sendable {
    let credentials: Credentials
    /// `nil` means every project, which is what `project=-1` says to Sentry.
    let projectID: String?
    /// `nil` means every environment. Today the organization this was built for has only
    /// `production`, so nothing is being mixed. The day a `staging` appears, an unfiltered count
    /// silently folds it in, which is the kind of wrong number nobody notices.
    let environment: String?
    /// The order every issue list is asked for in.
    let sort: IssueSort
    let session: URLSession
    /// Called when a response carries Sentry's deprecation headers.
    private let onDeprecation: (@Sendable (DeprecationNotice) -> Void)?

    public init(
        credentials: Credentials,
        projectID: String? = nil,
        environment: String? = nil,
        sort: IssueSort = .lastSeen,
        session: URLSession? = nil,
        onDeprecation: (@Sendable (DeprecationNotice) -> Void)? = nil
    ) {
        self.credentials = credentials
        self.projectID = projectID
        self.environment = environment
        self.sort = sort
        self.onDeprecation = onDeprecation
        if let session {
            self.session = session
        } else {
            let conf = URLSessionConfiguration.ephemeral
            // Ephemeral on purpose: no disk cache, no cookies, no stored credentials. Issue
            // titles can carry business data and have no business being written anywhere.
            conf.httpShouldSetCookies = false
            conf.httpCookieAcceptPolicy = .never
            conf.urlCache = nil
            conf.requestCachePolicy = .reloadIgnoringLocalCacheData
            conf.timeoutIntervalForRequest = 20
            // `waitsForConnectivity` is FALSE on purpose, and this came from reading the docs
            // rather than watching it fail: when true, a request with no network does not fail,
            // it waits until `timeoutIntervalForResource`, whose default is SEVEN DAYS. On a
            // five-minute poll that means tasks piling up in silence and a panel that never
            // says the network is down. Failing fast is right here: the next cycle retries in
            // minutes.
            conf.waitsForConnectivity = false
            conf.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: conf)
        }
    }

    // MARK: - Decoding

    /// Sentry mixes two ISO-8601 formats in the SAME response: an issue's `lastSeen` arrives as
    /// `2026-08-22T18:09:56Z` and a release's `dateCreated` as `2026-08-22T18:15:40.781127Z`.
    /// Plain `.iso8601` blows up on the second, `.withFractionalSeconds` blows up on the first.
    /// Hence both are tried.
    static let decoder: JSONDecoder = {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let withoutFraction = ISO8601DateFormatter()
        withoutFraction.formatOptions = [.withInternetDateTime]

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { inner in
            let text = try inner.singleValueContainer().decode(String.self)
            if let date = withFraction.date(from: text) ?? withoutFraction.date(from: text) {
                return date
            }
            throw DecodingError.dataCorrupted(
                .init(codingPath: inner.codingPath, debugDescription: "not an ISO-8601 date: \(text)")
            )
        }
        return decoder
    }()

    // MARK: - Transport

    func get(_ path: String, _ query: [URLQueryItem]) async throws -> Data {
        guard !credentials.organization.isEmpty else { throw SentryError.missingCredentials }
        let full = "api/0/organizations/\(credentials.organization)/\(path)/"
        return try await getAtPath(full, query)
    }

    /// Same as `get`, but with the full path: some endpoints do NOT hang off an organization,
    /// and `organizations/` is exactly the one needed to find out which organization it is.
    func getAtPath(_ path: String, _ query: [URLQueryItem]) async throws -> Data {
        guard !credentials.token.isEmpty else { throw SentryError.missingCredentials }
        // The trailing slash is NOT cosmetic: `…/projects` without it returns a flat 404, with
        // no redirect (measured against sentry.io). `appendingPathComponent` keeps it; replacing
        // this line with something that drops it breaks the whole app with an error that never
        // mentions slashes.
        var components = URLComponents(
            url: credentials.host.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )!
        // Only when there is something: assigning an empty array leaves the URL ending in a
        // bare `?` (`…/organizations/?`). Sentry tolerates it, but it is junk that later shows
        // up in someone else's logs and in any URL comparison.
        if !query.isEmpty {
            components.queryItems = query
            // `URLComponents` leaves `+` alone and Sentry reads it as a space, so searching for
            // "C++" would look for "C  ".
            components.percentEncodedQuery = components.percentEncodedQuery?.replacing("+", with: "%2B")
        }

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        // URLSession negotiates gzip on its own and Sentry honours it (measured: the issues
        // response arrives compressed). There is no ETag on any route of the API, so there is
        // no conditional revalidation to exploit: staying light means asking for little.
        request.setValue("centinela", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SentryError.unexpectedResponse("response without an HTTP status")
        }
        if let notice = Self.deprecation(in: http, path: path) { onDeprecation?(notice) }
        switch http.statusCode {
        case 200...299:
            return data
        case 401:
            throw SentryError.unauthorized
        case 403:
            throw SentryError.forbidden(Self.detail(in: data) ?? "403")
        case 429:
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw SentryError.rateLimited(retryAfter: wait)
        default:
            throw SentryError.http(http.statusCode, path: path, detail: Self.detail(in: data))
        }
    }

    /// Sentry explains most errors under `detail`, and a brownout's 410 under `message`.
    private static func detail(in data: Data) -> String? {
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return root?["detail"] as? String ?? root?["message"] as? String
    }

    func get<T: Decodable>(_ type: T.Type, _ path: String, _ query: [URLQueryItem]) async throws -> T {
        try decode(type, try await get(path, query), path: path)
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data, path: String) throws -> T {
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw SentryError.unexpectedResponse("\(path): \(error)")
        }
    }

    /// Reads Sentry's deprecation-policy headers. `internal` so the suite can exercise it
    /// without going to the network.
    static func deprecation(in http: HTTPURLResponse, path: String) -> DeprecationNotice? {
        guard let date = http.value(forHTTPHeaderField: "X-Sentry-Deprecation-Date") else { return nil }
        return DeprecationNotice(
            path: path,
            date: date,
            replacement: http.value(forHTTPHeaderField: "X-Sentry-Replacement-Endpoint")
        )
    }

    // The members below are `internal` rather than `private` because the queries live in
    // `SentryQueries.swift`, and `private` does not reach across files even inside one type.
    // Nothing here leaves the module.

    /// Project and environment, in one place. Every query goes through here so none of them can
    /// quietly ignore the filter the user chose.
    var scope: [URLQueryItem] {
        var items = [URLQueryItem(name: "project", value: projectID ?? "-1")]
        if let environment { items.append(.init(name: "environment", value: environment)) }
        return items
    }

}

public enum TimeWindow: String, CaseIterable, Sendable {
    case oneHour = "1h"
    case sixHours = "6h"
    case twentyFourHours = "24h"
    case sevenDays = "7d"
    case fourteenDays = "14d"

    public var label: String {
        switch self {
        case .oneHour: "1 hour"
        case .sixHours: "6 hours"
        case .twentyFourHours: "24 hours"
        case .sevenDays: "7 days"
        case .fourteenDays: "14 days"
        }
    }
}

/// What the menu-bar number counts.
///
/// Error *events* (`events-timeseries`, all issue statuses) read next to the panel's issue list as if
/// they were the same quantity: 147 events across 3 unresolved issues invites the reading that 144
/// are missing. They are different questions — one counts occurrences, the other open issue groups
/// — so this lets the number answer the one the reader means.
///
/// `.errorEvents` is the default because it rides the cheap series the cycle already fetches
/// (1685 B), keeping a fresh install off the periodic issue-list read that AGENTS.md keeps out of
/// the cheap cycle. Every other case adds one issue-list read per cycle, so choosing one is opting
/// into that traffic knowingly — and it persists once chosen.
public enum BadgeMetric: String, CaseIterable, Sendable {
    case errorEvents
    case unresolved
    case assignedToMe
    case new
    case escalating
    case regressed

    /// For the Settings picker.
    public var label: String {
        switch self {
        case .errorEvents: "Error events"
        case .unresolved: "Unresolved issues"
        case .assignedToMe: "Issues assigned to me"
        case .new: "New issues"
        case .escalating: "Escalating issues"
        case .regressed: "Regressed issues"
        }
    }

    /// The singular noun for the panel header. The head is the LAST word on purpose: the header
    /// pluralizes by appending "s".
    public var noun: String {
        switch self {
        case .errorEvents: "error"
        case .unresolved: "unresolved issue"
        case .assignedToMe: "assigned issue"
        case .new: "new issue"
        case .escalating: "escalating issue"
        case .regressed: "regressed issue"
        }
    }
}
