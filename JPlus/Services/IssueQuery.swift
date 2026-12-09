import Foundation
import Observation

/// The "Load resolved issues" setting for My Issues and space issue lists.
/// Off, those lists ask Jira only for unresolved issues; on, for every issue.
/// Either way, statuses in the Done category start unticked in the list's
/// status filter, since some sites leave done issues unresolved.
enum ResolvedIssues {
    /// App-wide, in `UserDefaults.standard`: read it with `store: .standard`,
    /// since the main window's default store is the account's own.
    static let storageKey = "loadsResolvedIssues"

    /// `base` with `resolution = Unresolved` added unless resolved issues load.
    static func jql(_ base: String, loadsResolved: Bool, orderBy: String) -> String {
        (loadsResolved ? base : "\(base) AND resolution = Unresolved") + " ORDER BY \(orderBy)"
    }
}

/// Drives a paginated JQL result set for a list view.
@Observable
final class IssueQuery {
    /// Target number of issues to pull on the first `run`.
    static let initialPageSize = 200
    static let loadMorePageSize = 50
    /// With `IssueSummary` fields, Jira often returns at most 100 per request even
    /// when `maxResults` is higher; the initial load pages until `initialPageSize`.
    private static let jiraListFieldsPageCap = 100

    private(set) var jql = ""
    private(set) var issues: [IssueSummary] = []
    private(set) var isLoading = false
    private(set) var hasMore = false
    private(set) var errorMessage: String?
    private(set) var hasRun = false

    private var nextPageToken: String?
    private var generation = 0
    /// Asked for with each page, so issues come with their pull requests.
    private var developmentFieldID: String?
    /// For the GraphQL gateway, which has live pull-request summaries.
    private var cloudId: String?
    /// Fetching live pull-request summaries for the pages loaded so far.
    private var pullRequestRefresh: Task<Void, Never>?

    /// Replaces the current results with the first page of `jql`. With
    /// `keepingResults`, the current issues stay listed until that page
    /// arrives, so a list can reload in place instead of flashing empty.
    /// The Development field (`developmentFieldID`) gives each issue a pull
    /// request state right away, but it's a cache Jira often leaves stale;
    /// with `cloudId`, each page's states are then replaced with live ones.
    func run(_ jql: String, using client: JiraClient, keepingResults: Bool = false, developmentFieldID: String? = nil, cloudId: String? = nil) async {
        generation += 1
        let myGeneration = generation
        pullRequestRefresh?.cancel()
        pullRequestRefresh = nil
        self.jql = jql
        self.developmentFieldID = developmentFieldID
        self.cloudId = cloudId
        if !keepingResults { issues = [] }
        nextPageToken = nil
        hasMore = false
        errorMessage = nil
        hasRun = true
        await fetchPage(generation: myGeneration, replacing: true, using: client)
    }

    func loadMore(using client: JiraClient) async {
        guard hasMore, !isLoading else { return }
        await fetchPage(generation: generation, replacing: false, using: client)
    }

    private func fetchPage(generation: Int, replacing: Bool, using client: JiraClient) async {
        isLoading = true
        defer { if generation == self.generation { isLoading = false } }
        do {
            if replacing {
                try await fetchInitialPages(generation: generation, using: client)
            } else {
                let page = try await client.search(
                    jql: jql, maxResults: Self.loadMorePageSize, nextPageToken: nextPageToken,
                    developmentFieldID: developmentFieldID
                )
                guard generation == self.generation else { return }
                issues += page.issues
                nextPageToken = page.nextPageToken
                hasMore = page.nextPageToken != nil && page.isLast != true
                refreshPullRequests(in: page.issues, generation: generation, using: client)
            }
        } catch where error.isCancellation {
            // Not run as far as the screen is concerned: it runs again when it reappears.
            guard generation == self.generation, replacing, issues.isEmpty else { return }
            hasRun = false
        } catch {
            guard generation == self.generation else { return }
            if replacing { issues = [] }
            errorMessage = error.localizedDescription
        }
    }

    private func fetchInitialPages(generation: Int, using client: JiraClient) async throws {
        var accumulated: [IssueSummary] = []
        var token: String?
        var lastIsLast: Bool?

        while accumulated.count < Self.initialPageSize {
            let remaining = Self.initialPageSize - accumulated.count
            let maxResults = min(remaining, Self.jiraListFieldsPageCap)
            let page = try await client.search(jql: jql, maxResults: maxResults, nextPageToken: token, developmentFieldID: developmentFieldID)
            guard generation == self.generation else { return }
            accumulated += page.issues
            token = page.nextPageToken
            lastIsLast = page.isLast
            if page.issues.isEmpty || token == nil || page.isLast == true { break }
        }

        issues = accumulated
        nextPageToken = token
        hasMore = token != nil && lastIsLast != true
        refreshPullRequests(in: accumulated, generation: generation, using: client)
    }

    /// Replaces the pull request states of `page` with live ones, a batch of
    /// issues per request. A batch that fails keeps the Development field's.
    private func refreshPullRequests(in page: [IssueSummary], generation: Int, using client: JiraClient) {
        guard developmentFieldID != nil, let cloudId, !page.isEmpty else { return }
        let keys = page.map(\.key)
        let previous = pullRequestRefresh
        pullRequestRefresh = Task { [weak self] in
            await previous?.value
            for start in stride(from: 0, to: keys.count, by: JiraClient.pullRequestSummaryBatchSize) {
                guard !Task.isCancelled else { return }
                let batch = Array(keys[start..<min(start + JiraClient.pullRequestSummaryBatchSize, keys.count)])
                guard let summaries = try? await client.pullRequestSummaries(keys: batch, cloudId: cloudId) else { continue }
                self?.apply(summaries, generation: generation)
            }
        }
    }

    private func apply(_ summaries: [String: PullRequestSummary?], generation: Int) {
        guard generation == self.generation else { return }
        var updated = issues
        var changed = false
        for index in updated.indices {
            let issue = updated[index]
            guard let summary = summaries[issue.key], issue.fields.pullRequests != summary else { continue }
            var fields = issue.fields
            fields.pullRequests = summary
            updated[index] = IssueSummary(id: issue.id, key: issue.key, fields: fields)
            changed = true
        }
        if changed { issues = updated }
    }
}
