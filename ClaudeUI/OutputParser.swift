import Foundation

/// Parses Claude Code terminal output to extract structured information
/// about plans, tool usage, file changes, and execution progress
class OutputParser {

    // MARK: - Singleton
    static let shared = OutputParser()

    // MARK: - State
    private var isInPlanMode = false
    private var planBuffer = ""
    private var currentToolExecution: ToolExecution?

    // MARK: - Regex Patterns

    // Plan detection patterns
    private let planModePatterns: [String] = [
        "## Plan",
        "# Plan",
        "Plan:",
        "Implementation Plan",
        "Execution Plan",
        "Here's my plan",
        "Here is my plan",
        "I'll create a plan",
        "Let me create a plan"
    ]

    private let planStepPattern = try! NSRegularExpression(
        pattern: #"^(?:\s*)?(\d+)[\.\)]\s+(.+)$"#,
        options: [.anchorsMatchLines]
    )

    private let subStepPattern = try! NSRegularExpression(
        pattern: #"^\s+[-•*]\s+(.+)$"#,
        options: [.anchorsMatchLines]
    )

    // Tool detection patterns
    private let toolPatterns: [ToolType: [String]] = [
        .read: ["Reading file:", "Read file:", "Reading:", "📖"],
        .write: ["Writing file:", "Write file:", "Writing:", "Created file:", "📝"],
        .edit: ["Editing file:", "Edit file:", "Editing:", "Modified:", "✏️"],
        .bash: ["Running command:", "Bash:", "Executing:", "$ ", "💻"],
        .glob: ["Searching for files:", "Glob:", "Finding files:"],
        .grep: ["Searching in files:", "Grep:", "Searching for:"],
        .task: ["Starting task:", "Task:", "Launching agent:"],
        .webFetch: ["Fetching URL:", "WebFetch:"],
        .webSearch: ["Searching web:", "WebSearch:"]
    ]

    // Progress patterns
    private let completedPatterns = ["✓", "✅", "[completed]", "[done]", "Complete", "Completed", "Done"]
    private let inProgressPatterns = ["→", "⏳", "[in_progress]", "Working on", "Currently", "..."]
    private let failedPatterns = ["✗", "❌", "[failed]", "Error:", "Failed:", "error:"]

    // Approval patterns
    private let approvalPatterns = [
        "Ready to proceed",
        "Shall I proceed",
        "Should I continue",
        "Do you want me to",
        "Would you like me to proceed",
        "Approve this plan",
        "waiting for approval"
    ]

    // File path pattern
    private let filePathPattern = try! NSRegularExpression(
        pattern: #"(?:^|\s)(/[^\s:]+\.[a-zA-Z]+)"#,
        options: []
    )

    // MARK: - Main Parse Method

    func parse(_ output: String) -> ParsedOutput {
        var result = ParsedOutput(rawText: output)

        // Detect plan mode
        if detectPlanMode(output) {
            result.planDetected = true
            isInPlanMode = true
            planBuffer = ""
        }

        // If in plan mode, accumulate plan content
        if isInPlanMode {
            planBuffer += output
            result.planContent = planBuffer

            // Try to extract steps from accumulated buffer
            let steps = extractPlanSteps(from: planBuffer)
            if !steps.isEmpty {
                // Convert to step updates
                for (index, stepTitle) in steps.enumerated() {
                    result.stepUpdates.append(StepUpdate(
                        stepNumber: index + 1,
                        newStatus: .pending,
                        message: stepTitle
                    ))
                }
            }
        }

        // Detect approval request
        result.isAwaitingApproval = detectApprovalRequest(output)
        if result.isAwaitingApproval {
            isInPlanMode = false // Plan is complete, waiting for approval
        }

        // Detect tool usage
        if let toolExec = detectToolExecution(output) {
            result.toolExecutions.append(toolExec)
        }

        // Detect file changes
        let fileChanges = detectFileChanges(output)
        result.fileChanges.append(contentsOf: fileChanges)

        // Detect step progress updates
        let progressUpdates = detectProgressUpdates(output)
        result.stepUpdates.append(contentsOf: progressUpdates)

        // Detect errors
        if let error = detectError(output) {
            result.errorMessage = error
        }

        // Detect execution completion
        result.isExecutionComplete = detectCompletion(output)

        return result
    }

    // MARK: - Reset State

    func reset() {
        isInPlanMode = false
        planBuffer = ""
        currentToolExecution = nil
    }

    // MARK: - Detection Methods

    private func detectPlanMode(_ output: String) -> Bool {
        let lowercased = output.lowercased()
        return planModePatterns.contains { pattern in
            lowercased.contains(pattern.lowercased())
        }
    }

    private func extractPlanSteps(from text: String) -> [String] {
        var steps: [String] = []

        let range = NSRange(text.startIndex..., in: text)
        let matches = planStepPattern.matches(in: text, options: [], range: range)

        for match in matches {
            if match.numberOfRanges >= 3,
               let stepRange = Range(match.range(at: 2), in: text) {
                let stepText = String(text[stepRange]).trimmingCharacters(in: .whitespaces)
                if !stepText.isEmpty {
                    steps.append(stepText)
                }
            }
        }

        return steps
    }

    private func detectApprovalRequest(_ output: String) -> Bool {
        let lowercased = output.lowercased()
        return approvalPatterns.contains { pattern in
            lowercased.contains(pattern.lowercased())
        }
    }

