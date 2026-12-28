import Foundation

/// The deep link that opens Claude Code on an issue (`claude-cli://open`, documented at
/// https://code.claude.com/docs/en/deep-links). It fills the prompt in and does not send it.
public enum ClaudeCode {
    /// The prompt carries the short id and the link, and NOT the title or the culprit. Those come
    /// from whatever threw the error, which can be a stranger's request, and text a stranger wrote
    /// does not belong in a prompt for an agent that runs commands.
    public static func link(for issue: SentryIssue, repository: String?) -> URL? {
        var components = URLComponents()
        components.scheme = "claude-cli"
        components.host = "open"
        let prompt = """
        Investigate Sentry issue \(issue.shortId): \(issue.permalink.absoluteString)
        Find the cause in this repository and explain it before changing anything.
        """
        components.queryItems = [URLQueryItem(name: "q", value: prompt)]
        // Without a usable repository Claude Code opens in the home directory, by its own rules.
        if let repository, isRepository(repository) {
            components.queryItems?.append(URLQueryItem(name: "repo", value: repository))
        }
        return components.url
    }

    /// GitHub's `owner/name`, which is the only form the link accepts.
    public static func isRepository(_ text: String) -> Bool {
        text.wholeMatch(of: #/[A-Za-z0-9-]+/[A-Za-z0-9._-]+/#) != nil
    }
}
