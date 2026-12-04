import Foundation
import ZweiDomain

/// Executes confirmed Write operations, Undo actions and target fingerprint re-reads across every Write connector.
public struct WriteToolRegistry: Sendable {
    public var gmail: (any GmailWriteClient)?
    public var calendar: (any CalendarWriteClient)?
    public var github: (any GitHubWriteClient)?
    public var x: (any XWriteClient)?
    public var reminders: (any RemindersClient)?
    /// The Reminders connector's settings (Zwei list, default nudge time), read at each Reminders Write so a change
    /// in Settings applies at once.
    public var remindersSettings: @Sendable () -> RemindersWriteSettings
    public var undoWindow: TimeInterval
    private var googleAccounts: GoogleAccountProvider?

    public init(
        gmail: (any GmailWriteClient)? = nil,
        calendar: (any CalendarWriteClient)? = nil,
        github: (any GitHubWriteClient)? = nil,
        x: (any XWriteClient)? = nil,
        reminders: (any RemindersClient)? = nil,
        remindersSettings: @escaping @Sendable () -> RemindersWriteSettings = { RemindersWriteSettings() },
        undoWindow: TimeInterval = WriteUndoRecord.defaultWindow,
        googleAccounts: GoogleAccountProvider? = nil
    ) {
        self.gmail = gmail
        self.calendar = calendar
        self.github = github
        self.x = x
        self.reminders = reminders
        self.remindersSettings = remindersSettings
        self.undoWindow = undoWindow
        self.googleAccounts = googleAccounts
    }

    /// All new Write ``ChatTool``s available for the configured Write clients. Every Write tool is new and carries a
    /// ``WriteToolSpec``; there is no "always allow".
    public func tools(now: @escaping @Sendable () -> Date = Date.init) -> [ChatTool] {
        var result: [ChatTool] = []
        if gmail != nil {
            result.append(contentsOf: gmailWriteTools(now: now))
        }
        if calendar != nil {
            result.append(contentsOf: calendarWriteTools(now: now))
        }
        if github != nil {
            result.append(contentsOf: githubWriteTools(now: now))
        }
        if x != nil {
            result.append(contentsOf: xWriteTools(now: now))
        }
        if reminders != nil {
            result.append(contentsOf: remindersWriteTools(now: now))
        }
        return result
    }

    /// System-prompt guidance included when Write tools are registered.
    public static let guidance =
        "Write tools change things at Gmail, Google Calendar, GitHub, X and Apple Reminders. Only call a Write tool when the user asked for it; if anything material is unclear or guessed, your Write call will be placed in a Proposal card for the user to Confirm, Cancel or revise."

    /// Re-reads the remote target to compute its current fingerprint before executing a confirmed Proposal.
    public func currentFingerprint(for ref: WriteTargetReference) async throws -> String? {
        if let scoped = try await scopedForGoogle(service: ref.service, account: ref.account) {
            return try await scoped.currentFingerprint(for: ref)
        }
        switch ref.service {
        case .gmail:
            guard let gmail else { return nil }
            return try await gmail.fetchMessageFingerprint(id: ref.serviceID)
        case .calendar:
            guard let calendar else { return nil }
            return try await calendar.fetchEventFingerprint(
                calendarID: ref.secondaryID ?? "primary", eventID: ref.serviceID)
        case .github:
            guard let github, let parsed = Self.parseGitHubTarget(ref.serviceID) else { return nil }
            return try await github.fetchIssueFingerprint(
                owner: parsed.owner, repo: parsed.repo, number: parsed.number)
        case .x:
            guard let x else { return nil }
            return try await x.fetchPostFingerprint(postID: ref.serviceID)
        case .reminders:
            guard let reminders else { return nil }
            return try await reminders.fingerprint(identifier: ref.serviceID)
        }
    }

