import Foundation
import UserNotifications
import Combine

// MARK: - Native macOS Notifications

@MainActor
class HALNotificationManager {
    static let shared = HALNotificationManager()

    private init() {
        requestPermission()
    }

    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if granted {
                print("[HAL] Notification permission granted")
            }
        }
    }

    func sendNotification(title: String, body: String, sound: Bool = true) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if sound {
            content.sound = .default
        }

        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil // Deliver immediately
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("[HAL] Notification error: \(error)")
            }
        }
    }

    func taskCompleted(_ taskDescription: String) {
        sendNotification(
            title: "HAL Task Complete",
            body: taskDescription
        )
    }

    func taskFailed(_ taskDescription: String, reason: String) {
        sendNotification(
            title: "HAL Task Failed",
            body: "\(taskDescription)\n\(reason)"
        )
    }

    func needsAttention(_ message: String) {
        sendNotification(
            title: "HAL Needs Your Input",
            body: message
        )
    }
}

// MARK: - Task Inbox Watcher

@MainActor
class TaskInboxWatcher: ObservableObject {
    static let shared = TaskInboxWatcher()

    @Published var pendingTasks: [InboxTask] = []
    @Published var isWatching = false
    @Published var completedTasks: [InboxTask] = []

    private var watcherTask: Task<Void, Never>?
    private let inboxPath: URL
    private let completedPath: URL

    struct InboxTask: Identifiable, Codable {
        let id: UUID
        let created: Date
        let prompt: String
        let priority: TaskPriority
        var status: TaskStatus
        var result: String?
        var error: String?

        enum TaskPriority: String, Codable {
            case low, normal, high, urgent
        }

        enum TaskStatus: String, Codable {
            case pending, running, completed, failed
        }
    }

    private init() {
        let halDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hal")
        self.inboxPath = halDir.appendingPathComponent("inbox")
        self.completedPath = halDir.appendingPathComponent("completed")

        // Create directories if needed
        try? FileManager.default.createDirectory(at: inboxPath, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: completedPath, withIntermediateDirectories: true)
    }

    func startWatching() {
        guard !isWatching else { return }
        isWatching = true

        watcherTask = Task {
            while !Task.isCancelled {
                await scanInbox()
                try? await Task.sleep(nanoseconds: 5_000_000_000) // Check every 5 seconds
            }
        }

        print("[HAL] Task inbox watcher started - watching \(inboxPath.path)")
    }

    func stopWatching() {
        watcherTask?.cancel()
        watcherTask = nil
        isWatching = false
    }

    private func scanInbox() async {
        do {
            let files = try FileManager.default.contentsOfDirectory(at: inboxPath, includingPropertiesForKeys: [.creationDateKey])

            for file in files where file.pathExtension == "task" {
                // Check if we already know about this task
                let taskId = file.deletingPathExtension().lastPathComponent
                if pendingTasks.contains(where: { $0.id.uuidString == taskId }) {
                    continue
                }

                // Load the task
                if let content = try? String(contentsOf: file, encoding: .utf8) {
                    let task = InboxTask(
                        id: UUID(uuidString: taskId) ?? UUID(),
                        created: Date(),
                        prompt: content.trimmingCharacters(in: .whitespacesAndNewlines),
                        priority: detectPriority(content),
                        status: .pending
                    )
                    pendingTasks.append(task)
                    print("[HAL] New inbox task: \(task.prompt.prefix(50))...")
                }
            }
        } catch {
            // Directory might not exist yet
        }
    }

    private func detectPriority(_ content: String) -> InboxTask.TaskPriority {
        let lower = content.lowercased()
        if lower.contains("urgent") || lower.contains("asap") || lower.contains("immediately") {
            return .urgent
        } else if lower.contains("important") || lower.contains("priority") {
            return .high
        } else if lower.contains("when you can") || lower.contains("low priority") {
            return .low
        }
        return .normal
    }

    func markCompleted(_ task: InboxTask, result: String) {
        var updatedTask = task
        updatedTask.status = .completed
        updatedTask.result = result

        // Move to completed
        pendingTasks.removeAll { $0.id == task.id }
        completedTasks.append(updatedTask)

        // Archive the file
        let sourceFile = inboxPath.appendingPathComponent("\(task.id.uuidString).task")
        let destFile = completedPath.appendingPathComponent("\(task.id.uuidString).completed.json")

        try? FileManager.default.removeItem(at: sourceFile)

        if let data = try? JSONEncoder().encode(updatedTask) {
            try? data.write(to: destFile)
        }

        // Send notification
        HALNotificationManager.shared.taskCompleted(task.prompt.prefix(100) + "...")
    }

