import QuickLook
import SwiftUI

/// Loads and displays one issue by key.
struct IssueDetailView: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.openURL) private var openURL
    let key: String
    /// Opens another issue in the app, such as the parent or a sub-task.
    let onOpenIssue: (String) -> Void

    private enum Phase {
        case loading
        case loaded(JiraIssue)
        case failed(String)
    }

    @State private var phase: Phase = .loading
    @State private var extras = IssueExtras()
    @State private var children: IssueSearchPage?
    /// The full comment list, which (unlike the issue's embedded comments) marks replies.
    @State private var comments: [JiraIssue.Comment]?
    /// The Team field; nil until loaded, and on a site without one.
    @State private var team: IssueTeamField?
    /// Linked branches and pull requests; nil until loaded, or if the site has none.
    @State private var development: IssueDevelopment?
    @State private var previewURL: URL?
    @State private var attachmentError: String?
    @AppStorage("showIssueDetailsPane") private var showsDetailsColumn = true
    #if os(iOS)
    /// On iPhone and iPad the pane is a sheet, opened only when asked for.
    @State private var showsDetailsSheet = false
    #endif

    private var showDetailsPane: Binding<Bool> {
        #if os(iOS)
        return $showsDetailsSheet
        #else
        return $showsDetailsColumn
        #endif
    }

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView("Loading \(key)…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ScaledContentUnavailableView {
                    Label("Couldn't Load \(key)", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            case .loaded(let issue):
                IssueContentView(issue: issue, extras: extras, children: children, comments: comments, onOpenIssue: onOpenIssue, onChanged: reloadIssue)
            }
        }
        .navigationTitle(key)
        .navigationSubtitleIfAvailable(subtitle)
        .adaptiveInspector(isPresented: showDetailsPane) {
            Group {
                if case .loaded(let issue) = phase {
                    IssueDetailsPane(issue: issue, team: team, development: development, onOpenIssue: onOpenIssue, onChanged: reloadIssue)
                } else {
                    Color.clear
                }
            }
            .inspectorColumnWidth(min: 260, ideal: 320, max: 460)
        }
        .environment(\.adfMedia, mediaContext)
        .quickLookPreview($previewURL)
        .alert("Couldn't Open Attachment", isPresented: Binding(
            get: { attachmentError != nil },
            set: { if !$0 { attachmentError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachmentError ?? "")
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showDetailsPane.wrappedValue.toggle()
                } label: {
                    Label("Details", systemImage: "sidebar.trailing")
                }
                .help(showDetailsPane.wrappedValue ? "Hide ticket details (⌥⌘0)" : "Show ticket details (⌥⌘0)")
                .keyboardShortcut("0", modifiers: [.command, .option])
            }
            ToolbarItemGroup(placement: .secondaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await load() }
                }
                .keyboardShortcut("r", modifiers: .command)
                if let client = session.client {
                    Button("Open in Jira", systemImage: "safari") {
                        openURL(client.browseURL(for: key))
                    }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .help("Open this issue in Jira (⇧⌘O)")
                }
            }
        }
        .loadTask { await load() }
    }

    private var subtitle: String {
        if case .loaded(let issue) = phase { return issue.fields.summary }
        return ""
    }

    /// Lets the description, comments and attachment list show and open this issue's files.
    private var mediaContext: ADFMediaContext? {
        guard case .loaded(let issue) = phase, let client = session.client else { return nil }
        return ADFMediaContext(
            client: client,
            attachments: issue.fields.attachments ?? [],
            attachmentIDsByMediaID: extras.attachmentIDsByMediaID,
            preview: { attachment in
                do {
                    previewURL = try await AttachmentStore.shared.file(for: attachment, using: client)
                } catch {
                    attachmentError = error.localizedDescription
                }
            }
        )
    }

    private func load() async {
        guard let client = session.client else {
            phase = .failed("Not signed in.")
            return
        }
        phase = .loading
        // Designs and attachment media ids come from the GraphQL gateway, child
        // issues from a search, and the team from a custom field whose id
        // differs by site: fetched alongside the issue, but never holding it
        // up or failing it.
        async let fetchedExtras = loadExtras(using: client)
        async let fetchedTeam = loadTeam(using: client)
        async let fetchedChildren = loadChildren(using: client)
        async let fetchedComments = try? client.allComments(issueKey: key)
        do {
            let issue = try await client.issue(key: key)
            phase = .loaded(issue)
            if let id = session.currentAccountID {
                IssueTitleCache.save([issue.key: issue.fields.summary], in: AccountDefaults.store(for: id))
            }
        } catch JiraError.notFound {
            phase = .failed("No issue with key \(key), or you don't have permission to view it.")
        } catch where error.isCancellation {
            // Still loading as far as the page is concerned; it loads again when it reappears.
            return
        } catch {
            phase = .failed(error.localizedDescription)
        }
        if let fetched = await fetchedTeam { team = fetched }
        if let fetched = await fetchedComments { comments = fetched }
        if let fetched = await fetchedChildren { children = fetched }
        if let fetched = await fetchedExtras { extras = fetched }
        if case .loaded(let issue) = phase, let fetched = await loadDevelopment(issueID: issue.id, using: client) {
            development = fetched
        }
    }

    /// Nil if dev-status fails, so a refresh keeps what's already shown.
    private func loadDevelopment(issueID: String, using client: JiraClient) async -> IssueDevelopment? {
        try? await client.development(issueID: issueID)
    }

    /// Re-reads the issue after an edit, keeping the page on screen.
    private func reloadIssue() async {
        guard let client = session.client else { return }
        async let fetchedComments = try? client.allComments(issueKey: key)
        async let fetchedTeam = loadTeam(using: client)
        guard let issue = try? await client.issue(key: key) else { return }
        // Set together, so a new comment doesn't show flat and then jump into its thread.
        if let fetched = await fetchedComments { comments = fetched }
        if let fetched = await fetchedTeam { team = fetched }
        phase = .loaded(issue)
        if let id = session.currentAccountID {
            IssueTitleCache.save([issue.key: issue.fields.summary], in: AccountDefaults.store(for: id))
        }
    }

    /// Nil if the search fails, so a refresh keeps what's already shown.
    /// Until a search succeeds, the sub-tasks embedded in the issue are listed.
    private func loadChildren(using client: JiraClient) async -> IssueSearchPage? {
        try? await client.childIssues(of: key)
    }

    /// Nil if the site has no Team field or the request fails, so a refresh
    /// keeps what's already shown.
    private func loadTeam(using client: JiraClient) async -> IssueTeamField? {
        guard let fieldID = try? await session.teamFieldID(),
              let team = try? await client.team(onIssue: key, fieldID: fieldID)
        else { return nil }
        return IssueTeamField(fieldID: fieldID, team: team)
    }

    /// Nil if the gateway fails, so a refresh keeps what's already shown.
    private func loadExtras(using client: JiraClient) async -> IssueExtras? {
        do {
            let cloudId = try await session.cloudId()
            return try await client.issueExtras(key: key, cloudId: cloudId)
        } catch {
            return nil
        }
    }
}

