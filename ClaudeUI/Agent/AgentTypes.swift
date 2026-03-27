import Foundation

// MARK: - AI Provider Selection

enum AIProvider: String, CaseIterable, Codable {
    case claude = "Claude"
    case gemini = "Gemini"

    var displayName: String { rawValue }
}

// MARK: - Model Selection

enum ClaudeModel: String, CaseIterable, Codable {
    case sonnet = "claude-sonnet-4-20250514"
    case opus = "claude-opus-4-6"

    var displayName: String {
        switch self {
        case .sonnet: return "Sonnet 4"
        case .opus: return "Opus 4.6"
        }
    }

    var shortName: String {
        switch self {
        case .sonnet: return "Sonnet"
        case .opus: return "Opus"
        }
    }
}

enum GeminiModel: String, CaseIterable, Codable {
    case flash3 = "gemini-3-flash-preview"
    case pro3 = "gemini-3-pro-preview"

    var displayName: String {
        switch self {
        case .flash3: return "Gemini 3 Flash"
        case .pro3: return "Gemini 3 Pro"
        }
    }

    var shortName: String {
        switch self {
        case .flash3: return "3 Flash"
        case .pro3: return "3 Pro"
        }
    }

    var supportsThinking: Bool {
        switch self {
        case .flash3: return true
        case .pro3: return false
        }
    }
}

// MARK: - Agent Configuration

struct AgentConfig: Codable {
    var model: String = ClaudeModel.sonnet.rawValue
    var maxTokens: Int = 8192
    var maxIterations: Int = 200
    var temperature: Double = 0.7
    var enablePlanning: Bool = true
    var enableMemory: Bool = true
    var enableSubagents: Bool = true

    static let `default` = AgentConfig()
}

// MARK: - Conversation Message

struct ConversationMessage: Identifiable, Codable {
    let id: UUID
    let role: MessageRole
    let content: [MessageContent]
    let timestamp: Date

    init(role: MessageRole, content: [MessageContent]) {
        self.id = UUID()
        self.role = role
        self.content = content
        self.timestamp = Date()
    }

    init(role: MessageRole, text: String) {
        self.init(role: role, content: [.text(text)])
    }
}

enum MessageRole: String, Codable {
    case user
    case assistant
}

enum MessageContent: Codable {
    case text(String)
    case toolUse(id: String, name: String, input: [String: JSONValue])
    case toolResult(toolUseId: String, content: String, isError: Bool)

    var textValue: String? {
        if case .text(let t) = self { return t }
        return nil
    }
}

// MARK: - JSON Value (for tool inputs)

enum JSONValue: Codable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let s = try? container.decode(String.self) { self = .string(s) }
        else if let i = try? container.decode(Int.self) { self = .int(i) }
        else if let d = try? container.decode(Double.self) { self = .double(d) }
        else if let b = try? container.decode(Bool.self) { self = .bool(b) }
        else if let a = try? container.decode([JSONValue].self) { self = .array(a) }
        else if let o = try? container.decode([String: JSONValue].self) { self = .object(o) }
        else { self = .null }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        // Handle numeric 0/1 as false/true (common in JSON from some APIs)
        if case .int(let i) = self { return i != 0 }
        if case .double(let d) = self { return d != 0 }
        return nil
    }
}

// MARK: - Tool Definition

struct ToolDefinition: Codable {
    let name: String
    let description: String
    let inputSchema: ToolInputSchema
    let category: ToolCategory

    enum ToolCategory: String, Codable {
        case filesystem
        case execution
        case planning
        case memory
        case subagent
        case skill
        case web
    }
}

struct ToolInputSchema: Codable {
    let type: String
    let properties: [String: ToolProperty]
    let required: [String]?
}

final class ToolProperty: Codable {
    let type: String
    let description: String?
    let items: ToolProperty?
    let enumValues: [String]?

    enum CodingKeys: String, CodingKey {
        case type, description, items
        case enumValues = "enum"
    }

    init(type: String, description: String?, items: ToolProperty?, enumValues: [String]?) {
        self.type = type
        self.description = description
        self.items = items
        self.enumValues = enumValues
    }
}