    func markFailed(_ task: InboxTask, error: String) {
        var updatedTask = task
        updatedTask.status = .failed
        updatedTask.error = error

        pendingTasks.removeAll { $0.id == task.id }
        completedTasks.append(updatedTask)

        HALNotificationManager.shared.taskFailed(
            String(task.prompt.prefix(50)),
            reason: error
        )
    }

    /// Create a task file programmatically
    func queueTask(_ prompt: String, priority: InboxTask.TaskPriority = .normal) -> UUID {
        let id = UUID()
        let taskFile = inboxPath.appendingPathComponent("\(id.uuidString).task")

        var content = prompt
        if priority == .urgent {
            content = "[URGENT] " + content
        } else if priority == .high {
            content = "[PRIORITY] " + content
        }

        try? content.write(to: taskFile, atomically: true, encoding: .utf8)
        print("[HAL] Queued task: \(id)")
        return id
    }
}

// MARK: - Auto-Retry Strategy

struct RetryStrategy {
    let maxAttempts: Int
    let backoffMultiplier: Double
    let initialDelay: TimeInterval
    let alternativeApproaches: [String]

    static let `default` = RetryStrategy(
        maxAttempts: 3,
        backoffMultiplier: 2.0,
        initialDelay: 1.0,
        alternativeApproaches: []
    )

    static func forTool(_ toolName: String) -> RetryStrategy {
        switch toolName {
        case "browser":
            return RetryStrategy(
                maxAttempts: 3,
                backoffMultiplier: 2.0,
                initialDelay: 2.0,
                alternativeApproaches: [
                    "Try refreshing the page first",
                    "Try using web_fetch instead if just reading content",
                    "Try finding the element with a different selector"
                ]
            )
        case "web_fetch":
            return RetryStrategy(
                maxAttempts: 2,
                backoffMultiplier: 1.5,
                initialDelay: 1.0,
                alternativeApproaches: [
                    "Try adding www. prefix to domain",
                    "Try using browser tool for dynamic content"
                ]
            )
        case "gmail":
            return RetryStrategy(
                maxAttempts: 2,
                backoffMultiplier: 2.0,
                initialDelay: 3.0,
                alternativeApproaches: [
                    "Try with a broader search query",
                    "Try limiting results with max_results parameter"
                ]
            )
        case "bash":
            return RetryStrategy(
                maxAttempts: 2,
                backoffMultiplier: 1.0,
                initialDelay: 0.5,
                alternativeApproaches: [
                    "Try with sudo if permission denied",
                    "Try checking if the command exists with 'which'"
                ]
            )
        default:
            return .default
        }
    }

    func delayForAttempt(_ attempt: Int) -> TimeInterval {
        return initialDelay * pow(backoffMultiplier, Double(attempt - 1))
    }
}

// MARK: - Success Pattern Learning

@MainActor
class ToolPatternLearner: ObservableObject {
    static let shared = ToolPatternLearner()

    @Published var patterns: [ToolPattern] = []

    private let patternsFile: URL

    struct ToolPattern: Codable, Identifiable {
        let id: UUID
        let taskType: String  // e.g., "unsubscribe", "cancel_subscription", "web_search"
        let toolSequence: [ToolStep]
        var successCount: Int
        var failureCount: Int
        let lastUsed: Date

        struct ToolStep: Codable {
            let tool: String
            let actionPattern: String  // e.g., "navigate", "click:button", "content"
        }

        var successRate: Double {
            let total = successCount + failureCount
            return total > 0 ? Double(successCount) / Double(total) : 0
        }
    }

    private init() {
        let halDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hal")
        self.patternsFile = halDir.appendingPathComponent("learned_patterns.json")
        loadPatterns()
    }

    func loadPatterns() {
        guard let data = try? Data(contentsOf: patternsFile),
              let loaded = try? JSONDecoder().decode([ToolPattern].self, from: data) else {
            return
        }
        patterns = loaded
    }

    func savePatterns() {
        if let data = try? JSONEncoder().encode(patterns) {
            try? data.write(to: patternsFile)
        }
    }