// MARK: - Content

private struct IssueContentView: View {
    let issue: JiraIssue
    let extras: IssueExtras
    /// Search results for the issue's children; nil until loaded.
    let children: IssueSearchPage?
    /// Every comment, with reply links; nil until loaded.
    let comments: [JiraIssue.Comment]?
    let onOpenIssue: (String) -> Void
    /// Called after an edit is saved, to reload the issue.
    let onChanged: () async -> Void

    private var fields: JiraIssue.Fields { issue.fields }

    /// The search results once loaded: they include assignees and an epic's
    /// child issues. Until then, the sub-tasks embedded in the issue.
    private var childIssues: [ChildIssue] {
        if let children { return children.issues.map(ChildIssue.init) }
        return (fields.subtasks ?? []).map(ChildIssue.init)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                Divider()
                DescriptionSection(issue: issue, onChanged: onChanged)
                // Always shown, so images and videos can be added to an issue without any.
                Divider()
                AttachmentList(issueKey: issue.key, attachments: fields.attachments ?? [], onChanged: onChanged)
                if !childIssues.isEmpty {
                    Divider()
                    ChildIssuesSection(
                        title: fields.issueType.isEpicLevel ? "Child issues" : "Subtasks",
                        parentKey: issue.key,
                        children: childIssues,
                        showsAssignees: children != nil,
                        isTruncated: children.map { $0.nextPageToken != nil && $0.isLast != true } ?? false,
                        onOpen: onOpenIssue
                    )
                }
                if let links = fields.issueLinks, !links.isEmpty {
                    Divider()
                    LinkedIssuesSection(links: links, onOpen: onOpenIssue)
                }
                if !extras.designs.isEmpty {
                    Divider()
                    section("Designs (\(extras.designs.count))") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(extras.designs) { design in
                                DesignRow(design: design)
                            }
                        }
                    }
                }
                Divider()
                CommentsSection(issue: issue, comments: comments, onChanged: onChanged)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            // One row where it fits; on an iPhone the parent gets a line of its own.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    parentBreadcrumb
                    typeKeyAndStatus
                }
                VStack(alignment: .leading, spacing: 6) {
                    if let parent = fields.parent {
                        ParentBreadcrumb(parent: parent, onOpen: onOpenIssue)
                    }
                    HStack(spacing: 8) { typeKeyAndStatus }
                }
            }
            EditableSummary(issue: issue, onChanged: onChanged)
        }
    }

    @ViewBuilder
    private var parentBreadcrumb: some View {
        if let parent = fields.parent {
            ParentBreadcrumb(parent: parent, onOpen: onOpenIssue)
            Image(systemName: "chevron.right").scaledFont(.caption2).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var typeKeyAndStatus: some View {
        IssueTypeBadge(name: fields.issueType.name)
            .fixedSize()
        Text(issue.key)
            .scaledFont(.callout.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .fixedSize()
        IssueCopyButtons(key: issue.key)
        Spacer()
        IssueStatusButton(issue: issue, onChanged: onChanged)
            .fixedSize()
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).scaledFont(.headline)
            content()
        }
    }
}

// MARK: - Details pane (right-hand column)

/// Ticket fields and the Ask AI menu, shown in the right-hand column.
private struct IssueDetailsPane: View {
    let issue: JiraIssue
    /// Nil until loaded, and on a site without a Team field.
    let team: IssueTeamField?
    /// Linked branches and pull requests; nil until loaded.
    let development: IssueDevelopment?
    let onOpenIssue: (String) -> Void
    /// Called after an edit is saved, to reload the issue.
    let onChanged: () async -> Void

    @State private var copiedPromptToast = false
    /// What happened with Send to Claude, Codex or Cursor when it needs
    /// saying: why it failed, or that the prompt was copied instead.
    @State private var agentNotice: (title: String, message: String)?
    #if os(macOS)
    // Read only so the Ask AI menu updates when Settings › AI changes them.
    @AppStorage(CodingAgent.claude.showsKey, store: .standard) private var showsClaude = CodingAgent.claude.showsByDefault
    @AppStorage(CodingAgent.codex.showsKey, store: .standard) private var showsCodex = CodingAgent.codex.showsByDefault
    @AppStorage(CodingAgent.cursor.showsKey, store: .standard) private var showsCursor = CodingAgent.cursor.showsByDefault
    #endif

