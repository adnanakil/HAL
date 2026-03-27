import Foundation
import Combine

/// Manages the execution state for a Claude session, tracking plans, progress, and tool usage
class ExecutionStateManager: ObservableObject {

    // MARK: - Published Properties

    @Published var mode: ExecutionMode = .interactive
    @Published var currentPlan: ExecutionPlan?
    @Published var toolHistory: [ToolExecution] = []
    @Published var fileChanges: [FileChange] = []
    @Published var taskList: [TaskItem] = []
    @Published var lastError: String?
    @Published var isPaused: Bool = false

    // MARK: - Private Properties

    private let outputParser = OutputParser.shared
    private let planBuilder = PlanBuilder()
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Computed Properties

    var currentStepIndex: Int? {
        currentPlan?.currentStepIndex
    }

    var currentStep: PlanStep? {
        guard let plan = currentPlan,
              let index = currentStepIndex,
              index < plan.steps.count else { return nil }
        return plan.steps[index]
    }

    var progressPercentage: Double {
        currentPlan?.progressPercentage ?? 0
    }

    var completedStepsCount: Int {
        currentPlan?.completedStepsCount ?? 0
    }

    var totalStepsCount: Int {
        currentPlan?.steps.count ?? 0
    }

    var hasActivePlan: Bool {
        currentPlan != nil && mode != .interactive
    }

    var isExecuting: Bool {
        mode == .executing && !isPaused
    }

    // MARK: - Initialization

    init() {}

    // MARK: - Output Processing

    /// Process output from Claude and update state accordingly
    /// NOTE: This must be called from the main thread
    func processOutput(_ output: String) {
        assert(Thread.isMainThread, "processOutput must be called from main thread")
        let parsed = outputParser.parse(output)
        handleParsedOutput(parsed)
    }

    private func handleParsedOutput(_ parsed: ParsedOutput) {
        // Handle plan detection
        if parsed.planDetected && currentPlan == nil {
            mode = .planning
        }

        // Build plan from step updates if we're in planning mode
        if mode == .planning && !parsed.stepUpdates.isEmpty {
            buildPlanFromUpdates(parsed.stepUpdates)
        }

        // Handle approval request
        if parsed.isAwaitingApproval && currentPlan != nil {
            mode = .awaitingApproval
            currentPlan?.status = .awaitingApproval
        }

        // Update tool history
        for toolExec in parsed.toolExecutions {
            if !toolHistory.contains(where: { $0.id == toolExec.id }) {
                toolHistory.append(toolExec)
            }
        }

        // Update file changes
        for fileChange in parsed.fileChanges {
            if !fileChanges.contains(where: { $0.filePath == fileChange.filePath && $0.changeType == fileChange.changeType }) {
                fileChanges.append(fileChange)
            }
        }

        // Update step progress
        if mode == .executing {
            updateStepProgress(from: parsed.stepUpdates)
        }

        // Handle errors
        if let error = parsed.errorMessage {
            lastError = error
        }

        // Handle completion
        if parsed.isExecutionComplete && mode == .executing {
            completeExecution()
        }
    }

    private func buildPlanFromUpdates(_ updates: [StepUpdate]) {
        planBuilder.reset()

        for update in updates {
            _ = planBuilder.addStep(
                number: update.stepNumber,
                title: update.message ?? "Step \(update.stepNumber)"
            )
        }

        currentPlan = planBuilder.build()
    }

    private func updateStepProgress(from updates: [StepUpdate]) {
        guard var plan = currentPlan else { return }

        for update in updates {
            if let index = plan.steps.firstIndex(where: { $0.number == update.stepNumber }) {
                var step = plan.steps[index]

                switch update.newStatus {
                case .inProgress:
                    if step.status == .pending {
                        step.status = .inProgress
                        step.startedAt = Date()
                    }
                case .completed:
                    step.status = .completed
                    step.completedAt = Date()
                case .failed(let reason):
                    step.status = .failed(reason)
                    step.completedAt = Date()
                default:
                    break
                }

                if let notes = update.message {
                    step.notes = notes
                }

                plan.steps[index] = step
            }
        }

        currentPlan = plan
    }

    // MARK: - Plan Management

    /// Create a new plan manually
    func createPlan(title: String, steps: [String]) {
        planBuilder.reset()
        _ = planBuilder.setTitle(title)
        _ = planBuilder.addSteps(from: steps)
        currentPlan = planBuilder.build()
        mode = .awaitingApproval
    }

    /// Approve the current plan and begin execution
    func approvePlan() {
        guard var plan = currentPlan else { return }

        plan.status = .approved
        plan.approvedAt = Date()
        currentPlan = plan

        mode = .executing

        // Mark first step as in progress
        startNextStep()
    }

    /// Reject the current plan
    func rejectPlan() {
        currentPlan?.status = .cancelled
        currentPlan = nil
        mode = .interactive
        outputParser.reset()
    }

    /// Pause execution
    func pauseExecution() {
        guard mode == .executing else { return }
        isPaused = true
    }

