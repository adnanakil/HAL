import SwiftUI

struct QuickActionsView: View {
    @ObservedObject var agent: Agent
    @ObservedObject var daemon = HALDaemonServer.shared
    @ObservedObject var inbox = TaskInboxWatcher.shared

    @State private var showingDaemonSettings = false

    var body: some View {
        VStack(spacing: 16) {
            // Daemon Status
            HStack {
                Circle()
                    .fill(daemon.isRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)

                Text(daemon.isRunning ? "Daemon Active" : "Daemon Offline")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Button(daemon.isRunning ? "Stop" : "Start") {
                    if daemon.isRunning {
                        daemon.stop()
                    } else {
                        daemon.start()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal)

            if daemon.isRunning {
                Text("curl -X POST http://localhost:\(daemon.port)/task -d 'your task'")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }

            Divider()

            // Pending Tasks
            if !inbox.pendingTasks.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "tray.full")
                        Text("Pending Tasks (\(inbox.pendingTasks.count))")
                            .font(.headline)
                        Spacer()
                    }

                    ForEach(inbox.pendingTasks.prefix(3)) { task in
                        HStack {
                            priorityIcon(task.priority)
                            Text(task.prompt.prefix(40) + "...")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Button("Run") {
                                Task {
                                    await agent.process(task.prompt)
                                    inbox.markCompleted(task, result: "Done")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
                .padding(.horizontal)

                Divider()
            }

            // Quick Actions Grid
            LazyVGrid(columns: [
                GridItem(.flexible()),
                GridItem(.flexible())
            ], spacing: 12) {
                ForEach(defaultQuickActions) { action in
                    QuickActionButton(action: action) {
                        Task {
                            await agent.process(action.prompt)
                        }
                    }
                }
            }
            .padding(.horizontal)

            Spacer()

            // Inbox Watcher Status
            HStack {
                Image(systemName: inbox.isWatching ? "eye.fill" : "eye.slash")
                    .foregroundColor(inbox.isWatching ? .green : .gray)

                Text("Inbox: ~/.hal/inbox/")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Spacer()

                Toggle("", isOn: Binding(
                    get: { inbox.isWatching },
                    set: { _ in
                        if inbox.isWatching {
                            inbox.stopWatching()
                        } else {
                            inbox.startWatching()
                        }
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
            .padding(.horizontal)
        }
        .padding(.vertical)
        .frame(minWidth: 300)
    }

    @ViewBuilder
    private func priorityIcon(_ priority: TaskInboxWatcher.InboxTask.TaskPriority) -> some View {
        switch priority {
        case .urgent:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.red)
        case .high:
            Image(systemName: "arrow.up.circle.fill")
                .foregroundColor(.orange)
        case .normal:
            Image(systemName: "circle.fill")
                .foregroundColor(.blue)
        case .low:
            Image(systemName: "arrow.down.circle")
                .foregroundColor(.gray)
        }
    }
}

struct QuickActionButton: View {
    let action: HALQuickAction
    let onTap: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 8) {
                Image(systemName: action.icon)
                    .font(.title2)
                    .foregroundColor(.accentColor)

                Text(action.name)
                    .font(.caption)
                    .fontWeight(.medium)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isHovered ? Color.accentColor.opacity(0.1) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Proactive Suggestions Banner

struct ProactiveSuggestionsBanner: View {
    @ObservedObject var engine = ProactiveSuggestionEngine.shared
    @ObservedObject var agent: Agent

    var body: some View {
        if let suggestion = engine.suggestions.first {
            HStack {
                Image(systemName: "lightbulb.fill")
                    .foregroundColor(.yellow)

                Text(suggestion.message)
                    .font(.caption)

                Spacer()

                if let action = suggestion.action {
                    Button("Try It") {
                        Task {
                            await agent.process(suggestion.message)
                        }
                        engine.suggestions.removeFirst()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Button {
                    engine.suggestions.removeFirst()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
            }
            .padding(8)
            .background(Color.yellow.opacity(0.1))
            .cornerRadius(8)
        }
    }
}

// MARK: - Preview

#Preview {
    QuickActionsView(agent: Agent(workingDirectory: URL(fileURLWithPath: "/")))
}
