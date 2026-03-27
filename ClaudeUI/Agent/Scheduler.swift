import Foundation
import Combine

/// Manages scheduled tasks and reminders for autonomous operation.
/// Uses in-memory Timers for short delays AND launchd plists to wake HAL
/// even when the app is closed. Tasks persist to disk across launches.
@MainActor
class TaskScheduler: ObservableObject {

    // MARK: - Types

    struct ScheduledTask: Identifiable, Codable {
        let id: UUID
        var title: String
        var message: String           // Message to send to agent when triggered
        var triggerAt: Date           // When to trigger
        var repeatInterval: TimeInterval?  // Optional repeat (in seconds)
        var status: TaskStatus
        var lastTriggeredAt: Date?
        var triggerCount: Int
        let createdAt: Date

        enum TaskStatus: String, Codable {
            case pending
            case triggered
            case completed
            case cancelled
        }

        var isActive: Bool {
            status == .pending && triggerAt > Date()
        }

        var timeUntilTrigger: TimeInterval {
            triggerAt.timeIntervalSinceNow
        }

        /// launchd label for this task
        var launchdLabel: String {
            "com.hal.scheduled.\(id.uuidString)"
        }
    }

    // MARK: - Properties

    @Published var tasks: [UUID: ScheduledTask] = [:]

    private var timers: [UUID: Timer] = [:]
    private let storageURL: URL
    private var onTrigger: ((ScheduledTask) -> Void)?

