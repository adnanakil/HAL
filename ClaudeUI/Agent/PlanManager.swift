import Foundation
import Combine

/// Manages planning for the agent - forces explicit plans before execution
@MainActor
class PlanManager: ObservableObject {
    @Published var currentPlan: Plan?
    @Published var planHistory: [Plan] = []

    private let storageURL: URL

    init(workingDirectory: URL) {
        self.storageURL = workingDirectory.appendingPathComponent(".claude/plans.json")
        loadPlans()
    }

    // MARK: - Plan Creation

    func createPlan(title: String, steps: [PlanStep]) -> Plan {
        let plan = Plan(title: title, steps: steps)
        currentPlan = plan
        planHistory.append(plan)
        savePlans()
        return plan
    }

    func createPlanFromResponse(_ response: String) -> Plan? {
        // Parse a plan from Claude's response
        // Expected format:
        // ## Plan: <title>
        // 1. <step title>: <description>
        // 2. <step title>: <description>
        // ...

        let lines = response.components(separatedBy: "\n")
        var title = "Untitled Plan"
        var steps: [PlanStep] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("## Plan:") || trimmed.hasPrefix("# Plan:") {
                title = trimmed
                    .replacingOccurrences(of: "## Plan:", with: "")
                    .replacingOccurrences(of: "# Plan:", with: "")
                    .trimmingCharacters(in: .whitespaces)
            } else if let range = trimmed.range(of: #"^(\d+)\.\s+(.+?):\s*(.*)$"#, options: .regularExpression) {
                // Numbered step: "1. Step title: description"
                let stepPart = trimmed[range]
                let components = String(stepPart).components(separatedBy: ":")
                if components.count >= 2 {
                    let stepTitle = components[0].replacingOccurrences(of: #"^\d+\.\s+"#, with: "", options: .regularExpression)
                    let stepDesc = components.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
                    steps.append(PlanStep(title: stepTitle, description: stepDesc))
                }
            } else if trimmed.hasPrefix("-") || trimmed.hasPrefix("*") {
                // Bullet point step: "- Step title: description"
                let content = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                let components = content.components(separatedBy: ":")
                if components.count >= 2 {
                    let stepTitle = components[0].trimmingCharacters(in: .whitespaces)
                    let stepDesc = components.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
                    steps.append(PlanStep(title: stepTitle, description: stepDesc))
                }
            }
        }

        guard !steps.isEmpty else { return nil }

        return createPlan(title: title, steps: steps)
    }

    // MARK: - Plan Execution

    func startPlan() {
        guard var plan = currentPlan else { return }
        plan.status = .inProgress
        currentPlan = plan
        savePlans()
    }

    func startStep(at index: Int) {
        guard var plan = currentPlan, index < plan.steps.count else { return }
        plan.steps[index].status = .inProgress
        plan.steps[index].startedAt = Date()
        currentPlan = plan
        savePlans()
    }

    func completeStep(at index: Int, result: String? = nil) {
        guard var plan = currentPlan, index < plan.steps.count else { return }
        plan.steps[index].status = .completed
        plan.steps[index].result = result
        plan.steps[index].completedAt = Date()

        // Check if all steps are complete
        if plan.steps.allSatisfy({ $0.status == .completed || $0.status == .skipped }) {
            plan.status = .completed
            plan.completedAt = Date()
        }

        currentPlan = plan
        savePlans()
    }

    func failStep(at index: Int, error: String) {
        guard var plan = currentPlan, index < plan.steps.count else { return }
        plan.steps[index].status = .failed
        plan.steps[index].result = "Error: \(error)"
        plan.steps[index].completedAt = Date()
        currentPlan = plan
        savePlans()
    }

    func skipStep(at index: Int, reason: String) {
        guard var plan = currentPlan, index < plan.steps.count else { return }
        plan.steps[index].status = .skipped
        plan.steps[index].result = "Skipped: \(reason)"
        currentPlan = plan
        savePlans()
    }