    private func detectToolExecution(_ output: String) -> ToolExecution? {
        for (toolType, patterns) in toolPatterns {
            for pattern in patterns {
                if output.contains(pattern) {
                    // Extract file path if present
                    var params: [String: String] = [:]

                    let range = NSRange(output.startIndex..., in: output)
                    if let match = filePathPattern.firstMatch(in: output, options: [], range: range),
                       let pathRange = Range(match.range(at: 1), in: output) {
                        params["file"] = String(output[pathRange])
                    }

                    return ToolExecution(
                        toolName: toolType,
                        parameters: params,
                        result: .pending
                    )
                }
            }
        }
        return nil
    }

    private func detectFileChanges(_ output: String) -> [FileChange] {
        var changes: [FileChange] = []

        // Look for file operation indicators
        let lines = output.components(separatedBy: .newlines)

        for line in lines {
            let range = NSRange(line.startIndex..., in: line)

            if let match = filePathPattern.firstMatch(in: line, options: [], range: range),
               let pathRange = Range(match.range(at: 1), in: line) {
                let filePath = String(line[pathRange])

                // Determine change type based on context
                let changeType: FileChangeType
                let lowercased = line.lowercased()

                if lowercased.contains("creat") || lowercased.contains("writ") || lowercased.contains("📝") {
                    changeType = .created
                } else if lowercased.contains("edit") || lowercased.contains("modif") || lowercased.contains("✏️") {
                    changeType = .modified
                } else if lowercased.contains("delet") || lowercased.contains("remov") {
                    changeType = .deleted
                } else if lowercased.contains("read") || lowercased.contains("📖") {
                    changeType = .read
                } else {
                    continue // Skip if can't determine type
                }

                changes.append(FileChange(
                    filePath: filePath,
                    changeType: changeType
                ))
            }
        }

        return changes
    }

    private func detectProgressUpdates(_ output: String) -> [StepUpdate] {
        var updates: [StepUpdate] = []

        let lines = output.components(separatedBy: .newlines)

        for line in lines {
            // Check for step completion
            for pattern in completedPatterns {
                if line.contains(pattern) {
                    // Try to extract step number
                    if let stepNum = extractStepNumber(from: line) {
                        updates.append(StepUpdate(
                            stepNumber: stepNum,
                            newStatus: .completed,
                            message: line.trimmingCharacters(in: .whitespaces)
                        ))
                    }
                }
            }

            // Check for step in progress
            for pattern in inProgressPatterns {
                if line.contains(pattern) {
                    if let stepNum = extractStepNumber(from: line) {
                        updates.append(StepUpdate(
                            stepNumber: stepNum,
                            newStatus: .inProgress,
                            message: line.trimmingCharacters(in: .whitespaces)
                        ))
                    }
                }
            }

            // Check for step failure
            for pattern in failedPatterns {
                if line.contains(pattern) {
                    if let stepNum = extractStepNumber(from: line) {
                        updates.append(StepUpdate(
                            stepNumber: stepNum,
                            newStatus: .failed(line),
                            message: line.trimmingCharacters(in: .whitespaces)
                        ))
                    }
                }
            }
        }

        return updates
    }

    private func extractStepNumber(from line: String) -> Int? {
        let range = NSRange(line.startIndex..., in: line)
        if let match = planStepPattern.firstMatch(in: line, options: [], range: range),
           let numRange = Range(match.range(at: 1), in: line) {
            return Int(String(line[numRange]))
        }

        // Also try to find standalone numbers that might be step references
        let numberPattern = try! NSRegularExpression(pattern: #"step\s*(\d+)"#, options: [.caseInsensitive])
        if let match = numberPattern.firstMatch(in: line, options: [], range: range),
           let numRange = Range(match.range(at: 1), in: line) {
            return Int(String(line[numRange]))
        }

        return nil
    }

    private func detectError(_ output: String) -> String? {
        let errorPatterns = ["Error:", "error:", "ERROR:", "Failed:", "failed:", "FAILED:"]

        for line in output.components(separatedBy: .newlines) {
            for pattern in errorPatterns {
                if line.contains(pattern) {
                    return line.trimmingCharacters(in: .whitespaces)
                }
            }
        }

        return nil
    }

    private func detectCompletion(_ output: String) -> Bool {
        let completionPatterns = [
            "All tasks completed",
            "Execution complete",
            "Plan completed",
            "All steps completed",
            "Done!",
            "Successfully completed"
        ]

        let lowercased = output.lowercased()
        return completionPatterns.contains { pattern in
            lowercased.contains(pattern.lowercased())
        }
    }
}

// MARK: - Plan Builder

/// Helper class to build an ExecutionPlan from parsed output
class PlanBuilder {
    private var title = "Execution Plan"
    private var summary = ""
    private var steps: [PlanStep] = []

    func setTitle(_ title: String) -> PlanBuilder {
        self.title = title
        return self
    }

    func setSummary(_ summary: String) -> PlanBuilder {
        self.summary = summary
        return self
    }

    func addStep(number: Int, title: String, description: String = "") -> PlanBuilder {
        let step = PlanStep(
            number: number,
            title: title,
            description: description
        )
        steps.append(step)
        return self
    }

    func addSteps(from titles: [String]) -> PlanBuilder {
        for (index, title) in titles.enumerated() {
            _ = addStep(number: index + 1, title: title)
        }
        return self
    }

    func build() -> ExecutionPlan {
        return ExecutionPlan(
            title: title,
            summary: summary,
            steps: steps.sorted { $0.number < $1.number },
            status: .draft
        )
    }

    func reset() {
        title = "Execution Plan"
        summary = ""
        steps = []
    }
}
