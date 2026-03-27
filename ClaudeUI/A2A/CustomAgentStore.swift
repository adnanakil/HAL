import Foundation

// MARK: - Custom Agent Definition

struct CustomAgentDefinition: Codable, Identifiable {
    let id: String
    var name: String
    var model: String  // "sonnet", "flash", etc.
    var systemPrompt: String
    var tools: [String]  // built-in tool IDs (web_search, web_fetch, etc.)
    var customTools: [String]  // custom tool IDs
    var routingKeywords: [String]
    var routingDescription: String
    var maxIterations: Int
    var enabled: Bool
    var createdBy: String  // phone number or user ID
    var createdAt: Date

    /// Normalized ID for safe comparison
    var normalizedId: String { id.lowercased() }
}

// MARK: - Custom Tool Definition

struct CustomToolDefinition: Codable, Identifiable {
    let id: String
    var name: String
    var description: String
    var parameters: ToolParameterSchema
    var implementation: ToolImplementation
    var enabled: Bool

    var normalizedId: String { id.lowercased() }
}

struct ToolParameterSchema: Codable {
    var type: String  // "object"
    var properties: [String: ToolParameterProperty]
    var required: [String]
}

struct ToolParameterProperty: Codable {
    var type: String
    var description: String?
    var enumValues: [String]?

    enum CodingKeys: String, CodingKey {
        case type, description
        case enumValues = "enum"
    }
}

struct ToolImplementation: Codable {
    var type: ImplementationType  // shell or python
    var command: String  // shell command template or python code
    var timeout: Int  // seconds

    enum ImplementationType: String, Codable {
        case shell
        case python
    }
}

// MARK: - Custom Agent Store

class CustomAgentStore {
    static let shared = CustomAgentStore()

    private let fileURL: URL
    private(set) var agents: [CustomAgentDefinition] = []

    static let maxAgents = 20

    /// Built-in agent IDs that cannot be used for custom agents
    static let reservedIds: Set<String> = [
        "texting-agent", "browser-agent", "email-agent", "calendar-agent",
        "shell-agent", "file-agent", "brainstorm-agent", "create-agent",
        "claude-code-agent"
    ]

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hal")) {
        self.fileURL = directory.appendingPathComponent("custom_agents.json")
        load()
    }

    // MARK: - CRUD

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            agents = []
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            agents = try decoder.decode([CustomAgentDefinition].self, from: data)
        } catch {
            print("[CustomAgentStore] Failed to load: \(error)")
            agents = []
        }
    }

    func save() {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(agents)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("[CustomAgentStore] Failed to save: \(error)")
        }
    }

    func add(_ agent: CustomAgentDefinition) -> Result<CustomAgentDefinition, CustomStoreError> {
        let normalized = agent.normalizedId
        if Self.reservedIds.contains(normalized) {
            return .failure(.reservedId(agent.id))
        }
        if agents.contains(where: { $0.normalizedId == normalized }) {
            return .failure(.duplicateId(agent.id))
        }
        if agents.count >= Self.maxAgents {
            return .failure(.limitReached("Maximum \(Self.maxAgents) custom agents"))
        }
        // Validate custom tools exist
        for toolId in agent.customTools {
            if CustomToolStore.shared.get(toolId) == nil {
                return .failure(.toolNotFound(toolId))
            }
        }
        agents.append(agent)
        save()
        return .success(agent)
    }

    func update(_ id: String, fields: [String: Any]) -> Result<CustomAgentDefinition, CustomStoreError> {
        guard let index = agents.firstIndex(where: { $0.normalizedId == id.lowercased() }) else {
            return .failure(.notFound(id))
        }
        var agent = agents[index]
        if let name = fields["name"] as? String { agent.name = name }
        if let model = fields["model"] as? String { agent.model = model }
        if let systemPrompt = fields["system_prompt"] as? String { agent.systemPrompt = systemPrompt }
        if let tools = fields["tools"] as? [String] { agent.tools = tools }
        if let customTools = fields["custom_tools"] as? [String] { agent.customTools = customTools }
        if let keywords = fields["routing_keywords"] as? [String] { agent.routingKeywords = keywords }
        if let desc = fields["routing_description"] as? String { agent.routingDescription = desc }
        if let maxIter = fields["max_iterations"] as? Int { agent.maxIterations = maxIter }
        if let enabled = fields["enabled"] as? Bool { agent.enabled = enabled }
        agents[index] = agent
        save()
        return .success(agent)
    }

    func delete(_ id: String) -> Result<Void, CustomStoreError> {
        let normalized = id.lowercased()
        if Self.reservedIds.contains(normalized) {
            return .failure(.reservedId(id))
        }
        guard let index = agents.firstIndex(where: { $0.normalizedId == normalized }) else {
            return .failure(.notFound(id))
        }
        agents.remove(at: index)
        save()
        return .success(())
    }

    func get(_ id: String) -> CustomAgentDefinition? {
        agents.first(where: { $0.normalizedId == id.lowercased() })
    }

    func listAll() -> [CustomAgentDefinition] {
        agents
    }

    func enabledAgents() -> [CustomAgentDefinition] {
        agents.filter { $0.enabled }
    }

    /// Remove a custom tool reference from all agents
    func removeToolReference(_ toolId: String) {
        let normalized = toolId.lowercased()
        var changed = false
        for i in 0..<agents.count {
            if agents[i].customTools.contains(where: { $0.lowercased() == normalized }) {
                agents[i].customTools.removeAll { $0.lowercased() == normalized }
                changed = true
            }
        }
        if changed { save() }
    }
}

