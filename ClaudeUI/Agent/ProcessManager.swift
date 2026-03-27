import Foundation

/// Manages background processes for non-blocking command execution
@MainActor
class ProcessManager: ObservableObject {

    // MARK: - Types

    struct BackgroundProcess: Identifiable {
        let id: UUID
        let command: String
        let workingDirectory: URL
        let startedAt: Date
        var status: ProcessStatus
        var exitCode: Int32?
        var output: String
        var endedAt: Date?

        var isRunning: Bool {
            status == .running
        }

        var runtime: TimeInterval {
            let end = endedAt ?? Date()
            return end.timeIntervalSince(startedAt)
        }
    }

    enum ProcessStatus: String {
        case running
        case completed
        case failed
        case killed
    }

    // MARK: - Properties

    @Published var processes: [UUID: BackgroundProcess] = [:]

    private var runningProcesses: [UUID: Process] = [:]
    private var outputPipes: [UUID: Pipe] = [:]
    private var cleanupTimer: Timer?

    // Configuration
    private let maxOutputSize = 100_000 // Max chars to keep per process
    private let processRetentionTime: TimeInterval = 3600 // Keep finished processes for 1 hour

    // MARK: - Initialization

    init() {
        startCleanupTimer()
    }

    // MARK: - Process Management

    /// Start a command in the background, returns immediately
    func startProcess(command: String, workingDirectory: URL) -> UUID {
        let processId = UUID()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = workingDirectory

        // Set up environment
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (env["PATH"] ?? "")
        process.environment = env

        // Set up output pipe
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Create process record
        var backgroundProcess = BackgroundProcess(
            id: processId,
            command: command,
            workingDirectory: workingDirectory,
            startedAt: Date(),
            status: .running,
            exitCode: nil,
            output: "",
            endedAt: nil
        )
        processes[processId] = backgroundProcess

        // Handle output asynchronously
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let output = String(data: data, encoding: .utf8) else { return }

            Task { @MainActor in
                self?.appendOutput(processId: processId, output: output)
            }
        }

