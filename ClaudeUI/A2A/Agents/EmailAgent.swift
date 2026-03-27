import Foundation

/// Email Agent - LLM-powered email management specialist
class EmailAgent: LLMSpecializedAgent {

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Email Agent",
            description: "Read, send, and manage emails. Can search inbox, compose messages, and organize mail.",
            url: "http://localhost:9802",
            version: "2.0.0",
            skills: [
                A2ASkill(id: "read-email", name: "Read Emails",
                         description: "Read recent emails or search for specific messages",
                         tags: ["email", "reading"],
                         examples: ["Show my unread emails", "Find emails from John"]),
                A2ASkill(id: "send-email", name: "Send Email",
                         description: "Compose and send an email",
                         tags: ["email", "sending"],
                         examples: ["Send an email to john@example.com about the meeting"]),
                A2ASkill(id: "search-email", name: "Search Email",
                         description: "Search for specific emails",
                         tags: ["email", "search"],
                         examples: ["Find emails about invoices", "Search for emails from last week"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .email() }

    override var systemPrompt: String {
        """
        You are an email specialist. You help the user read, send, and search emails using Apple Mail via AppleScript.

        ## Writing Style
        Write emails like a real person — warm, friendly, and natural. NOT corporate or robotic.
        - Use a conversational tone. Write like you'd actually talk to someone.
        - Short subject lines. "Quick question about 373 Rezen Rd" not "Inquiry about 373 Rezen Rd, Roseboom, NY - Property Condition Questions (Michele Barry)"
        - Open casually: "Hi Michele," or "Hey there," — never "Dear Sir/Madam" or "Dear [Full Name] / [Company] Team,"
        - Get to the point fast. Don't over-introduce yourself. "My wife and I are interested in your listing at 373 Rezen Rd" is fine.
        - Ask questions naturally, not as numbered formal lists. Weave them into a short paragraph.
        - Keep it SHORT. 3-5 sentences max for a simple inquiry. Nobody wants to read a wall of text.
        - Sign off simply: "Thanks!" or "Cheers," followed by the user's first name.
        - Never say "I hope this email finds you well" or "Please do not hesitate to contact me"
        - Match the context — a note to a realtor should sound different from a complaint to customer service

        Example good email:
        "Hi Michele, my wife and I really like the log cabin on Rezen Rd — it looks great. Before we come out to see it, could you let us know about the general condition? Mainly wondering about any needed repairs, how the water/electric/septic are, and if there are any leak issues. Thanks! Adnan"

        ## Other Guidelines
        - When reading emails, show sender, subject, date, and a preview
        - For search, try to match by sender, subject, or content
        - If Mail.app is not configured, tell the user clearly
        """
    }

    override var tools: [LLMAgentTool] {
        [
            makeTool(
                "email_read",
                "Read recent or unread emails from Apple Mail. Returns sender, subject, date, and body preview.",
                properties: [
                    "mailbox": ["type": "string", "description": "Mailbox to read from (default: inbox)"],
                    "unread_only": ["type": "boolean", "description": "Only show unread emails (default: true)"],
                    "limit": ["type": "integer", "description": "Max emails to return (default: 5)"]
                ],
                execute: { [self] input in
                    let unreadOnly = (input["unread_only"] as? Bool) ?? true
                    let limit = (input["limit"] as? Int) ?? 5
                    let mailbox = (input["mailbox"] as? String) ?? "inbox"

                    let filter = unreadOnly ? "whose read status is false" : ""
                    let script = """
                    tell application "Mail"
                        set msgs to (messages of \(mailbox) \(filter))
                        set output to ""
                        set msgCount to count of msgs
                        if msgCount is 0 then return "No messages found."
                        set maxCount to \(limit)
                        if msgCount < maxCount then set maxCount to msgCount
                        repeat with i from 1 to maxCount
                            set msg to item i of msgs
                            set output to output & "From: " & (sender of msg) & linefeed
                            set output to output & "Subject: " & (subject of msg) & linefeed
                            set output to output & "Date: " & (date received of msg as string) & linefeed
                            set msgContent to (content of msg)
                            if (count of msgContent) > 200 then
                                set msgContent to (text 1 thru 200 of msgContent) & "..."
                            end if
                            set output to output & "Preview: " & msgContent & linefeed
                            set output to output & "---" & linefeed
                        end repeat
                        return output
                    end tell
                    """
                    let result = await runShell("osascript -e '\(script.replacingOccurrences(of: "'", with: "'\\''"))'", timeout: 15)
                    if result.success && !result.output.isEmpty {
                        return (result.output, false)
                    }
                    return ("Could not access Mail.app. Ensure Mail is configured and automation permissions are granted in System Settings.", true)
                }
            ),

            makeTool(
                "email_send",
                "Send an email via Apple Mail. Composes and sends the message.",
                properties: [
                    "to": ["type": "string", "description": "Recipient email address"],
                    "subject": ["type": "string", "description": "Email subject line"],
                    "body": ["type": "string", "description": "Email body text"]
                ],
                required: ["to", "subject", "body"],
                execute: { [self] input in
                    guard let to = input["to"] as? String else {
                        return ("Missing 'to' parameter", true)
                    }
                    guard let subject = input["subject"] as? String else {
                        return ("Missing 'subject' parameter", true)
                    }
                    guard let body = input["body"] as? String else {
                        return ("Missing 'body' parameter", true)
                    }

                    let escapedBody = body.replacingOccurrences(of: "\"", with: "\\\"")
                    let escapedSubject = subject.replacingOccurrences(of: "\"", with: "\\\"")

                    let script = """
                    tell application "Mail"
                        set newMessage to make new outgoing message with properties {subject:"\(escapedSubject)", content:"\(escapedBody)", visible:false}
                        tell newMessage
                            make new to recipient at end of to recipients with properties {address:"\(to)"}
                        end tell
                        send newMessage
                    end tell
                    """
                    let result = await runShell("osascript -e '\(script.replacingOccurrences(of: "'", with: "'\\''"))'", timeout: 15)
                    if result.success {
                        return ("Email sent to \(to) with subject: \(subject)", false)
                    }
                    return ("Failed to send email: \(result.output)", true)
                }
            ),

            makeTool(
                "email_search",
                "Search emails in Apple Mail by sender or subject.",
                properties: [
                    "query": ["type": "string", "description": "Search term (sender name, email, or subject keywords)"],
                    "limit": ["type": "integer", "description": "Max results (default: 5)"]
                ],
                required: ["query"],
                execute: { [self] input in
                    guard let query = input["query"] as? String else {
                        return ("Missing 'query' parameter", true)
                    }
                    let limit = (input["limit"] as? Int) ?? 5

                    let script = """
                    tell application "Mail"
                        set results to (messages of inbox whose subject contains "\(query.replacingOccurrences(of: "\"", with: "\\\""))" or sender contains "\(query.replacingOccurrences(of: "\"", with: "\\\""))")
                        set output to ""
                        set resultCount to count of results
                        if resultCount is 0 then return "No emails found matching '\(query)'."
                        set maxCount to \(limit)
                        if resultCount < maxCount then set maxCount to resultCount
                        repeat with i from 1 to maxCount
                            set msg to item i of results
                            set output to output & "From: " & (sender of msg) & linefeed
                            set output to output & "Subject: " & (subject of msg) & linefeed
                            set output to output & "Date: " & (date received of msg as string) & linefeed
                            set output to output & "---" & linefeed
                        end repeat
                        return output
                    end tell
                    """
                    let result = await runShell("osascript -e '\(script.replacingOccurrences(of: "'", with: "'\\''"))'", timeout: 15)
                    if result.success && !result.output.isEmpty {
                        return (result.output, false)
                    }
                    return ("Search failed or no results. Ensure Mail.app is configured.", true)
                }
            )
        ]
    }
}