    /// Captures a target reference and initial fingerprint for a staged ``WriteOperation``.
    public func captureTargetReference(
        service: WriteService,
        serviceID: String?,
        secondaryID: String?,
        account: String? = nil
    ) async -> WriteTargetReference? {
        guard let serviceID, !serviceID.isEmpty else { return nil }
        let probe = WriteTargetReference(service: service, serviceID: serviceID, secondaryID: secondaryID, fingerprint: "", account: account)
        guard let fingerprint = try? await currentFingerprint(for: probe) else { return nil }
        return WriteTargetReference(
            service: service, serviceID: serviceID, secondaryID: secondaryID, fingerprint: fingerprint, account: account)
    }

    /// Executes one ``WriteOperation`` directly and returns its structured outcome (with link and optional Undo).
    public func execute(_ operation: WriteOperation, now: Date = Date()) async -> WriteExecutionResult {
        do {
            let outcome = try await perform(
                toolName: operation.toolName,
                arguments: operation.arguments,
                writeID: operation.id,
                now: now
            )
            return outcome
        } catch {
            return WriteExecutionResult(
                id: operation.id,
                summary: operation.summary,
                url: nil,
                succeeded: false,
                errorMessage: error.localizedDescription,
                undo: nil
            )
        }
    }

    /// Executes a ``WriteUndoRecord`` to reverse a previously completed Write.
    public func executeUndo(_ undo: WriteUndoRecord) async throws {
        _ = try await perform(
            toolName: undo.undoToolName,
            arguments: undo.undoArguments,
            writeID: UUID(),
            now: Date(),
            allowUndoGeneration: false
        )
    }

    public func validateGoogleAccount(service: WriteService, account: String?) async throws {
        if googleAccounts != nil, service == .gmail || service == .calendar {
            guard let account = nonEmpty(account) else {
                throw GoogleAccountError.choose(try await googleAccounts?().map(\.id) ?? [])
            }
            _ = try await scopedForGoogle(service: service, account: account)
        }
    }

    private func scopedForGoogle(service: WriteService, account: String?) async throws -> WriteToolRegistry? {
        guard let googleAccounts, service == .gmail || service == .calendar else { return nil }
        let accounts = try await googleAccounts()
        let selected = if let account = nonEmpty(account) {
            accounts.first { $0.id.caseInsensitiveCompare(account) == .orderedSame }
        } else {
            // Proposals created by the single-account app belong to the original Keychain slot.
            accounts.first(where: \.keepsLegacyIDs)
        }
        guard let selected else { throw GoogleAccountError.unavailable(account ?? "from the original connection") }
        let gmail = selected.gmailWrites
        let calendar = selected.calendarWrites
        guard service == .gmail ? gmail != nil : calendar != nil else {
            throw GoogleAccountError.unavailable(selected.id)
        }
        return WriteToolRegistry(gmail: gmail, calendar: calendar, undoWindow: undoWindow)
    }

    // MARK: Core execution

