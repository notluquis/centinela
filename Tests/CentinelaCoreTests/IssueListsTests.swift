import Foundation
import Testing

@testable import CentinelaCore

@Suite("Sorting, search and replays")
struct IssueListsTests {
    private func client(_ session: URLSession, sort: IssueSort = .lastSeen) -> SentryClient {
        SentryClient(
            credentials: Credentials(
                token: "t", organization: "example", host: URL(string: "https://sentry.example")!
            ),
            sort: sort, session: session
        )
    }

    private func issue(_ shortId: String) -> String {
        """
        [{"id":"41","shortId":"\(shortId)","title":"TypeError: x","culprit":"",
          "permalink":"https://example.sentry.io/issues/41/","lastSeen":"2026-08-22T18:09:56Z",
          "count":"3","project":{"id":"1","slug":"example-api","name":"example-api"}}]
        """
    }

    /// The query as Sentry reads it, where a bare `+` is a space.
    private func asked(_ session: URLSession, _ index: Int = 0) throws -> [String: String] {
        let path = try #require(StubServer.requests(session).dropFirst(index).first?.path)
        let query = try #require(path.split(separator: "?", maxSplits: 1).last)
        return Dictionary(uniqueKeysWithValues: query.split(separator: "&").map {
            let pair = $0.split(separator: "=", maxSplits: 1).map(String.init)
            let value = pair.count > 1 ? pair[1].replacing("+", with: " ").removingPercentEncoding : nil
            return (pair[0], value ?? "")
        })
    }

    @Test("Sentry is asked to sort", arguments: [
        (IssueSort.lastSeen, "date"), (.firstSeen, "new"), (.events, "freq"), (.users, "user")
    ])
    func sorting(sort: IssueSort, expected: String) async throws {
        let session = StubServer.session()
        StubServer.enqueue(session, "/issues/", "[]")
        _ = try await client(session, sort: sort).unresolvedIssues(window: .twentyFourHours)
        #expect(try asked(session)["sort"] == expected)
    }

    @Test("A search stays inside its filter", arguments: [
        (IssueFilter.unresolved, #"is:unresolved title:"*timed out*""#),
        (.archived, #"is:archived title:"*timed out*""#),
        (.all, #"title:"*timed out*""#)
    ])
    func searchInFilter(filter: IssueFilter, expected: String) async throws {
        let session = StubServer.session()
        StubServer.enqueue(session, "/issues/", "[]")
        _ = try await client(session).search("timed out", in: filter)
        #expect(try asked(session)["query"] == expected)
    }

    /// Titles are what gets pasted, and they are full of what Sentry's search syntax reads as
    /// something else.
    @Test("What was typed is searched for literally", arguments: [
        ("TypeError: x is undefined", #"title:"*TypeError: x is undefined*""#),
        (#"no "id" given"#, #"title:"*no \"id\" given*""#),
        (#"a\b"#, #"title:"*a\\b*""#),
        ("2 * 3", #"title:"*2 \* 3*""#),
        ("C++ & more", #"title:"*C++ & more*""#)
    ])
    func literal(text: String, expected: String) async throws {
        let session = StubServer.session()
        StubServer.enqueue(session, "/issues/", "[]")
        _ = try await client(session).search(text, in: .all)
        #expect(try asked(session)["query"] == expected)
    }

    @Test("An id finds its issue whatever the filter, and in any case")
    func idLookup() async throws {
        let session = StubServer.session()
        StubServer.enqueue(session, "/issues/", issue("EXAMPLE-API-41"))
        let found = try await client(session).search("example-api-41", in: .archived)
        #expect(found.map(\.shortId) == ["EXAMPLE-API-41"])
        #expect(StubServer.requests(session).count == 1)
        let sent = try asked(session)
        #expect(sent["query"] == "example-api-41")
        #expect(sent["shortIdLookup"] == "1")
    }

    /// `not-found` has the shape of an id. Sentry then searches it as text, in every state.
    @Test("A word that only looks like an id is searched for as text")
    func notAnID() async throws {
        let session = StubServer.session()
        StubServer.enqueue(session, "/issues/", issue("EXAMPLE-API-41"))
        StubServer.enqueue(session, "/issues/", "[]")
        let found = try await client(session).search("not-found", in: .unresolved)
        #expect(found.isEmpty)
        #expect(try asked(session, 1)["query"] == #"is:unresolved title:"*not-found*""#)
    }

    @Test("Replay counts name their data source")
    func replayCounts() async throws {
        let session = StubServer.session()
        StubServer.enqueue(session, "/replay-count/", #"{"41":2,"42":0}"#)
        let counts = try await client(session).replayCounts(issueIDs: ["41", "42"], window: .sevenDays)
        #expect(counts == ["41": 2, "42": 0])
        let sent = try asked(session)
        #expect(sent["data_source"] == "errors", "left out it means the dataset Sentry is removing")
        #expect(sent["query"] == "issue.id:[41,42]")
        #expect(sent["project"] == "-1")
    }

    @Test("Replay links lead to Sentry's pages")
    func replayLinks() throws {
        let replay = try JSONDecoder().decode(Replay.self, from: Data(#"{"id":"abc"}"#.utf8))
        let page = replay.page(on: URL(string: "https://sentry.io")!, organization: "example")
        #expect(page.absoluteString == "https://sentry.io/organizations/example/replays/abc/")
        let issues = try SentryClient.decoder.decode([SentryIssue].self, from: Data(issue("A-1").utf8))
        #expect(issues.first?.replaysPage.absoluteString == "https://example.sentry.io/issues/41/replays/")
    }
}

@Suite("Quiet hours")
struct QuietHoursTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private func at(_ hour: Int, _ minute: Int = 0, day: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 6, day: day, hour: hour, minute: minute))!
    }

    @Test("The hours can cross midnight, and the end is outside", arguments: [
        (22, 8, 21, 59, false), (22, 8, 22, 0, true), (22, 8, 3, 0, true), (22, 8, 7, 59, true), (22, 8, 8, 0, false),
        (13, 14, 12, 59, false), (13, 14, 13, 30, true), (13, 14, 14, 0, false), (9, 9, 9, 0, false)
    ])
    func contains(from: Int, until: Int, hour: Int, minute: Int, expected: Bool) {
        let hours = QuietHours(isOn: true, start: from * 60, end: until * 60)
        #expect(hours.contains(at(hour, minute), calendar: calendar) == expected)
    }

    @Test("Off means off")
    func off() {
        let hours = QuietHours(isOn: false, start: 0, end: 1439)
        #expect(!hours.contains(at(12), calendar: calendar))
        #expect(hours.nextChange(after: at(12), calendar: calendar) == nil)
    }

    @Test("It wakes up at the nearest edge")
    func nextChange() {
        let hours = QuietHours(isOn: true, start: 22 * 60 + 30, end: 8 * 60)
        #expect(hours.nextChange(after: at(12), calendar: calendar) == at(22, 30))
        #expect(hours.nextChange(after: at(23), calendar: calendar) == at(8, day: 11))
        #expect(hours.nextChange(after: at(22, 30), calendar: calendar) == at(8, day: 11))
    }
}