// MARK: - Custom Tool Store

class CustomToolStore {
    static let shared = CustomToolStore()

    private let fileURL: URL
    private(set) var tools: [CustomToolDefinition] = []

    static let maxTools = 50

    /// Built-in tool names that cannot be used for custom tools
    static let reservedNames: Set<String> = [
        "bash", "read_file", "write_file", "edit_file", "apply_patch",
        "glob", "grep", "web_fetch", "web_search", "image", "browser",
        "firebase", "analytics", "railway", "xcode", "mail", "gmail",
        "learn_rule", "delegate", "text_message", "calendar",
        "todo_write", "subagent", "specialized_agent", "process",
        "schedule", "pending", "manage_agents"
    ]

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hal")) {
        self.fileURL = directory.appendingPathComponent("custom_tools.json")
        load()
    }

    // MARK: - CRUD

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            tools = []
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            tools = try JSONDecoder().decode([CustomToolDefinition].self, from: data)
        } catch {
            print("[CustomToolStore] Failed to load: \(error)")
            tools = []
        }
    }

    func save() {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(tools)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            print("[CustomToolStore] Failed to save: \(error)")
        }
    }

    func add(_ tool: CustomToolDefinition) -> Result<CustomToolDefinition, CustomStoreError> {
        let normalized = tool.normalizedId
        if Self.reservedNames.contains(normalized) {
            return .failure(.reservedId(tool.id))
        }
        if tools.contains(where: { $0.normalizedId == normalized }) {
            return .failure(.duplicateId(tool.id))
        }
        if tools.count >= Self.maxTools {
            return .failure(.limitReached("Maximum \(Self.maxTools) custom tools"))
        }
        tools.append(tool)
        save()
        return .success(tool)
    }

    func update(_ id: String, fields: [String: Any]) -> Result<CustomToolDefinition, CustomStoreError> {
        guard let index = tools.firstIndex(where: { $0.normalizedId == id.lowercased() }) else {
            return .failure(.notFound(id))
        }
        var tool = tools[index]
        if let name = fields["name"] as? String { tool.name = name }
        if let desc = fields["description"] as? String { tool.description = desc }
        if let enabled = fields["enabled"] as? Bool { tool.enabled = enabled }
        // Implementation fields
        if let implType = fields["implementation_type"] as? String,
           let type = ToolImplementation.ImplementationType(rawValue: implType) {
            tool.implementation = ToolImplementation(
                type: type,
                command: (fields["command"] as? String) ?? tool.implementation.command,
                timeout: (fields["timeout"] as? Int) ?? tool.implementation.timeout
            )
        } else {
            if let command = fields["command"] as? String {
                tool.implementation.command = command
            }
            if let timeout = fields["timeout"] as? Int {
                tool.implementation.timeout = timeout
            }
        }
        tools[index] = tool
        save()
        return .success(tool)
    }

    func delete(_ id: String) -> Result<Void, CustomStoreError> {
        let normalized = id.lowercased()
        if Self.reservedNames.contains(normalized) {
            return .failure(.reservedId(id))
        }
        guard let index = tools.firstIndex(where: { $0.normalizedId == normalized }) else {
            return .failure(.notFound(id))
        }
        tools.remove(at: index)
        save()

        // Remove this tool from any custom agent's customTools list
        CustomAgentStore.shared.removeToolReference(id)

        return .success(())
    }

    func get(_ id: String) -> CustomToolDefinition? {
        tools.first(where: { $0.normalizedId == id.lowercased() })
    }

    func listAll() -> [CustomToolDefinition] {
        tools
    }

    /// Execute a custom tool with given parameters
    func execute(_ toolId: String, params: [String: String]) async -> (output: String, isError: Bool) {
        guard let tool = get(toolId), tool.enabled else {
            return ("Tool '\(toolId)' not found or disabled", true)
        }

        switch tool.implementation.type {
        case .shell:
            return await executeShellTool(tool, params: params)
        case .python:
            return await executePythonTool(tool, params: params)
        }
    }

    // MARK: - Shell Tool Execution

    private func executeShellTool(_ tool: CustomToolDefinition, params: [String: String]) async -> (output: String, isError: Bool) {
        var command = tool.implementation.command

        // Substitute parameters with shell-safe quoting
        for (key, value) in params {
            let safeValue = shellQuote(value)
            command = command.replacingOccurrences(of: "{\(key)}", with: safeValue)
        }

        let timeout = min(tool.implementation.timeout, 60)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/usr/local/bin:/opt/homebrew/bin"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()

            let timeoutTask = Task {
                try await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
                if process.isRunning { process.terminate() }
            }

            process.waitUntilExit()
            timeoutTask.cancel()

            let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

            var output = stdout
            if !stderr.isEmpty {
                if !output.isEmpty { output += "\n" }
                output += "stderr: \(stderr)"
            }
            if output.isEmpty { output = "(no output)" }

            // Truncate long output
            if output.count > 10000 {
                output = String(output.prefix(10000)) + "\n...(truncated)"
            }

            return (output, process.terminationStatus != 0)
        } catch {
            return ("Failed to execute: \(error.localizedDescription)", true)
        }
    }

    // MARK: - Python Tool Execution

    private func executePythonTool(_ tool: CustomToolDefinition, params: [String: String]) async -> (output: String, isError: Bool) {
        // Build a restricted Python script
        let paramsJson: String
        do {
            let data = try JSONSerialization.data(withJSONObject: params)
            paramsJson = String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            return ("Failed to serialize params: \(error)", true)
        }

        // Security: block dangerous constructs
        let blocked = ["import ", "__import__", "open(", "exec(", "eval(", "getattr(", "setattr(",
                        "delattr(", "globals(", "locals(", "compile(", "__builtins__",
                        "subprocess", "os.system", "os.popen", "shutil.rmtree"]
        for pattern in blocked {
            if tool.implementation.command.contains(pattern) {
                return ("BLOCKED: Tool code contains forbidden pattern '\(pattern)'", true)
            }
        }

        let wrappedCode = """
        import json, math, re, datetime, collections
        params = json.loads('''\(paramsJson.replacingOccurrences(of: "'", with: "\\'"))''')
        result = None
        \(tool.implementation.command)
        if result is not None:
            print(str(result))
        """

        let timeout = min(tool.implementation.timeout, 30)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", wrappedCode]

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/usr/local/bin:/opt/homebrew/bin"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()

            let timeoutTask = Task {
                try await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
                if process.isRunning { process.terminate() }
            }

            process.waitUntilExit()
            timeoutTask.cancel()

            let stdout = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let stderr = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

            var output = stdout
            if !stderr.isEmpty {
                if !output.isEmpty { output += "\n" }
                output += "stderr: \(stderr)"
            }
            if output.isEmpty { output = "(no output)" }

            if output.count > 10000 {
                output = String(output.prefix(10000)) + "\n...(truncated)"
            }

            return (output, process.terminationStatus != 0)
        } catch {
            return ("Failed to execute: \(error.localizedDescription)", true)
        }
    }

    // MARK: - Helpers

    /// Shell-safe quoting (equivalent to shlex.quote in Python)
    private func shellQuote(_ value: String) -> String {
        if value.isEmpty { return "''" }
        // If string is safe, return as-is
        let safeChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-/"))
        if value.unicodeScalars.allSatisfy({ safeChars.contains($0) }) {
            return value
        }
        // Otherwise wrap in single quotes, escaping embedded single quotes
        return "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

// MARK: - Errors

enum CustomStoreError: Error, LocalizedError {
    case reservedId(String)
    case duplicateId(String)
    case notFound(String)
    case limitReached(String)
    case toolNotFound(String)
    case invalidInput(String)

    var errorDescription: String? {
        switch self {
        case .reservedId(let id): return "'\(id)' is a reserved/built-in name"
        case .duplicateId(let id): return "'\(id)' already exists"
        case .notFound(let id): return "'\(id)' not found"
        case .limitReached(let msg): return msg
        case .toolNotFound(let id): return "Custom tool '\(id)' not found"
        case .invalidInput(let msg): return msg
        }
    }
}