    private var fields: JiraIssue.Fields { issue.fields }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                CollapsibleSection("Details", storageKey: "issuePane.details") {
                    IssueStatusButton(issue: issue, onChanged: onChanged)
                } content: {
                VStack(alignment: .leading, spacing: 14) {
                    field("Assignee") { IssuePersonField(issue: issue, role: .assignee, onChanged: onChanged) }
                    field("Reporter") { IssuePersonField(issue: issue, role: .reporter, onChanged: onChanged) }
                    field("Type") { IssueTypeBadge(name: fields.issueType.name) }
                    // Always shown, so a priority can be set on an issue without one.
                    field("Priority") { IssuePriorityField(issue: issue, onChanged: onChanged) }
                    // Shown without a parent only where one can be added, so not on every epic.
                    if fields.parent != nil || IssueParentField.canAddParent(to: issue) {
                        field("Parent") { IssueParentField(issue: issue, onOpen: onOpenIssue, onChanged: onChanged) }
                    }
                    // Always shown, so a version can be added to an issue without one.
                    field("Fix versions") { FixVersionsField(issue: issue, onChanged: onChanged) }
                    // Always shown, so a component can be added to an issue without one.
                    field("Components") { ComponentsField(issue: issue, onChanged: onChanged) }
                    if !fields.labels.isEmpty {
                        field("Labels") { TagList(items: fields.labels) }
                    }
                    field("Created") {
                        Text(fields.created.formatted(date: .abbreviated, time: .shortened))
                    }
                    field("Updated") {
                        Text(fields.updated, format: .relative(presentation: .named))
                            .help(fields.updated.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let team {
                        field("Team") { IssueTeamFieldView(issue: issue, field: team, onChanged: onChanged) }
                    }
                }
                .scaledFont(.callout)
                }

                if let development, !development.isEmpty {
                    Divider()
                    CollapsibleSection("Development", storageKey: "issuePane.development") {
                        DevelopmentSection(development: development)
                    }
                }

                if let promptKind = IssueAIPromptKind.forIssue(issue) {
                    Divider()
                    CollapsibleSection("AI", storageKey: "issuePane.ai") {
                        AskAIMenu(kind: promptKind,
                                  onCopy: { copyPrompt(kind: promptKind) },
                                  sendTargets: sendTargets(kind: promptKind))
                    }
                }

            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay(alignment: .bottom) {
            if copiedPromptToast {
                Text("Prompt copied")
                    .scaledFont(.callout.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: copiedPromptToast)
        .alert(agentNotice?.title ?? "",
               isPresented: Binding(get: { agentNotice != nil }, set: { if !$0 { agentNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(agentNotice?.message ?? "")
        }
    }

    /// Send to Claude…, Codex… and Cursor…, as turned on in Settings › AI.
    /// None where an agent can't be started from the app (iOS), which leaves
    /// Ask AI… with Copy Prompt only.
    private func sendTargets(kind: IssueAIPromptKind) -> [AskAIMenu.SendTarget] {
        #if os(macOS)
        let shown: [CodingAgent: Bool] = [.claude: showsClaude, .codex: showsCodex, .cursor: showsCursor]
        return CodingAgent.allCases.filter { shown[$0] ?? false }.map { agent in
            AskAIMenu.SendTarget(id: agent.rawValue, title: agent.title) {
                guard let folder = AgentLauncher.chooseFolder(for: issue.key, agent: agent) else { return }
                let prompt = IssueAIPrompts.text(for: issue, kind: kind)
                Task {
                    do {
                        switch try await AgentLauncher.launch(agent, prompt: prompt, in: folder) {
                        case .sent:
                            break
                        case .promptCopied(let reason):
                            agentNotice = ("Prompt Copied", reason)
                        }
                    } catch {
                        agentNotice = ("Couldn't Send to \(agent.title)", error.localizedDescription)
                    }
                }
            }
        }
        #else
        return []
        #endif
    }

    private func copyPrompt(kind: IssueAIPromptKind) {
        let text = IssueAIPrompts.text(for: issue, kind: kind)
        Clipboard.copy(text)
        copiedPromptToast = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedPromptToast = false
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .scaledFont(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            content()
        }
    }
}

/// Every file attached to the issue, newest first. Click one to preview it,
/// or delete it from its row. Files dropped here, pasted or chosen are
/// uploaded straight away.
private struct AttachmentList: View {
    let issueKey: String
    let attachments: [JiraIssue.Attachment]
    /// Called after an upload or delete, to reload the issue.
    let onChanged: () async -> Void

    @Environment(SessionStore.self) private var session
    /// Files on their way up, shown until the issue reloads with them.
    @State private var uploading: [PendingAttachment] = []
    @State private var isDropTargeted = false
    @State private var uploadError: String?
    /// The attachment waiting for the user to confirm its deletion.
    @State private var confirmingDeletion: JiraIssue.Attachment?
    /// Attachments being deleted, shown dimmed until the issue reloads without them.
    @State private var deleting: Set<String> = []
    @State private var deleteError: String?

    private var newestFirst: [JiraIssue.Attachment] {
        attachments.sorted { ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(attachments.isEmpty ? "Attachments" : "Attachments (\(attachments.count))").scaledFont(.headline)
                Spacer(minLength: 4)
                AddMediaButtons(onAdd: upload, onFailure: { uploadError = $0 })
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }

            if attachments.isEmpty && uploading.isEmpty {
                Text(dropHint)
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .multilineTextAlignment(.center)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 3]))
                        .foregroundStyle(Color.secondary.opacity(0.4)))
            }

            VStack(alignment: .leading, spacing: 2) {
                ForEach(uploading) { pending in
                    UploadingRow(attachment: pending)
                }
                ForEach(newestFirst) { attachment in
                    AttachmentRow(attachment: attachment, isDeleting: deleting.contains(attachment.id)) {
                        confirmingDeletion = attachment
                    }
                }
            }
            .padding(.horizontal, -6)
        }
        .padding(isDropTargeted ? 6 : 0)
        .background {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.accentColor.opacity(0.08))
                    .strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: isDropTargeted)
        .onDrop(of: MediaImport.droppableTypes, isTargeted: $isDropTargeted) { providers in
            Task {
                let found = await MediaImport.load(from: providers)
                if found.isEmpty {
                    uploadError = "That couldn't be read as a file."
                } else {
                    upload(found)
                }
            }
            return true
        }
        .alert("Couldn't Attach", isPresented: Binding(
            get: { uploadError != nil },
            set: { if !$0 { uploadError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(uploadError ?? "")
        }
        .confirmationDialog(
            "Delete \(confirmingDeletion?.filename ?? "attachment")?",
            isPresented: Binding(
                get: { confirmingDeletion != nil },
                set: { if !$0 { confirmingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: confirmingDeletion
        ) { attachment in
            Button("Delete", role: .destructive) { delete(attachment) }
        } message: { _ in
            Text("It's removed from \(issueKey) for everyone. This can't be undone.")
        }
        .alert("Couldn't Delete Attachment", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
    }

    private var dropHint: String {
        #if os(macOS)
        "Drop files here to attach them."
        #else
        "Add photos, files or something you've copied."
        #endif
    }

    private func delete(_ attachment: JiraIssue.Attachment) {
        guard let client = session.client, !deleting.contains(attachment.id) else { return }
        deleting.insert(attachment.id)
        Task {
            do {
                try await client.deleteAttachment(id: attachment.id)
                await onChanged()
            } catch {
                deleteError = "\(attachment.filename): \(error.localizedDescription)"
            }
            deleting.remove(attachment.id)
        }
    }

    private func upload(_ items: [PendingAttachment]) {
        guard let client = session.client else { return }
        uploading.append(contentsOf: items)
        Task {
            var failures: [String] = []
            for item in items {
                do {
                    let data = try await item.contents()
                    _ = try await client.attach(data, filename: item.filename, mimeType: item.mimeType, to: issueKey)
                } catch {
                    failures.append("\(item.filename): \(error.localizedDescription)")
                }
                item.discard()
            }
            await onChanged()
            let ids = Set(items.map(\.id))
            uploading.removeAll { ids.contains($0.id) }
            if !failures.isEmpty {
                uploadError = failures.joined(separator: "\n")
            }
        }
    }
}

/// A file being uploaded, in place of its row until it's on the issue.
private struct UploadingRow: View {
    let attachment: PendingAttachment

    @State private var thumbnail: PlatformImage?

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let thumbnail {
                    Image(platformImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: attachment.symbolName)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary.opacity(0.5))
                }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .opacity(0.6)
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Uploading…")
                    .scaledFont(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            ProgressView().controlSize(.small)
        }
        .scaledFont(.callout)
        .padding(6)
        .task(id: attachment.id) { thumbnail = attachment.thumbnail }
    }
}

private struct AttachmentRow: View {
    let attachment: JiraIssue.Attachment
    let isDeleting: Bool
    /// Asks to delete the attachment; the list confirms first.
    let onDelete: () -> Void

    @Environment(\.adfMedia) private var media
    @State private var thumbnail: PlatformImage?
    @State private var isOpening = false
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 0) {
            previewButton
            #if os(macOS)
            if isHovered && !isDeleting {
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Delete \(attachment.filename)")
            }
            #endif
        }
        .background(isHovered ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .onHover { isHovered = $0 }
        .opacity(isDeleting ? 0.5 : 1)
        .disabled(isDeleting)
        .contextMenu {
            Button("Delete…", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }

    private var previewButton: some View {
        Button {
            guard let media else { return }
            Task {
                isOpening = true
                await media.preview(attachment)
                isOpening = false
            }
        } label: {
            HStack(spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.filename)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(details)
                        .scaledFont(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if isOpening || isDeleting {
                    ProgressView().controlSize(.small)
                }
            }
            .scaledFont(.callout)
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOpening)
        .help("Preview \(attachment.filename)")
        .task(id: attachment.id) {
            guard attachment.isImage, let media else { return }
            thumbnail = try? await AttachmentStore.shared.thumbnail(for: attachment, using: media.client)
        }
    }

    private var icon: some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        return Group {
            if let thumbnail {
                Image(platformImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: attachment.symbolName)
                    .scaledFont(.title3)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary.opacity(0.5))
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.quaternary))
    }

    /// "335 kB · Sep 8, 2026"
    private var details: String {
        var parts: [String] = []
        if let size = attachment.size {
            parts.append(Int64(size).formatted(.byteCount(style: .file)))
        }
        if let created = attachment.created {
            parts.append(created.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Fix versions

/// The issue's fix versions. Click to check or uncheck versions in a popover.
private struct FixVersionsField: View {
    let issue: JiraIssue
    let onChanged: () async -> Void

    @State private var isEditing = false
    /// The project's versions, loaded when the popover first opens and kept for reopening.
    @State private var projectVersions: [JiraVersion]?

    var body: some View {
        EditableFieldButton(help: "Change fix versions", isEditing: $isEditing) {
            if issue.fields.fixVersions.isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                TagList(items: issue.fields.fixVersions.map(\.name))
            }
        } editor: {
            FixVersionsPicker(issue: issue, projectVersions: $projectVersions, onChanged: onChanged)
        }
    }
}

/// A checkbox per version of the issue's project. Each click is saved at once.
private struct FixVersionsPicker: View {
    let issue: JiraIssue
    @Binding var projectVersions: [JiraVersion]?
    let onChanged: () async -> Void

    @Environment(SessionStore.self) private var session
    @State private var checked: Set<String> = []
    /// Versions the issue had when the popover opened. They stay in the top
    /// list while it's open, so unchecking one doesn't move it away.
    @State private var initiallyChecked: Set<String> = []
    @State private var saving: Set<String> = []
    @State private var showsReleased = false
    @State private var loadError: String?
    @State private var saveError: String?

    /// Past this many rows the list scrolls instead of growing the popover.
    private static let maxUnscrolledRows = 12

    /// Unreleased versions, plus any the issue had, lowest first ("v1.9" before "v1.17").
    private var topVersions: [JiraVersion] {
        (projectVersions ?? [])
            .filter { (!$0.released && !$0.archived) || initiallyChecked.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Released versions the issue didn't have, most recently released first.
    /// By date rather than name, since names mix schemes ("App_05_17_2024", "V1.0.1").
    private var releasedVersions: [JiraVersion] {
        (projectVersions ?? [])
            .filter { $0.released && !$0.archived && !initiallyChecked.contains($0.id) }
            .sorted {
                // `yyyy-MM-dd` strings sort by date; undated versions go last.
                let (a, b) = ($0.releaseDate ?? "", $1.releaseDate ?? "")
                return a != b ? a > b : $0.name.localizedStandardCompare($1.name) == .orderedDescending
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if projectVersions != nil {
                let rowCount = topVersions.count + (showsReleased ? releasedVersions.count : 0)
                if rowCount > Self.maxUnscrolledRows {
                    ScrollView { list }
                        .frame(height: 360)
                } else {
                    list
                }
            } else if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading versions…").foregroundStyle(.secondary)
                }
                .padding(12)
            }

            if let saveError {
                Divider()
                Label(saveError, systemImage: "exclamationmark.triangle")
                    .scaledFont(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
            }
        }
        .frame(width: 280, alignment: .leading)
        .task { await start() }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 4) {
            if topVersions.isEmpty {
                Text("No unreleased versions").foregroundStyle(.secondary)
            }
            ForEach(topVersions) { row($0) }
            if !releasedVersions.isEmpty {
                // Not a DisclosureGroup: its content is inset, which knocks the dates out of line.
                Button {
                    showsReleased.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption.weight(.semibold))
                            .rotationEffect(.degrees(showsReleased ? 90 : 0))
                            .frame(width: 14)
                        Text("Released (\(releasedVersions.count))")
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
                if showsReleased {
                    ForEach(releasedVersions) { row($0) }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ version: JiraVersion) -> some View {
        HStack(spacing: 8) {
            Toggle(version.name, isOn: Binding(
                get: { checked.contains(version.id) },
                set: { include in Task { await save(version, included: include) } }
            ))
            .checkboxToggleStyle()
            .disabled(saving.contains(version.id))
            Spacer(minLength: 8)
            if saving.contains(version.id) {
                ProgressView().controlSize(.mini)
            } else if let day = version.releaseDay {
                Text(day.formatted(date: .abbreviated, time: .omitted))
                    .scaledFont(.caption)
                    .foregroundStyle(version.overdue == true ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .help(version.overdue == true ? "Overdue: past its release date" : "Release date")
            }
        }
    }

    private func start() async {
        checked = Set(issue.fields.fixVersions.map(\.id))
        initiallyChecked = checked
        guard projectVersions == nil, let client = session.client else { return }
        do {
            projectVersions = try await client.versionsWithoutCounts(projectKey: issue.projectKey)
        } catch {
            loadError = "Couldn't load versions: \(error.localizedDescription)"
        }
    }

    /// Checks or unchecks straight away, then saves; undone if Jira refuses.
    private func save(_ version: JiraVersion, included: Bool) async {
        guard let client = session.client, !saving.contains(version.id) else { return }
        saveError = nil
        saving.insert(version.id)
        if included { checked.insert(version.id) } else { checked.remove(version.id) }
        do {
            try await client.setFixVersion(id: version.id, included: included, onIssue: issue.key)
            saving.remove(version.id)
            await onChanged()
        } catch {
            saving.remove(version.id)
            if included { checked.remove(version.id) } else { checked.insert(version.id) }
            saveError = "Couldn't \(included ? "add" : "remove") \(version.name): \(error.localizedDescription)"
        }
    }
}

/// The issue's components. Click to check or uncheck components in a popover.
private struct ComponentsField: View {
    let issue: JiraIssue
    let onChanged: () async -> Void

    @State private var isEditing = false
    /// The project's components, loaded when the popover first opens and kept for reopening.
    @State private var projectComponents: [JiraComponent]?

    var body: some View {
        EditableFieldButton(help: "Change components", isEditing: $isEditing) {
            if issue.fields.components.isEmpty {
                Text("None").foregroundStyle(.secondary)
            } else {
                TagList(items: issue.fields.components.map(\.name))
            }
        } editor: {
            ComponentsPicker(issue: issue, projectComponents: $projectComponents, onChanged: onChanged)
        }
    }
}

/// A checkbox per component of the issue's project. Each click is saved at once.
private struct ComponentsPicker: View {
    let issue: JiraIssue
    @Binding var projectComponents: [JiraComponent]?
    let onChanged: () async -> Void

    @Environment(SessionStore.self) private var session
    /// Checked by name, since that's all an issue's embedded components carry.
    @State private var checked: Set<String> = []
    @State private var saving: Set<String> = []
    @State private var loadError: String?
    @State private var saveError: String?

    private static let maxUnscrolledRows = 12

    /// The project's components, plus any the issue has that the project
    /// no longer lists, by name.
    private var names: [String] {
        let all = Set((projectComponents ?? []).map(\.name)).union(issue.fields.components.map(\.name))
        return all.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if projectComponents != nil {
                if names.count > Self.maxUnscrolledRows {
                    ScrollView { list }
                        .frame(height: 360)
                } else {
                    list
                }
            } else if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Loading components…").foregroundStyle(.secondary)
                }
                .padding(12)
            }

            if let saveError {
                Divider()
                Label(saveError, systemImage: "exclamationmark.triangle")
                    .scaledFont(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
            }
        }
        .frame(width: 280, alignment: .leading)
        .task { await start() }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 4) {
            if names.isEmpty {
                Text("This project has no components").foregroundStyle(.secondary)
            }
            ForEach(names, id: \.self) { name in
                HStack(spacing: 8) {
                    Toggle(name, isOn: Binding(
                        get: { checked.contains(name) },
                        set: { include in Task { await save(name, included: include) } }
                    ))
                    .checkboxToggleStyle()
                    .disabled(saving.contains(name))
                    Spacer(minLength: 8)
                    if saving.contains(name) {
                        ProgressView().controlSize(.mini)
                    }
                }
                .help(projectComponents?.first { $0.name == name }?.description ?? "")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func start() async {
        checked = Set(issue.fields.components.map(\.name))
        guard projectComponents == nil, let client = session.client else { return }
        do {
            projectComponents = try await client.components(projectKey: issue.projectKey)
        } catch {
            loadError = "Couldn't load components: \(error.localizedDescription)"
        }
    }

    /// Checks or unchecks straight away, then saves; undone if Jira refuses.
    private func save(_ name: String, included: Bool) async {
        guard let client = session.client, !saving.contains(name) else { return }
        saveError = nil
        saving.insert(name)
        if included { checked.insert(name) } else { checked.remove(name) }
        do {
            try await client.setComponent(named: name, included: included, onIssue: issue.key)
            saving.remove(name)
            await onChanged()
        } catch {
            saving.remove(name)
            if included { checked.remove(name) } else { checked.insert(name) }
            saveError = "Couldn't \(included ? "add" : "remove") \(name): \(error.localizedDescription)"
        }
    }
}

// MARK: - Parent and child issues

/// A sub-task or child issue as listed on its parent.
private struct ChildIssue: Identifiable {
    let key: String
    let summary: String
    let status: JiraIssue.Status?
    let typeName: String?
    let assignee: JiraUser?

    var id: String { key }

    init(_ issue: IssueSummary) {
        key = issue.key
        summary = issue.fields.summary
        status = issue.fields.status
        typeName = issue.fields.issueType.name
        assignee = issue.fields.assignee
    }

    init(_ ref: JiraIssue.IssueRef) {
        key = ref.key
        summary = ref.fields?.summary ?? ref.key
        status = ref.fields?.status
        typeName = ref.fields?.issueType?.name
        assignee = nil
    }
}

/// Sub-tasks, or an epic's child issues, with overall progress. Long lists
/// start collapsed; rows open the issue in the app.
private struct ChildIssuesSection: View {
    let title: String
    let parentKey: String
    let children: [ChildIssue]
    /// False while listing the sub-tasks embedded in the issue, which carry no assignee.
    let showsAssignees: Bool
    /// More children exist than one search returns; the rest are linked in Jira.
    let isTruncated: Bool
    let onOpen: (String) -> Void

    @Environment(SessionStore.self) private var session
    @State private var isExpanded = false

    private static let collapsedLimit = 10

    private var visibleChildren: ArraySlice<ChildIssue> {
        isExpanded ? children[...] : children.prefix(Self.collapsedLimit)
    }

    private var counts: JiraVersion.IssueStatusCounts {
        var toDo = 0, inProgress = 0, done = 0
        for child in children {
            switch child.status?.statusCategory?.key {
            case "done": done += 1
            case "indeterminate": inProgress += 1
            default: toDo += 1
            }
        }
        return JiraVersion.IssueStatusCounts(unmapped: 0, toDo: toDo, inProgress: inProgress, done: done)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(title) (\(children.count)\(isTruncated ? "+" : ""))").scaledFont(.headline)
                Spacer()
                // A partial list would give a misleading percentage.
                if !isTruncated { progress }
            }

            VStack(spacing: 0) {
                ForEach(Array(visibleChildren.enumerated()), id: \.element.id) { index, child in
                    if index > 0 { Divider() }
                    ChildIssueRow(child: child, showsAssignee: showsAssignees, onOpen: onOpen)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))

            footer
        }
    }

    private var progress: some View {
        let counts = counts
        return HStack(spacing: 8) {
            VersionProgressBar(counts: counts)
                .frame(width: 120, height: 6)
            Text("\(counts.done) of \(counts.total) done")
                .scaledFont(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .help("\(counts.done) done, \(counts.inProgress) in progress, \(counts.toDo) to do")
    }

    @ViewBuilder
    private var footer: some View {
        let hiddenCount = children.count - Self.collapsedLimit
        if hiddenCount > 0 || isTruncated {
            HStack(spacing: 16) {
                if hiddenCount > 0 {
                    Button(isExpanded ? "Show Less" : "Show \(hiddenCount) More") {
                        withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
                    }
                }
                if isTruncated, let client = session.client {
                    Link("View All in Jira", destination: client.browseURL(jql: JiraClient.childIssuesJQL(of: parentKey)))
                }
            }
            .linkButtonStyle()
            .scaledFont(.callout)
        }
    }
}

private struct ChildIssueRow: View {
    let child: ChildIssue
    let showsAssignee: Bool
    let onOpen: (String) -> Void

    @State private var isHovered = false

    var body: some View {
        Button { onOpen(child.key) } label: {
            HStack(spacing: 10) {
                IssueTypeBadge(name: child.typeName ?? "Issue", iconOnly: true)
                    .frame(width: 18)
                Text(child.key)
                    .scaledFont(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Text(child.summary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if showsAssignee {
                    AvatarView(user: child.assignee, size: 20)
                        .help(child.assignee?.displayName ?? "Unassigned")
                }
                if let status = child.status {
                    // Fixed column so the badges line up whatever their length.
                    StatusBadge(status: status)
                        .frame(minWidth: 110, alignment: .leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(isHovered ? Color.primary.opacity(0.06) : .clear)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(child.summary)
        .contextMenu { IssueKeyMenu(key: child.key, onOpen: onOpen) }
    }
}

/// Issues linked to this one, grouped by how they relate: "blocks",
/// "is duplicated by", "relates to". Rows open the issue in the app.
private struct LinkedIssuesSection: View {
    let links: [JiraIssue.IssueLink]
    let onOpen: (String) -> Void

    private struct Group: Identifiable {
        let relation: String
        let issues: [ChildIssue]
        var id: String { relation }
    }

    /// One group per relation, in the order Jira lists them.
    private var groups: [Group] {
        var order: [String] = []
        var byRelation: [String: [ChildIssue]] = [:]
        for link in links {
            guard let other = link.otherIssue else { continue }
            let relation = link.relation
            if byRelation[relation] == nil { order.append(relation) }
            byRelation[relation, default: []].append(ChildIssue(other))
        }
        return order.map { Group(relation: $0, issues: byRelation[$0] ?? []) }
    }

    var body: some View {
        let groups = groups
        VStack(alignment: .leading, spacing: 10) {
            Text("Linked issues (\(groups.reduce(0) { $0 + $1.issues.count }))").scaledFont(.headline)
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.relation.prefix(1).uppercased() + group.relation.dropFirst())
                        .scaledFont(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    VStack(spacing: 0) {
                        ForEach(Array(group.issues.enumerated()), id: \.element.id) { index, issue in
                            if index > 0 { Divider() }
                            ChildIssueRow(child: issue, showsAssignee: false, onOpen: onOpen)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                }
            }
        }
    }
}

/// The parent at the start of the header: type, key and title. Opens the parent.
private struct ParentBreadcrumb: View {
    let parent: JiraIssue.IssueRef
    let onOpen: (String) -> Void

    @State private var isHovered = false

    var body: some View {
        Button { onOpen(parent.key) } label: {
            HStack(spacing: 5) {
                if let typeName = parent.fields?.issueType?.name {
                    IssueTypeBadge(name: typeName, iconOnly: true)
                }
                Text(parent.key)
                    .monospaced()
                    .fixedSize()
                if let summary = parent.fields?.summary {
                    Text(summary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .scaledFont(.callout)
            .foregroundStyle(isHovered ? .primary : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(isHovered ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Keeps the text flush with the title below; the padding is only for the hover highlight.
        .padding(.leading, -6)
        .onHover { isHovered = $0 }
        .help("Open parent \(parent.key)")
        .contextMenu { IssueKeyMenu(key: parent.key, onOpen: onOpen) }
    }
}

/// The parent card with a pencil to change or remove it, or None to add one:
/// an epic, or another issue to become a sub-task of.
private struct IssueParentField: View {
    let issue: JiraIssue
    let onOpen: (String) -> Void
    let onChanged: () async -> Void

    @Environment(SessionStore.self) private var session
    @State private var isEditing = false

    /// Standard issues, which can go under an epic or another issue. Epics
    /// rarely have a level above them, so None isn't offered there.
    static func canAddParent(to issue: JiraIssue) -> Bool {
        !issue.fields.issueType.isEpicLevel
    }

    var body: some View {
        if let parent = issue.fields.parent {
            HStack(alignment: .top, spacing: 4) {
                ParentCard(parent: parent, onOpen: onOpen)
                Button { isEditing = true } label: {
                    Image(systemName: "pencil")
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Change parent")
                .popover(isPresented: $isEditing, arrowEdge: .leading) { picker }
            }
        } else {
            EditableFieldButton(help: "Add to an epic, or make a sub-task of another issue", isEditing: $isEditing) {
                Text("None").foregroundStyle(.secondary)
            } editor: {
                picker
            }
        }
    }

    private var picker: some View {
        ParentPicker(issue: issue, isPresented: $isEditing) { choice in
            guard let client = session.client else { throw JiraError.unauthorized }
            switch choice {
            case .parent(let key):
                try await client.setParent(key: key, onIssue: issue.key)
            case .remove:
                try await client.setParent(key: nil, onIssue: issue.key)
            case .subtask(of: let key, let typeID):
                try await client.makeSubtask(issue.key, of: key, projectKey: issue.projectKey, subtaskTypeID: typeID)
            }
            await onChanged()
        }
    }
}

/// The parent in the details column: type, key, status and title. Opens the parent.
private struct ParentCard: View {
    let parent: JiraIssue.IssueRef
    let onOpen: (String) -> Void

    @State private var isHovered = false

    var body: some View {
        Button { onOpen(parent.key) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if let typeName = parent.fields?.issueType?.name {
                        IssueTypeBadge(name: typeName, iconOnly: true)
                    }
                    Text(parent.key).scaledFont(.callout.monospaced())
                    Spacer(minLength: 4)
                    if let status = parent.fields?.status {
                        StatusBadge(status: status)
                    }
                }
                if let summary = parent.fields?.summary {
                    Text(summary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(isHovered ? 0.08 : 0.04), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Open \(parent.key)")
        .contextMenu { IssueKeyMenu(key: parent.key, onOpen: onOpen) }
    }
}

/// Open, Open in Jira, Copy URL, and Copy Key, as in issue lists.
private struct IssueKeyMenu: View {
    let key: String
    let onOpen: (String) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("Open \(key)") { onOpen(key) }
        if let client = session.client {
            let url = client.browseURL(for: key)
            Button("Open in Jira") { openURL(url) }
            Button("Copy URL") {
                Clipboard.copy(url.absoluteString)
            }
        }
        Button("Copy Key") {
            Clipboard.copy(key)
        }
    }
}

// MARK: - Pieces

/// Copy Link and Copy Key, shown beside the key in the header.
private struct IssueCopyButtons: View {
    let key: String

    @Environment(SessionStore.self) private var session

    var body: some View {
        HStack(spacing: 2) {
            if let client = session.client {
                CopyIconButton(title: "Copy Link", systemImage: "link", help: "Copy a link to \(key)") {
                    client.browseURL(for: key).absoluteString
                }
            }
            CopyIconButton(title: "Copy Key", systemImage: "doc.on.doc", help: "Copy \(key)") { key }
        }
        .fixedSize()
    }
}

/// An icon button that copies text and shows a checkmark for a moment after.
private struct CopyIconButton: View {
    let title: String
    let systemImage: String
    let help: String
    let text: () -> String

    @State private var copied = false

    var body: some View {
        Button {
            Clipboard.copy(text())
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Label(title, systemImage: copied ? "checkmark" : systemImage)
                .labelStyle(.iconOnly)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .scaledFont(.callout)
        .foregroundStyle(copied ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        .help(help)
    }
}

/// Ask AI…: copy the ticket's prompt, or (on a Mac) start a coding agent with it.
private struct AskAIMenu: View {
    struct SendTarget: Identifiable {
        let id: String
        /// "Claude", shown as Send to Claude….
        let title: String
        let action: () -> Void
    }

    let kind: IssueAIPromptKind
    let onCopy: () -> Void
    let sendTargets: [SendTarget]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Menu {
                Button("Copy Prompt", systemImage: "doc.on.doc", action: onCopy)
                ForEach(sendTargets) { target in
                    Button("Send to \(target.title)…", systemImage: "terminal", action: target.action)
                }
            } label: {
                Label("Ask AI…", systemImage: "sparkles")
                    .frame(maxWidth: .infinity)
            }
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .help("\(kind.summary): copy a prompt for an AI agent, or start a coding agent with it")
        }
    }
}

/// A details-pane section with a headline title that collapses when clicked.
/// Whether it's collapsed is remembered across tickets and launches.
private struct CollapsibleSection<Accessory: View, Content: View>: View {
    let title: String
    let accessory: Accessory
    let content: Content

    @AppStorage private var isCollapsed: Bool

    init(_ title: String, storageKey: String,
         @ViewBuilder accessory: () -> Accessory = { EmptyView() },
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.accessory = accessory()
        self.content = content()
        _isCollapsed = AppStorage(wrappedValue: false, storageKey + ".collapsed")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { isCollapsed.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        Text(title).scaledFont(.headline)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isCollapsed ? "Show \(title)" : "Hide \(title)")
                accessory
            }
            if !isCollapsed {
                content
            }
        }
    }
}

/// Branches and pull requests linked to the issue, each opening on its code host.
private struct DevelopmentSection: View {
    let development: IssueDevelopment

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !development.pullRequests.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(development.pullRequests) { PullRequestRow(pullRequest: $0) }
                }
            }
            if !development.branches.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(development.branches) { BranchRow(branch: $0) }
                }
            }
        }
        .scaledFont(.callout)
    }
}

private struct PullRequestRow: View {
    let pullRequest: IssueDevelopment.PullRequest

    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = pullRequest.url { openURL(url) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                PullRequestStateIcon(state: pullRequest.status)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pullRequest.title)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        PullRequestStatusBadge(status: pullRequest.status, color: PullRequestStateIcon.color(for: pullRequest.status))
                        Text(subtitle)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .scaledFont(.caption)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(pullRequest.url == nil)
        .help(pullRequest.url?.absoluteString ?? "")
        .contextMenu {
            if let url = pullRequest.url {
                Button("Open Pull Request") { openURL(url) }
                Button("Copy Link") { Clipboard.copy(url.absoluteString) }
            }
            if let branch = pullRequest.sourceBranch {
                Button("Copy Branch Name") { Clipboard.copy(branch) }
            }
        }
    }

    private var subtitle: String {
        [pullRequest.repositoryName, pullRequest.number].filter { !$0.isEmpty }.joined(separator: " ")
    }

}

private struct PullRequestStatusBadge: View {
    let status: IssueDevelopment.PullRequest.Status
    let color: Color

    var body: some View {
        Text(status.title.uppercased())
            .scaledFont(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(color)
    }
}

private struct BranchRow: View {
    let branch: IssueDevelopment.Branch

    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = branch.url { openURL(url) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "arrow.branch")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(branch.name)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if !branch.repositoryName.isEmpty {
                        Text(branch.repositoryName)
                            .scaledFont(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(branch.url == nil)
        .help(branch.url?.absoluteString ?? "")
        .contextMenu {
            Button("Copy Branch Name") { Clipboard.copy(branch.name) }
            if let url = branch.url {
                Button("Open Branch") { openURL(url) }
                Button("Copy Link") { Clipboard.copy(url.absoluteString) }
            }
        }
    }
}

/// A linked design, with buttons to open it in Figma.
private struct DesignRow: View {
    let design: IssueDesign

    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "pencil.and.ruler.fill")
                .scaledFont(.title3)
                .foregroundStyle(.purple)
                .frame(width: 36, height: 36)
                .background(.purple.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(design.name)
                    .fontWeight(.medium)
                    .lineLimit(2)
                    .textSelection(.enabled)
                HStack(spacing: 8) {
                    Text(design.providerName).foregroundStyle(.secondary)
                    if design.isReadyForDev {
                        ReadyForDevBadge()
                    }
                }
                .scaledFont(.caption)
            }
            Spacer(minLength: 12)
            if let inspectURL = design.inspectURL, inspectURL != design.url {
                Button("Dev Mode") { openURL(inspectURL) }
                    .help("Open in \(design.providerName)'s Dev Mode")
            }
            Button("Open in \(design.providerName)") { openURL(design.url) }
                .help(design.url.absoluteString)
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        .contextMenu {
            Button("Open in \(design.providerName)") { openURL(design.url) }
            if let inspectURL = design.inspectURL, inspectURL != design.url {
                Button("Open in Dev Mode") { openURL(inspectURL) }
            }
            Divider()
            Button("Copy Link") {
                Clipboard.copy(design.url.absoluteString)
            }
        }
    }
}

private struct ReadyForDevBadge: View {
    var body: some View {
        Label("Ready for dev", systemImage: "chevron.left.forwardslash.chevron.right")
            .scaledFont(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.green.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(.green)
    }
}
