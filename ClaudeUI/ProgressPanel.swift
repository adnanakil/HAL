import SwiftUI

/// Side panel showing execution progress, tool activity, and file changes
struct ProgressPanel: View {
    @ObservedObject var stateManager: ExecutionStateManager
    @State private var selectedTab = 0

    var body: some View {
        VStack(spacing: 0) {
            // Tab picker
            Picker("View", selection: $selectedTab) {
                Text("Plan").tag(0)
                Text("Activity").tag(1)
                Text("Files").tag(2)
            }
            .pickerStyle(.segmented)
            .padding()

            Divider()

            // Tab content
            switch selectedTab {
            case 0:
                PlanView(stateManager: stateManager)
            case 1:
                ToolActivityView(stateManager: stateManager)
            case 2:
                FileChangesView(stateManager: stateManager)
            default:
                EmptyView()
            }
        }
        .frame(minWidth: 280, maxWidth: 400)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

// MARK: - Tool Activity View

struct ToolActivityView: View {
    @ObservedObject var stateManager: ExecutionStateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundColor(.accentColor)
                Text("Tool Activity")
                    .font(.headline)
                Spacer()
                Text("\(stateManager.toolHistory.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.2))
                    .cornerRadius(10)
            }
            .padding()

            Divider()

            if stateManager.toolHistory.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(stateManager.toolHistory.reversed()) { tool in
                            ToolExecutionRow(tool: tool)
                        }
                    }
                    .padding()
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 40))
                .foregroundColor(.secondary)

            Text("No Tool Activity")
                .font(.headline)
                .foregroundColor(.secondary)

            Text("Tool executions will appear here")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .padding()
    }
}

struct ToolExecutionRow: View {
    let tool: ToolExecution

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Tool icon
            Image(systemName: tool.toolName.icon)
                .foregroundColor(resultColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 4) {
                // Tool name and status
                HStack {
                    Text(tool.toolName.rawValue)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    Spacer()

                    resultIndicator
                }

                // Parameters
                if let file = tool.parameters["file"] {
                    Text(file)
                        .font(.caption)
                        .foregroundColor(.blue)
                        .lineLimit(1)
                }

                // Timestamp
                Text(tool.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundColor(.secondary)

                // Duration if available
                if let duration = tool.duration {
                    Text(String(format: "%.2fs", duration))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    @ViewBuilder
    private var resultIndicator: some View {
        switch tool.result {
        case .pending:
            ProgressView()
                .scaleEffect(0.6)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
                .font(.caption)
        case .failure:
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
                .font(.caption)
        }
    }

    private var resultColor: Color {
        switch tool.result {
        case .pending: return .blue
        case .success: return .green
        case .failure: return .red
        }
    }
}

// MARK: - File Changes View

struct FileChangesView: View {
    @ObservedObject var stateManager: ExecutionStateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Image(systemName: "doc.on.doc")
                    .foregroundColor(.accentColor)
                Text("File Changes")
                    .font(.headline)
                Spacer()
                Text("\(stateManager.fileChanges.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.2))
                    .cornerRadius(10)
            }
            .padding()

            Divider()

            if stateManager.fileChanges.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(stateManager.fileChanges.reversed()) { change in
                            FileChangeRow(change: change)
                        }
                    }
                    .padding()
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc")
                .font(.system(size: 40))
                .foregroundColor(.secondary)

            Text("No File Changes")
                .font(.headline)
                .foregroundColor(.secondary)

            Text("Modified files will appear here")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .padding()
    }
}

struct FileChangeRow: View {
    let change: FileChange

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            // Change type icon
            Image(systemName: change.changeType.icon)
                .foregroundColor(changeColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 4) {
                // Filename
                Text(change.fileName)
                    .font(.subheadline)
                    .fontWeight(.medium)

                // Directory
                Text(change.directory)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                // Change type badge
                HStack {
                    Text(change.changeType.rawValue)
                        .font(.caption2)
                        .foregroundColor(changeColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(changeColor.opacity(0.1))
                        .cornerRadius(4)

                    Spacer()

                    Text(change.timestamp, style: .time)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(6)
    }

    private var changeColor: Color {
        switch change.changeType {
        case .created: return .green
        case .modified: return .orange
        case .deleted: return .red
        case .read: return .blue
        }
    }
}

// MARK: - Task List View

struct TaskListView: View {
    @ObservedObject var stateManager: ExecutionStateManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Image(systemName: "checklist")
                    .foregroundColor(.accentColor)
                Text("Task List")
                    .font(.headline)
                Spacer()
            }
            .padding()

            Divider()

            if stateManager.taskList.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(stateManager.taskList) { task in
                            TaskItemRow(task: task)
                        }
                    }
                    .padding()
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "checklist")
                .font(.system(size: 40))
                .foregroundColor(.secondary)

            Text("No Tasks")
                .font(.headline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 100)
        .padding()
    }
}

struct TaskItemRow: View {
    let task: TaskItem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: task.status.icon)
                .foregroundColor(statusColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(task.subject)
                    .font(.subheadline)
                    .strikethrough(task.status == .completed)

                if !task.description.isEmpty {
                    Text(task.description)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var statusColor: Color {
        switch task.status {
        case .pending: return .secondary
        case .inProgress: return .blue
        case .completed: return .green
        }
    }
}

// MARK: - Current Activity Indicator

struct CurrentActivityView: View {
    @ObservedObject var stateManager: ExecutionStateManager

    var body: some View {
        if let currentStep = stateManager.currentStep {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ProgressView()
                        .scaleEffect(0.7)

                    Text("Current Activity")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Text(currentStep.title)
                    .font(.subheadline)
                    .fontWeight(.medium)

                if let lastTool = stateManager.toolHistory.last,
                   !lastTool.result.isComplete {
                    HStack(spacing: 4) {
                        Image(systemName: lastTool.toolName.icon)
                            .font(.caption)
                        Text(lastTool.toolName.rawValue)
                            .font(.caption)
                        if let file = lastTool.parameters["file"] {
                            Text("- \((file as NSString).lastPathComponent)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.blue.opacity(0.1))
            .cornerRadius(8)
        }
    }
}

// MARK: - Preview

#Preview {
    let stateManager = ExecutionStateManager()

    // Add sample data
    stateManager.createPlan(title: "Sample Plan", steps: [
        "Read configuration",
        "Update models",
        "Build UI"
    ])

    stateManager.recordToolExecution(ToolExecution(
        toolName: .read,
        parameters: ["file": "/path/to/Models.swift"]
    ))

    stateManager.recordToolExecution(ToolExecution(
        toolName: .edit,
        parameters: ["file": "/path/to/ContentView.swift"],
        result: .success("File edited")
    ))

    stateManager.recordFileChange(FileChange(
        filePath: "/Users/demo/Projects/App/Models.swift",
        changeType: .modified
    ))

    stateManager.recordFileChange(FileChange(
        filePath: "/Users/demo/Projects/App/NewFile.swift",
        changeType: .created
    ))

    return ProgressPanel(stateManager: stateManager)
        .frame(width: 320, height: 600)
}
