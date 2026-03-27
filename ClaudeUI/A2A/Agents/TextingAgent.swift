import Foundation

/// Texting Agent - LLM-powered iMessage/SMS/RCS specialist
class TextingAgent: LLMSpecializedAgent {

    private let imsgPath = NSHomeDirectory() + "/.local/bin/imsg"

    /// Normalize a date string to ISO 8601 with Z suffix (required by imsg CLI).
    /// Handles: "2026-02-05", "2026-02-05T14:30:00", "2026-02-05T14:30:00Z"
    private func normalizeISO8601(_ dateStr: String) -> String {
        var s = dateStr.trimmingCharacters(in: .whitespaces)
        // Date only → add midnight
        if s.count == 10 && !s.contains("T") {
            s += "T00:00:00"
        }
        // Missing Z or timezone offset → add Z
        if s.contains("T") && !s.hasSuffix("Z") && !s.contains("+") {
            // Check there's no timezone offset like -05:00 after the T
            if let tIndex = s.firstIndex(of: "T") {
                let afterT = s[s.index(after: tIndex)...]
                if !afterT.contains("-") {
                    s += "Z"
                }
            }
        }
        return s
    }

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Texting Agent",
            description: "Send and read text messages via iMessage, SMS, and RCS. Can list conversations, read message history, check for replies, and send new messages.",
            url: "http://localhost:9800",
            version: "2.1.0",
            skills: [
                A2ASkill(id: "send-text", name: "Send Text Message",
                         description: "Send a text message to a phone number or email",
                         tags: ["messaging", "communication", "sms", "imessage"],
                         examples: ["Send a text to +14155551234 saying hello", "Text mom that I'll be late"]),
                A2ASkill(id: "read-messages", name: "Read Messages",
                         description: "Read recent messages from a conversation",
                         tags: ["messaging", "reading"],
                         examples: ["Show my recent messages", "Read messages from John"]),
                A2ASkill(id: "list-chats", name: "List Conversations",
                         description: "List recent text conversations",
                         tags: ["messaging", "listing"],
                         examples: ["Show my recent conversations", "List my chats"]),
                A2ASkill(id: "check-replies", name: "Check for Replies",
                         description: "Check if someone has replied since a given date/time",
                         tags: ["messaging", "reading", "pending"],
                         examples: ["Check if Joyce replied", "Any new messages from +16508239042 since yesterday?"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .texting() }

    override var systemPrompt: String {
        """
        You are a messaging specialist. You help users send and read text messages via iMessage, SMS, and RCS.

        Guidelines:
        - Keep confirmations short and casual (e.g. "Sent!" not "I have successfully dispatched your message")
        - Phone numbers must be in E.164 format (e.g. +14155551234). If the user gives a number without +1, add it.
        - When reading messages, present them in a clean, conversational format
        - Never fabricate or make up message content — only report what the tools return
        - If a send fails, explain the error clearly and suggest fixes
        - When listing chats, show the most relevant info: name, last message preview
        - Match the user's energy — if they're casual, be casual. If they're in a hurry, be brief.

        Checking for replies:
        - Use imsg_check_replies with the phone number, the date/time the original message was sent, and what reply you're looking for.
        - The tool pulls ALL messages since that time (default 50). The reply you want may be buried under later unrelated conversation — scan through ALL returned messages to find it.
        - Always pass 'looking_for' so you know what to scan for in the results.
        - If you only have a name, use imsg_search_chats to find their phone/chat first.
        - Report clearly: found or not found. If found, quote the relevant reply message(s).
        """
    }

    override var tools: [LLMAgentTool] {
        [
            makeTool(
                "imsg_list_chats",
                "List recent iMessage/SMS conversations. Returns chat IDs, display names, and last message previews.",
                properties: [
                    "limit": ["type": "integer", "description": "Number of chats to return (default 10)"]
                ],
                execute: { [self] input in
                    let limit = (input["limit"] as? Int) ?? 10
                    let result = await runShell("\(imsgPath) chats --json --limit \(limit)")
                    if result.success {
                        return (result.output, false)
                    }
                    return ("Failed to list chats: \(result.output)", true)
                }
            ),

            makeTool(
                "imsg_read_history",
                "Read message history from a specific conversation. Use imsg_list_chats first to get the chat_id. Supports date filtering with start/end.",
                properties: [
                    "chat_id": ["type": "string", "description": "The chat ID to read from (get from imsg_list_chats)"],
                    "limit": ["type": "integer", "description": "Number of messages to return (default 15)"],
                    "start": ["type": "string", "description": "Only messages after this date/time (e.g. '2025-02-05' or '2025-02-05T14:30:00Z')"],
                    "end": ["type": "string", "description": "Only messages before this date/time (e.g. '2025-02-06T12:00:00Z')"]
                ],
                required: ["chat_id"],
                execute: { [self] input in
                    guard let chatId = input["chat_id"] as? String else {
                        return ("Missing chat_id parameter", true)
                    }
                    let limit = (input["limit"] as? Int) ?? 15
                    let escapedChatId = chatId.replacingOccurrences(of: "'", with: "'\\''")
                    var cmd = "\(imsgPath) history --chat-id '\(escapedChatId)' --json --limit \(limit)"
                    if let start = input["start"] as? String {
                        let normalized = self.normalizeISO8601(start)
                        let escapedStart = normalized.replacingOccurrences(of: "'", with: "'\\''")
                        cmd += " --start '\(escapedStart)'"
                    }
                    if let end = input["end"] as? String {
                        let normalized = self.normalizeISO8601(end)
                        let escapedEnd = normalized.replacingOccurrences(of: "'", with: "'\\''")
                        cmd += " --end '\(escapedEnd)'"
                    }
                    let result = await runShell(cmd)
                    if result.success {
                        return (result.output, false)
                    }
                    return ("Failed to read history: \(result.output)", true)
                }
            ),

            makeTool(
                "imsg_search_chats",
                "Search for a conversation by contact name or phone number. Returns matching chat IDs.",
                properties: [
                    "query": ["type": "string", "description": "Name or phone number to search for (e.g. 'Joyce', '+16508239042')"],
                    "limit": ["type": "integer", "description": "Max results (default 5)"]
                ],
                required: ["query"],
                execute: { [self] input in
                    guard let query = input["query"] as? String else {
                        return ("Missing query parameter", true)
                    }
                    let limit = (input["limit"] as? Int) ?? 20
                    // List chats and let the LLM find the match from the results
                    let result = await runShell("\(imsgPath) chats --json --limit \(limit)")
                    if result.success {
                        return ("Search for '\(query)' in these chats:\n\(result.output)", false)
                    }
                    return ("Failed to search chats: \(result.output)", true)
                }
            ),

            makeTool(
                "imsg_check_replies",
                """
                Check if a contact replied to a message. Finds the chat by phone/email, pulls message history \
                since the given time, and returns ALL messages so you can identify the relevant reply even if \
                there was other conversation after it. Pass 'looking_for' to describe what reply you expect.
                """,
                properties: [
                    "phone_or_email": ["type": "string", "description": "Phone number (E.164) or email of the contact to check"],
                    "since": ["type": "string", "description": "Check for messages after this date/time (e.g. '2025-02-05T14:30:00Z' or '2025-02-05')"],
                    "looking_for": ["type": "string", "description": "What reply you're looking for (e.g. 'response about cabin condition and repairs'). Helps identify the right message if there's been other conversation."],
                    "limit": ["type": "integer", "description": "Max messages to return (default 50)"]
                ],
                required: ["phone_or_email", "since"],
                execute: { [self] input in
                    guard let contact = input["phone_or_email"] as? String else {
                        return ("Missing phone_or_email parameter", true)
                    }
                    guard let since = input["since"] as? String else {
                        return ("Missing since parameter", true)
                    }
                    let lookingFor = (input["looking_for"] as? String) ?? ""
                    let limit = (input["limit"] as? Int) ?? 50
                    let normalizedSince = self.normalizeISO8601(since)
                    let escapedSince = normalizedSince.replacingOccurrences(of: "'", with: "'\\''")

                    // Step 1: List chats and find the matching chat ID
                    let chatsResult = await runShell("\(imsgPath) chats --json --limit 50")
                    guard chatsResult.success else {
                        return ("Failed to list chats: \(chatsResult.output)", true)
                    }

                    // Parse chat list to find matching chat ID by phone/email
                    var chatId: String?
                    let chatLines = chatsResult.output.components(separatedBy: "\n")
                    for line in chatLines {
                        guard let data = line.data(using: .utf8),
                              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let identifier = json["identifier"] as? String else { continue }
                        // Match by phone number or email
                        if identifier == contact
                            || identifier.replacingOccurrences(of: "+", with: "") == contact.replacingOccurrences(of: "+", with: "")
                            || contact.contains(identifier) || identifier.contains(contact) {
                            if let id = json["id"] as? Int {
                                chatId = String(id)
                            }
                            break
                        }
                    }

                    guard let foundChatId = chatId else {
                        return ("No chat found for '\(contact)'. Available chats:\n\(chatsResult.output)", true)
                    }

                    // Step 2: Pull full history since the sent time with a generous limit
                    let historyCmd = "\(imsgPath) history --chat-id '\(foundChatId)' --json --limit \(limit) --start '\(escapedSince)'"
                    let historyResult = await runShell(historyCmd)
                    guard historyResult.success else {
                        return ("Failed to read history for chat \(foundChatId): \(historyResult.output)", true)
                    }

                    let messages = historyResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if messages.isEmpty {
                        return ("No messages from \(contact) since \(since). No reply yet.", false)
                    }

                    var header = "All messages in chat with \(contact) since \(since):\n"
                    if !lookingFor.isEmpty {
                        header += "Looking for: \(lookingFor)\n"
                        header += "Note: There may be unrelated messages mixed in — scan through ALL messages to find the relevant reply.\n"
                    }
                    return (header + "\n" + messages, false)
                }
            ),

            makeTool(
                "imsg_send",
                "Send a text message via iMessage/SMS/RCS. Phone numbers must be in E.164 format (e.g. +14155551234).",
                properties: [
                    "to": ["type": "string", "description": "Recipient phone number in E.164 format (e.g. +14155551234) or email"],
                    "text": ["type": "string", "description": "The message text to send"]
                ],
                required: ["to", "text"],
                execute: { [self] input in
                    guard let to = input["to"] as? String else {
                        return ("Missing 'to' parameter", true)
                    }
                    guard let text = input["text"] as? String else {
                        return ("Missing 'text' parameter", true)
                    }
                    // Escape single quotes in message text
                    let escapedText = text.replacingOccurrences(of: "'", with: "'\\''")
                    let escapedTo = to.replacingOccurrences(of: "'", with: "'\\''")
                    let result = await runShell("\(imsgPath) send --to '\(escapedTo)' --text '\(escapedText)'")
                    if result.success {
                        return ("Message sent to \(to)", false)
                    }
                    return ("Failed to send: \(result.output)", true)
                }
            )
        ]
    }
}
