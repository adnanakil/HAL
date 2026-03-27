import SwiftUI

/// Main view displaying the execution plan with step progress
struct PlanView: View {
    @ObservedObject var stateManager: ExecutionStateManager
    @State private var isExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            planHeader

            if isExpanded {
                Divider()

                // Steps list
                if let plan = stateManager.currentPlan {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(plan.steps) { step in
                                PlanStepRow(
                                    step: step,
                                    isCurrentStep: stateManager.currentStep?.id == step.id
                                )
                            }
                        }
                        .padding()
                    }
                } else {
                    emptyState
                }

                Divider()

                // Progress bar and controls
                if stateManager.currentPlan != nil {
                    progressSection
                }

                // Approval bar if needed
                if stateManager.mode == .awaitingApproval {
                    PlanApprovalBar(stateManager: stateManager)
                }
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
    }

    private var planHeader: some View {
        HStack {
            Image(systemName: "list.bullet.clipboard")
                .foregroundColor(.accentColor)

            Text(stateManager.currentPlan?.title ?? "Execution Plan")
                .font(.headline)

            Spacer()

            // Mode indicator
            ExecutionModeIndicator(mode: stateManager.mode)

            // Collapse button
            Button(action: { withAnimation { isExpanded.toggle() } }) {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text")
                .font(.system(size: 40))
                .foregroundColor(.secondary)

            Text("No Active Plan")
                .font(.headline)
                .foregroundColor(.secondary)

            Text("Claude will display the plan here when in plan mode")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .padding()
    }

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Progress text
            HStack {
                Text("Progress:")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Text("\(stateManager.completedStepsCount)/\(stateManager.totalStepsCount) steps")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Text("(\(Int(stateManager.progressPercentage))%)")
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }

            // Progress bar
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.secondary.opacity(0.2))

                    RoundedRectangle(cornerRadius: 4)
                        .fill(progressColor)
                        .frame(width: geometry.size.width * (stateManager.progressPercentage / 100))
                }
            }
            .frame(height: 8)

            // Control buttons
            if stateManager.mode == .executing {
                executionControls
            }
        }
        .padding()
    }

    private var progressColor: Color {
        switch stateManager.mode {
        case .executing:
            return .blue
        case .completed:
            return .green
        case .failed:
            return .red
        default:
            return .accentColor
        }
    }

    private var executionControls: some View {
        HStack {
            if stateManager.isPaused {
                Button(action: { stateManager.resumeExecution() }) {
                    Label("Resume", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button(action: { stateManager.pauseExecution() }) {
                    Label("Pause", systemImage: "pause.fill")
                }
            }

            Spacer()

            Button(action: { stateManager.cancelExecution() }) {
                Label("Cancel", systemImage: "xmark")
            }
            .foregroundColor(.red)
        }
        .font(.caption)
    }
}

// MARK: - Plan Step Row

struct PlanStepRow: View {
    let step: PlanStep
    let isCurrentStep: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Status icon
            statusIcon
                .frame(width: 24)

            // Step content
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(step.number).")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text(step.title)
                        .font(.subheadline)
                        .fontWeight(isCurrentStep ? .semibold : .regular)
                        .foregroundColor(isCurrentStep ? .primary : .secondary)
                }

                if !step.description.isEmpty {
                    Text(step.description)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                // Sub-steps if any
                if !step.subSteps.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(step.subSteps, id: \.self) { subStep in
                            HStack(spacing: 4) {
                                Text("•")
                                    .foregroundColor(.secondary)
                                Text(subStep)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(.leading, 8)
                }

                // Files affected
                if !step.filesAffected.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "doc")
                            .font(.caption2)
                        Text(step.filesAffected.joined(separator: ", "))
                            .font(.caption2)
                            .foregroundColor(.blue)
                            .lineLimit(1)
                    }
                }
            }

            Spacer()
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(isCurrentStep ? Color.accentColor.opacity(0.1) : Color.clear)
        .cornerRadius(6)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch step.status {
        case .pending:
            Image(systemName: "circle")
                .foregroundColor(.secondary)
        case .inProgress:
            ProgressView()
                .scaleEffect(0.7)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .skipped:
            Image(systemName: "minus.circle.fill")
                .foregroundColor(.gray)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
        }
    }
}

// MARK: - Plan Approval Bar

struct PlanApprovalBar: View {
    @ObservedObject var stateManager: ExecutionStateManager

    var body: some View {
        VStack(spacing: 12) {
            Divider()

            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("Plan Ready for Review")
                    .font(.headline)
            }

            Text("Review the steps above and approve to begin execution.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 16) {
                Button(action: { stateManager.rejectPlan() }) {
                    Label("Reject", systemImage: "xmark")
                }
                .buttonStyle(.bordered)

                Button(action: { stateManager.approvePlan() }) {
                    Label("Approve Plan", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .background(Color.orange.opacity(0.1))
    }
}

// MARK: - Execution Mode Indicator

struct ExecutionModeIndicator: View {
    let mode: ExecutionMode

    var body: some View {
        HStack(spacing: 4) {
            modeIndicator

            Text(mode.displayName)
                .font(.caption)
                .foregroundColor(modeColor)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(modeColor.opacity(0.1))
        .cornerRadius(12)
    }

    @ViewBuilder
    private var modeIndicator: some View {
        switch mode {
        case .executing:
            ProgressView()
                .scaleEffect(0.5)
        default:
            Image(systemName: mode.icon)
                .font(.caption)
                .foregroundColor(modeColor)
        }
    }

    private var modeColor: Color {
        switch mode {
        case .interactive: return .blue
        case .planning: return .orange
        case .awaitingApproval: return .yellow
        case .executing: return .green
        case .completed: return .green
        case .failed: return .red
        }
    }
}

// MARK: - Preview

#Preview {
    let stateManager = ExecutionStateManager()

    // Create a sample plan for preview
    stateManager.createPlan(title: "Sample Plan", steps: [
        "Explore codebase structure",
        "Read existing Models.swift",
        "Create PlanModels.swift",
        "Update ClaudeSessionManager",
        "Build PlanView UI"
    ])

    // Mark some steps as completed
    stateManager.markStepCompleted(1)
    stateManager.markStepCompleted(2)
    stateManager.markStepInProgress(3)

    return PlanView(stateManager: stateManager)
        .frame(width: 350, height: 500)
}
