import Foundation
import Network
import AppKit
import Combine

// MARK: - HAL Daemon HTTP Server
// Allows sending tasks to HAL via HTTP from anywhere on your network

@MainActor
class HALDaemonServer: ObservableObject {
    static let shared = HALDaemonServer()

    @Published var isRunning = false
    @Published var port: UInt16 = 9999
    @Published var lastRequest: String?
    @Published var requestCount: Int = 0

    private var listener: NWListener?

    // SMS agent pool — keyed by phone number for conversation continuity
    private var smsAgents: [String: Agent] = [:]

    private init() {}

    func start() {
        guard !isRunning else { return }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true

            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)

            listener?.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        print("[HAL Daemon] HTTP server listening on port \(self?.port ?? 0)")
                        print("[HAL Daemon] Send tasks: curl -X POST http://localhost:\(self?.port ?? 0)/task -d 'your task here'")
                    case .failed(let error):
                        print("[HAL Daemon] Server failed: \(error)")
                        self?.isRunning = false
                    case .cancelled:
                        self?.isRunning = false
                    default:
                        break
                    }
                }
            }

            listener?.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            listener?.start(queue: .main)
        } catch {
            print("[HAL Daemon] Failed to start: \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .main)

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self, let data = data else {
                connection.cancel()
                return
            }

            let request = String(data: data, encoding: .utf8) ?? ""
            Task { @MainActor in
                self.handleHTTPRequest(request, connection: connection)
            }
        }
    }

    private func handleHTTPRequest(_ request: String, connection: NWConnection) {
        requestCount += 1
        lastRequest = request

        // Parse HTTP request
        let lines = request.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            sendResponse(connection, status: 400, body: "Bad Request")
            return
        }

        let parts = firstLine.components(separatedBy: " ")
        guard parts.count >= 2 else {
            sendResponse(connection, status: 400, body: "Bad Request")
            return
        }

        let method = parts[0]
        let path = parts[1]

        // Find body (after empty line)
        var body = ""
        if let emptyLineIndex = lines.firstIndex(of: "") {
            body = lines.dropFirst(emptyLineIndex + 1).joined(separator: "\n")
        }

        switch (method, path) {
        case ("GET", "/"):
            sendResponse(connection, status: 200, body: """
                HAL Daemon Server v1.0

                Endpoints:
                - POST /task - Submit a task (body = task prompt)
                - POST /urgent - Submit an urgent task
                - POST /sms - Twilio SMS webhook (receives SMS, responds via TwiML)
                - GET /status - Get HAL status
                - GET /queue - Get pending tasks

                Example:
                curl -X POST http://localhost:\(port)/task -d 'Search for flights to NYC'
                """)

        case ("POST", "/task"):
            let taskId = TaskInboxWatcher.shared.queueTask(body, priority: .normal)
            sendResponse(connection, status: 202, body: "Task queued: \(taskId)")

            // Also announce it
            Task {
                await speakAnnouncement("New task received")
            }

        case ("POST", "/urgent"):
            let taskId = TaskInboxWatcher.shared.queueTask(body, priority: .urgent)
            sendResponse(connection, status: 202, body: "Urgent task queued: \(taskId)")

            Task {
                await speakAnnouncement("Urgent task received")
            }

        case ("GET", "/status"):
            let status = """
                {
                    "daemon": "running",
                    "pendingTasks": \(TaskInboxWatcher.shared.pendingTasks.count),
                    "completedTasks": \(TaskInboxWatcher.shared.completedTasks.count),
                    "requestCount": \(requestCount)
                }
                """
            sendResponse(connection, status: 200, body: status, contentType: "application/json")

        case ("GET", "/queue"):
            let tasks = TaskInboxWatcher.shared.pendingTasks.map { task in
                "[\(task.priority.rawValue)] \(task.prompt.prefix(80))"
            }.joined(separator: "\n")
            sendResponse(connection, status: 200, body: tasks.isEmpty ? "No pending tasks" : tasks)

        case ("POST", "/sms"):
            let params = parseFormBody(body)
            guard let messageBody = params["Body"], let from = params["From"] else {
                sendTwiMLResponse(connection, message: "Sorry, I couldn't read your message.")
                return
            }
            print("[HAL SMS] Incoming from \(from): \(messageBody)")
            Task {
                await self.handleSMS(from: from, message: messageBody, connection: connection)
            }

        default:
            sendResponse(connection, status: 404, body: "Not Found")
        }
    }

    // MARK: - SMS Handling

    /// Public entry point for SMS requests routed from SimpleDaemonManager
    func handleIncomingSMS(request: String, connection: NWConnection) {
        // Parse HTTP body
        let lines = request.components(separatedBy: "\r\n")
        var body = ""
        if let emptyLineIndex = lines.firstIndex(of: "") {
            body = lines.dropFirst(emptyLineIndex + 1).joined(separator: "\n")
        }

        let params = parseFormBody(body)
        guard let messageBody = params["Body"], let from = params["From"] else {
            sendTwiMLResponse(connection, message: "Sorry, I couldn't read your message.")
            return
        }
        print("[HAL SMS] Incoming from \(from): \(messageBody)")
        Task {
            await self.handleSMS(from: from, message: messageBody, connection: connection)
        }
    }

    private func handleSMS(from phoneNumber: String, message: String, connection: NWConnection) async {
        // Get or create an Agent for this phone number
        let agent = getOrCreateSMSAgent(for: phoneNumber)

        // Use AsyncStream to bridge Combine events to async/await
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

        // Run the agent in a separate task
        Task {
            await agent.run(message)
        }

        // Wait for response with a 25-second timeout (Twilio allows ~30s)
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            continuation.yield("Still thinking... I'll text you when I'm done.")
            continuation.finish()
        }

        var responseText = ""
        for await text in stream {
            responseText = text
            break // Take the first response
        }

        timeoutTask.cancel()
        cancellable.cancel()

        let reply = sanitizeForSMS(responseText)
        print("[HAL SMS] Replying to \(phoneNumber): \(reply.prefix(100))...")
        sendTwiMLResponse(connection, message: reply)
    }

    private func getOrCreateSMSAgent(for phoneNumber: String) -> Agent {
        if let existing = smsAgents[phoneNumber] {
            return existing
        }

        // Create a working directory for this phone number's conversation
        let sanitizedPhone = phoneNumber.replacingOccurrences(of: "+", with: "").replacingOccurrences(of: " ", with: "")
        let smsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hal/sms/\(sanitizedPhone)")

        try? FileManager.default.createDirectory(at: smsDir, withIntermediateDirectories: true)

        var config = AgentConfig()
        config.enablePlanning = false
        config.maxIterations = 10

        let agent = Agent(workingDirectory: smsDir, config: config)
        smsAgents[phoneNumber] = agent
        print("[HAL SMS] Created new agent for \(phoneNumber) at \(smsDir.path)")
        return agent
    }

    // MARK: - SMS Helpers

    private func parseFormBody(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        let pairs = body.components(separatedBy: "&")
        for pair in pairs {
            let kv = pair.components(separatedBy: "=")
            guard kv.count == 2 else { continue }
            let key = kv[0].removingPercentEncoding ?? kv[0]
            let value = kv[1]
                .replacingOccurrences(of: "+", with: " ")
                .removingPercentEncoding ?? kv[1]
            result[key] = value
        }
        return result
    }

    private func sendTwiMLResponse(_ connection: NWConnection, message: String) {
        // XML-escape the message
        let escaped = message
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")

        let twiml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Response><Message>\(escaped)</Message></Response>"
        sendResponse(connection, status: 200, body: twiml, contentType: "text/xml")
    }

    /// Truncate and strip markdown for SMS delivery (max 1500 chars)
    private func sanitizeForSMS(_ text: String) -> String {
        var cleaned = text
        // Strip markdown bold/italic
        cleaned = cleaned.replacingOccurrences(of: "**", with: "")
        cleaned = cleaned.replacingOccurrences(of: "__", with: "")
        cleaned = cleaned.replacingOccurrences(of: "~~", with: "")
        // Strip markdown headers
        cleaned = cleaned.replacingOccurrences(of: "### ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "## ", with: "")
        cleaned = cleaned.replacingOccurrences(of: "# ", with: "")
        // Strip code fences
        cleaned = cleaned.replacingOccurrences(of: "```", with: "")
        // Strip inline code backticks
        cleaned = cleaned.replacingOccurrences(of: "`", with: "")

        // Truncate to 1500 chars
        if cleaned.count > 1500 {
            cleaned = String(cleaned.prefix(1497)) + "..."
        }

        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendResponse(_ connection: NWConnection, status: Int, body: String, contentType: String = "text/plain") {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 202: statusText = "Accepted"
        case 400: statusText = "Bad Request"
        case 404: statusText = "Not Found"
        default: statusText = "Unknown"
        }

        let response = """
            HTTP/1.1 \(status) \(statusText)\r
            Content-Type: \(contentType)\r
            Content-Length: \(body.utf8.count)\r
            Connection: close\r
            \r
            \(body)
            """

        connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

// MARK: - Voice Announcements

func speakAnnouncement(_ text: String) async {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    process.arguments = ["-v", "Samantha", text]  // Samantha is a nice macOS voice

    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        print("[HAL] Voice announcement failed: \(error)")
    }
}

// MARK: - System Integration

@MainActor
class HALSystemIntegration {
    static let shared = HALSystemIntegration()

    private init() {}

    /// Open HAL from anywhere using a global hotkey (requires Accessibility permission)
    func setupGlobalHotkey() {
        // Note: This would require additional setup with CGEvent taps
        // For now, users can use Alfred/Raycast integration
        print("[HAL] Global hotkey setup - use Alfred/Raycast for quick access")
    }

    /// Add HAL to menu bar for quick status
    func setupMenuBarIcon() {
        // This would create an NSStatusItem
        print("[HAL] Menu bar icon available in main app")
    }

    /// Watch clipboard for actionable content
    func startClipboardWatcher() {
        Task {
            var lastClipboard = ""
            while true {
                if let content = NSPasteboard.general.string(forType: .string),
                   content != lastClipboard {
                    lastClipboard = content
                    analyzeClipboardContent(content)
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000) // Check every 2 seconds
            }
        }
    }

    private func analyzeClipboardContent(_ content: String) {
        // Detect actionable patterns
        let patterns: [(regex: String, suggestion: String)] = [
            ("unsubscribe", "Looks like an unsubscribe link - want me to handle it?"),
            ("https://.*cancel", "Detected a cancellation link - need help canceling?"),
            ("error:|exception:|failed:", "Copied an error message - want me to help debug?"),
            ("^\\d{10,}$", "Phone number copied - want me to look it up?"),
        ]

        for (pattern, suggestion) in patterns {
            if content.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                ProactiveSuggestionEngine.shared.suggestions.append(ProactiveSuggestion(
                    trigger: .contextualHint(context: "clipboard"),
                    message: suggestion,
                    action: "process_clipboard",
                    priority: 3
                ))

                // Only one suggestion per clipboard
                break
            }
        }
    }
}

// MARK: - Quick Actions

struct HALQuickAction: Identifiable {
    let id = UUID()
    let name: String
    let icon: String
    let prompt: String
}

let defaultQuickActions: [HALQuickAction] = [
    HALQuickAction(
        name: "Unsubscribe All",
        icon: "envelope.badge.shield.half.filled",
        prompt: "Find all marketing emails from the last week and unsubscribe from them"
    ),
    HALQuickAction(
        name: "Summarize Inbox",
        icon: "envelope.open",
        prompt: "Summarize my unread emails from today"
    ),
    HALQuickAction(
        name: "Cancel Subscriptions",
        icon: "creditcard.trianglebadge.exclamationmark",
        prompt: "Help me find and cancel unused subscriptions"
    ),
    HALQuickAction(
        name: "Clean Downloads",
        icon: "arrow.down.circle",
        prompt: "List files in my Downloads folder older than 30 days that can be deleted"
    ),
    HALQuickAction(
        name: "Daily Briefing",
        icon: "newspaper",
        prompt: "Give me a morning briefing: weather, calendar events, and top news"
    ),
    HALQuickAction(
        name: "Debug Last Error",
        icon: "ladybug",
        prompt: "Look at my most recent error in the terminal and help me fix it"
    ),
]
