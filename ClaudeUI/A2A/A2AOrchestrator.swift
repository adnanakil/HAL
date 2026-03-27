import Foundation
import Combine

/// A2A Orchestrator - Bridges the main Claude agent with specialized A2A agents
/// Registers as tools in the existing ToolRegistry system
@MainActor
class A2AOrchestrator: ObservableObject {
    static let shared = A2AOrchestrator()

    @Published var isInitialized = false
    @Published var agentStatuses: [String: Bool] = [:]

    private var registry: A2AAgentRegistry

    init() {
        self.registry = A2AAgentRegistry.shared
    }

    // MARK: - Initialization

    /// Initialize all A2A agents and their servers
    func initialize() {
        guard !isInitialized else { return }

        print("[A2A Orchestrator] Initializing specialized agents...")

        // Initialize built-in agents
        registry.initializeBuiltInAgents()

        // Initialize custom agents from persistent storage
        registry.initializeCustomAgents()

        // Update status
        for card in registry.getAllAgents() {
            agentStatuses[card.name] = registry.runningServers[card.name]?.isRunning ?? false
        }

        isInitialized = true
        print("[A2A Orchestrator] Initialized \(agentStatuses.count) agents (built-in + custom)")
    }

    /// Shutdown all agents
    func shutdown() {
        registry.stopAllServers()
        isInitialized = false
        agentStatuses = [:]
    }

    // MARK: - Tool Registration

    /// Get tool definitions for registering with ToolRegistry
    func getToolDefinitions() -> [A2AToolDefinition] {
        return [
            // Meta tool for delegating to any specialized agent
            A2AToolDefinition(
                name: "delegate",
                description: """
                Delegate a task to a specialized agent. Use this when a task is better handled by a domain expert.

                Available agents:
                - Texting Agent: Send/read iMessages, SMS, RCS
                - Browser Agent: Navigate web, search, fill forms, extract content
                - Email Agent: Read/send/search emails
                - Calendar Agent: View/create events, check availability
                - Shell Agent: Execute shell commands
                - File Agent: Read/write/search/edit files
                - Brainstorm Agent: Creative thinking, generate ideas, explore concepts
                - Create Agent: Write content, scripts, documents
                - Claude Code Agent: FULL coding agent. Write code, build projects, fix bugs, refactor, run tests.

                For coding/development tasks, ALWAYS use Claude Code Agent.
                """,
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "task": [
                            "type": "string",
                            "description": "The task to delegate in natural language"
                        ],
                        "agent": [
                            "type": "string",
                            "description": "Optional: specific agent name to use",
                            "enum": ["Texting Agent", "Browser Agent", "Email Agent", "Calendar Agent", "Shell Agent", "File Agent", "Brainstorm Agent", "Create Agent", "Claude Code Agent"]
                        ],
                        "working_directory": [
                            "type": "string",
                            "description": "Working directory for the agent (used by Claude Code Agent)"
                        ]
                    ],
                    "required": ["task"]
                ]
            ),