    // MARK: - Plan Queries

    var currentStepIndex: Int? {
        currentPlan?.steps.firstIndex { $0.status == .pending || $0.status == .inProgress }
    }

    var currentStep: PlanStep? {
        guard let index = currentStepIndex else { return nil }
        return currentPlan?.steps[index]
    }

    var isComplete: Bool {
        currentPlan?.status == .completed
    }

    var progress: Double {
        currentPlan?.progress ?? 0
    }

    // MARK: - Plan Summary for Context

    func getPlanSummary() -> String {
        guard let plan = currentPlan else {
            return "No active plan."
        }

        var summary = "## Current Plan: \(plan.title)\n"
        summary += "Progress: \(Int(plan.progress * 100))%\n\n"

        for (index, step) in plan.steps.enumerated() {
            let statusIcon: String
            switch step.status {
            case .pending: statusIcon = "⬜"
            case .inProgress: statusIcon = "🔄"
            case .completed: statusIcon = "✅"
            case .failed: statusIcon = "❌"
            case .skipped: statusIcon = "⏭️"
            }
            summary += "\(index + 1). \(statusIcon) \(step.title)"
            if let result = step.result {
                summary += " - \(result.prefix(50))"
            }
            summary += "\n"
        }

        return summary
    }

    // MARK: - Persistence

    private func loadPlans() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            planHistory = try JSONDecoder().decode([Plan].self, from: data)
            // Restore current plan if there's an incomplete one
            currentPlan = planHistory.last { $0.status == .inProgress || $0.status == .pending }
        } catch {
            print("Failed to load plans: \(error)")
        }
    }

    private func savePlans() {
        do {
            // Ensure directory exists
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(planHistory)
            try data.write(to: storageURL)
        } catch {
            print("Failed to save plans: \(error)")
        }
    }

    func clearCurrentPlan() {
        currentPlan = nil
    }
}

// MARK: - TodoWrite Tool Integration

extension PlanManager {
    /// Format for the TodoWrite tool that Claude uses to create/update plans
    struct TodoWriteInput: Codable {
        let action: TodoAction
        let title: String?
        let steps: [TodoStep]?
        let stepIndex: Int?
        let status: String?
        let result: String?

        enum TodoAction: String, Codable {
            case create
            case updateStep
            case complete
            case clear
        }

        struct TodoStep: Codable {
            let title: String
            let description: String
        }
    }

    func handleTodoWrite(_ input: TodoWriteInput) -> ToolExecutionResult {
        switch input.action {
        case .create:
            guard let title = input.title, let steps = input.steps else {
                return .error("Missing title or steps for plan creation")
            }
            let planSteps = steps.map { PlanStep(title: $0.title, description: $0.description) }
            let plan = createPlan(title: title, steps: planSteps)
            return .success("Created plan '\(plan.title)' with \(plan.steps.count) steps")

        case .updateStep:
            guard let index = input.stepIndex, let status = input.status else {
                return .error("Missing stepIndex or status for step update")
            }
            switch status {
            case "completed":
                completeStep(at: index, result: input.result)
                return .success("Marked step \(index + 1) as completed")
            case "failed":
                failStep(at: index, error: input.result ?? "Unknown error")
                return .success("Marked step \(index + 1) as failed")
            case "skipped":
                skipStep(at: index, reason: input.result ?? "No reason given")
                return .success("Skipped step \(index + 1)")
            case "in_progress":
                startStep(at: index)
                return .success("Started step \(index + 1)")
            default:
                return .error("Unknown status: \(status)")
            }

        case .complete:
            guard var plan = currentPlan else {
                return .error("No active plan to complete")
            }
            plan.status = .completed
            plan.completedAt = Date()
            currentPlan = plan
            savePlans()
            return .success("Plan completed")

        case .clear:
            clearCurrentPlan()
            return .success("Plan cleared")
        }
    }
}
