import Foundation
import Combine

private func wdaLog(_ message: String) {
    print("[HAL WDA] \(message)")
    let logFile = URL(fileURLWithPath: "/tmp/hal_debug.log")
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[WDA \(timestamp)] \(message)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: logFile.path) {
            if let handle = try? FileHandle(forWritingTo: logFile) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: logFile)
        }
    }
}

@MainActor
class WDAMessageBridge: ObservableObject {
    static let shared = WDAMessageBridge()

    @Published var isConnected = false
    @Published var isPolling = false
    @Published var lastError: String?

    private var sessionId: String?
    private let wdaBaseURL = "http://localhost:8101"
    private let pollInterval: TimeInterval = 3
    private var pollTask: Task<Void, Never>?

    // Track the last seen message per contact to detect new incoming messages.
    // Key = contact name, Value = the cell name string of the last message we processed.
    private var lastSeenMessage: [String: String] = [:]
    private let lastSeenPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".hal/wda_last_seen.json")

    // Track conversations we're currently generating a reply for (don't re-enter)
    private var processingContacts: Set<String> = []

    // Backoff tracking: if WDA keeps failing (e.g. phone locked), slow down to avoid thrashing
    private var consecutiveFailures = 0
    private let maxBackoffInterval: TimeInterval = 60  // cap at 60s between polls
    private var currentPollInterval: TimeInterval = 7

    weak var daemonManager: SimpleDaemonManager?

    private init() {
        loadLastSeen()
    }

    // MARK: - Persistence

    private func loadLastSeen() {
        guard let data = try? Data(contentsOf: lastSeenPath),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        lastSeenMessage = dict
        wdaLog("Loaded last seen for \(lastSeenMessage.count) contacts")
    }

    private func saveLastSeen() {
        guard let data = try? JSONEncoder().encode(lastSeenMessage) else { return }
        try? data.write(to: lastSeenPath, options: .atomic)
    }

    // MARK: - WDA HTTP Helpers

    private func wdaRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil) async -> (Data?, Int) {
        let urlString = "\(wdaBaseURL)\(path)"
        guard let url = URL(string: urlString) else { return (nil, 0) }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        if let body = body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (data, statusCode)
        } catch {
            return (nil, 0)
        }
    }

    private func wdaJSON(_ path: String, method: String = "GET", body: [String: Any]? = nil) async -> [String: Any]? {
        let (data, status) = await wdaRequest(path, method: method, body: body)
        guard let data = data, status >= 200 && status < 300 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func createSession() async -> Bool {
        let body: [String: Any] = [
            "capabilities": [
                "alwaysMatch": ["platformName": "iOS"]
            ]
        ]
        guard let json = await wdaJSON("/session", method: "POST", body: body),
              let sessionInfo = json["value"] as? [String: Any],
              let sid = sessionInfo["sessionId"] as? String else {
            wdaLog("Failed to create WDA session")
            isConnected = false
            return false
        }
        sessionId = sid
        isConnected = true
        lastError = nil
        wdaLog("Created WDA session: \(sid)")
        return true
    }

    func ensureSession() async -> Bool {
        let (_, status) = await wdaRequest("/status")
        guard status == 200 else {
            isConnected = false
            lastError = "WDA not reachable at \(wdaBaseURL)"
            return false
        }

        if let sid = sessionId {
            let (data, checkStatus) = await wdaRequest("/session/\(sid)/source")
            if checkStatus == 200 {
                // Verify it's actual XML source and not an error body
                if let data = data, let body = String(data: data, encoding: .utf8),
                   body.contains("XCUIElement") || body.contains("<AppiumAUT>") {
                    isConnected = true
                    return true
                }
                // 200 but bad body — phone may be locked (WDA returns "Not authorized")
                if let data = data, let body = String(data: data, encoding: .utf8),
                   body.contains("Not authorized") || body.contains("not authorized") {
                    lastError = "Phone locked — unlock to resume"
                    wdaLog("Phone appears locked (Not authorized). Session \(sid) is valid but UI access denied.")
                    return false
                }
            }
            // Session truly expired (e.g. 404/invalid session id) — recreate
            if checkStatus == 404 || checkStatus == 500 {
                wdaLog("Session \(sid) expired (HTTP \(checkStatus)), recreating...")
                return await createSession()
            }
            // Other failure — don't recreate, just report
            wdaLog("Session check returned HTTP \(checkStatus)")
            return false
        }

        return await createSession()
    }

    func getPageSource() async -> String? {
        guard let sid = sessionId else { return nil }
        guard let json = await wdaJSON("/session/\(sid)/source"),
              let source = json["value"] as? String,
              source.count > 100  // Real page source is always large; errors are tiny
        else { return nil }
        return source
    }

    func findElement(predicate: String) async -> String? {
        guard let sid = sessionId else { return nil }
        let body: [String: Any] = [
            "using": "predicate string",
            "value": predicate
        ]
        guard let json = await wdaJSON("/session/\(sid)/element", method: "POST", body: body),
              let value = json["value"] as? [String: Any],
              let elementId = value["ELEMENT"] as? String else {
            return nil
        }
        return elementId
    }

    func tapElement(_ elementId: String) async {
        guard let sid = sessionId else { return }
        _ = await wdaRequest("/session/\(sid)/element/\(elementId)/click", method: "POST", body: [:])
    }

    func typeText(_ text: String) async {
        guard let sid = sessionId else { return }
        let body: [String: Any] = ["value": [text]]
        _ = await wdaRequest("/session/\(sid)/wda/keys", method: "POST", body: body)
    }

    func openMessagesApp() async {
        guard let sid = sessionId else { return }
        let body: [String: Any] = ["bundleId": "com.apple.MobileSMS"]
        _ = await wdaRequest("/session/\(sid)/wda/apps/launch", method: "POST", body: body)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
    }

    // MARK: - Polling Engine

    func startPolling() {
        guard pollTask == nil else { return }
        isPolling = true
        wdaLog("Starting iMessage polling (interval: \(pollInterval)s)")

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { break }
                await self.pollForNewMessages()
                try? await Task.sleep(nanoseconds: UInt64(self.currentPollInterval * 1_000_000_000))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
        isPolling = false
        wdaLog("Stopped iMessage polling")
    }

    private func pollForNewMessages() async {
        guard await ensureSession() else {
            consecutiveFailures += 1
            if consecutiveFailures <= 3 {
                wdaLog("Poll skipped: no WDA session (failure \(consecutiveFailures))")
            } else if consecutiveFailures == 4 {
                wdaLog("Poll failing repeatedly — phone may be locked. Backing off. Will retry silently.")
            }
            // Exponential backoff: 7, 14, 28, 56, 60(cap) seconds
            currentPollInterval = min(pollInterval * pow(2.0, Double(min(consecutiveFailures - 1, 4))), maxBackoffInterval)
            return
        }

        await openMessagesApp()
        await dismissAlerts()
        await navigateToConversationList()

        guard let source = await getPageSource() else {
            consecutiveFailures += 1
            if consecutiveFailures <= 3 {
                wdaLog("Poll: failed to get page source (failure \(consecutiveFailures))")
            }
            currentPollInterval = min(pollInterval * pow(2.0, Double(min(consecutiveFailures - 1, 4))), maxBackoffInterval)
            return
        }

        // Success — reset backoff
        if consecutiveFailures > 0 {
            wdaLog("Poll recovered after \(consecutiveFailures) failures")
        }
        consecutiveFailures = 0
        currentPollInterval = pollInterval

        // Parse conversation list: each cell name = "ContactName, LastMessage, Time"
        let conversations = parseConversationList(from: source)
        wdaLog("Poll: found \(conversations.count) conversations")
        if conversations.isEmpty { return }

        for conv in conversations {
            // Skip if we're already processing this contact
            guard !processingContacts.contains(conv.contactName) else { continue }

            // Check if this is a new message we haven't seen
            let previouslySeen = lastSeenMessage[conv.contactName]

            // First encounter: if conversation is marked "Unread", process it.
            // Otherwise seed the state and skip (prevents replying to old read conversations).
            if previouslySeen == nil {
                if conv.isUnread {
                    wdaLog("First encounter with \(conv.contactName) — Unread, will process")
                } else {
                    wdaLog("First encounter with \(conv.contactName) — seeding and skipping")
                    lastSeenMessage[conv.contactName] = conv.cellName
                    saveLastSeen()
                    continue
                }
            }

            // No change since last poll — skip
            guard conv.cellName != previouslySeen else { continue }

            // Cell name changed — update tracking
            lastSeenMessage[conv.contactName] = conv.cellName
            saveLastSeen()

            wdaLog("Conversation changed for \(conv.contactName): \(conv.messagePreview)")

            // Open the conversation to verify the LAST message is actually incoming
            let escaped = conv.contactName.replacingOccurrences(of: "'", with: "\\'")
            guard let cell = await findElement(predicate: "type == 'XCUIElementTypeCell' AND name BEGINSWITH '\(escaped)'") else {
                wdaLog("Could not find cell for \(conv.contactName)")
                continue
            }

            await tapElement(cell)
            try? await Task.sleep(nanoseconds: 1_200_000_000)

            guard let convSource = await getPageSource() else {
                wdaLog("Failed to get conversation source for \(conv.contactName)")
                await navigateToConversationList()
                continue
            }

            // Get ALL cell names from the transcript to check what the very last message is
            guard let lastCellData = getLastMessageInfo(from: convSource) else {
                wdaLog("Could not parse transcript for \(conv.contactName)")
                await navigateToConversationList()
                continue
            }

            // Only respond if the very last message is from the contact (not "Your iMessage")
            guard lastCellData.isIncoming else {
                wdaLog("Last message in \(conv.contactName) is outgoing — skipping")
                await navigateToConversationList()
                continue
            }

            // Extract recent messages for conversation context
            let recentMessages = getRecentMessages(from: convSource, count: 5)
            let context = formatConversationContext(recentMessages, currentSender: conv.contactName)

            wdaLog("New incoming message from \(conv.contactName): \(lastCellData.messageText)")
            if let ctx = context {
                wdaLog("Context (\(recentMessages.count - 1) prior messages): \(String(ctx.prefix(200)))")
            }

            // Mark as processing and handle
            processingContacts.insert(conv.contactName)
            await processIncomingMessage(contactName: conv.contactName, message: lastCellData.messageText, conversationContext: context)

            // Navigate back for next conversation
            await navigateToConversationList()
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    struct LastMessageInfo {
        let isIncoming: Bool
        let messageText: String
    }

    struct TranscriptMessage {
        let sender: String  // contact name or "You"
        let text: String
        let isIncoming: Bool
    }

    /// Extract the last N messages from the conversation transcript for context.
    private func getRecentMessages(from xmlSource: String, count: Int = 5) -> [TranscriptMessage] {
        guard let data = xmlSource.data(using: .utf8) else { return [] }

        let parser = SimpleXMLAttributeParser(data: data)
        let cellNames = parser.collectAttributes(
            elementType: "XCUIElementTypeCell",
            attributeName: "name",
            parentName: "TranscriptCollectionView"
        )

        var messages: [TranscriptMessage] = []

        for cellName in cellNames {
            guard !cellName.isEmpty else { continue }
            let lower = cellName.lowercased()

            // Skip chrome cells
            if lower.contains("notifications silenced") { continue }
            if lower == "delivered" || lower == "read" || lower == "sent" { continue }
            if lower.hasPrefix("today ") || lower.hasPrefix("yesterday ") { continue }

            // Outgoing: "Your iMessage, MessageText, Time" or "Your Text Message, ..."
            if cellName.hasPrefix("Your iMessage, ") || cellName.hasPrefix("Your Text Message, ") {
                let prefix = cellName.hasPrefix("Your iMessage, ") ? "Your iMessage, " : "Your Text Message, "
                let rest = String(cellName.dropFirst(prefix.count))
                let parts = rest.components(separatedBy: ", ")
                if parts.count >= 2 {
                    let text = parts.dropLast().joined(separator: ", ").trimmingCharacters(in: .whitespaces)
                    if !text.isEmpty {
                        messages.append(TranscriptMessage(sender: "You", text: text, isIncoming: false))
                    }
                }
                continue
            }

            // Incoming: "ContactName, MessageText, Time"
            let parts = cellName.components(separatedBy: ", ")
            if parts.count >= 3 {
                let sender = parts[0]
                let text = parts.dropFirst().dropLast().joined(separator: ", ").trimmingCharacters(in: .whitespaces)
                if !text.isEmpty {
                    messages.append(TranscriptMessage(sender: sender, text: text, isIncoming: true))
                }
            }
            // Link previews or other cells — include raw if short enough
            else if parts.count >= 1, !lower.isEmpty, lower.count < 200 {
                messages.append(TranscriptMessage(sender: "?", text: cellName, isIncoming: false))
            }
        }

        // Return last N messages
        return Array(messages.suffix(count))
    }

    /// Format recent messages as context string for the agent
    private func formatConversationContext(_ messages: [TranscriptMessage], currentSender: String) -> String? {
        guard messages.count > 1 else { return nil }  // No context if only the triggering message

        // Exclude the very last message (that's the triggering message, already passed separately)
        let context = messages.dropLast()
        guard !context.isEmpty else { return nil }

        var lines: [String] = []
        for msg in context {
            let label = msg.isIncoming ? msg.sender : "You (\(currentSender))"
            lines.append("\(label): \(msg.text)")
        }
        return lines.joined(separator: "\n")
    }

    /// Check the very last message cell in the transcript to determine if it's incoming or outgoing.
    private func getLastMessageInfo(from xmlSource: String) -> LastMessageInfo? {
        guard let data = xmlSource.data(using: .utf8) else { return nil }

        let parser = SimpleXMLAttributeParser(data: data)
        let cellNames = parser.collectAttributes(
            elementType: "XCUIElementTypeCell",
            attributeName: "name",
            parentName: "TranscriptCollectionView"
        )

        // Walk backwards through cells to find the last actual message (skip chrome)
        for cellName in cellNames.reversed() {
            // Skip empty or chrome-only cells
            guard !cellName.isEmpty else { continue }

            // Outgoing messages start with "Your iMessage, "
            if cellName.hasPrefix("Your iMessage, ") || cellName.hasPrefix("Your Text Message, ") {
                return LastMessageInfo(isIncoming: false, messageText: "")
            }

            // Chrome cells: timestamps, delivery status, notifications
            let lower = cellName.lowercased()
            if lower.contains("notifications silenced") { continue }
            if lower == "delivered" || lower == "read" || lower == "sent" { continue }
            if lower.hasPrefix("today ") || lower.hasPrefix("yesterday ") { continue }

            // This should be an incoming message: "ContactName, MessageText, Time"
            let parts = cellName.components(separatedBy: ", ")
            guard parts.count >= 3 else { continue }

            let messageText = parts.dropFirst().dropLast().joined(separator: ", ")
                .trimmingCharacters(in: .whitespaces)
            guard !messageText.isEmpty else { continue }

            return LastMessageInfo(isIncoming: true, messageText: messageText)
        }

        return nil
    }

    /// Dismiss common iOS alerts that block interaction (e.g. "Send Read Receipts", "Report Junk")
    private func dismissAlerts() async {
        // Try to dismiss any alert by tapping common dismiss buttons
        let dismissButtons = ["Not Now", "Don't Allow", "OK", "Cancel", "Close"]
        for buttonName in dismissButtons {
            if let btn = await findElement(predicate: "type == 'XCUIElementTypeButton' AND name == '\(buttonName)'") {
                await tapElement(btn)
                wdaLog("Dismissed alert via '\(buttonName)' button")
                try? await Task.sleep(nanoseconds: 500_000_000)
                return
            }
        }
    }

    private func navigateToConversationList() async {
        // The back button in Messages is named "backButton"
        if let backButton = await findElement(predicate: "name == 'backButton'") {
            await tapElement(backButton)
            try? await Task.sleep(nanoseconds: 800_000_000)
        }
    }

    // MARK: - Conversation List Parsing

    struct ConversationInfo {
        let contactName: String
        let messagePreview: String
        let cellName: String       // Full cell name for dedup
        let isUnread: Bool         // Has "Unread" indicator in cell name
    }

    private func parseConversationList(from xmlSource: String) -> [ConversationInfo] {
        // Cell name format: "ContactName, MessagePreview, Time"
        // e.g. "John Smith, Hal, is the economy headed to recession, 8:35 AM"
        // If last message was ours: cell still shows contact name but preview is our text
        guard let data = xmlSource.data(using: .utf8) else { return [] }

        var results: [ConversationInfo] = []
        let parser = SimpleXMLAttributeParser(data: data)
        let cellNames = parser.collectAttributes(
            elementType: "XCUIElementTypeCell",
            attributeName: "name",
            parentName: "ConversationList"
        )

        for cellName in cellNames {
            guard let parsed = parseConversationCellName(cellName) else { continue }
            results.append(parsed)
        }

        return results
    }

    /// Parse a cell name like "John Smith, Hal are you there, 8:35 AM"
    /// or "+1 (555) 123-4567, Unread, How's it going Hal, 12:00 PM"
    /// Returns nil for unparseable or group chats we can't handle yet
    private func parseConversationCellName(_ cellName: String) -> ConversationInfo? {
        var parts = cellName.components(separatedBy: ", ")
        guard parts.count >= 3 else { return nil }

        // The contact name is the first part
        let contactName = parts[0].trimmingCharacters(in: .whitespaces)
        guard !contactName.isEmpty else { return nil }

        // Check for and strip "Unread" indicator (appears as second field on fresh iPhones)
        let isUnread = parts.contains("Unread")
        parts.removeAll { $0 == "Unread" }
        guard parts.count >= 3 else { return nil }

        // The time is the last part
        // The message preview is everything between first and last comma-separated parts
        let messagePreview = parts.dropFirst().dropLast().joined(separator: ", ")
            .trimmingCharacters(in: .whitespaces)

        return ConversationInfo(
            contactName: contactName,
            messagePreview: messagePreview,
            cellName: cellName,
            isUnread: isUnread
        )
    }

    // MARK: - Agent Integration

    private func processIncomingMessage(contactName: String, message: String, conversationContext: String? = nil, followUpDepth: Int = 0) async {
        guard let daemon = daemonManager else {
            wdaLog("No daemon manager — can't process message from \(contactName)")
            processingContacts.remove(contactName)
            return
        }

        let agentKey = contactName
        let agent = daemon.getOrCreateAgent(for: agentKey)
        daemon.ensureSMSSession(for: agentKey, contactName: contactName)

        var fullMessage = """
            [iMessage from \(contactName)]
            IMPORTANT: You are responding via iMessage. Just reply with your text response directly — the iMessage system will deliver it automatically. Do NOT use delegate, text_message, or any messaging tools to reply. Your text output IS the iMessage reply. Keep responses conversational — max 3-4 sentences or a few brief bullet points. Emojis are fine.
            """

        // Include conversation context so the agent can see what was discussed recently
        if let context = conversationContext {
            fullMessage += """


            Recent conversation context (last few messages):
            \(context)
            """
        }

        fullMessage += """


        Latest message:
        \(message)
        """

        let (stream, continuation) = AsyncStream<String>.makeStream()
        var gotResponse = false

        let cancellable = agent.eventPublisher.sink { event in
            switch event {
            case .response(let text):
                gotResponse = true
                continuation.yield(text)
            case .completed(let result):
                if !gotResponse {
                    continuation.yield(result.response)
                }
                continuation.finish()
            case .error(let err):
                continuation.yield("Sorry, I hit an error: \(err)")
                continuation.finish()
            default:
                break
            }
        }

        let smsAgent = agent
        let msg = fullMessage
        let smsSessionId = daemon.smsSessionIDs[agentKey]
        let sm = daemon.sessionManager
        let contact = contactName

        Task.detached {
            Task { @MainActor in
                await smsAgent.run(msg)
            }

            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                continuation.yield("Sorry, I took too long to respond. Please try again.")
                continuation.finish()
            }

            var responseText = ""
            for await text in stream {
                responseText = text
                break
            }

            timeoutTask.cancel()
            cancellable.cancel()

            let reply = Self.sanitizeForIMessage(responseText)
            wdaLog("Sending iMessage reply to \(contact): \(String(reply.prefix(100)))...")

            Task { @MainActor [weak self] in
                guard let self = self else { return }

                // Re-open the conversation — poll loop may have navigated away
                await self.openMessagesApp()
                await self.navigateToConversationList()

                // Find and tap the contact's conversation to enter it
                let escaped = contact.replacingOccurrences(of: "'", with: "\\'")
                if let cell = await self.findElement(predicate: "type == 'XCUIElementTypeCell' AND name BEGINSWITH '\(escaped)'") {
                    await self.tapElement(cell)
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                } else {
                    wdaLog("Could not find conversation for \(contact) to send reply")
                    self.processingContacts.remove(contact)
                    return
                }

                await self.sendMessageInCurrentConversation(reply)

                if let sid = smsSessionId, let sm = sm {
                    sm.updateSession(sid, lastMessage: "iMsg: \(String(reply.prefix(80)))")
                }

                // After sending, check if user sent a follow-up while we were generating.
                // Wait a moment for Messages UI to update with our sent message.
                try? await Task.sleep(nanoseconds: 1_500_000_000)

                // Re-read the conversation transcript to see if last message is now incoming
                // (max 3 consecutive follow-ups to prevent infinite recursion)
                let depth = followUpDepth
                if depth < 3,
                   let convSource = await self.getPageSource(),
                   let lastMsg = self.getLastMessageInfo(from: convSource),
                   lastMsg.isIncoming {
                    // User sent a message while we were processing — handle it immediately
                    let followUpMessages = self.getRecentMessages(from: convSource, count: 5)
                    let followUpContext = self.formatConversationContext(followUpMessages, currentSender: contact)
                    wdaLog("Follow-up detected from \(contact) (depth \(depth + 1)): \(lastMsg.messageText)")
                    await self.processIncomingMessage(contactName: contact, message: lastMsg.messageText, conversationContext: followUpContext, followUpDepth: depth + 1)
                    // processIncomingMessage will handle navigating back and clearing processingContacts
                    return
                }

                // No follow-up — navigate back and update tracking
                await self.navigateToConversationList()
                try? await Task.sleep(nanoseconds: 500_000_000)

                // Update lastSeenMessage to the current cell name (which should show our reply)
                if let source = await self.getPageSource() {
                    let conversations = self.parseConversationList(from: source)
                    if let updated = conversations.first(where: { $0.contactName == contact }) {
                        self.lastSeenMessage[contact] = updated.cellName
                        self.saveLastSeen()
                    }
                }

                // Done processing this contact
                self.processingContacts.remove(contact)
            }
        }
    }

    // MARK: - Sending

    func sendMessageInCurrentConversation(_ text: String) async {
        guard let messageField = await findElement(predicate: "name == 'messageBodyField'") else {
            wdaLog("Could not find messageBodyField")
            return
        }

        await tapElement(messageField)
        try? await Task.sleep(nanoseconds: 500_000_000)

        await typeText(text)
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        // Send button only appears after text is typed — retry a few times
        var sendButton: String?
        for attempt in 1...3 {
            sendButton = await findElement(predicate: "name == 'sendButton'")
            if sendButton != nil { break }
            wdaLog("Send button not found (attempt \(attempt)/3), waiting...")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }

        guard let btn = sendButton else {
            wdaLog("Could not find sendButton after retries")
            return
        }

        await tapElement(btn)
        try? await Task.sleep(nanoseconds: 500_000_000)
        wdaLog("Message sent successfully")
    }

    // MARK: - Sanitization

    nonisolated private static func sanitizeForIMessage(_ text: String) -> String {
        var cleaned = text
        cleaned = cleaned.replacingOccurrences(of: "**", with: "")
        cleaned = cleaned.replacingOccurrences(of: "__", with: "")
        cleaned = cleaned.replacingOccurrences(of: "~~", with: "")
        cleaned = cleaned.replacingOccurrences(of: "### ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "## ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "# ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "```", with: "")
        cleaned = cleaned.replacingOccurrences(of: "`", with: "")
        cleaned = cleaned.replacingOccurrences(of: "•", with: "-")

        while cleaned.contains("\n\n\n") {
            cleaned = cleaned.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }

        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        if cleaned.count > 5000 {
            cleaned = String(cleaned.prefix(4997)) + "..."
        }

        return cleaned
    }
}

// MARK: - Simple XML Attribute Parser

/// Extracts `name` attributes from cells inside a named parent collection view.
/// Works for both ConversationList and TranscriptCollectionView.
class SimpleXMLAttributeParser: NSObject, XMLParserDelegate {
    private let parser: XMLParser
    private var results: [String] = []

    private var targetElementType: String = ""
    private var targetAttributeName: String = ""
    private var targetParentName: String = ""

    private var insideParent = false
    private var parentDepth = 0

    init(data: Data) {
        self.parser = XMLParser(data: data)
        super.init()
        self.parser.delegate = self
    }

    /// Collect attribute values from elements of a given type inside a named parent.
    func collectAttributes(elementType: String, attributeName: String, parentName: String) -> [String] {
        results = []
        targetElementType = elementType
        targetAttributeName = attributeName
        targetParentName = parentName
        insideParent = false
        parentDepth = 0
        parser.parse()
        return results
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attr: [String: String] = [:]) {
        let name = attr["name"] ?? ""
        let type = attr["type"] ?? elementName

        if name == targetParentName {
            insideParent = true
            parentDepth = 0
        }

        if insideParent {
            parentDepth += 1

            // Only collect from direct-ish children (depth 1 = immediate child of the collection view)
            // But cells can be nested, so collect from any depth
            if type == targetElementType, let value = attr[targetAttributeName], !value.isEmpty {
                results.append(value)
            }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if insideParent {
            parentDepth -= 1
            if parentDepth <= 0 {
                insideParent = false
            }
        }
    }
}
