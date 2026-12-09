import Foundation

enum JiraError: LocalizedError {
    case invalidResponse
    case unauthorized
    case forbidden
    case notFound
    case http(status: Int, message: String?)
    case decoding(Error)
    case network(Error)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Jira returned an unexpected response."
        case .unauthorized:
            return "Jira rejected the credentials. Check the email and API token."
        case .forbidden:
            return "This account doesn't have permission to access that resource."
        case .notFound:
            return "Not found. Check the site address."
        case .http(let status, let message):
            return message.map { "Jira error \(status): \($0)" } ?? "Jira error \(status)."
        case .decoding:
            return "Couldn't read Jira's response."
        case .network(let error):
            return error.localizedDescription
        }
    }
}

extension Error {
    /// A request stopped because whatever asked for it went away, such as a
    /// screen sliding off before its data arrived. Not a failure to show:
    /// the screen loads again when it comes back.
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if (self as? URLError)?.code == .cancelled { return true }
        if case .network(let underlying)? = self as? JiraError { return underlying.isCancellation }
        return false
    }
}

/// Thin, stateless REST client for Jira Cloud (`/rest/api/3`).
/// One instance per signed-in account; construct a new one on sign-in.
struct JiraClient: Sendable {
    let credentials: JiraCredentials
    private let session: URLSession
    private let decoder: JSONDecoder