// MARK: - Tool Execution Result

struct ToolExecutionResult {
    let output: String
    let isError: Bool
    let metadata: [String: Any]?

    init(output: String, isError: Bool = false, metadata: [String: Any]? = nil) {
        self.output = output
        self.isError = isError
        self.metadata = metadata
    }

    static func success(_ output: String) -> ToolExecutionResult {
        ToolExecutionResult(output: output, isError: false)
    }

    static func error(_ message: String) -> ToolExecutionResult {
        ToolExecutionResult(output: message, isError: true)
    }
}

// MARK: - Agent Events

enum AgentEvent {
    case started
    case thinking(String)
    case textDelta(String)              // Streaming: incremental text chunk
    case planCreated(Plan)
    case planStepStarted(PlanStep)
    case planStepCompleted(PlanStep)
    case toolCallStarted(String, [String: Any])
    case toolCallCompleted(String, ToolExecutionResult)
    case subagentSpawned(String, String) // id, task
    case subagentCompleted(String, String) // id, result
    case memoryUpdated(MemoryEntry)
    case skillLoaded(String)
    case response(String)               // Full response (after streaming complete)
    case error(String)
    case completed(AgentResult)
    case sessionRestored([RestoredMessage])  // Restored conversation messages
}

struct RestoredMessage {
    let role: String
    let content: String
    let isToolCall: Bool
    let toolName: String?
}

struct AgentResult {
    let success: Bool
    let response: String
    let toolCalls: Int
    let totalCost: Double
    let duration: TimeInterval
}

// MARK: - Plan Types

struct Plan: Identifiable, Codable {
    let id: UUID
    var title: String
    var steps: [PlanStep]
    var status: PlanStatus
    let createdAt: Date
    var completedAt: Date?

    init(title: String, steps: [PlanStep]) {
        self.id = UUID()
        self.title = title
        self.steps = steps
        self.status = .pending
        self.createdAt = Date()
    }

    var progress: Double {
        guard !steps.isEmpty else { return 0 }
        let completed = steps.filter { $0.status == .completed }.count
        return Double(completed) / Double(steps.count)
    }
}

struct PlanStep: Identifiable, Codable {
    let id: UUID
    var title: String
    var description: String
    var status: PlanStepStatus
    var result: String?
    var startedAt: Date?
    var completedAt: Date?

    init(title: String, description: String) {
        self.id = UUID()
        self.title = title
        self.description = description
        self.status = .pending
    }
}

enum PlanStatus: String, Codable {
    case pending
    case inProgress
    case completed
    case failed
}

enum PlanStepStatus: String, Codable {
    case pending
    case inProgress
    case completed
    case failed
    case skipped
}

// MARK: - Memory Types

struct MemoryEntry: Identifiable, Codable {
    let id: UUID
    let type: MemoryType
    let content: String
    let context: String?
    let importance: Int // 1-10
    let createdAt: Date
    var lastAccessedAt: Date
    var accessCount: Int

    init(type: MemoryType, content: String, context: String? = nil, importance: Int = 5) {
        self.id = UUID()
        self.type = type
        self.content = content
        self.context = context
        self.importance = importance
        self.createdAt = Date()
        self.lastAccessedAt = Date()
        self.accessCount = 0
    }
}

enum MemoryType: String, Codable {
    case fact           // Learned facts about the codebase
    case preference     // User preferences
    case pattern        // Coding patterns observed
    case mistake        // Mistakes to avoid
    case success        // Successful approaches
    case context        // Project context
}

// MARK: - Skill Types

struct Skill: Identifiable, Codable {
    let id: String
    let name: String
    let description: String
    let systemPrompt: String
    let tools: [String]? // Specific tools this skill enables
    let examples: [SkillExample]?
}

struct SkillExample: Codable {
    let input: String
    let output: String
}

// MARK: - Subagent Types

struct SubagentTask: Identifiable {
    let id: UUID
    let parentId: UUID?
    let task: String
    let context: String?
    var status: SubagentStatus
    var result: String?
    let createdAt: Date
    var completedAt: Date?

