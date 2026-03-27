import Foundation
import Combine

/// Manages async subagents that can run independently and report back
@MainActor
class SubagentRegistry: ObservableObject {

    // MARK: - Types

    struct SubagentRun: Identifiable, Codable {
        let id: UUID
        let parentSessionId: UUID?
        let task: String
        let context: String?
        var status: RunStatus
        var result: String?
        var error: String?
        let createdAt: Date
        var startedAt: Date?
        var endedAt: Date?
        var cost: Double

        // Plan approval fields
        var requiresPlanApproval: Bool
        var plan: String?
        var planFeedback: String?
        var planAttempts: Int
        var approvedPlan: String?

        enum RunStatus: String, Codable {
            case pending
            case running
            case completed
            case failed
            case cancelled
            case awaitingApproval
        }

        var isActive: Bool {
            status == .pending || status == .running || status == .awaitingApproval
        }

        var runtime: TimeInterval? {
            guard let start = startedAt else { return nil }
            let end = endedAt ?? Date()
            return end.timeIntervalSince(start)
        }
    }

    // MARK: - Properties

    @Published var runs: [UUID: SubagentRun] = [:]

    private var runningAgents: [UUID: Agent] = [:]
    private var cancellables: [UUID: AnyCancellable] = [:]
    private let storageURL: URL
    private var onComplete: ((SubagentRun) -> Void)?

    /// Stored configs so pending runs can be started later
    private var runConfigs: [UUID: (workingDirectory: URL, config: AgentConfig)] = [:]

    // Configuration
    private let maxConcurrentAgents = 3
    private let retentionTime: TimeInterval = 3600 * 24 // Keep completed runs for 24 hours

    /// Tools allowed during the planning phase (read-only exploration)
    private static let planningPhaseTools: Set<String> = ["read_file", "glob", "grep"]

    // MARK: - Initialization

    init(workingDirectory: URL) {
        self.storageURL = workingDirectory.appendingPathComponent(".claude/subagents.json")
        loadRuns()
    }

    /// Set callback for when subagents complete
    func setCompletionHandler(_ handler: @escaping (SubagentRun) -> Void) {
        self.onComplete = handler
    }

    // MARK: - Subagent Management

    /// Spawn a new async subagent
    func spawn(
        task: String,
        context: String? = nil,
        parentSessionId: UUID? = nil,
        requiresPlanApproval: Bool = false,
        workingDirectory: URL,
        config: AgentConfig
    ) -> SubagentRun {
        let run = SubagentRun(
            id: UUID(),
            parentSessionId: parentSessionId,
            task: task,
            context: context,
            status: .pending,
            result: nil,
            error: nil,
            createdAt: Date(),
            startedAt: nil,
            endedAt: nil,
            cost: 0,
            requiresPlanApproval: requiresPlanApproval,
            plan: nil,
            planFeedback: nil,
            planAttempts: 0,
            approvedPlan: nil
        )

        runs[run.id] = run
        runConfigs[run.id] = (workingDirectory: workingDirectory, config: config)
        saveRuns()

        // Check if we can start immediately
        if activeCount < maxConcurrentAgents {
            startRun(runId: run.id, workingDirectory: workingDirectory, config: config)
        }

        return run
    }

    /// Get status of a subagent run
    func status(runId: UUID) -> SubagentRun? {
        return runs[runId]
    }

    /// Wait for a subagent to complete (with timeout)
    func waitForCompletion(runId: UUID, timeout: TimeInterval = 300) async -> SubagentRun? {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if let run = runs[runId], !run.isActive {
                return run
            }
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
        }