    /// Resume execution
    func resumeExecution() {
        guard mode == .executing && isPaused else { return }
        isPaused = false
    }

    /// Cancel current execution
    func cancelExecution() {
        currentPlan?.status = .cancelled
        mode = .interactive
        isPaused = false
    }

    /// Mark the current step as completed and move to next
    func completeCurrentStep() {
        guard var plan = currentPlan,
              let index = currentStepIndex else { return }

        var step = plan.steps[index]
        step.status = .completed
        step.completedAt = Date()
        plan.steps[index] = step

        currentPlan = plan

        // Check if all steps are done
        if plan.steps.allSatisfy({ $0.status == .completed || $0.status == .skipped }) {
            completeExecution()
        } else {
            startNextStep()
        }
    }

    /// Skip the current step
    func skipCurrentStep() {
        guard var plan = currentPlan,
              let index = currentStepIndex else { return }

        var step = plan.steps[index]
        step.status = .skipped
        plan.steps[index] = step

        currentPlan = plan
        startNextStep()
    }

    /// Mark a specific step as completed
    func markStepCompleted(_ stepNumber: Int) {
        guard var plan = currentPlan,
              let index = plan.steps.firstIndex(where: { $0.number == stepNumber }) else { return }

        var step = plan.steps[index]
        step.status = .completed
        step.completedAt = Date()
        plan.steps[index] = step

        currentPlan = plan
    }

    /// Mark a specific step as in progress
    func markStepInProgress(_ stepNumber: Int) {
        guard var plan = currentPlan,
              let index = plan.steps.firstIndex(where: { $0.number == stepNumber }) else { return }

        var step = plan.steps[index]
        step.status = .inProgress
        step.startedAt = Date()
        plan.steps[index] = step

        currentPlan = plan
    }

    private func startNextStep() {
        guard var plan = currentPlan,
              let nextIndex = plan.steps.firstIndex(where: { $0.status == .pending }) else { return }

        var step = plan.steps[nextIndex]
        step.status = .inProgress
        step.startedAt = Date()
        plan.steps[nextIndex] = step

        currentPlan = plan
    }

    private func completeExecution() {
        guard var plan = currentPlan else { return }

        plan.status = .completed
        plan.completedAt = Date()
        currentPlan = plan

        mode = .completed
    }

    // MARK: - Tool Tracking

    /// Record a tool execution
    func recordToolExecution(_ tool: ToolExecution) {
        toolHistory.append(tool)
    }

    /// Update the result of a tool execution
    func updateToolResult(id: UUID, result: ToolResult) {
        if let index = toolHistory.firstIndex(where: { $0.id == id }) {
            var tool = toolHistory[index]
            tool.result = result
            tool.duration = Date().timeIntervalSince(tool.timestamp)
            toolHistory[index] = tool
        }
    }

    // MARK: - File Change Tracking

    /// Record a file change
    func recordFileChange(_ change: FileChange) {
        // Avoid duplicates for the same file/operation
        if !fileChanges.contains(where: { $0.filePath == change.filePath && $0.changeType == change.changeType }) {
            fileChanges.append(change)
        }
    }

    // MARK: - Task List Management

    /// Add a task to the list
    func addTask(_ task: TaskItem) {
        taskList.append(task)
    }

    /// Update task status
    func updateTaskStatus(id: UUID, status: TaskItemStatus) {
        if let index = taskList.firstIndex(where: { $0.id == id }) {
            var task = taskList[index]
            task.status = status
            if status == .completed {
                task.completedAt = Date()
            }
            taskList[index] = task
        }
    }

    // MARK: - Reset

    /// Reset all state
    func reset() {
        mode = .interactive
        currentPlan = nil
        toolHistory = []
        fileChanges = []
        taskList = []
        lastError = nil
        isPaused = false
        outputParser.reset()
        planBuilder.reset()
    }

    /// Clear history but keep current plan
    func clearHistory() {
        toolHistory = []
        fileChanges = []
        lastError = nil
    }
}

// MARK: - Execution Mode

enum ExecutionMode: Equatable {
    case interactive      // Normal chat/command mode
    case planning         // Claude is creating a plan
    case awaitingApproval // Plan ready for user approval
    case executing        // Running the approved plan
    case completed        // Plan execution finished
    case failed(String)   // Execution failed

    var displayName: String {
        switch self {
        case .interactive: return "Interactive"
        case .planning: return "Planning"
        case .awaitingApproval: return "Awaiting Approval"
        case .executing: return "Executing"
        case .completed: return "Completed"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }

    var icon: String {
        switch self {
        case .interactive: return "bubble.left.and.bubble.right"
        case .planning: return "doc.text"
        case .awaitingApproval: return "hourglass"
        case .executing: return "play.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    var color: String {
        switch self {
        case .interactive: return "blue"
        case .planning: return "orange"
        case .awaitingApproval: return "yellow"
        case .executing: return "green"
        case .completed: return "green"
        case .failed: return "red"
        }
    }
}