    func recordSuccess(taskType: String, toolSequence: [(tool: String, action: String)]) {
        let steps = toolSequence.map { ToolPattern.ToolStep(tool: $0.tool, actionPattern: $0.action) }

        // Check if we have this pattern
        if let index = patterns.firstIndex(where: { $0.taskType == taskType && stepsMatch($0.toolSequence, steps) }) {
            patterns[index].successCount += 1
        } else {
            // New pattern
            let pattern = ToolPattern(
                id: UUID(),
                taskType: taskType,
                toolSequence: steps,
                successCount: 1,
                failureCount: 0,
                lastUsed: Date()
            )
            patterns.append(pattern)
        }
        savePatterns()
    }

    func recordFailure(taskType: String, toolSequence: [(tool: String, action: String)]) {
        let steps = toolSequence.map { ToolPattern.ToolStep(tool: $0.tool, actionPattern: $0.action) }

        if let index = patterns.firstIndex(where: { $0.taskType == taskType && stepsMatch($0.toolSequence, steps) }) {
            patterns[index].failureCount += 1
            savePatterns()
        }
    }

    func getBestPattern(for taskType: String) -> ToolPattern? {
        return patterns
            .filter { $0.taskType == taskType && $0.successRate > 0.5 }
            .sorted { $0.successRate > $1.successRate }
            .first
    }

    private func stepsMatch(_ a: [ToolPattern.ToolStep], _ b: [ToolPattern.ToolStep]) -> Bool {
        guard a.count == b.count else { return false }
        for (stepA, stepB) in zip(a, b) {
            if stepA.tool != stepB.tool || stepA.actionPattern != stepB.actionPattern {
                return false
            }
        }
        return true
    }
}

// MARK: - Proactive Suggestions

struct ProactiveSuggestion: Identifiable {
    let id = UUID()
    let trigger: SuggestionTrigger
    let message: String
    let action: String?
    let priority: Int

    enum SuggestionTrigger {
        case toolFailure(toolName: String, errorPattern: String)
        case repeatedAction(action: String, count: Int)
        case timeBasedReminder(description: String)
        case contextualHint(context: String)
    }
}

@MainActor
class ProactiveSuggestionEngine: ObservableObject {
    static let shared = ProactiveSuggestionEngine()

    @Published var suggestions: [ProactiveSuggestion] = []

    private var recentToolCalls: [(tool: String, success: Bool, timestamp: Date)] = []

    func recordToolCall(tool: String, success: Bool) {
        recentToolCalls.append((tool, success, Date()))

        // Keep only last 50
        if recentToolCalls.count > 50 {
            recentToolCalls.removeFirst()
        }

        analyzePatternsAndSuggest()
    }

    private func analyzePatternsAndSuggest() {
        suggestions.removeAll()

        // Check for repeated failures
        let recentFailures = recentToolCalls.suffix(10).filter { !$0.success }
        if recentFailures.count >= 3 {
            let toolCounts = Dictionary(grouping: recentFailures, by: { $0.tool })
                .mapValues { $0.count }

            if let (tool, count) = toolCounts.max(by: { $0.value < $1.value }), count >= 2 {
                suggestions.append(ProactiveSuggestion(
                    trigger: .toolFailure(toolName: tool, errorPattern: "repeated"),
                    message: "The \(tool) tool has failed \(count) times recently. Would you like me to try a different approach?",
                    action: "try_alternative_\(tool)",
                    priority: 1
                ))
            }
        }

        // Check for browser without content extraction
        let recentBrowser = recentToolCalls.suffix(5).filter { $0.tool == "browser" }
        if recentBrowser.count >= 3 {
            suggestions.append(ProactiveSuggestion(
                trigger: .contextualHint(context: "browser_heavy"),
                message: "You're using the browser frequently. Remember to use 'content' action to extract text instead of screenshots when possible.",
                action: nil,
                priority: 2
            ))
        }
    }
}

// MARK: - Daemon Mode Entry Point

extension Agent {
    /// Process pending inbox tasks autonomously
    func processPendingInboxTasks() async {
        let watcher = TaskInboxWatcher.shared

        for task in watcher.pendingTasks where task.status == .pending {
            print("[HAL Daemon] Processing: \(task.prompt.prefix(50))...")

            // Mark as running
            var runningTask = task
            runningTask.status = .running

            do {
                // Process the task
                await process(task.prompt)
                watcher.markCompleted(task, result: "Completed successfully")
            } catch {
                watcher.markFailed(task, error: error.localizedDescription)
            }
        }
    }
}