    /// Without a session, the demo site's requests go to `DemoServer` and
    /// everyone else's to the network.
    init(credentials: JiraCredentials, session: URLSession? = nil) {
        self.credentials = credentials
        self.session = session ?? (credentials.isDemo ? DemoSite.urlSession : .shared)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = JiraDateParser.parse(raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unrecognized date: \(raw)")
            }
            return date
        }
        self.decoder = decoder
    }

    // MARK: - Endpoints

    /// Validates credentials and returns the current user.
    func myself() async throws -> JiraUser {
        try await get("/rest/api/3/myself")
    }

    /// Fetches one issue by key, e.g. "VPE-5555".
    func issue(key: String) async throws -> JiraIssue {
        try await get(
            "/rest/api/3/issue/\(key)",
            query: [URLQueryItem(name: "fields", value: JiraIssue.requestedFields.joined(separator: ","))]
        )
    }

    /// Runs a JQL query. Pass the previous page's `nextPageToken` to continue,
    /// and the Development field's id to have each issue's pull requests.
    func search(jql: String, maxResults: Int = 50, nextPageToken: String? = nil, developmentFieldID: String? = nil) async throws -> IssueSearchPage {
        let fields = IssueSummary.requestedFields + [developmentFieldID].compactMap { $0 }
        var query = [
            URLQueryItem(name: "jql", value: jql),
            URLQueryItem(name: "fields", value: fields.joined(separator: ",")),
            URLQueryItem(name: "maxResults", value: String(maxResults)),
        ]
        if let nextPageToken {
            query.append(URLQueryItem(name: "nextPageToken", value: nextPageToken))
        }
        return try await get("/rest/api/3/search/jql", query: query)
    }

    /// An issue's sub-tasks, or an epic's child issues, in rank order.
    func childIssues(of key: String) async throws -> IssueSearchPage {
        try await search(jql: Self.childIssuesJQL(of: key), maxResults: 100)
    }

    /// The query behind `childIssues(of:)`, also used to open the full list in Jira.
    static func childIssuesJQL(of key: String) -> String {
        "parent = \(key) ORDER BY rank ASC"
    }

    /// Runs a JQL query returning the given fields, decoded as `Issue`.
    func search<Issue: Decodable>(jql: String, fields: [String], maxResults: Int = 50, nextPageToken: String? = nil) async throws -> SearchPage<Issue> {
        var query = [
            URLQueryItem(name: "jql", value: jql),
            URLQueryItem(name: "fields", value: fields.joined(separator: ",")),
            URLQueryItem(name: "maxResults", value: String(maxResults)),
        ]
        if let nextPageToken {
            query.append(URLQueryItem(name: "nextPageToken", value: nextPageToken))
        }
        return try await get("/rest/api/3/search/jql", query: query)
    }

    /// Every comment on an issue, oldest first.
    func allComments(issueKey: String) async throws -> [JiraIssue.Comment] {
        struct Page: Decodable {
            let comments: [JiraIssue.Comment]
            let startAt: Int
            let total: Int
        }
        var all: [JiraIssue.Comment] = []
        var startAt = 0
        repeat {
            let page: Page = try await get("/rest/api/3/issue/\(issueKey)/comment", query: [
                URLQueryItem(name: "startAt", value: String(startAt)),
                URLQueryItem(name: "maxResults", value: "100"),
            ])
            all += page.comments
            startAt += page.comments.count
            if page.comments.isEmpty || startAt >= page.total { break }
        } while true
        return all
    }

    /// Jira's fast estimate of how many issues match.
    func approximateCount(jql: String) async throws -> Int {
        struct Count: Decodable { let count: Int }
        let result: Count = try await post("/rest/api/3/search/approximate-count", json: ["jql": jql])
        return result.count
    }

    /// Creation date of the oldest visible issue.
    func earliestCreated() async throws -> Date? {
        struct Created: Decodable, Sendable {
            let fields: Fields
            struct Fields: Decodable, Sendable { let created: Date }
        }
        let page: SearchPage<Created> = try await search(jql: "created is not EMPTY ORDER BY created ASC", fields: ["created"], maxResults: 1)
        return page.issues.first?.fields.created
    }

    /// Every status on the site, across all workflows.
    func statuses() async throws -> [JiraIssue.Status] {
        try await get("/rest/api/3/status")
    }

    /// All projects visible to the user, ordered by name.
    func projects() async throws -> [JiraProject] {
        var all: [JiraProject] = []
        var startAt = 0
        while all.count < 2000 {
            let page: ProjectPage = try await get("/rest/api/3/project/search", query: [
                URLQueryItem(name: "orderBy", value: "name"),
                URLQueryItem(name: "startAt", value: String(startAt)),
                URLQueryItem(name: "maxResults", value: "100"),
            ])
            all += page.values
            startAt += page.values.count
            if page.isLast || page.values.isEmpty { break }
        }
        return all
    }

    /// All versions of a project, newest first, with per-status issue counts.
    func versions(projectKey: String) async throws -> [JiraVersion] {
        var all: [JiraVersion] = []
        var startAt = 0
        while all.count < 2000 {
            let page: VersionPage = try await get("/rest/api/3/project/\(projectKey)/version", query: [
                URLQueryItem(name: "orderBy", value: "-sequence"),
                URLQueryItem(name: "expand", value: "issuesstatus"),
                URLQueryItem(name: "startAt", value: String(startAt)),
                URLQueryItem(name: "maxResults", value: "50"),
            ])
            all += page.values
            startAt += page.values.count
            if page.isLast || page.values.isEmpty { break }
        }
        return all
    }

    /// Every version of a project in one response, without issue counts.
    func versionsWithoutCounts(projectKey: String) async throws -> [JiraVersion] {
        try await get("/rest/api/3/project/\(projectKey)/versions")
    }

    /// Adds or removes one fix version, leaving the issue's others as they are,
    /// so concurrent changes to different versions can't undo each other.
    func setFixVersion(id versionID: String, included: Bool, onIssue key: String) async throws {
        try await put("/rest/api/3/issue/\(key)", json: [
            "update": ["fixVersions": [[included ? "add" : "remove": ["id": versionID]]]],
        ])
    }

    /// Every component of a project.
    func components(projectKey: String) async throws -> [JiraComponent] {
        try await get("/rest/api/3/project/\(projectKey)/components")
    }

    /// Adds or removes one component by name, leaving the issue's others as
    /// they are, so concurrent changes to different components can't undo each other.
    func setComponent(named name: String, included: Bool, onIssue key: String) async throws {
        try await put("/rest/api/3/issue/\(key)", json: [
            "update": ["components": [[included ? "add" : "remove": ["name": name]]]],
        ])
    }

    /// Renames an issue.
    func setSummary(_ summary: String, onIssue key: String) async throws {
        try await put("/rest/api/3/issue/\(key)", json: ["fields": ["summary": summary]])
    }

    /// Puts an issue under another, or takes it out from under its parent
    /// when `parentKey` is nil. Jira can accept an edit without making it
    /// (when the field isn't on the edit screen), so the issue is read back.
    func setParent(key parentKey: String?, onIssue key: String) async throws {
        let parent: [String: Any] = parentKey.map { ["key": $0] } ?? ["id": NSNull()]
        try await put("/rest/api/3/issue/\(key)", json: ["fields": ["parent": parent]])
        struct Check: Decodable {
            let fields: Fields
            struct Fields: Decodable { let parent: JiraIssue.IssueRef? }
        }
        let check: Check = try await get("/rest/api/3/issue/\(key)", query: [URLQueryItem(name: "fields", value: "parent")])
        guard check.fields.parent?.key.uppercased() == parentKey?.uppercased() else {
            throw JiraError.http(status: 200, message: parentKey == nil
                ? "Jira didn't remove the parent. The Parent field may not be on this issue's edit screen."
                : "Jira didn't change the parent. The Parent field may not be on this issue's edit screen.")
        }
    }

    /// Makes an issue a sub-task of `parentKey`, or moves a sub-task to
    /// another parent. An ordinary edit can't change an issue's level, so
    /// this uses Jira's bulk move, which runs as a task; it waits for the
    /// task, then reads the issue back to check the move happened.
    func makeSubtask(_ key: String, of parentKey: String, projectKey: String, subtaskTypeID: String) async throws {
        struct Submitted: Decodable { let taskId: String }
        let submitted: Submitted = try await post("/rest/api/3/bulk/issues/move", json: [
            "sendBulkNotification": true,
            "targetToSourcesMapping": [
                "\(projectKey),\(subtaskTypeID),\(parentKey)": [
                    "issueIdsOrKeys": [key],
                    // Fill required fields and map the status as Jira's own Move would.
                    "inferFieldDefaults": true,
                    "inferStatusDefaults": true,
                    "inferSubtaskTypeDefault": true,
                    // True fails with a 500 on sites with classification levels.
                    "inferClassificationDefaults": false,
                ] as [String: Any],
            ],
        ])
        let failures = try await waitForBulkTask(submitted.taskId)

        struct Check: Decodable {
            let fields: Fields
            struct Fields: Decodable { let parent: JiraIssue.IssueRef? }
        }
        let check: Check = try await get("/rest/api/3/issue/\(key)", query: [URLQueryItem(name: "fields", value: "parent")])
        guard check.fields.parent?.key.uppercased() == parentKey.uppercased() else {
            throw JiraError.http(status: 200, message: failures.isEmpty
                ? "Jira didn't move \(key) under \(parentKey)."
                : failures.joined(separator: " "))
        }
    }

    /// Waits for a bulk operation to finish, returning Jira's reasons for
    /// any issue it couldn't change. Throws if the task fails or runs long.
    private func waitForBulkTask(_ taskID: String) async throws -> [String] {
        struct Progress: Decodable {
            let status: String
            let failures: [String]

            enum CodingKeys: String, CodingKey { case status, failedAccessibleIssues }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                status = try container.decode(String.self, forKey: .status)
                // Issue id to its error messages; read loosely, as only the text matters.
                let failed = (try? container.decodeIfPresent([String: [String]].self, forKey: .failedAccessibleIssues)) ?? nil
                failures = failed?.values.flatMap { $0 } ?? []
            }
        }
        for _ in 0..<60 {
            let progress: Progress = try await get("/rest/api/3/bulk/queue/\(taskID)")
            switch progress.status {
            case "COMPLETE":
                return progress.failures
            case "FAILED", "DEAD", "CANCELLED", "CANCEL_REQUESTED":
                throw JiraError.http(status: 200, message: progress.failures.isEmpty
                    ? "Jira couldn't move the issue." : progress.failures.joined(separator: " "))
            default:
                try await Task.sleep(for: .seconds(1))
            }
        }
        throw JiraError.http(status: 200, message: "Jira is still moving the issue. Refresh in a minute to see it.")
    }

    /// Assigns an issue, or unassigns it when `accountID` is nil.
    func setAssignee(accountID: String?, onIssue key: String) async throws {
        try await put("/rest/api/3/issue/\(key)/assignee", json: ["accountId": accountID ?? NSNull()])
    }

    /// Changes an issue's reporter. Needs the Modify Reporter permission.
    func setReporter(accountID: String, onIssue key: String) async throws {
        try await put("/rest/api/3/issue/\(key)", json: ["fields": ["reporter": ["accountId": accountID]]])
    }

    /// The priorities this issue can be given, in the site's order, or nil
    /// if the issue's edit screen doesn't include Priority.
    func allowedPriorities(issueKey: String) async throws -> [JiraIssue.Priority]? {
        struct EditMeta: Decodable {
            let fields: Fields
            struct Fields: Decodable { let priority: Field? }
            struct Field: Decodable { let allowedValues: [JiraIssue.Priority]? }
        }
        let meta: EditMeta = try await get("/rest/api/3/issue/\(issueKey)/editmeta")
        return meta.fields.priority?.allowedValues
    }

    /// Changes an issue's priority.
    func setPriority(id priorityID: String, onIssue key: String) async throws {
        try await put("/rest/api/3/issue/\(key)", json: ["fields": ["priority": ["id": priorityID]]])
    }

    /// The id of the site's Team field, such as "customfield_10001", or nil
    /// if the site has none. It is a custom field, so the id isn't fixed.
    func teamFieldID() async throws -> String? {
        struct Field: Decodable {
            let id: String
            let schema: Schema?
            struct Schema: Decodable { let custom: String? }
        }
        let fields: [Field] = try await get("/rest/api/3/field")
        return fields.first { $0.schema?.custom == "com.atlassian.jira.plugin.system.customfieldtypes:atlassian-team" }?.id
    }

    /// The id of the site's Development field (linked branches and pull
    /// requests), such as "customfield_10000", or nil if the site has none.
    func developmentFieldID() async throws -> String? {
        struct Field: Decodable {
            let id: String
            let schema: Schema?
            struct Schema: Decodable { let custom: String? }
        }
        let fields: [Field] = try await get("/rest/api/3/field")
        return fields.first { $0.schema?.custom?.hasSuffix(":devsummarycf") == true }?.id
    }

    /// The team an issue is given to in its Team field, if any.
    func team(onIssue key: String, fieldID: String) async throws -> JiraTeam? {
        struct Response: Decodable { let fields: [String: JiraTeam?] }
        let response: Response = try await get(
            "/rest/api/3/issue/\(key)",
            query: [URLQueryItem(name: "fields", value: fieldID)]
        )
        return response.fields[fieldID] ?? nil
    }

    /// Sets an issue's Team field, or clears it when `teamID` is nil.
    func setTeam(id teamID: String?, fieldID: String, onIssue key: String) async throws {
        let value: Any = teamID ?? NSNull()
        try await put("/rest/api/3/issue/\(key)", json: ["fields": [fieldID: value]])
    }

    /// People who can be assigned the issue, matching `query` by name or email.
    func assignableUsers(issueKey: String, query: String) async throws -> [JiraUser] {
        try await get("/rest/api/3/user/assignable/search", query: [
            URLQueryItem(name: "issueKey", value: issueKey),
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "maxResults", value: "20"),
        ])
    }

    /// Active people on the site matching `query`, leaving out apps and bots.
    func users(matching query: String) async throws -> [JiraUser] {
        let users: [JiraUser] = try await get("/rest/api/3/user/search", query: [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "maxResults", value: "20"),
        ])
        return users.filter { ($0.accountType ?? "atlassian") == "atlassian" && $0.active != false }
    }

    /// The people with these account ids, e.g. the authors of Confluence
    /// comments, which name only the id. Ids with no one behind them are left out.
    func users(accountIDs: [String]) async throws -> [JiraUser] {
        struct Page: Decodable { let values: [JiraUser] }
        let page: Page = try await get("/rest/api/3/user/bulk", query: accountIDs.map { URLQueryItem(name: "accountId", value: $0) } + [
            URLQueryItem(name: "maxResults", value: String(max(accountIDs.count, 1))),
        ])
        return page.values
    }

    /// The moves the workflow allows from the issue's current status.
    func transitions(issueKey: String) async throws -> [JiraTransition] {
        struct Response: Decodable { let transitions: [JiraTransition] }
        let response: Response = try await get("/rest/api/3/issue/\(issueKey)/transitions")
        return response.transitions
    }

    /// Moves an issue to another status.
    func transition(issueKey: String, transitionID: String) async throws {
        var request = makeRequest(path: "/rest/api/3/issue/\(issueKey)/transitions", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["transition": ["id": transitionID]])
        _ = try await sendData(request)
    }

    /// The description as Jira wiki markup. API v2 converts to and from ADF on
    /// the server, keeping images, tables, links and mentions through a
    /// plain-text edit, which a local ADF conversion would lose.
    func descriptionWikiMarkup(issueKey: String) async throws -> String {
        struct Response: Decodable {
            let fields: Fields
            struct Fields: Decodable { let description: String? }
        }
        let response: Response = try await get(
            "/rest/api/2/issue/\(issueKey)",
            query: [URLQueryItem(name: "fields", value: "description")]
        )
        return response.fields.description ?? ""
    }

    /// Replaces the description with wiki markup; empty text clears it.
    func setDescription(wikiMarkup: String, onIssue key: String) async throws {
        let trimmed = wikiMarkup.trimmingCharacters(in: .whitespacesAndNewlines)
        try await put("/rest/api/2/issue/\(key)", json: [
            "fields": ["description": trimmed.isEmpty ? NSNull() : wikiMarkup as Any],
        ])
    }

    /// Adds a comment written in wiki markup.
    func addComment(wikiMarkup: String, to issueKey: String) async throws {
        struct Created: Decodable { let id: String }
        let _: Created = try await post("/rest/api/2/issue/\(issueKey)/comment", json: ["body": wikiMarkup])
    }

    /// Replies to a comment. REST can't create replies yet, so this uses the
    /// GraphQL gateway's `addComment`, which takes ADF rather than wiki
    /// markup: `text` is plain text, converted like a new ticket's description.
    /// - Parameters:
    ///   - parentID: The comment that started the thread.
    ///   - issueID: The issue's numeric id, not its key.
    func addReply(_ text: String, toComment parentID: String, issueID: String, cloudId: String) async throws {
        struct Response: Decodable {
            let data: DataField?
            let errors: [Message]?
            struct DataField: Decodable { let jira: Jira? }
            struct Jira: Decodable { let addComment: Payload? }
            struct Payload: Decodable {
                let success: Bool
                let errors: [Message]?
            }
            struct Message: Decodable { let message: String? }
        }
        let query = """
        mutation JPlusAddComment($input: JiraAddCommentInput!) {
          jira {
            addComment(input: $input) {
              success
              errors { message }
              comment { commentId }
            }
          }
        }
        """
        let response: Response = try await graphQL(
            operationName: "JPlusAddComment",
            query: query,
            variables: ["input": [
                "issueId": "ari:cloud:jira:\(cloudId):issue/\(issueID)",
                "content": ["version": 1, "jsonValue": ADFBuilder.document(from: text)],
                "threadParentId": parentID,
            ]]
        )
        guard let payload = response.data?.jira?.addComment, payload.success else {
            let messages = (response.data?.jira?.addComment?.errors ?? response.errors ?? []).compactMap(\.message)
            throw JiraError.http(status: 200, message: messages.isEmpty ? "Jira didn't accept the reply." : messages.joined(separator: " "))
        }
    }

    /// Project metadata including the issue types available for creation.
    func projectDetail(key: String) async throws -> JiraProjectDetail {
        try await get("/rest/api/3/project/\(key)")
    }

    /// Ids of the fields on the create screen for this project and issue
    /// type, such as "fixVersions". Creating fails if it sets a field that
    /// isn't on the screen.
    func createFieldIDs(projectKey: String, issueTypeId: String) async throws -> Set<String> {
        struct Page: Decodable {
            let fields: [Field]
            let total: Int?
            struct Field: Decodable { let fieldId: String }
        }
        var ids = Set<String>()
        var startAt = 0
        while startAt < 1000 {
            let page: Page = try await get("/rest/api/3/issue/createmeta/\(projectKey)/issuetypes/\(issueTypeId)", query: [
                URLQueryItem(name: "startAt", value: String(startAt)),
                URLQueryItem(name: "maxResults", value: "200"),
            ])
            ids.formUnion(page.fields.map(\.fieldId))
            startAt += page.fields.count
            if page.fields.isEmpty || startAt >= (page.total ?? startAt) { break }
        }
        return ids
    }

    /// Creates an issue. `description` is plain text, converted to ADF.
    /// The fix version and team are left unset when nil.
    func createIssue(projectKey: String, issueTypeId: String, summary: String, description: String,
                     fixVersionID: String? = nil, team: IssueTeamField? = nil) async throws -> CreatedIssue {
        var fields: [String: Any] = [
            "project": ["key": projectKey],
            "issuetype": ["id": issueTypeId],
            "summary": summary,
        ]
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            fields["description"] = ADFBuilder.document(from: trimmed)
        }
        if let fixVersionID {
            fields["fixVersions"] = [["id": fixVersionID]]
        }
        if let team, let chosen = team.team {
            fields[team.fieldID] = chosen.id
        }
        return try await post("/rest/api/3/issue", json: ["fields": fields])
    }

    /// Uploads one attachment to an issue.
    @discardableResult
    func attach(_ data: Data, filename: String, mimeType: String, to issueKey: String) async throws -> [JiraAttachment] {
        try await upload(data, filename: filename, mimeType: mimeType, to: "/rest/api/3/issue/\(issueKey)/attachments", xsrfToken: "no-check")
    }

    /// Deletes an attachment from its issue.
    func deleteAttachment(id: String) async throws {
        try await delete("/rest/api/3/attachment/\(id)")
    }

    /// Posts one file as `multipart/form-data`, its part named `file`, with
    /// any other `fields` before it. Atlassian refuses uploads without the
    /// XSRF header: Jira documents `no-check` for it, Confluence `nocheck`.
    func upload<T: Decodable>(_ data: Data, filename: String, mimeType: String, to path: String, xsrfToken: String, fields: [String: String] = [:]) async throws -> T {
        let boundary = "JPlus-\(UUID().uuidString)"
        var body = Data()
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            body.append("--\(boundary)\r\n")
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            body.append("\(value)\r\n")
        }
        body.append("--\(boundary)\r\n")
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(filename.replacingOccurrences(of: "\"", with: "_"))\"\r\n")
        body.append("Content-Type: \(mimeType)\r\n\r\n")
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n")

        var request = makeRequest(path: path, method: "POST")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(xsrfToken, forHTTPHeaderField: "X-Atlassian-Token")
        request.httpBody = body
        request.timeoutInterval = 120
        return try await send(request)
    }

    /// The bytes behind a link on this site, such as a Confluence
    /// attachment's `downloadLink` (`/wiki/download/attachments/…?version=1`).
    func siteData(at link: String, timeout: TimeInterval = 120) async throws -> Data {
        guard let parsed = URLComponents(string: link) else { throw JiraError.invalidResponse }
        var request = makeRequest(path: parsed.path, query: parsed.queryItems ?? [], method: "GET")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = timeout
        return try await sendData(request)
    }

    /// The site's cloud id, needed to build ARIs for the GraphQL gateway.
    func cloudId() async throws -> String {
        struct TenantInfo: Decodable { let cloudId: String }
        let info: TenantInfo = try await get("/_edge/tenant_info")
        return info.cloudId
    }

    /// The Atlassian organization the site belongs to. Teams are the
    /// organization's rather than Jira's, so team queries need it.
    func orgId(cloudId: String) async throws -> String {
        let response: TeamsResponse = try await graphQL(
            operationName: "JPlusOrg",
            query: "query JPlusOrg($cloudId: ID!) { tenantContexts(cloudIds: [$cloudId]) { orgId } }",
            variables: ["cloudId": cloudId]
        )
        guard let orgId = response.data?.tenantContexts?.first??.orgId else {
            throw response.failure("Couldn't find this site's organization.")
        }
        return orgId
    }

    /// Teams whose name matches `query`, or every team for an empty query.
    /// The match is fuzzy: "App Team" also finds "App Server Team". Teams are
    /// only in the GraphQL gateway, not in REST.
    func teams(matching query: String, orgId: String, cloudId: String) async throws -> [JiraTeam] {
        try await searchTeams(query, selecting: "", orgId: orgId, cloudId: cloudId).map(\.team)
    }

    /// Account ids of everyone in the team called `name`, matched exactly
    /// but ignoring case.
    func teamMemberAccountIDs(teamNamed name: String, orgId: String, cloudId: String) async throws -> Set<String> {
        let members = "members(first: 100, after: $after) { pageInfo { hasNextPage endCursor } nodes { member { accountId } } }"
        let found = try await searchTeams(name, selecting: members, orgId: orgId, cloudId: cloudId)
        guard let team = found.first(where: { $0.displayName?.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw JiraError.http(status: 200, message: "This site has no team named \(name).")
        }

        var accountIDs = Set<String>()
        var page = team.members
        var pages = 0
        while let current = page {
            accountIDs.formUnion((current.nodes ?? []).compactMap { $0?.member?.accountId })
            pages += 1
            guard current.pageInfo.hasNextPage, let after = current.pageInfo.endCursor, pages < 20 else { break }
            let next: TeamsResponse = try await graphQL(
                operationName: "JPlusTeamMembers",
                query: """
                query JPlusTeamMembers($id: ID!, $site: String!, $after: String) {
                  team { teamV2(id: $id, siteId: $site) { id \(members) } }
                }
                """,
                variables: ["id": team.id, "site": cloudId, "after": after]
            )
            guard let more = next.data?.team?.teamV2?.members else {
                throw next.failure("Empty GraphQL response.")
            }
            page = more
        }
        return accountIDs
    }

    /// Runs the team search, asking for `selection` on each team besides its id and name.
    private func searchTeams(_ query: String, selecting selection: String, orgId: String, cloudId: String) async throws -> [TeamsResponse.Team] {
        let response: TeamsResponse = try await graphQL(
            operationName: "JPlusTeamSearch",
            query: """
            query JPlusTeamSearch($org: ID!, $site: String!, $name: String!, $after: String) {
              team {
                teamSearchV2(organizationId: $org, siteId: $site, filter: { query: $name }, first: 50, after: $after) {
                  nodes { team { id displayName \(selection) } }
                }
              }
            }
            """,
            variables: ["org": "ari:cloud:platform::org/\(orgId)", "site": cloudId, "name": query]
        )
        guard let nodes = response.data?.team?.teamSearchV2?.nodes else {
            throw response.failure("Empty GraphQL response.")
        }
        return nodes.compactMap(\.team)
    }

    /// "Version highlights" for a project's versions, keyed by version id.
    /// Covers unreleased, released and archived versions, paging through all.
    /// Pass `search` (a version name) to fetch just the matching versions.
    func versionHighlights(projectId: String, cloudId: String, search: String? = nil) async throws -> [String: VersionHighlights] {
        let query = """
        query JPlusVersionHighlights($projectId: ID!, $filter: [JiraVersionStatus], $search: String, $after: String) {
          jira {
            versionsForProject(jiraProjectId: $projectId, filter: $filter, searchString: $search, first: 50, after: $after) {
              pageInfo { hasNextPage endCursor }
              edges { node {
                versionId name description
                richTextSection @optIn(to: "JiraVersionRichTextSection") { title content { json } }
              } }
            }
          }
        }
        """
        var baseVariables: [String: Any] = [
            "projectId": "ari:cloud:jira:\(cloudId):project/\(projectId)",
            "filter": ["UNRELEASED", "RELEASED", "ARCHIVED"],
        ]
        if let search, !search.isEmpty { baseVariables["search"] = search }

        var result: [String: VersionHighlights] = [:]
        var after: String?
        var pages = 0
        repeat {
            var variables = baseVariables
            if let after { variables["after"] = after }
            let page: VersionHighlightsPage = try await graphQL(
                operationName: "JPlusVersionHighlights",
                query: query,
                variables: variables,
                experimentalAPIs: ["VersionsForProject"]
            )
            if let errors = page.errors, !errors.isEmpty, page.data == nil {
                throw JiraError.http(status: 200, message: errors.map(\.message).joined(separator: " "))
            }
            guard let connection = page.data?.jira.versionsForProject else {
                let message = page.errors?.map(\.message).joined(separator: " ") ?? "Empty GraphQL response."
                throw JiraError.http(status: 200, message: message)
            }
            for edge in connection.edges {
                let node = edge.node
                result[node.versionId] = VersionHighlights(
                    versionId: node.versionId,
                    title: node.richTextSection?.title,
                    content: node.richTextSection?.content?.json,
                    description: node.description.flatMap { $0.isEmpty ? nil : $0 }
                )
            }
            after = connection.pageInfo.hasNextPage ? connection.pageInfo.endCursor : nil
            pages += 1
        } while after != nil && pages < 40
        return result
    }

    /// Most issues `pullRequestSummaries` takes in one request.
    static let pullRequestSummaryBatchSize = 100

    /// Live pull-request summaries for up to `pullRequestSummaryBatchSize`
    /// issues, keyed by issue key; an issue with none maps to nil. The
    /// Development field in searches is a cache that is often stale and
    /// leaves pull requests out, so lists correct it with this.
    func pullRequestSummaries(keys: [String], cloudId: String) async throws -> [String: PullRequestSummary?] {
        let query = """
        query JPlusPullRequestSummaries($cloudId: ID!, $keys: [String!]!) {
          jira {
            issuesByKey(cloudId: $cloudId, keys: $keys) {
              key
              devSummary { pullrequest { overall { count state stateCount } } }
            }
          }
        }
        """
        let response: PullRequestSummariesResponse = try await graphQL(
            operationName: "JPlusPullRequestSummaries",
            query: query,
            variables: ["cloudId": cloudId, "keys": keys]
        )
        var result: [String: PullRequestSummary?] = [:]
        for issue in response.data?.jira?.issuesByKey ?? [] {
            guard let issue else { continue }
            result[issue.key] = PullRequestSummary(overall: issue.devSummary?.pullrequest?.overall)
        }
        return result
    }

    /// Designs linked to an issue (Jira's "Designs" panel, filled by Figma for
    /// Jira) and the media file id of each attachment. Neither is in REST.
    /// A field that fails comes back empty as long as the other one loaded.
    func issueExtras(key: String, cloudId: String) async throws -> IssueExtras {
        let query = """
        query JPlusIssueExtras($cloudId: ID!, $key: String!) {
          jira {
            issueByKey(cloudId: $cloudId, key: $key) {
              designs(first: 50) @optIn(to: "GraphStoreIssueAssociatedDesign") {
                edges { node { ... on DevOpsDesign { id displayName url inspectUrl status } } }
              }
              attachments(first: 100) {
                edges { node { attachmentId mediaApiFileId } }
              }
            }
          }
        }
        """
        let response: IssueExtrasResponse = try await graphQL(
            operationName: "JPlusIssueExtras",
            query: query,
            variables: ["cloudId": cloudId, "key": key],
            // The design graph refuses queries that don't name the site.
            headers: ["X-Query-Context": "ari:cloud:platform::site/\(cloudId)"]
        )
        guard let issue = response.data?.jira?.issueByKey else {
            let message = response.errors?.map(\.message).joined(separator: " ") ?? "Empty GraphQL response."
            throw JiraError.http(status: 200, message: message)
        }

        var extras = IssueExtras()
        extras.designs = (issue.designs?.nodes ?? []).compactMap { node in
            guard let id = node.id, let url = node.url.flatMap(URL.init(string:)) else { return nil }
            let name = node.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return IssueDesign(
                id: id,
                name: name.isEmpty ? url.absoluteString : name,
                url: url,
                inspectURL: node.inspectUrl.flatMap(URL.init(string:)),
                isReadyForDev: node.status == "READY_FOR_DEVELOPMENT"
            )
        }
        for node in issue.attachments?.nodes ?? [] {
            if let mediaID = node.mediaApiFileId, let attachmentID = node.attachmentId {
                extras.attachmentIDsByMediaID[mediaID] = attachmentID
            }
        }
        return extras
    }

    /// Branches and pull requests linked to an issue (Jira's Development panel).
    /// The summary says which code hosts (GitHub, Bitbucket…) have data; the
    /// detail is then read per host. A host whose detail fails is left out.
    func development(issueID: String) async throws -> IssueDevelopment {
        let summary: DevStatusSummaryResponse = try await get(
            "/rest/dev-status/latest/issue/summary",
            query: [URLQueryItem(name: "issueId", value: issueID)]
        )
        func hosts(_ item: DevStatusSummaryResponse.Item?) -> [String] {
            (item?.byInstanceType ?? [:]).filter { ($0.value.count ?? 0) > 0 }.map(\.key).sorted()
        }
        var requests: [(host: String, dataType: String)] = []
        requests += hosts(summary.summary?.pullrequest).map { ($0, "pullrequest") }
        requests += hosts(summary.summary?.branch).map { ($0, "branch") }
        guard !requests.isEmpty else { return IssueDevelopment() }

        let details = await withTaskGroup(of: DevStatusDetailResponse?.self) { group in
            for request in requests {
                group.addTask {
                    try? await self.get("/rest/dev-status/latest/issue/detail", query: [
                        URLQueryItem(name: "issueId", value: issueID),
                        URLQueryItem(name: "applicationType", value: request.host),
                        URLQueryItem(name: "dataType", value: request.dataType),
                    ])
                }
            }
            var result: [DevStatusDetailResponse] = []
            for await detail in group { if let detail { result.append(detail) } }
            return result
        }

        var development = IssueDevelopment()
        var seenBranches = Set<String>()
        var seenPullRequests = Set<String>()
        for detail in details.flatMap({ $0.detail ?? [] }) {
            for branch in detail.branches ?? [] {
                guard let name = branch.name, !name.isEmpty else { continue }
                let item = IssueDevelopment.Branch(
                    name: name,
                    url: branch.url.flatMap(URL.init(string:)),
                    repositoryName: branch.repository?.name ?? ""
                )
                if seenBranches.insert(item.id).inserted { development.branches.append(item) }
            }
            for pr in detail.pullRequests ?? [] {
                guard let number = pr.id else { continue }
                let item = IssueDevelopment.PullRequest(
                    number: number,
                    title: pr.name ?? number,
                    url: pr.url.flatMap(URL.init(string:)),
                    status: .init(raw: pr.status),
                    repositoryName: pr.repositoryName ?? "",
                    sourceBranch: pr.source?.branch,
                    lastUpdate: pr.lastUpdate.flatMap(JiraDateParser.parse)
                )
                if seenPullRequests.insert(item.id).inserted { development.pullRequests.append(item) }
            }
        }
        // Open ones first, then the most recently updated.
        development.pullRequests.sort { a, b in
            let aOpen = a.status == .open || a.status == .draft
            let bOpen = b.status == .open || b.status == .draft
            if aOpen != bOpen { return aOpen }
            return (a.lastUpdate ?? .distantPast) > (b.lastUpdate ?? .distantPast)
        }
        development.branches.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return development
    }

    /// An attachment's bytes.
    func attachmentContent(id: String) async throws -> Data {
        try await attachmentData("content", id: id, timeout: 120)
    }

    /// Jira's small preview of an image attachment (about 200 px).
    func attachmentThumbnail(id: String) async throws -> Data {
        try await attachmentData("thumbnail", id: id, timeout: 30)
    }

    /// With `redirect=false` Jira sends the bytes itself instead of redirecting
    /// to the media service with a short-lived token.
    private func attachmentData(_ kind: String, id: String, timeout: TimeInterval) async throws -> Data {
        var request = makeRequest(
            path: "/rest/api/3/attachment/\(kind)/\(id)",
            query: [URLQueryItem(name: "redirect", value: "false")],
            method: "GET"
        )
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = timeout
        return try await sendData(request)
    }

    /// Web URL for an issue on this site.
    func browseURL(for issueKey: String) -> URL {
        credentials.siteURL.appending(path: "browse/\(issueKey)")
    }

    /// Web URL for an attachment. In a browser it downloads the file.
    func browseURL(for attachment: JiraIssue.Attachment) -> URL {
        credentials.siteURL.appending(path: "secure/attachment/\(attachment.id)/\(attachment.filename)")
    }

    /// Web URL for a version's release page, all issues tab.
    func browseURL(projectKey: String, versionID: String) -> URL {
        credentials.siteURL.appending(path: "projects/\(projectKey)/versions/\(versionID)/tab/release-report-all-issues")
    }

    /// Web URL for a JQL query on this site.
    func browseURL(jql: String) -> URL {
        var components = URLComponents(url: credentials.siteURL, resolvingAgainstBaseURL: false)!
        components.path = "/issues/"
        components.percentEncodedQuery = Self.encodeQuery([URLQueryItem(name: "jql", value: jql)])
        return components.url!
    }

    // MARK: - Transport

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try await send(makeRequest(path: path, query: query, method: "GET"))
    }

    func post<T: Decodable>(_ path: String, json: [String: Any]) async throws -> T {
        var request = makeRequest(path: path, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await send(request)
    }

    /// For edits, which answer 204 No Content.
    func put(_ path: String, json: [String: Any]) async throws {
        var request = makeRequest(path: path, method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        _ = try await sendData(request)
    }

    /// For edits that answer with the updated resource, like Confluence pages.
    func put<T: Decodable>(_ path: String, json: [String: Any]) async throws -> T {
        var request = makeRequest(path: path, method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await send(request)
    }

    func delete(_ path: String) async throws {
        _ = try await sendData(makeRequest(path: path, method: "DELETE"))
    }

    /// Atlassian's GraphQL gateway on the site domain accepts the same Basic auth.
    func graphQL<T: Decodable>(operationName: String, query: String, variables: [String: Any], experimentalAPIs: [String] = [], headers: [String: String] = [:]) async throws -> T {
        var request = makeRequest(path: "/gateway/api/graphql", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !experimentalAPIs.isEmpty {
            request.setValue(experimentalAPIs.joined(separator: ", "), forHTTPHeaderField: "X-ExperimentalApi")
        }
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "operationName": operationName,
            "query": query,
            "variables": variables,
        ])
        return try await send(request)
    }

    private func makeRequest(path: String, query: [URLQueryItem] = [], method: String) -> URLRequest {
        var components = URLComponents(url: credentials.siteURL, resolvingAgainstBaseURL: false)!
        components.path = path
        components.percentEncodedQuery = query.isEmpty ? nil : Self.encodeQuery(query)

        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue(credentials.authorizationHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        return request
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await sendData(request)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw JiraError.decoding(error)
        }
    }

    private func sendData(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if error.isCancellation { throw CancellationError() }
            throw JiraError.network(error)
        }

        guard let http = response as? HTTPURLResponse else { throw JiraError.invalidResponse }

        switch http.statusCode {
        case 200..<300: return data
        case 401: throw JiraError.unauthorized
        case 403: throw JiraError.forbidden
        case 404: throw JiraError.notFound
        default:  throw JiraError.http(status: http.statusCode, message: Self.errorMessage(from: data))
        }
    }

    private static let queryAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// Percent-encodes everything outside the unreserved set, so `+`, `&`, `=`
    /// and spaces inside JQL survive the round trip.
    static func encodeQuery(_ items: [URLQueryItem]) -> String {
        items.map { item in
            let name = item.name.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? item.name
            let value = (item.value ?? "").addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? ""
            return "\(name)=\(value)"
        }.joined(separator: "&")
    }

    /// Jira error bodies are usually `{"errorMessages":[…],"errors":{…}}`.
    private static func errorMessage(from data: Data) -> String? {
        struct Body: Decodable {
            let errorMessages: [String]?
            let errors: [String: String]?
            /// Where Confluence's v1 API says what went wrong.
            let message: String?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        let fieldErrors = (body.errors ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        let messages = (body.errorMessages ?? []) + fieldErrors + [body.message].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }
}

/// Wire shape of the organization and team GraphQL queries.
private struct TeamsResponse: Decodable {
    let data: DataField?
    let errors: [Message]?

    struct DataField: Decodable {
        let tenantContexts: [TenantContext?]?
        let team: TeamQuery?
    }
    struct TenantContext: Decodable { let orgId: String? }
    struct TeamQuery: Decodable {
        let teamSearchV2: Search?
        let teamV2: Team?
    }
    struct Search: Decodable { let nodes: [SearchNode]? }
    struct SearchNode: Decodable { let team: Team? }
    struct Team: Decodable {
        /// An ARI: `ari:cloud:identity::team/<id>`.
        let id: String
        let displayName: String?
        let members: Members?

        /// The form the issue's Team field uses, with the bare id.
        var team: JiraTeam {
            JiraTeam(id: id.split(separator: "/").last.map(String.init) ?? id, name: displayName ?? "Unnamed team")
        }
    }
    struct Members: Decodable {
        let pageInfo: PageInfo
        let nodes: [MemberNode?]?
    }
    struct PageInfo: Decodable {
        let hasNextPage: Bool
        let endCursor: String?
    }
    struct MemberNode: Decodable { let member: Member? }
    struct Member: Decodable { let accountId: String? }
    struct Message: Decodable { let message: String }

    func failure(_ fallback: String) -> JiraError {
        .http(status: 200, message: errors.flatMap { $0.isEmpty ? nil : $0.map(\.message).joined(separator: " ") } ?? fallback)
    }
}

/// Jira emits timestamps like `2025-09-24T10:11:12.345-0700`, which the
/// ISO 8601 parsers reject because of the colon-less offset.
nonisolated enum JiraDateParser {
    nonisolated(unsafe) private static let jiraFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return formatter
    }()

    static func parse(_ raw: String) -> Date? {
        if let date = jiraFormatter.date(from: raw) { return date }
        if let date = try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true)) {
            return date
        }
        return try? Date(raw, strategy: .iso8601)
    }
}

private extension Data {
    mutating func append(_ string: String) {
        append(Data(string.utf8))
    }
}