            // Direct agent tools
            A2AToolDefinition(
                name: "text",
                description: "Send or read text messages via iMessage/SMS/RCS",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": ["send", "read", "list"],
                            "description": "Action to perform"
                        ],
                        "to": [
                            "type": "string",
                            "description": "Phone number to send to (for send action)"
                        ],
                        "message": [
                            "type": "string",
                            "description": "Message text (for send action)"
                        ],
                        "chat_id": [
                            "type": "string",
                            "description": "Chat ID to read (for read action)"
                        ]
                    ],
                    "required": ["action"]
                ]
            ),

            A2AToolDefinition(
                name: "browse",
                description: "Control the web browser - navigate, search, interact with pages",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": ["navigate", "search", "click", "type", "screenshot", "content", "links"],
                            "description": "Browser action to perform"
                        ],
                        "url": [
                            "type": "string",
                            "description": "URL to navigate to"
                        ],
                        "query": [
                            "type": "string",
                            "description": "Search query"
                        ],
                        "selector": [
                            "type": "string",
                            "description": "CSS selector or text for interaction"
                        ],
                        "text": [
                            "type": "string",
                            "description": "Text to type"
                        ]
                    ],
                    "required": ["action"]
                ]
            ),

            A2AToolDefinition(
                name: "calendar",
                description: "Manage calendar events - list, create, check availability",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "action": [
                            "type": "string",
                            "enum": ["list", "create", "check"],
                            "description": "Calendar action"
                        ],
                        "title": [
                            "type": "string",
                            "description": "Event title (for create)"
                        ],
                        "date": [
                            "type": "string",
                            "description": "Date/time (natural language like 'tomorrow at 2pm')"
                        ],
                        "range": [
                            "type": "string",
                            "enum": ["today", "tomorrow", "week"],
                            "description": "Time range for listing"
                        ]
                    ],
                    "required": ["action"]
                ]
            )
        ]
    }

    // MARK: - Task Execution

    /// Execute a delegated task
    func executeTask(task: String, agentName: String? = nil) async -> A2ATaskResult {
        guard isInitialized else {
            return A2ATaskResult(success: false, output: "A2A Orchestrator not initialized", agent: nil)
        }

        do {
            let result: (agent: String, task: A2ATask)

            if let name = agentName {
                // Use specific agent
                let taskResult = try await registry.sendTask(to: name, message: task)
                result = (name, taskResult)
            } else {
                // Auto-route to best agent
                result = try await registry.routeTask(message: task)
            }

            // Extract response text
            let output = extractOutput(from: result.task)

            return A2ATaskResult(
                success: result.task.status.state == .completed,
                output: output,
                agent: result.agent,
                taskId: result.task.id,
                state: result.task.status.state
            )

        } catch {
            return A2ATaskResult(
                success: false,
                output: "Error: \(error.localizedDescription)",
                agent: agentName
            )
        }
    }

    /// Execute a direct agent tool (text, browse, calendar)
    func executeDirectTool(name: String, input: [String: Any]) async -> A2ATaskResult {
        switch name {
        case "text":
            return await executeTextTool(input)
        case "browse":
            return await executeBrowseTool(input)
        case "calendar":
            return await executeCalendarTool(input)
        default:
            return A2ATaskResult(success: false, output: "Unknown tool: \(name)", agent: nil)
        }
    }

    // MARK: - Direct Tool Implementations

    private func executeTextTool(_ input: [String: Any]) async -> A2ATaskResult {
        let action = input["action"] as? String ?? "list"

        var message: String
        switch action {
        case "send":
            let to = input["to"] as? String ?? ""
            let text = input["message"] as? String ?? ""
            message = "send to \(to) saying \(text)"
        case "read":
            let chatId = input["chat_id"] as? String
            message = chatId != nil ? "read messages from chat \(chatId!)" : "read recent messages"
        default:
            message = "list conversations"
        }

        return await executeTask(task: message, agentName: "Texting Agent")
    }

    private func executeBrowseTool(_ input: [String: Any]) async -> A2ATaskResult {
        let action = input["action"] as? String ?? "screenshot"

        var message: String
        switch action {
        case "navigate":
            let url = input["url"] as? String ?? ""
            message = "navigate to \(url)"
        case "search":
            let query = input["query"] as? String ?? ""
            message = "search for \(query)"
        case "click":
            let selector = input["selector"] as? String ?? ""
            message = "click \"\(selector)\""
        case "type":
            let text = input["text"] as? String ?? ""
            let selector = input["selector"] as? String ?? "input"
            message = "type \"\(text)\" into \"\(selector)\""
        case "content":
            message = "extract page content"
        case "links":
            message = "list all links"
        default:
            message = "take screenshot"
        }

        return await executeTask(task: message, agentName: "Browser Agent")
    }

    private func executeCalendarTool(_ input: [String: Any]) async -> A2ATaskResult {
        let action = input["action"] as? String ?? "list"

        var message: String
        switch action {
        case "create":
            let title = input["title"] as? String ?? "New Event"
            let date = input["date"] as? String ?? "tomorrow"
            message = "create event \(title) \(date)"
        case "check":
            let date = input["date"] as? String ?? "today"
            message = "am I free \(date)"
        default:
            let range = input["range"] as? String ?? "today"
            message = "list events \(range)"
        }

        return await executeTask(task: message, agentName: "Calendar Agent")
    }

    // MARK: - Helpers

    private func extractOutput(from task: A2ATask) -> String {
        // Try to get from artifacts first
        if let artifact = task.artifacts?.first,
           let text = artifact.parts.first?.text {
            return text
        }

        // Try to get from last message
        if let message = task.history?.last,
           message.role == .agent,
           let text = message.parts.first?.text {
            return text
        }

        // Try status message
        if let statusMsg = task.status.message,
           let text = statusMsg.parts.first?.text {
            return text
        }

        return "Task completed with no output"
    }

    // MARK: - Status

    /// Get status summary of all agents
    func getStatusSummary() -> String {
        guard isInitialized else {
            return "A2A Orchestrator not initialized"
        }

        var summary = "🤖 Specialized Agents:\n\n"
        for card in registry.getAllAgents() {
            let running = registry.runningServers[card.name]?.isRunning ?? false
            let status = running ? "✅" : "❌"
            summary += "\(status) \(card.name)\n"
            summary += "   \(card.description.prefix(60))...\n"
            summary += "   Skills: \(card.skills.map { $0.name }.joined(separator: ", "))\n\n"
        }
        return summary
    }
}

// MARK: - Supporting Types

struct A2AToolDefinition {
    let name: String
    let description: String
    let inputSchema: [String: Any]
}

struct A2ATaskResult {
    let success: Bool
    let output: String
    let agent: String?
    var taskId: String?
    var state: A2ATaskState?
}