        return runs[runId]
    }

    /// Cancel a subagent run
    func cancel(runId: UUID) -> Bool {
        guard var run = runs[runId], run.isActive else { return false }

        run.status = .cancelled
        run.endedAt = Date()
        runs[runId] = run

        // Cancel the running agent
        cancellables[runId]?.cancel()
        cancellables.removeValue(forKey: runId)
        runningAgents.removeValue(forKey: runId)

        saveRuns()
        startPendingRuns()

        return true
    }

    /// List all runs (optionally filter by status)
    func list(status: SubagentRun.RunStatus? = nil, parentId: UUID? = nil) -> [SubagentRun] {
        var result = Array(runs.values)

        if let status = status {
            result = result.filter { $0.status == status }
        }

        if let parentId = parentId {
            result = result.filter { $0.parentSessionId == parentId }
        }

        return result.sorted { $0.createdAt > $1.createdAt }
    }

    /// Get result of a completed subagent
    func getResult(runId: UUID) -> String? {
        guard let run = runs[runId], run.status == .completed else { return nil }
        return run.result
    }

    // MARK: - Plan Approval

    /// Approve a subagent's plan — stores the approved plan and restarts the run for execution
    func approve(runId: UUID) -> Bool {
        guard var run = runs[runId], run.status == .awaitingApproval, let plan = run.plan else {
            return false
        }

        run.approvedPlan = plan
        run.status = .pending
        run.startedAt = nil
        runs[runId] = run
        saveRuns()

        // Re-start the run — now in execution phase (approvedPlan is set)
        if let stored = runConfigs[runId], activeCount < maxConcurrentAgents {
            startRun(runId: runId, workingDirectory: stored.workingDirectory, config: stored.config)
        }

        return true
    }

    /// Reject a subagent's plan with feedback — clears plan, stores feedback, re-runs planning
    func reject(runId: UUID, feedback: String) -> Bool {
        guard var run = runs[runId], run.status == .awaitingApproval else {
            return false
        }

        run.planFeedback = feedback
        run.plan = nil
        run.status = .pending
        run.startedAt = nil
        runs[runId] = run
        saveRuns()

        // Re-start planning with feedback
        if let stored = runConfigs[runId], activeCount < maxConcurrentAgents {
            startRun(runId: runId, workingDirectory: stored.workingDirectory, config: stored.config)
        }

        return true
    }

    // MARK: - Private Methods

    private var activeCount: Int {
        runs.values.filter { $0.status == .running }.count
    }

    private func startRun(runId: UUID, workingDirectory: URL, config: AgentConfig) {
        guard var run = runs[runId], run.status == .pending else { return }

        // Store config for later reuse
        runConfigs[runId] = (workingDirectory: workingDirectory, config: config)

        run.status = .running
        run.startedAt = Date()
        runs[runId] = run
        saveRuns()

        let isPlanningPhase = run.requiresPlanApproval && run.approvedPlan == nil

        // Create subagent with limited capabilities
        let subagentConfig = AgentConfig(
            model: config.model,
            maxTokens: config.maxTokens,
            maxIterations: isPlanningPhase ? 15 : 30,
            temperature: config.temperature,
            enablePlanning: false,
            enableMemory: false,
            enableSubagents: false
        )

        let subagent = Agent(workingDirectory: workingDirectory, config: subagentConfig)

        // If planning phase, restrict tools to read-only
        if isPlanningPhase {
            subagent.toolRegistry.filterToAllowed(Self.planningPhaseTools)
        }

        runningAgents[runId] = subagent

        // Collect results
        var resultText = ""
        var totalCost: Double = 0

        let cancellable = subagent.eventPublisher.sink { [weak self] event in
            Task { @MainActor in
                switch event {
                case .response(let text):
                    resultText += text
                case .completed(let result):
                    totalCost = result.totalCost
                    if isPlanningPhase {
                        self?.completePlanningPhase(runId: runId, plan: resultText, cost: totalCost)
                    } else {
                        self?.completeRun(runId: runId, result: resultText, cost: totalCost)
                    }
                case .error(let error):
                    self?.failRun(runId: runId, error: error)
                default:
                    break
                }
            }
        }

        cancellables[runId] = cancellable

        // Build prompt
        Task {
            let prompt: String
            if isPlanningPhase {
                var planPrompt = """
                You are a planning agent. Your job is to explore the codebase and produce a detailed implementation plan.
                Do NOT implement anything — only read files, search, and then output a step-by-step plan.

                Task: \(run.task)
                """
                if let ctx = run.context {
                    planPrompt += "\n\nContext: \(ctx)"
                }
                if let feedback = run.planFeedback {
                    planPrompt += "\n\nPrevious plan was rejected. Feedback: \(feedback)"
                    planPrompt += "\nPlan attempt: \(run.planAttempts + 1)"
                }
                planPrompt += "\n\nOutput your plan as a numbered list of concrete steps."
                prompt = planPrompt
            } else if let approvedPlan = run.approvedPlan {
                // Execution phase with approved plan
                var execPrompt = """
                Execute the following approved plan:

                \(approvedPlan)

                Original task: \(run.task)
                """
                if let ctx = run.context {
                    execPrompt += "\n\nContext: \(ctx)"
                }
                prompt = execPrompt
            } else {
                // Normal run (no plan approval required)
                prompt = run.context != nil
                    ? "\(run.context!)\n\nTask: \(run.task)"
                    : run.task
            }
            await subagent.run(prompt)
        }
    }

    private func completePlanningPhase(runId: UUID, plan: String, cost: Double) {
        guard var run = runs[runId] else { return }

        run.status = .awaitingApproval
        run.plan = plan
        run.planAttempts += 1
        run.cost += cost
        runs[runId] = run

        // Clean up the planning agent but keep config
        cancellables.removeValue(forKey: runId)
        runningAgents.removeValue(forKey: runId)

        saveRuns()

        onComplete?(run)
    }

    private func completeRun(runId: UUID, result: String, cost: Double) {
        guard var run = runs[runId] else { return }

        run.status = .completed
        run.result = result
        run.endedAt = Date()
        run.cost += cost
        runs[runId] = run

        cleanup(runId: runId)
        saveRuns()
        startPendingRuns()

        onComplete?(run)
    }

    private func failRun(runId: UUID, error: String) {
        guard var run = runs[runId] else { return }

        run.status = .failed
        run.error = error
        run.endedAt = Date()
        runs[runId] = run

        cleanup(runId: runId)
        saveRuns()
        startPendingRuns()

        onComplete?(run)
    }

    private func cleanup(runId: UUID) {
        cancellables.removeValue(forKey: runId)
        runningAgents.removeValue(forKey: runId)
        // Only remove config when run is terminal
        if let run = runs[runId], !run.isActive {
            runConfigs.removeValue(forKey: runId)
        }
    }

    private func startPendingRuns() {
        let pending = runs.values.filter { $0.status == .pending }.sorted { $0.createdAt < $1.createdAt }

        for run in pending {
            if activeCount >= maxConcurrentAgents { break }
            if let stored = runConfigs[run.id] {
                startRun(runId: run.id, workingDirectory: stored.workingDirectory, config: stored.config)
            }
        }
    }

    // MARK: - Persistence

    private func loadRuns() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }

        do {
            let data = try Data(contentsOf: storageURL)
            let loadedRuns = try JSONDecoder().decode([SubagentRun].self, from: data)
            runs = Dictionary(uniqueKeysWithValues: loadedRuns.map { ($0.id, $0) })

            // Clean up old completed runs
            let cutoff = Date().addingTimeInterval(-retentionTime)
            runs = runs.filter { _, run in
                run.isActive || (run.endedAt ?? Date()) > cutoff
            }
        } catch {
            print("Failed to load subagent runs: \(error)")
        }
    }

    private func saveRuns() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(Array(runs.values))
            try data.write(to: storageURL, options: .atomic)
        } catch {
            print("Failed to save subagent runs: \(error)")
        }
    }

    // MARK: - Tool Creation

    func createTool(workingDirectory: URL, config: AgentConfig) -> ToolRegistry.Tool {
        return ToolRegistry.Tool(
            definition: ToolDefinition(
                name: "subagent",
                description: """
                    Spawn and manage async subagents for parallel task execution. Actions:
                    - spawn: Create a new subagent (runs in background). Set require_plan_approval=true to review its plan before execution.
                    - status: Check status of a subagent (shows plan when awaiting approval)
                    - result: Get result of completed subagent
                    - list: List all subagent runs
                    - cancel: Cancel a running subagent
                    - wait: Wait for a subagent to complete (with timeout)
                    - approve: Approve a subagent's plan (when status is awaitingApproval)
                    - reject: Reject a subagent's plan with feedback (re-runs planning)
                    Subagents run independently and can be checked later.
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Action to perform", items: nil, enumValues: ["spawn", "status", "result", "list", "cancel", "wait", "approve", "reject"]),
                        "task": ToolProperty(type: "string", description: "Task for the subagent (for spawn)", items: nil, enumValues: nil),
                        "context": ToolProperty(type: "string", description: "Additional context (for spawn)", items: nil, enumValues: nil),
                        "runId": ToolProperty(type: "string", description: "Run ID (for status/result/cancel/wait/approve/reject)", items: nil, enumValues: nil),
                        "timeout": ToolProperty(type: "integer", description: "Timeout in seconds (for wait, default 60)", items: nil, enumValues: nil),
                        "require_plan_approval": ToolProperty(type: "boolean", description: "If true, subagent produces a plan first for your review before executing (for spawn)", items: nil, enumValues: nil),
                        "feedback": ToolProperty(type: "string", description: "Feedback explaining why the plan was rejected (for reject)", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .subagent
            ),
            execute: { [weak self] input in
                guard let self = self else { return .error("SubagentRegistry deallocated") }
                return await self.executeTool(input, workingDirectory: workingDirectory, config: config)
            }
        )
    }

    private func executeTool(_ input: [String: JSONValue], workingDirectory: URL, config: AgentConfig) async -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing action")
        }

        switch action {
        case "spawn":
            guard let task = input["task"]?.stringValue else {
                return .error("Missing task for spawn")
            }

            let context = input["context"]?.stringValue
            let requirePlan = input["require_plan_approval"]?.boolValue ?? false
            let run = spawn(
                task: task,
                context: context,
                parentSessionId: nil,
                requiresPlanApproval: requirePlan,
                workingDirectory: workingDirectory,
                config: config
            )

            var msg = """
                Spawned subagent: \(run.id.uuidString)
                Task: \(task)
                Status: \(run.status.rawValue)
                """
            if requirePlan {
                msg += "\nPlan approval: REQUIRED — subagent will produce a plan first."
                msg += "\nUse 'subagent status' to check for the plan, then 'approve' or 'reject'."
            } else {
                msg += "\n\nUse 'subagent status' or 'subagent wait' to check progress."
                msg += "\nUse 'subagent result' to get the output when complete."
            }

            return .success(msg)

        case "status":
            guard let runIdStr = input["runId"]?.stringValue,
                  let runId = UUID(uuidString: runIdStr) else {
                return .error("Missing or invalid runId")
            }

            guard let run = status(runId: runId) else {
                return .error("Subagent run not found")
            }

            var statusText = """
                Subagent: \(run.id.uuidString)
                Status: \(run.status.rawValue)
                Task: \(run.task)
                """

            if let runtime = run.runtime {
                statusText += "\nRuntime: \(String(format: "%.1f", runtime))s"
            }
            if let error = run.error {
                statusText += "\nError: \(error)"
            }
            if run.status == .awaitingApproval, let plan = run.plan {
                statusText += "\n\n--- PLAN (attempt \(run.planAttempts)) ---\n\(plan)\n--- END PLAN ---"
                statusText += "\n\nUse 'approve' to proceed or 'reject' with feedback to revise."
                if let prevFeedback = run.planFeedback {
                    statusText += "\nPrevious feedback: \(prevFeedback)"
                }
            }
            if run.status == .completed {
                statusText += "\nResult available - use 'subagent result' to retrieve"
            }

            return .success(statusText)

        case "result":
            guard let runIdStr = input["runId"]?.stringValue,
                  let runId = UUID(uuidString: runIdStr) else {
                return .error("Missing or invalid runId")
            }

            guard let result = getResult(runId: runId) else {
                if let run = runs[runId] {
                    if run.isActive {
                        return .error("Subagent still running. Use 'wait' or check 'status'.")
                    } else if run.status == .failed {
                        return .error("Subagent failed: \(run.error ?? "Unknown error")")
                    }
                }
                return .error("Subagent not found or no result available")
            }

            return .success(result)

        case "list":
            let allRuns = list()
            if allRuns.isEmpty {
                return .success("No subagent runs")
            }

            let lines = allRuns.prefix(20).map { run -> String in
                let status = run.status.rawValue.uppercased()
                let taskPreview = String(run.task.prefix(50))
                var line = "[\(run.id.uuidString.prefix(8))] \(status.padding(toLength: 18, withPad: " ", startingAt: 0)) \(taskPreview)"
                if run.status == .awaitingApproval {
                    line += " [NEEDS APPROVAL]"
                }
                return line
            }

            return .success(lines.joined(separator: "\n"))

        case "cancel":
            guard let runIdStr = input["runId"]?.stringValue,
                  let runId = UUID(uuidString: runIdStr) else {
                return .error("Missing or invalid runId")
            }

            if cancel(runId: runId) {
                return .success("Subagent cancelled")
            } else {
                return .error("Failed to cancel (not running or not found)")
            }

        case "wait":
            guard let runIdStr = input["runId"]?.stringValue,
                  let runId = UUID(uuidString: runIdStr) else {
                return .error("Missing or invalid runId")
            }

            let timeout = TimeInterval(input["timeout"]?.intValue ?? 60)
            let result = await waitForCompletion(runId: runId, timeout: timeout)

            if let run = result {
                if run.status == .completed {
                    return .success("Subagent completed.\n\nResult:\n\(run.result ?? "No output")")
                } else if run.status == .failed {
                    return .error("Subagent failed: \(run.error ?? "Unknown error")")
                } else if run.status == .awaitingApproval {
                    var msg = "Subagent plan ready for review."
                    if let plan = run.plan {
                        msg += "\n\n--- PLAN ---\n\(plan)\n--- END PLAN ---"
                    }
                    msg += "\n\nUse 'approve' or 'reject' with feedback."
                    return .success(msg)
                } else {
                    return .error("Subagent still running after \(Int(timeout))s timeout")
                }
            } else {
                return .error("Subagent not found")
            }

        case "approve":
            guard let runIdStr = input["runId"]?.stringValue,
                  let runId = UUID(uuidString: runIdStr) else {
                return .error("Missing or invalid runId")
            }

            if approve(runId: runId) {
                return .success("Plan approved. Subagent is now executing the approved plan.")
            } else {
                return .error("Cannot approve: subagent not in awaitingApproval status or no plan available")
            }

        case "reject":
            guard let runIdStr = input["runId"]?.stringValue,
                  let runId = UUID(uuidString: runIdStr) else {
                return .error("Missing or invalid runId")
            }

            let feedback = input["feedback"]?.stringValue ?? "Plan rejected without specific feedback"

            if reject(runId: runId, feedback: feedback) {
                return .success("Plan rejected. Subagent will re-plan with your feedback:\n\(feedback)")
            } else {
                return .error("Cannot reject: subagent not in awaitingApproval status")
            }

        default:
            return .error("Unknown action: \(action)")
        }
    }
}