        // Handle process termination
        process.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                self?.handleProcessTermination(processId: processId, exitCode: proc.terminationStatus)
            }
        }

        // Start the process
        do {
            try process.run()
            runningProcesses[processId] = process
            outputPipes[processId] = pipe
        } catch {
            backgroundProcess.status = .failed
            backgroundProcess.output = "Failed to start process: \(error.localizedDescription)"
            backgroundProcess.endedAt = Date()
            processes[processId] = backgroundProcess
        }

        return processId
    }

    /// Poll a process for status and output
    func poll(processId: UUID) -> BackgroundProcess? {
        return processes[processId]
    }

    /// Get the last N lines of output
    func getLog(processId: UUID, offset: Int = 0, limit: Int = 100) -> String? {
        guard let process = processes[processId] else { return nil }

        let lines = process.output.components(separatedBy: "\n")
        let start = max(0, offset)
        let end = min(lines.count, start + limit)

        guard start < lines.count else { return "" }
        return lines[start..<end].joined(separator: "\n")
    }

    /// Send input to a running process (for interactive commands)
    func sendInput(processId: UUID, input: String) -> Bool {
        guard let pipe = outputPipes[processId],
              let process = runningProcesses[processId],
              process.isRunning else {
            return false
        }

        // Note: For proper stdin support, we'd need a separate input pipe
        // This is a simplified implementation
        return false
    }

    /// Kill a running process
    func kill(processId: UUID) -> Bool {
        guard let process = runningProcesses[processId], process.isRunning else {
            return false
        }

        process.terminate()

        // Update status
        if var backgroundProcess = processes[processId] {
            backgroundProcess.status = .killed
            backgroundProcess.endedAt = Date()
            processes[processId] = backgroundProcess
        }

        cleanup(processId: processId)
        return true
    }

    /// List all processes (running and recent finished)
    func list() -> [BackgroundProcess] {
        return Array(processes.values).sorted { $0.startedAt > $1.startedAt }
    }

    /// List only running processes
    func listRunning() -> [BackgroundProcess] {
        return processes.values.filter { $0.isRunning }.sorted { $0.startedAt > $1.startedAt }
    }

    // MARK: - Private Methods

    private func appendOutput(processId: UUID, output: String) {
        guard var process = processes[processId] else { return }

        process.output += output

        // Truncate if too large (keep tail)
        if process.output.count > maxOutputSize {
            let startIndex = process.output.index(process.output.endIndex, offsetBy: -maxOutputSize)
            process.output = "[...truncated...]\n" + String(process.output[startIndex...])
        }

        processes[processId] = process
    }

    private func handleProcessTermination(processId: UUID, exitCode: Int32) {
        guard var process = processes[processId] else { return }

        process.status = exitCode == 0 ? .completed : .failed
        process.exitCode = exitCode
        process.endedAt = Date()
        processes[processId] = process

        cleanup(processId: processId)
    }

    private func cleanup(processId: UUID) {
        runningProcesses.removeValue(forKey: processId)
        outputPipes[processId]?.fileHandleForReading.readabilityHandler = nil
        outputPipes.removeValue(forKey: processId)
    }

    private func startCleanupTimer() {
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.cleanupOldProcesses()
            }
        }
    }

    private func cleanupOldProcesses() {
        let cutoff = Date().addingTimeInterval(-processRetentionTime)

        for (id, process) in processes {
            if !process.isRunning, let endedAt = process.endedAt, endedAt < cutoff {
                processes.removeValue(forKey: id)
            }
        }
    }

    // MARK: - Tool Creation

    /// Create the process tool for the agent
    func createTool() -> ToolRegistry.Tool {
        return ToolRegistry.Tool(
            definition: ToolDefinition(
                name: "process",
                description: """
                    Manage background processes. Actions:
                    - start: Start a command in background, returns process ID
                    - poll: Check status and get recent output
                    - log: Get process output (with offset/limit)
                    - list: List all processes
                    - kill: Terminate a running process
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Action: start, poll, log, list, kill", items: nil, enumValues: ["start", "poll", "log", "list", "kill"]),
                        "command": ToolProperty(type: "string", description: "Command to run (for start)", items: nil, enumValues: nil),
                        "processId": ToolProperty(type: "string", description: "Process ID (for poll, log, kill)", items: nil, enumValues: nil),
                        "offset": ToolProperty(type: "integer", description: "Log offset (for log)", items: nil, enumValues: nil),
                        "limit": ToolProperty(type: "integer", description: "Log line limit (for log)", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .execution
            ),
            execute: { [weak self] input in
                guard let self = self else { return .error("ProcessManager deallocated") }
                return await self.executeTool(input)
            }
        )
    }

    private func executeTool(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing action")
        }

        switch action {
        case "start":
            guard let command = input["command"]?.stringValue else {
                return .error("Missing command for start action")
            }
            let workingDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let processId = startProcess(command: command, workingDirectory: workingDir)
            return .success("Started process \(processId.uuidString)\nUse process poll with this ID to check status.")

        case "poll":
            guard let processIdStr = input["processId"]?.stringValue,
                  let processId = UUID(uuidString: processIdStr) else {
                return .error("Missing or invalid processId")
            }
            guard let process = poll(processId: processId) else {
                return .error("Process not found")
            }
            let tail = String(process.output.suffix(2000))
            return .success("""
                Process: \(processId.uuidString)
                Status: \(process.status.rawValue)
                Runtime: \(String(format: "%.1f", process.runtime))s
                Exit Code: \(process.exitCode.map { String($0) } ?? "N/A")

                Recent Output:
                \(tail)
                """)

        case "log":
            guard let processIdStr = input["processId"]?.stringValue,
                  let processId = UUID(uuidString: processIdStr) else {
                return .error("Missing or invalid processId")
            }
            let offset = input["offset"]?.intValue ?? 0
            let limit = input["limit"]?.intValue ?? 100
            guard let log = getLog(processId: processId, offset: offset, limit: limit) else {
                return .error("Process not found")
            }
            return .success(log)

        case "list":
            let processList = list()
            if processList.isEmpty {
                return .success("No processes")
            }
            let lines = processList.map { process -> String in
                let status = process.isRunning ? "RUNNING" : process.status.rawValue.uppercased()
                let runtime = String(format: "%.1fs", process.runtime)
                let cmd = String(process.command.prefix(60))
                return "\(process.id.uuidString.prefix(8)) \(status.padding(toLength: 10, withPad: " ", startingAt: 0)) \(runtime.padding(toLength: 10, withPad: " ", startingAt: 0)) \(cmd)"
            }
            return .success(lines.joined(separator: "\n"))

        case "kill":
            guard let processIdStr = input["processId"]?.stringValue,
                  let processId = UUID(uuidString: processIdStr) else {
                return .error("Missing or invalid processId")
            }
            if kill(processId: processId) {
                return .success("Process killed")
            } else {
                return .error("Failed to kill process (not running or not found)")
            }

        default:
            return .error("Unknown action: \(action)")
        }
    }
}
