import Foundation
import ZweiDomain

public enum GoogleReadTools {
    public static let accountArgument = "account"
    public static let accountGuidance = """
        Gmail searches and Calendar listings cover every connected account when account is empty. Set account to an
        email address only when the user or Workflow specifies one. For a message, thread, attachment or event
        lookup, pass the Google account shown with the original result.
        """

    public static func make(gmail: any GmailClient, calendar: any CalendarClient,
                            accounts: @escaping GoogleAccountProvider) -> [ChatTool] {
        wrap(GmailTools.tools(client: gmail), collection: "gmail_search", accounts: accounts,
             tools: { $0.gmail.map { GmailTools.tools(client: $0) } ?? [] })
        + wrap(CalendarTools.tools(client: calendar), collection: "calendar_list_events", accounts: accounts,
               tools: { $0.calendar.map { CalendarTools.tools(client: $0) } ?? [] })
        + [ChatTool(name: "google_list_accounts", description: "List connected Google accounts and available services.") { _ in
            let connected = try await accounts()
            return connected.isEmpty ? "No Google accounts are connected." : connected.map { account in
                let services = [account.gmail == nil ? nil : "Gmail", account.calendar == nil ? nil : "Calendar"]
                return "\(account.id): \(services.compactMap { $0 }.joined(separator: ", "))"
            }.joined(separator: "\n")
        }]
    }

    private static func wrap(
        _ templates: [ChatTool], collection: String, accounts: @escaping GoogleAccountProvider,
        tools: @escaping @Sendable (GoogleConnectorAccount) -> [ChatTool]
    ) -> [ChatTool] {
        templates.map { template in
            let lists = template.name == collection
            var tool = template
            tool.parameters[accountArgument] = lists
                ? "Google account email when explicitly requested. Pass an empty string for all connected accounts."
                : "Google account email shown with the original result. Pass an empty string only if one is connected."
            tool.optionalParameters.insert(accountArgument)
            tool.description += " " + accountGuidance
            tool.execute = { arguments, context in
                let requested = arguments[accountArgument]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                let connected = try await accounts().compactMap { account in
                    tools(account).first { $0.name == template.name }.map { (account, $0) }
                }
                let selected = requested.isEmpty ? connected : connected.filter { $0.0.id.lowercased() == requested }
                guard !selected.isEmpty else {
                    if requested.isEmpty { throw GmailError.notConnected }
                    throw GoogleAccountError.unavailable(requested)
                }
                if !lists && selected.count > 1 { throw GoogleAccountError.choose(selected.map { $0.0.id }) }
                var output = ChatToolOutput(text: "")
                var notes: [String] = []
                var succeeded = false
                var lastError: (any Error)?
                for (account, connectorTool) in selected {
                    do {
                        let result = try await connectorTool.execute(arguments, context)
                        succeeded = true
                        output.items += result.items.map(account.item)
                        output.citations += result.citations
                        if let footer = result.footer { notes.append("\(account.id): \(footer)") }
                        if result.items.isEmpty { notes.append("\(account.id): \(result.text)") }
                    } catch {
                        try Task.checkCancellation()
                        lastError = error
                        notes.append("\(account.id): \(error.localizedDescription)")
                    }
                }
                if !succeeded, selected.count == 1, let lastError { throw lastError }
                output.text = notes.joined(separator: "\n")
                output.footer = notes.isEmpty ? nil : output.text
                return output
            }
            return tool
        }
    }
}
