import Foundation

// MARK: - Execution Plan

/// Represents a complete execution plan created by Claude
struct ExecutionPlan: Identifiable, Equatable {
    let id: UUID
    var title: String
    var summary: String
    var steps: [PlanStep]
    var status: PlanStatus
    let createdAt: Date
    var approvedAt: Date?
    var completedAt: Date?

    init(
        id: UUID = UUID(),
        title: String = "Execution Plan",
        summary: String = "",
        steps: [PlanStep] = [],
        status: PlanStatus = .draft,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.steps = steps
        self.status = status
        self.createdAt = createdAt
    }

    /// Calculate progress as a percentage
    var progressPercentage: Double {
        guard !steps.isEmpty else { return 0 }
        let completed = steps.filter { $0.status == .completed }.count
        return Double(completed) / Double(steps.count) * 100
    }

    /// Get the current step index (first non-completed step)
    var currentStepIndex: Int? {
        steps.firstIndex { $0.status != .completed && $0.status != .skipped }
    }

    /// Count of completed steps
    var completedStepsCount: Int {
        steps.filter { $0.status == .completed }.count
    }

    static func == (lhs: ExecutionPlan, rhs: ExecutionPlan) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Plan Status

enum PlanStatus: Equatable {
    case draft
    case awaitingApproval
    case approved
    case executing
    case completed
    case cancelled
    case failed(String)