    private let launchAgentsDir: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/LaunchAgents")
    }()

    // MARK: - Initialization

    init(workingDirectory: URL) {
        self.storageURL = workingDirectory.appendingPathComponent(".claude/scheduler.json")
        loadTasks()
        rescheduleAllTasks()
    }

    /// Set the callback for when tasks trigger
    func setTriggerHandler(_ handler: @escaping (ScheduledTask) -> Void) {
        self.onTrigger = handler
    }

    // MARK: - Task Management

    /// Schedule a new task at a specific date
    func schedule(
        title: String,
        message: String,
        triggerAt: Date,
        repeatInterval: TimeInterval? = nil
    ) -> ScheduledTask {
        let task = ScheduledTask(
            id: UUID(),
            title: title,
            message: message,
            triggerAt: triggerAt,
            repeatInterval: repeatInterval,
            status: .pending,
            lastTriggeredAt: nil,
            triggerCount: 0,
            createdAt: Date()
        )

        tasks[task.id] = task
        scheduleTimer(for: task)
        installLaunchdJob(for: task)
        saveTasks()

        return task
    }

    /// Schedule a task for X seconds/minutes/hours/days from now
    func scheduleIn(
        title: String,
        message: String,
        seconds: TimeInterval? = nil,
        minutes: TimeInterval? = nil,
        hours: TimeInterval? = nil,
        days: TimeInterval? = nil,
        repeatInterval: TimeInterval? = nil
    ) -> ScheduledTask {
        var totalSeconds: TimeInterval = 0
        if let s = seconds { totalSeconds += s }
        if let m = minutes { totalSeconds += m * 60 }
        if let h = hours { totalSeconds += h * 3600 }
        if let d = days { totalSeconds += d * 86400 }

        let triggerAt = Date().addingTimeInterval(totalSeconds)
        return schedule(title: title, message: message, triggerAt: triggerAt, repeatInterval: repeatInterval)
    }

    /// Schedule a task at a specific time (e.g., "tomorrow at 9:00")
    func scheduleAt(
        title: String,
        message: String,
        time: String,
        daysFromNow: Int = 0,
        repeatInterval: TimeInterval? = nil
    ) -> ScheduledTask? {
        guard let triggerDate = parseTime(time, daysFromNow: daysFromNow) else {
            return nil
        }
        return schedule(title: title, message: message, triggerAt: triggerDate, repeatInterval: repeatInterval)
    }

    /// Cancel a scheduled task
    func cancel(taskId: UUID) -> Bool {
        guard var task = tasks[taskId] else { return false }

        task.status = .cancelled
        tasks[taskId] = task

        timers[taskId]?.invalidate()
        timers.removeValue(forKey: taskId)

        removeLaunchdJob(for: task)
        saveTasks()
        return true
    }

    /// Update a task
    func update(taskId: UUID, title: String? = nil, message: String? = nil, triggerAt: Date? = nil) -> Bool {
        guard var task = tasks[taskId] else { return false }

        if let title = title { task.title = title }
        if let message = message { task.message = message }
        if let triggerAt = triggerAt {
            task.triggerAt = triggerAt
            timers[taskId]?.invalidate()
            scheduleTimer(for: task)
            removeLaunchdJob(for: task)
            installLaunchdJob(for: task)
        }

        tasks[taskId] = task
        saveTasks()
        return true
    }

    /// List all tasks
    func list(includeCompleted: Bool = false) -> [ScheduledTask] {
        var result = Array(tasks.values)
        if !includeCompleted {
            result = result.filter { $0.status == .pending }
        }
        return result.sorted { $0.triggerAt < $1.triggerAt }
    }

    /// Get upcoming tasks
    func upcoming(limit: Int = 10) -> [ScheduledTask] {
        return list()
            .filter { $0.triggerAt > Date() }
            .prefix(limit)
            .map { $0 }
    }

    // MARK: - Time Parsing

    /// Parse a time string like "9:00", "14:30", "9am", "2:30pm" into a Date
    private func parseTime(_ timeStr: String, daysFromNow: Int = 0) -> Date? {
        let calendar = Calendar.current
        var baseDate = Date()
        if daysFromNow > 0 {
            baseDate = calendar.date(byAdding: .day, value: daysFromNow, to: baseDate) ?? baseDate
        }

        let cleaned = timeStr.trimmingCharacters(in: .whitespaces).lowercased()

        // Try "9am", "2pm", "9:30am", "2:30pm"
        let ampmPattern = #"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)$"#
        if let match = cleaned.range(of: ampmPattern, options: .regularExpression) {
            let matched = String(cleaned[match])
            let parts = matched.components(separatedBy: CharacterSet(charactersIn: ":apm ")).filter { !$0.isEmpty }
            if let hourPart = Int(parts[0]) {
                var hour = hourPart
                let minute = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
                let isPM = matched.contains("pm")
                let isAM = matched.contains("am")

                if isPM && hour < 12 { hour += 12 }
                if isAM && hour == 12 { hour = 0 }

                return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: baseDate)
            }
        }

        // Try "9:00", "14:30" (24-hour)
        let timePattern = #"^(\d{1,2}):(\d{2})$"#
        if cleaned.range(of: timePattern, options: .regularExpression) != nil {
            let parts = cleaned.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2 {
                return calendar.date(bySettingHour: parts[0], minute: parts[1], second: 0, of: baseDate)
            }
        }

        // Try just an hour "9", "14"
        if let hour = Int(cleaned), hour >= 0 && hour <= 23 {
            return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: baseDate)
        }

        return nil
    }

    // MARK: - Timer Management

    private func scheduleTimer(for task: ScheduledTask) {
        let delay = max(0, task.triggerAt.timeIntervalSinceNow)

        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.triggerTask(taskId: task.id)
            }
        }

        timers[task.id] = timer
    }

    private func triggerTask(taskId: UUID) {
        guard var task = tasks[taskId], task.status == .pending else { return }

        task.status = .triggered
        task.lastTriggeredAt = Date()
        task.triggerCount += 1

        if let interval = task.repeatInterval {
            task.triggerAt = Date().addingTimeInterval(interval)
            task.status = .pending
            scheduleTimer(for: task)
            installLaunchdJob(for: task) // Reinstall for next occurrence
        } else {
            task.status = .completed
            removeLaunchdJob(for: task)
        }

        tasks[taskId] = task
        saveTasks()

        onTrigger?(task)
    }

    private func rescheduleAllTasks() {
        var anyTriggered = false

        for task in tasks.values where task.status == .pending {
            if task.triggerAt > Date() {
                scheduleTimer(for: task)
            } else if task.repeatInterval != nil {
                var updatedTask = task
                let missedTime = Date().timeIntervalSince(task.triggerAt)
                let intervals = ceil(missedTime / task.repeatInterval!)
                updatedTask.triggerAt = task.triggerAt.addingTimeInterval(intervals * task.repeatInterval!)
                tasks[task.id] = updatedTask
                scheduleTimer(for: updatedTask)
            } else {
                // Overdue one-time task — trigger it now
                triggerTask(taskId: task.id)
                anyTriggered = true
            }
        }

        if anyTriggered {
            saveTasks()
        }
    }

    // MARK: - launchd Integration

    /// Install a launchd plist to wake HAL at the scheduled time
    private func installLaunchdJob(for task: ScheduledTask) {
        // Only install for tasks > 5 min out (short timers don't need launchd)
        guard task.triggerAt.timeIntervalSinceNow > 300 else { return }

        let calendar = Calendar.current
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: task.triggerAt)

        // Build the plist XML
        var calendarInterval = ""
        if let month = components.month {
            calendarInterval += "        <key>Month</key>\n        <integer>\(month)</integer>\n"
        }
        if let day = components.day {
            calendarInterval += "        <key>Day</key>\n        <integer>\(day)</integer>\n"
        }
        if let hour = components.hour {
            calendarInterval += "        <key>Hour</key>\n        <integer>\(hour)</integer>\n"
        }
        if let minute = components.minute {
            calendarInterval += "        <key>Minute</key>\n        <integer>\(minute)</integer>\n"
        }

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(task.launchdLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>/usr/bin/open</string>
                <string>-a</string>
                <string>HAL</string>
            </array>
            <key>StartCalendarInterval</key>
            <dict>
        \(calendarInterval)    </dict>
            <key>StandardOutPath</key>
            <string>/tmp/hal-launchd.log</string>
            <key>StandardErrorPath</key>
            <string>/tmp/hal-launchd.log</string>
        </dict>
        </plist>
        """

        let plistURL = launchAgentsDir.appendingPathComponent("\(task.launchdLabel).plist")

        do {
            try FileManager.default.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)
            try plist.write(to: plistURL, atomically: true, encoding: .utf8)

            // Load the job
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["load", plistURL.path]
            try process.run()
            process.waitUntilExit()

            print("[Scheduler] Installed launchd job: \(task.launchdLabel) for \(task.triggerAt)")
        } catch {
            print("[Scheduler] Failed to install launchd job: \(error)")
        }
    }

    /// Remove a launchd plist
    private func removeLaunchdJob(for task: ScheduledTask) {
        let plistURL = launchAgentsDir.appendingPathComponent("\(task.launchdLabel).plist")

        guard FileManager.default.fileExists(atPath: plistURL.path) else { return }

        do {
            // Unload first
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["unload", plistURL.path]
            try process.run()
            process.waitUntilExit()

            // Delete plist
            try FileManager.default.removeItem(at: plistURL)
            print("[Scheduler] Removed launchd job: \(task.launchdLabel)")
        } catch {
            print("[Scheduler] Failed to remove launchd job: \(error)")
        }
    }

    /// Clean up all HAL launchd plists
    func cleanupAllLaunchdJobs() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: launchAgentsDir, includingPropertiesForKeys: nil) else { return }

        for file in files where file.lastPathComponent.hasPrefix("com.hal.scheduled.") {
            do {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                process.arguments = ["unload", file.path]
                try process.run()
                process.waitUntilExit()
                try FileManager.default.removeItem(at: file)
            } catch {
                print("[Scheduler] Cleanup error: \(error)")
            }
        }
    }

    // MARK: - Persistence

    private func loadTasks() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }

        do {
            let data = try Data(contentsOf: storageURL)
            let loadedTasks = try JSONDecoder().decode([ScheduledTask].self, from: data)
            tasks = Dictionary(uniqueKeysWithValues: loadedTasks.map { ($0.id, $0) })
        } catch {
            print("Failed to load scheduled tasks: \(error)")
        }
    }

    private func saveTasks() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(Array(tasks.values))
            try data.write(to: storageURL, options: .atomic)
        } catch {
            print("Failed to save scheduled tasks: \(error)")
        }
    }

    // MARK: - Tool Creation

    func createTool() -> ToolRegistry.Tool {
        return ToolRegistry.Tool(
            definition: ToolDefinition(
                name: "schedule",
                description: """
                    Schedule tasks to run later — even if HAL is closed. Uses macOS launchd to wake HAL at the right time.
                    Actions:
                    - add: Schedule a task. Specify when with minutes/hours/days OR time + daysFromNow.
                    - list: List pending scheduled tasks
                    - cancel: Cancel a scheduled task
                    - update: Update a scheduled task

                    Examples:
                    - Check email in 2 hours: {action: "add", title: "Check email replies", message: "Check inbox for replies to the realtor emails I sent", hours: 2}
                    - Tomorrow at 9am: {action: "add", title: "Morning check", message: "Check for cabin email replies", time: "9am", daysFromNow: 1}
                    - Every 30 min: {action: "add", title: "Monitor", message: "Check build status", minutes: 30, repeatMinutes: 30}
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Action: add, list, cancel, update", items: nil, enumValues: ["add", "list", "cancel", "update"]),
                        "title": ToolProperty(type: "string", description: "Task title (for add/update)", items: nil, enumValues: nil),
                        "message": ToolProperty(type: "string", description: "The prompt to send to HAL when triggered (for add). Write this as a complete instruction.", items: nil, enumValues: nil),
                        "minutes": ToolProperty(type: "number", description: "Minutes from now (for add)", items: nil, enumValues: nil),
                        "hours": ToolProperty(type: "number", description: "Hours from now (for add)", items: nil, enumValues: nil),
                        "days": ToolProperty(type: "number", description: "Days from now (for add)", items: nil, enumValues: nil),
                        "time": ToolProperty(type: "string", description: "Specific time like '9am', '14:30', '9:00' (for add, use with daysFromNow)", items: nil, enumValues: nil),
                        "daysFromNow": ToolProperty(type: "integer", description: "Days from today for the time parameter (0=today, 1=tomorrow, etc.)", items: nil, enumValues: nil),
                        "taskId": ToolProperty(type: "string", description: "Task ID (for cancel/update)", items: nil, enumValues: nil),
                        "repeatMinutes": ToolProperty(type: "number", description: "Repeat interval in minutes (for add)", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .planning
            ),
            execute: { [weak self] input in
                guard let self = self else { return .error("Scheduler deallocated") }
                return self.executeTool(input)
            }
        )
    }

    private func executeTool(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing action")
        }

        switch action {
        case "add":
            guard let title = input["title"]?.stringValue,
                  let message = input["message"]?.stringValue else {
                return .error("Missing title or message")
            }

            var repeatInterval: TimeInterval? = nil
            if let repeatMins = input["repeatMinutes"]?.intValue, repeatMins > 0 {
                repeatInterval = TimeInterval(repeatMins) * 60
            }

            // Method 1: Specific time + daysFromNow
            if let timeStr = input["time"]?.stringValue {
                let daysFromNow = input["daysFromNow"]?.intValue ?? 0
                guard let task = scheduleAt(title: title, message: message, time: timeStr, daysFromNow: daysFromNow, repeatInterval: repeatInterval) else {
                    return .error("Could not parse time '\(timeStr)'. Use formats like '9am', '14:30', '9:00'")
                }

                let triggerTime = task.triggerAt.formatted(date: .abbreviated, time: .shortened)
                let launchdNote = task.triggerAt.timeIntervalSinceNow > 300 ? " (launchd will wake HAL)" : ""
                return .success("""
                    Scheduled: \(task.title)
                    ID: \(task.id.uuidString)
                    Triggers at: \(triggerTime)\(launchdNote)
                    \(repeatInterval != nil ? "Repeats every \(Int(repeatInterval! / 60)) minutes" : "One-time")
                    """)
            }

            // Method 2: minutes/hours/days from now
            var totalMinutes: TimeInterval = 0
            if let m = input["minutes"]?.intValue { totalMinutes += TimeInterval(m) }
            if let h = input["hours"]?.intValue { totalMinutes += TimeInterval(h) * 60 }
            if let d = input["days"]?.intValue { totalMinutes += TimeInterval(d) * 1440 }

            if totalMinutes <= 0 {
                return .error("Specify when: minutes, hours, days, or time + daysFromNow")
            }

            let task = scheduleIn(
                title: title,
                message: message,
                minutes: totalMinutes,
                repeatInterval: repeatInterval
            )

            let triggerTime = task.triggerAt.formatted(date: .abbreviated, time: .shortened)
            let launchdNote = task.triggerAt.timeIntervalSinceNow > 300 ? " (launchd will wake HAL)" : ""
            return .success("""
                Scheduled: \(task.title)
                ID: \(task.id.uuidString)
                Triggers at: \(triggerTime)\(launchdNote)
                \(repeatInterval != nil ? "Repeats every \(Int(repeatInterval! / 60)) minutes" : "One-time")
                """)

        case "list":
            let taskList = list()
            if taskList.isEmpty {
                return .success("No pending scheduled tasks")
            }

            let lines = taskList.map { task -> String in
                let time = task.triggerAt.formatted(date: .abbreviated, time: .shortened)
                let timeUntil = formatTimeInterval(task.timeUntilTrigger)
                return "[\(task.id.uuidString.prefix(8))] \(task.title) — in \(timeUntil) (\(time))"
            }
            return .success(lines.joined(separator: "\n"))

        case "cancel":
            guard let taskIdStr = input["taskId"]?.stringValue,
                  let taskId = UUID(uuidString: taskIdStr) else {
                return .error("Missing or invalid taskId")
            }

            if cancel(taskId: taskId) {
                return .success("Task cancelled and launchd job removed")
            } else {
                return .error("Task not found")
            }

        case "update":
            guard let taskIdStr = input["taskId"]?.stringValue,
                  let taskId = UUID(uuidString: taskIdStr) else {
                return .error("Missing or invalid taskId")
            }

            let updated = update(
                taskId: taskId,
                title: input["title"]?.stringValue,
                message: input["message"]?.stringValue
            )

            if updated {
                return .success("Task updated")
            } else {
                return .error("Task not found")
            }

        default:
            return .error("Unknown action: \(action)")
        }
    }

    private func formatTimeInterval(_ interval: TimeInterval) -> String {
        if interval < 60 {
            return "\(Int(interval))s"
        } else if interval < 3600 {
            return "\(Int(interval / 60))m"
        } else if interval < 86400 {
            let hours = Int(interval / 3600)
            let mins = Int((interval.truncatingRemainder(dividingBy: 3600)) / 60)
            return "\(hours)h \(mins)m"
        } else {
            let days = Int(interval / 86400)
            let hours = Int((interval.truncatingRemainder(dividingBy: 86400)) / 3600)
            return "\(days)d \(hours)h"
        }
    }
}