    private func perform(
        toolName: String,
        arguments: [String: String],
        writeID: UUID,
        now: Date,
        allowUndoGeneration: Bool = true
    ) async throws -> WriteExecutionResult {
        if let prefix = toolName.split(separator: "_").first,
           let service = WriteService(rawValue: String(prefix)),
           let scoped = try await scopedForGoogle(service: service, account: arguments[GoogleReadTools.accountArgument]) {
            var result = try await scoped.perform(toolName: toolName, arguments: arguments, writeID: writeID,
                                                  now: now, allowUndoGeneration: allowUndoGeneration)
            result.undo?.undoArguments[GoogleReadTools.accountArgument] = arguments[GoogleReadTools.accountArgument]
            return result
        }
        let expiresAt = now.addingTimeInterval(undoWindow)
        switch toolName {
        case "gmail_archive_message":
            guard let gmail else { throw GmailError.notConnected }
            let id = required(arguments, "message_id")
            let receipt = try await gmail.modifyLabels(messageID: id, addLabelIDs: [], removeLabelIDs: ["INBOX"])
            let undo = allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: "gmail_modify_labels",
                    undoArguments: ["message_id": id, "add_labels": "INBOX", "remove_labels": ""],
                    summary: "Move back to Inbox",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Archived email \(id)", url: receipt.url, succeeded: true, undo: undo)

        case "gmail_mark_read":
            guard let gmail else { throw GmailError.notConnected }
            let id = required(arguments, "message_id")
            let receipt = try await gmail.modifyLabels(messageID: id, addLabelIDs: [], removeLabelIDs: ["UNREAD"])
            let undo = allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: "gmail_mark_unread",
                    undoArguments: ["message_id": id],
                    summary: "Mark unread again",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Marked email \(id) as read", url: receipt.url, succeeded: true, undo: undo)

        case "gmail_mark_unread":
            guard let gmail else { throw GmailError.notConnected }
            let id = required(arguments, "message_id")
            let receipt = try await gmail.modifyLabels(messageID: id, addLabelIDs: ["UNREAD"], removeLabelIDs: [])
            let undo = allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: "gmail_mark_read",
                    undoArguments: ["message_id": id],
                    summary: "Mark read again",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Marked email \(id) as unread", url: receipt.url, succeeded: true, undo: undo)

        case "gmail_modify_labels":
            guard let gmail else { throw GmailError.notConnected }
            let id = required(arguments, "message_id")
            let add = Self.splitCSV(arguments["add_labels"])
            let remove = Self.splitCSV(arguments["remove_labels"])
            let receipt = try await gmail.modifyLabels(messageID: id, addLabelIDs: add, removeLabelIDs: remove)
            let undo = allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: "gmail_modify_labels",
                    undoArguments: [
                        "message_id": id,
                        "add_labels": remove.joined(separator: ","),
                        "remove_labels": add.joined(separator: ","),
                    ],
                    summary: "Restore previous labels",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Updated labels on email \(id)", url: receipt.url, succeeded: true, undo: undo)

        case "gmail_send_email":
            guard let gmail else { throw GmailError.notConnected }
            let to = required(arguments, "to")
            let subject = arguments["subject"] ?? ""
            let body = arguments["body"] ?? ""
            let replyTo = nonEmpty(arguments["reply_to_message_id"])
            let threadID = nonEmpty(arguments["thread_id"])
            let receipt = try await gmail.sendMessage(
                to: to, subject: subject, body: body, replyToMessageID: replyTo, threadID: threadID)
            // Sent mail is NEVER undoable.
            return WriteExecutionResult(
                id: writeID, summary: "Sent to \(to)", url: receipt.url, succeeded: true, undo: nil)

        case "calendar_move_event":
            guard let calendar else { throw CalendarError.notConnected }
            let eventID = required(arguments, "event_id")
            let calendarID = nonEmpty(arguments["calendar_id"]) ?? "primary"
            let start = required(arguments, "start")
            let end = required(arguments, "end")
            let receipt = try await calendar.moveEvent(
                calendarID: calendarID, eventID: eventID, newStart: start, newEnd: end)
            let undo: WriteUndoRecord? =
                if allowUndoGeneration, let prevStart = receipt.previousStart, let prevEnd = receipt.previousEnd {
                    WriteUndoRecord(
                        undoToolName: "calendar_move_event",
                        undoArguments: [
                            "calendar_id": calendarID,
                            "event_id": eventID,
                            "start": prevStart,
                            "end": prevEnd,
                        ],
                        summary: "Move '\(receipt.summary)' back to \(prevStart)",
                        expiresAt: expiresAt
                    )
                } else {
                    nil
                }
            return WriteExecutionResult(
                id: writeID,
                summary: "Moved '\(receipt.summary)' to \(start)",
                url: receipt.url,
                succeeded: true,
                undo: undo
            )

        case "calendar_create_event":
            guard let calendar else { throw CalendarError.notConnected }
            let calendarID = nonEmpty(arguments["calendar_id"]) ?? "primary"
            let summary = required(arguments, "summary")
            let start = required(arguments, "start")
            let end = required(arguments, "end")
            let receipt = try await calendar.createEvent(
                calendarID: calendarID,
                summary: summary,
                start: start,
                end: end,
                description: nonEmpty(arguments["description"]),
                location: nonEmpty(arguments["location"])
            )
            return WriteExecutionResult(
                id: writeID,
                summary: "Created event '\(summary)'",
                url: receipt.url,
                succeeded: true,
                undo: nil
            )

        case "calendar_delete_event":
            guard let calendar else { throw CalendarError.notConnected }
            let calendarID = nonEmpty(arguments["calendar_id"]) ?? "primary"
            let eventID = required(arguments, "event_id")
            try await calendar.deleteEvent(calendarID: calendarID, eventID: eventID)
            return WriteExecutionResult(
                id: writeID, summary: "Deleted event \(eventID)", url: nil, succeeded: true, undo: nil)

        case "github_add_comment":
            guard let github else { throw GitHubClientError.notConnected }
            let (owner, repo) = try Self.splitRepo(required(arguments, "repo"))
            let number = Int(required(arguments, "number")) ?? 0
            let body = required(arguments, "body")
            let receipt = try await github.addIssueComment(owner: owner, repo: repo, number: number, body: body)
            // Public comments are NEVER undoable.
            return WriteExecutionResult(
                id: writeID,
                summary: "Commented on \(owner)/\(repo)#\(number)",
                url: receipt.url,
                succeeded: true,
                undo: nil
            )

        case "github_set_labels":
            guard let github else { throw GitHubClientError.notConnected }
            let (owner, repo) = try Self.splitRepo(required(arguments, "repo"))
            let number = Int(required(arguments, "number")) ?? 0
            let labels = Self.splitCSV(arguments["labels"])
            let receipt = try await github.setIssueLabels(owner: owner, repo: repo, number: number, labels: labels)
            let undo = allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: "github_set_labels",
                    undoArguments: [
                        "repo": "\(owner)/\(repo)",
                        "number": String(number),
                        "labels": receipt.previousLabels.joined(separator: ","),
                    ],
                    summary: "Restore previous labels on \(owner)/\(repo)#\(number)",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID,
                summary: "Set labels on \(owner)/\(repo)#\(number)",
                url: receipt.url,
                succeeded: true,
                undo: undo
            )

        case "github_update_issue_state":
            guard let github else { throw GitHubClientError.notConnected }
            let (owner, repo) = try Self.splitRepo(required(arguments, "repo"))
            let number = Int(required(arguments, "number")) ?? 0
            let state = required(arguments, "state")
            let receipt = try await github.updateIssueState(owner: owner, repo: repo, number: number, state: state)
            return WriteExecutionResult(
                id: writeID,
                summary: "Set \(owner)/\(repo)#\(number) to \(state)",
                url: receipt.url,
                succeeded: true,
                undo: nil
            )

        case "x_create_post":
            guard let x else { throw XClientError.notConnected }
            let text = required(arguments, "text")
            let replyTo = nonEmpty(arguments["reply_to_post_id"])
            let receipt = try await x.createPost(text: text, replyToPostID: replyTo)
            // Public X posts are NEVER undoable.
            return WriteExecutionResult(
                id: writeID, summary: "Posted on X", url: receipt.url, succeeded: true, undo: nil)

        case "x_bookmark_post":
            guard let x else { throw XClientError.notConnected }
            let postID = required(arguments, "post_id")
            let receipt = try await x.bookmarkPost(postID: postID)
            let undo = allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: "x_remove_bookmark",
                    undoArguments: ["post_id": postID],
                    summary: "Remove bookmark on post \(postID)",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Bookmarked X post \(postID)", url: receipt.url, succeeded: true, undo: undo)

        case "x_remove_bookmark":
            guard let x else { throw XClientError.notConnected }
            let postID = required(arguments, "post_id")
            let receipt = try await x.removeBookmark(postID: postID)
            let undo = allowUndoGeneration
                ? WriteUndoRecord(
                    undoToolName: "x_bookmark_post",
                    undoArguments: ["post_id": postID],
                    summary: "Bookmark post \(postID) again",
                    expiresAt: expiresAt
                )
                : nil
            return WriteExecutionResult(
                id: writeID, summary: "Removed bookmark on X post \(postID)", url: receipt.url, succeeded: true, undo: undo)

        case let name where name.hasPrefix(Self.remindersToolPrefix):
            return try await performReminders(
                toolName: name, arguments: arguments, writeID: writeID, now: now, expiresAt: expiresAt,
                allowUndoGeneration: allowUndoGeneration)

        default:
            throw NSError(
                domain: "ZweiConnectors.WriteToolRegistry",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown Write tool: \(toolName)"]
            )
        }
    }

    // MARK: Tool definitions

    private func gmailWriteTools(now: @escaping @Sendable () -> Date) -> [ChatTool] {
        [
            makeTool(
                name: "gmail_archive_message",
                description: "Archive a Gmail message by removing the INBOX label (Write).",
                parameters: ["message_id": "Gmail message ID to archive"],
                spec: WriteToolSpec(
                    service: .gmail,
                    kind: .gmailArchive,
                    actionVerbs: ["archive"],
                    requiresExplicitContent: false
                ) { args in
                    let id = args["message_id"] ?? ""
                    return WriteOperationPreview(
                        summary: "Archive Gmail message \(id)",
                        details: [ItemDetail(label: "Message ID", value: id)],
                        targetServiceID: id,
                        targetHints: [id]
                    )
                },
                now: now
            ),
            makeTool(
                name: "gmail_mark_read",
                description: "Mark a Gmail message as read (Write).",
                parameters: ["message_id": "Gmail message ID to mark as read"],
                spec: WriteToolSpec(
                    service: .gmail,
                    kind: .gmailMarkRead,
                    actionVerbs: ["mark read", "mark as read", "marked read"],
                    requiresExplicitContent: false
                ) { args in
                    let id = args["message_id"] ?? ""
                    return WriteOperationPreview(
                        summary: "Mark Gmail message \(id) as read",
                        details: [ItemDetail(label: "Message ID", value: id)],
                        targetServiceID: id,
                        targetHints: [id]
                    )
                },
                now: now
            ),
            makeTool(
                name: "gmail_mark_unread",
                description: "Mark a Gmail message as unread (Write).",
                parameters: ["message_id": "Gmail message ID to mark as unread"],
                spec: WriteToolSpec(
                    service: .gmail,
                    kind: .gmailMarkUnread,
                    actionVerbs: ["mark unread", "mark as unread"],
                    requiresExplicitContent: false
                ) { args in
                    let id = args["message_id"] ?? ""
                    return WriteOperationPreview(
                        summary: "Mark Gmail message \(id) as unread",
                        details: [ItemDetail(label: "Message ID", value: id)],
                        targetServiceID: id,
                        targetHints: [id]
                    )
                },
                now: now
            ),
            makeTool(
                name: "gmail_modify_labels",
                description: "Add or remove labels on a Gmail message (Write).",
                parameters: [
                    "message_id": "Gmail message ID",
                    "add_labels": "Comma-separated label IDs to add (or '')",
                    "remove_labels": "Comma-separated label IDs to remove (or '')",
                ],
                spec: WriteToolSpec(
                    service: .gmail,
                    kind: .gmailModifyLabels,
                    actionVerbs: ["label", "tag", "unlabel", "remove label", "add label", "star", "unstar"],
                    requiresExplicitContent: false
                ) { args in
                    let id = args["message_id"] ?? ""
                    let add = Self.splitCSV(args["add_labels"])
                    let remove = Self.splitCSV(args["remove_labels"])
                    var details = [ItemDetail(label: "Message ID", value: id)]
                    if !add.isEmpty { details.append(ItemDetail(label: "Add labels", value: add.joined(separator: ", "))) }
                    if !remove.isEmpty { details.append(ItemDetail(label: "Remove labels", value: remove.joined(separator: ", "))) }
                    return WriteOperationPreview(
                        summary: "Update labels on Gmail message \(id)",
                        details: details,
                        targetServiceID: id,
                        materialFields: add + remove,
                        targetHints: [id]
                    )
                },
                now: now
            ),
            makeTool(
                name: "gmail_send_email",
                description: "Send an email from the user's Gmail account (Write; cannot be undone).",
                parameters: [
                    "to": "Recipient email address",
                    "subject": "Email subject line",
                    "body": "Plain-text email body",
                    "reply_to_message_id": "Optional message ID being replied to (or '')",
                    "thread_id": "Optional Gmail thread ID (or '')",
                ],
                spec: WriteToolSpec(
                    service: .gmail,
                    kind: .gmailSend,
                    actionVerbs: ["send", "email", "reply"],
                    requiresExplicitContent: true
                ) { args in
                    let to = args["to"] ?? ""
                    let subject = args["subject"] ?? ""
                    let body = args["body"] ?? ""
                    return WriteOperationPreview(
                        summary: "Send email to \(to): \(subject)",
                        details: [
                            ItemDetail(label: "To", value: to),
                            ItemDetail(label: "Subject", value: subject),
                            ItemDetail(label: "Body", value: body),
                        ],
                        targetServiceID: nonEmpty(args["reply_to_message_id"]),
                        materialFields: [body, subject].filter { !$0.isEmpty },
                        targetHints: [to]
                    )
                },
                now: now
            ),
        ]
    }

    private func calendarWriteTools(now: @escaping @Sendable () -> Date) -> [ChatTool] {
        [
            makeTool(
                name: "calendar_move_event",
                description: "Move a Google Calendar event to a new start and end time (Write).",
                parameters: [
                    "event_id": "Google Calendar event ID",
                    "calendar_id": "Calendar ID (pass 'primary' for the primary calendar)",
                    "start": "New start time (ISO-8601)",
                    "end": "New end time (ISO-8601)",
                ],
                spec: WriteToolSpec(
                    service: .calendar,
                    kind: .calendarMoveEvent,
                    actionVerbs: ["move", "reschedule", "push", "shift"],
                    requiresExplicitContent: false
                ) { args in
                    let eventID = args["event_id"] ?? ""
                    let calID = nonEmpty(args["calendar_id"]) ?? "primary"
                    let start = args["start"] ?? ""
                    let end = args["end"] ?? ""
                    return WriteOperationPreview(
                        summary: "Move event \(eventID) to \(start)",
                        details: [
                            ItemDetail(label: "Event ID", value: eventID),
                            ItemDetail(label: "New start", value: start),
                            ItemDetail(label: "New end", value: end),
                        ],
                        targetServiceID: eventID,
                        targetSecondaryID: calID,
                        materialFields: [start].filter { !$0.isEmpty },
                        targetHints: [eventID]
                    )
                },
                now: now
            ),
            makeTool(
                name: "calendar_create_event",
                description: "Create a new Google Calendar event (Write).",
                parameters: [
                    "calendar_id": "Calendar ID ('primary')",
                    "summary": "Event title",
                    "start": "Start time (ISO-8601)",
                    "end": "End time (ISO-8601)",
                    "description": "Optional description (or '')",
                    "location": "Optional location (or '')",
                ],
                spec: WriteToolSpec(
                    service: .calendar,
                    kind: .calendarCreateEvent,
                    actionVerbs: ["create", "schedule", "book", "add event"],
                    requiresExplicitContent: false
                ) { args in
                    let summary = args["summary"] ?? ""
                    let start = args["start"] ?? ""
                    let end = args["end"] ?? ""
                    return WriteOperationPreview(
                        summary: "Create calendar event '\(summary)' at \(start)",
                        details: [
                            ItemDetail(label: "Title", value: summary),
                            ItemDetail(label: "Start", value: start),
                            ItemDetail(label: "End", value: end),
                        ],
                        materialFields: [summary, start].filter { !$0.isEmpty },
                        targetHints: [summary]
                    )
                },
                now: now
            ),
            makeTool(
                name: "calendar_delete_event",
                description: "Delete a Google Calendar event (Write).",
                parameters: [
                    "calendar_id": "Calendar ID ('primary')",
                    "event_id": "Google Calendar event ID to delete",
                ],
                spec: WriteToolSpec(
                    service: .calendar,
                    kind: .calendarDeleteEvent,
                    actionVerbs: ["delete", "cancel", "remove"],
                    requiresExplicitContent: false
                ) { args in
                    let eventID = args["event_id"] ?? ""
                    let calID = nonEmpty(args["calendar_id"]) ?? "primary"
                    return WriteOperationPreview(
                        summary: "Delete calendar event \(eventID)",
                        details: [ItemDetail(label: "Event ID", value: eventID)],
                        targetServiceID: eventID,
                        targetSecondaryID: calID,
                        targetHints: [eventID]
                    )
                },
                now: now
            ),
        ]
    }

    private func githubWriteTools(now: @escaping @Sendable () -> Date) -> [ChatTool] {
        [
            makeTool(
                name: "github_add_comment",
                description: "Post a comment on a GitHub issue or pull request (Write; cannot be undone).",
                parameters: [
                    "repo": "Repository in 'owner/name' form",
                    "number": "Issue or pull request number",
                    "body": "Comment body in Markdown",
                ],
                spec: WriteToolSpec(
                    service: .github,
                    kind: .githubAddComment,
                    actionVerbs: ["comment", "reply"],
                    requiresExplicitContent: true
                ) { args in
                    let repo = args["repo"] ?? ""
                    let number = args["number"] ?? ""
                    let body = args["body"] ?? ""
                    let target = "\(repo)#\(number)"
                    return WriteOperationPreview(
                        summary: "Comment on \(target)",
                        details: [
                            ItemDetail(label: "Target", value: target),
                            ItemDetail(label: "Body", value: body),
                        ],
                        targetServiceID: target,
                        materialFields: [body].filter { !$0.isEmpty },
                        targetHints: [repo, "#\(number)"]
                    )
                },
                now: now
            ),
            makeTool(
                name: "github_set_labels",
                description: "Replace the labels on a GitHub issue or pull request (Write).",
                parameters: [
                    "repo": "Repository in 'owner/name' form",
                    "number": "Issue or pull request number",
                    "labels": "Comma-separated label names",
                ],
                spec: WriteToolSpec(
                    service: .github,
                    kind: .githubSetLabels,
                    actionVerbs: ["label", "labels", "tag"],
                    requiresExplicitContent: false
                ) { args in
                    let repo = args["repo"] ?? ""
                    let number = args["number"] ?? ""
                    let labels = Self.splitCSV(args["labels"])
                    let target = "\(repo)#\(number)"
                    return WriteOperationPreview(
                        summary: "Set labels on \(target): \(labels.joined(separator: ", "))",
                        details: [
                            ItemDetail(label: "Target", value: target),
                            ItemDetail(label: "Labels", value: labels.joined(separator: ", ")),
                        ],
                        targetServiceID: target,
                        materialFields: labels,
                        targetHints: [repo, "#\(number)"]
                    )
                },
                now: now
            ),
            makeTool(
                name: "github_update_issue_state",
                description: "Close or reopen a GitHub issue (Write).",
                parameters: [
                    "repo": "Repository in 'owner/name' form",
                    "number": "Issue number",
                    "state": "'open' or 'closed'",
                ],
                spec: WriteToolSpec(
                    service: .github,
                    kind: .githubUpdateIssueState,
                    actionVerbs: ["close", "reopen"],
                    requiresExplicitContent: false
                ) { args in
                    let repo = args["repo"] ?? ""
                    let number = args["number"] ?? ""
                    let state = args["state"] ?? ""
                    let target = "\(repo)#\(number)"
                    return WriteOperationPreview(
                        summary: "Set \(target) to \(state)",
                        details: [
                            ItemDetail(label: "Target", value: target),
                            ItemDetail(label: "State", value: state),
                        ],
                        targetServiceID: target,
                        targetHints: [repo, "#\(number)"]
                    )
                },
                now: now
            ),
        ]
    }

    private func xWriteTools(now: @escaping @Sendable () -> Date) -> [ChatTool] {
        [
            makeTool(
                name: "x_create_post",
                description: "Publish a public post on X (Write; cannot be undone).",
                parameters: [
                    "text": "Post text",
                    "reply_to_post_id": "Optional post ID to reply to (or '')",
                ],
                spec: WriteToolSpec(
                    service: .x,
                    kind: .xPost,
                    actionVerbs: ["post", "tweet", "publish"],
                    requiresExplicitContent: true
                ) { args in
                    let text = args["text"] ?? ""
                    return WriteOperationPreview(
                        summary: "Post on X: \(text)",
                        details: [ItemDetail(label: "Text", value: text)],
                        targetServiceID: nonEmpty(args["reply_to_post_id"]),
                        materialFields: [text].filter { !$0.isEmpty },
                        targetHints: ["x", "post"]
                    )
                },
                now: now
            ),
            makeTool(
                name: "x_bookmark_post",
                description: "Bookmark a post on X (Write).",
                parameters: ["post_id": "X post ID to bookmark"],
                spec: WriteToolSpec(
                    service: .x,
                    kind: .xBookmark,
                    actionVerbs: ["bookmark"],
                    requiresExplicitContent: false
                ) { args in
                    let postID = args["post_id"] ?? ""
                    return WriteOperationPreview(
                        summary: "Bookmark X post \(postID)",
                        details: [ItemDetail(label: "Post ID", value: postID)],
                        targetServiceID: postID,
                        targetHints: [postID]
                    )
                },
                now: now
            ),
            makeTool(
                name: "x_remove_bookmark",
                description: "Remove a bookmark on X (Write).",
                parameters: ["post_id": "X post ID to unbookmark"],
                spec: WriteToolSpec(
                    service: .x,
                    kind: .xRemoveBookmark,
                    actionVerbs: ["unbookmark", "remove bookmark"],
                    requiresExplicitContent: false
                ) { args in
                    let postID = args["post_id"] ?? ""
                    return WriteOperationPreview(
                        summary: "Remove bookmark on X post \(postID)",
                        details: [ItemDetail(label: "Post ID", value: postID)],
                        targetServiceID: postID,
                        targetHints: [postID]
                    )
                },
                now: now
            ),
        ]
    }

    func makeTool(
        name: String,
        description: String,
        parameters: [String: String],
        spec: WriteToolSpec,
        now: @escaping @Sendable () -> Date
    ) -> ChatTool {
        let registry = self
        var parameters = parameters
        var writeSpec = spec
        if googleAccounts != nil, spec.service == .gmail || spec.service == .calendar {
            parameters[GoogleReadTools.accountArgument] = "Email of the specific Google account for this Write. Use google_list_accounts or the account on the Item."
            writeSpec.preview = { arguments in
                var preview = spec.preview(arguments)
                if let account = arguments[GoogleReadTools.accountArgument] {
                    preview.details.append(ItemDetail(label: "Google account", value: account))
                    preview.materialFields.append(account)
                }
                return preview
            }
        }
        return ChatTool(
            name: name, description: description, parameters: parameters, writeSpec: writeSpec,
            executeOutput: { arguments, context in
                let completed = spec.completeArguments?(arguments, context) ?? arguments
                let outcome = try await registry.perform(
                    toolName: name, arguments: completed, writeID: UUID(), now: now())
                let linkText = outcome.url.map { " (\($0.absoluteString))" } ?? ""
                return ChatToolOutput(
                    text: "\(outcome.summary)\(linkText)",
                    writeExecution: outcome
                )
            })
    }

    // MARK: Helpers

    func required(_ arguments: [String: String], _ key: String) -> String {
        (arguments[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func nonEmpty(_ value: String?) -> String? {
        let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func splitCSV(_ raw: String?) -> [String] {
        (raw ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func splitRepo(_ repo: String) throws -> (owner: String, name: String) {
        let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            throw GitHubClientError.invalidRepository(repo)
        }
        return (parts[0], parts[1])
    }

    private static func parseGitHubTarget(_ target: String) -> (owner: String, repo: String, number: Int)? {
        let hashParts = target.split(separator: "#", maxSplits: 1)
        guard hashParts.count == 2, let number = Int(hashParts[1]),
            let (owner, repo) = try? splitRepo(String(hashParts[0]))
        else { return nil }
        return (owner, repo, number)
    }
}