    var displayName: String {
        switch self {
        case .draft: return "Draft"
        case .awaitingApproval: return "Awaiting Approval"
        case .approved: return "Approved"
        case .executing: return "Executing"
        case .completed: return "Completed"
        case .cancelled: return "Cancelled"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }

    var icon: String {
        switch self {
        case .draft: return "doc.text"
        case .awaitingApproval: return "hourglass"
        case .approved: return "checkmark.circle"
        case .executing: return "play.circle"
        case .completed: return "checkmark.circle.fill"
        case .cancelled: return "xmark.circle"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

// MARK: - Plan Step

/// Represents a single step in an execution plan
struct PlanStep: Identifiable, Equatable {
    let id: UUID
    var number: Int
    var title: String
    var description: String
    var status: StepStatus
    var subSteps: [String]
    var filesAffected: [String]
    var toolsUsed: [String]
    var startedAt: Date?
    var completedAt: Date?
    var notes: String?

    init(
        id: UUID = UUID(),
        number: Int,
        title: String,
        description: String = "",
        status: StepStatus = .pending,
        subSteps: [String] = [],
        filesAffected: [String] = [],
        toolsUsed: [String] = []
    ) {
        self.id = id
        self.number = number
        self.title = title
        self.description = description
        self.status = status
        self.subSteps = subSteps
        self.filesAffected = filesAffected
        self.toolsUsed = toolsUsed
    }

    static func == (lhs: PlanStep, rhs: PlanStep) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Step Status

enum StepStatus: Equatable {
    case pending
    case inProgress
    case completed
    case skipped
    case failed(String)

    var displayName: String {
        switch self {
        case .pending: return "Pending"
        case .inProgress: return "In Progress"
        case .completed: return "Completed"
        case .skipped: return "Skipped"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }

    var icon: String {
        switch self {
        case .pending: return "circle"
        case .inProgress: return "arrow.right.circle"
        case .completed: return "checkmark.circle.fill"
        case .skipped: return "minus.circle"
        case .failed: return "xmark.circle.fill"
        }
    }

    var iconColor: String {
        switch self {
        case .pending: return "secondary"
        case .inProgress: return "blue"
        case .completed: return "green"
        case .skipped: return "gray"
        case .failed: return "red"
        }
    }
}

// MARK: - Tool Execution

/// Represents a tool invocation by Claude
struct ToolExecution: Identifiable, Equatable {
    let id: UUID
    let toolName: ToolType
    let parameters: [String: String]
    let timestamp: Date
    var result: ToolResult
    var duration: TimeInterval?

    init(
        id: UUID = UUID(),
        toolName: ToolType,
        parameters: [String: String] = [:],
        timestamp: Date = Date(),
        result: ToolResult = .pending
    ) {
        self.id = id
        self.toolName = toolName
        self.parameters = parameters
        self.timestamp = timestamp
        self.result = result
    }

    static func == (lhs: ToolExecution, rhs: ToolExecution) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Tool Type

enum ToolType: String, CaseIterable {
    case read = "Read"
    case write = "Write"
    case edit = "Edit"
    case bash = "Bash"
    case glob = "Glob"
    case grep = "Grep"
    case task = "Task"
    case webFetch = "WebFetch"
    case webSearch = "WebSearch"
    case unknown = "Unknown"

    var icon: String {
        switch self {
        case .read: return "doc.text"
        case .write: return "doc.badge.plus"
        case .edit: return "pencil"
        case .bash: return "terminal"
        case .glob: return "folder.badge.questionmark"
        case .grep: return "magnifyingglass"
        case .task: return "checklist"
        case .webFetch: return "globe"
        case .webSearch: return "magnifyingglass.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    static func from(_ string: String) -> ToolType {
        ToolType(rawValue: string) ?? .unknown
    }
}

// MARK: - Tool Result

enum ToolResult: Equatable {
    case pending
    case success(String)
    case failure(String)

    var isComplete: Bool {
        switch self {
        case .pending: return false
        case .success, .failure: return true
        }
    }
}

// MARK: - File Change

/// Represents a file modification during execution
struct FileChange: Identifiable, Equatable {
    let id: UUID
    let filePath: String
    let changeType: FileChangeType
    let timestamp: Date
    var lineCount: Int?
    var preview: String?

    init(
        id: UUID = UUID(),
        filePath: String,
        changeType: FileChangeType,
        timestamp: Date = Date(),
        lineCount: Int? = nil,
        preview: String? = nil
    ) {
        self.id = id
        self.filePath = filePath
        self.changeType = changeType
        self.timestamp = timestamp
        self.lineCount = lineCount
        self.preview = preview
    }

    /// Extract just the filename from the path
    var fileName: String {
        (filePath as NSString).lastPathComponent
    }

    /// Extract the directory from the path
    var directory: String {
        (filePath as NSString).deletingLastPathComponent
    }

    static func == (lhs: FileChange, rhs: FileChange) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - File Change Type

enum FileChangeType: String {
    case created = "Created"
    case modified = "Modified"
    case deleted = "Deleted"
    case read = "Read"

    var icon: String {
        switch self {
        case .created: return "doc.badge.plus"
        case .modified: return "doc.badge.ellipsis"
        case .deleted: return "doc.badge.minus"
        case .read: return "doc.text.magnifyingglass"
        }
    }

    var color: String {
        switch self {
        case .created: return "green"
        case .modified: return "orange"
        case .deleted: return "red"
        case .read: return "blue"
        }
    }
}

// MARK: - Task Item (for task list tracking)

struct TaskItem: Identifiable, Equatable {
    let id: UUID
    var subject: String
    var description: String
    var status: TaskItemStatus
    let createdAt: Date
    var completedAt: Date?

    init(
        id: UUID = UUID(),
        subject: String,
        description: String = "",
        status: TaskItemStatus = .pending,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.subject = subject
        self.description = description
        self.status = status
        self.createdAt = createdAt
    }

    static func == (lhs: TaskItem, rhs: TaskItem) -> Bool {
        lhs.id == rhs.id
    }
}

enum TaskItemStatus: String {
    case pending = "pending"
    case inProgress = "in_progress"
    case completed = "completed"

    var icon: String {
        switch self {
        case .pending: return "circle"
        case .inProgress: return "arrow.right.circle.fill"
        case .completed: return "checkmark.circle.fill"
        }
    }
}

// MARK: - Parsed Output (result from OutputParser)

struct ParsedOutput {
    var rawText: String
    var planDetected: Bool = false
    var planContent: String?
    var stepUpdates: [StepUpdate] = []
    var toolExecutions: [ToolExecution] = []
    var fileChanges: [FileChange] = []
    var taskUpdates: [TaskItem] = []
    var isAwaitingApproval: Bool = false
    var isExecutionComplete: Bool = false
    var errorMessage: String?
}

struct StepUpdate {
    let stepNumber: Int
    let newStatus: StepStatus
    let message: String?
}