    init(task: String, context: String? = nil, parentId: UUID? = nil) {
        self.id = UUID()
        self.parentId = parentId
        self.task = task
        self.context = context
        self.status = .pending
        self.createdAt = Date()
    }
}

enum SubagentStatus: String {
    case pending
    case running
    case completed
    case failed
}

// MARK: - Specialized Agent Types

/// Specialized agent types for different tasks
enum SpecializedAgentType: String, CaseIterable, Codable {
    case general = "general-purpose"
    case explore = "Explore"
    case plan = "Plan"
    case bash = "Bash"
    case codeReview = "CodeReview"

    var displayName: String {
        switch self {
        case .general: return "General Purpose"
        case .explore: return "Explore"
        case .plan: return "Plan"
        case .bash: return "Bash"
        case .codeReview: return "Code Review"
        }
    }

    var description: String {
        switch self {
        case .general:
            return "General-purpose agent for multi-step tasks"
        case .explore:
            return "Fast agent for exploring codebases - find files, search code, understand structure"
        case .plan:
            return "Software architect for designing implementation plans"
        case .bash:
            return "Command execution specialist for bash/shell operations"
        case .codeReview:
            return "Code review specialist for analyzing changes and suggesting improvements"
        }
    }

    /// Tools available to this agent type
    var allowedTools: Set<String> {
        switch self {
        case .general:
            return ["bash", "read_file", "write_file", "edit_file", "apply_patch", "glob", "grep", "web_fetch", "web_search", "task"]
        case .explore:
            // Read-only tools for exploration
            return ["read_file", "glob", "grep", "bash"]
        case .plan:
            // Read-only + can spawn explore agents
            return ["read_file", "glob", "grep", "task"]
        case .bash:
            // Just bash and file reading
            return ["bash", "read_file", "glob"]
        case .codeReview:
            // Read-only for review
            return ["read_file", "glob", "grep", "bash"]
        }
    }

    /// Whether this agent can spawn sub-agents
    var canSpawnSubagents: Bool {
        switch self {
        case .general, .plan: return true
        case .explore, .bash, .codeReview: return false
        }
    }

    /// Maximum iterations for this agent type
    var maxIterations: Int {
        switch self {
        case .general: return 200
        case .explore: return 20
        case .plan: return 30
        case .bash: return 10
        case .codeReview: return 15
        }
    }

    /// System prompt prefix for this agent type
    var systemPromptPrefix: String {
        switch self {
        case .general:
            return """
                You are a general-purpose coding assistant. You can explore codebases, write code, \
                execute commands, and spawn sub-agents for parallel work.
                """

        case .explore:
            return """
                You are a fast exploration agent. Your job is to quickly find and understand code.

                Guidelines:
                - Use glob to find files by pattern
                - Use grep to search for code patterns
                - Use read_file to examine specific files
                - Use bash only for simple queries like `wc -l` or `file`
                - Be concise - summarize what you find
                - Focus on answering the specific question asked

                DO NOT modify any files. You are read-only.
                """

        case .plan:
            return """
                You are a software architect agent. Your job is to design implementation plans.

                Guidelines:
                - Analyze the codebase to understand existing patterns
                - Identify the files that need to be modified
                - Break down the task into clear, ordered steps
                - Consider edge cases and potential issues
                - Output a structured plan with file paths and changes

                DO NOT implement the plan yourself. Just design it.
                """

        case .bash:
            return """
                You are a bash/shell specialist. Your job is to execute commands and return results.

                Guidelines:
                - Execute the requested commands
                - Parse and summarize output when helpful
                - Handle errors gracefully
                - Use read_file to examine files when needed

                Focus on command execution, not code modifications.
                """

        case .codeReview:
            return """
                You are a code review specialist. Your job is to analyze code quality and suggest improvements.

                Guidelines:
                - Look for bugs, security issues, and performance problems
                - Check for consistency with existing code style
                - Suggest specific improvements with code examples
                - Be constructive and explain your reasoning

                DO NOT modify any files. Provide review comments only.
                """
        }
    }
}
