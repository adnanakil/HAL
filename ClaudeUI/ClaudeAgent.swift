import Foundation
import Combine

// MARK: - API Types

struct AnthropicMessage: Codable {
    let role: String
    let content: [ContentBlock]
}

enum ContentBlock: Codable {
    case text(String)
    case toolUse(id: String, name: String, input: [String: AnyCodable])
    case toolResult(toolUseId: String, content: String, isError: Bool)

    enum CodingKeys: String, CodingKey {
        case type, text, id, name, input, toolUseId = "tool_use_id", content, isError = "is_error"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)

        switch type {
        case "text":
            let text = try container.decode(String.self, forKey: .text)
            self = .text(text)
        case "tool_use":
            let id = try container.decode(String.self, forKey: .id)
            let name = try container.decode(String.self, forKey: .name)
            let input = try container.decode([String: AnyCodable].self, forKey: .input)
            self = .toolUse(id: id, name: name, input: input)
        case "tool_result":
            let toolUseId = try container.decode(String.self, forKey: .toolUseId)
            let content = try container.decode(String.self, forKey: .content)
            let isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
            self = .toolResult(toolUseId: toolUseId, content: content, isError: isError)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown type: \(type)")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .toolUse(let id, let name, let input):
            try container.encode("tool_use", forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(input, forKey: .input)
        case .toolResult(let toolUseId, let content, let isError):
            try container.encode("tool_result", forKey: .type)
            try container.encode(toolUseId, forKey: .toolUseId)
            try container.encode(content, forKey: .content)
            if isError {
                try container.encode(isError, forKey: .isError)
            }
        }
    }
}

struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            value = string
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else {
            value = NSNull()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case let string as String:
            try container.encode(string)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let bool as Bool:
            try container.encode(bool)
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }

    var stringValue: String? { value as? String }
    var intValue: Int? { value as? Int }
    var boolValue: Bool? { value as? Bool }
}

struct APIRequest: Codable {
    let model: String
    let maxTokens: Int
    let messages: [MessageParam]
    let tools: [ToolDefinition]?
    let system: String?

    enum CodingKeys: String, CodingKey {
        case model, messages, tools, system
        case maxTokens = "max_tokens"
    }
}

struct MessageParam: Codable {
    let role: String
    let content: MessageContent
}

enum MessageContent: Codable {
    case text(String)
    case blocks([ContentBlock])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            self = .text(text)
        } else {
            let blocks = try container.decode([ContentBlock].self)
            self = .blocks(blocks)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text):
            try container.encode(text)
        case .blocks(let blocks):
            try container.encode(blocks)
        }
    }
}

struct APIResponse: Codable {
    let id: String
    let type: String
    let role: String
    let content: [ContentBlock]
    let stopReason: String?
    let usage: Usage?

    enum CodingKeys: String, CodingKey {
        case id, type, role, content, usage
        case stopReason = "stop_reason"
    }
}

struct Usage: Codable {
    let inputTokens: Int
    let outputTokens: Int

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
    }
}

struct ToolDefinition: Codable {
    let name: String
    let description: String
    let inputSchema: InputSchema

    enum CodingKeys: String, CodingKey {
        case name, description
        case inputSchema = "input_schema"
    }
}

struct InputSchema: Codable {
    let type: String
    let properties: [String: PropertySchema]
    let required: [String]?
}

final class PropertySchema: Codable {
    let type: String
    let description: String?
    let items: PropertySchema?
    let `enum`: [String]?

    init(type: String, description: String?, items: PropertySchema?, `enum`: [String]?) {
        self.type = type
        self.description = description
        self.items = items
        self.enum = `enum`
    }
}

// MARK: - Tool Execution

struct AgentToolResult {
    let output: String
    let isError: Bool
}

// MARK: - Agent Events

enum AgentEvent {
    case thinking(String)
    case toolCall(name: String, input: [String: Any])
    case toolResult(name: String, output: String, isError: Bool)
    case text(String)
    case error(String)
    case done
}

// MARK: - Claude Agent

@MainActor
class ClaudeAgent: ObservableObject {
    @Published var isProcessing = false
    @Published var currentToolCall: String?
    @Published var totalCost: Double = 0.0

    let eventPublisher = PassthroughSubject<AgentEvent, Never>()

    private var conversationHistory: [MessageParam] = []
    private let workingDirectory: URL
    private let apiKey: String
    private let model = "claude-sonnet-4-20250514"
    private let maxTokens = 8192

    private let tools: [ToolDefinition] = [
        ToolDefinition(
            name: "bash",
            description: "Execute a bash command and return its output. Use this for running shell commands, scripts, git operations, etc.",
            inputSchema: InputSchema(
                type: "object",
                properties: [
                    "command": PropertySchema(type: "string", description: "The bash command to execute", items: nil, enum: nil)
                ],
                required: ["command"]
            )
        ),
        ToolDefinition(
            name: "read_file",
            description: "Read the contents of a file at the specified path.",
            inputSchema: InputSchema(
                type: "object",
                properties: [
                    "path": PropertySchema(type: "string", description: "The file path to read (relative to working directory or absolute)", items: nil, enum: nil)
                ],
                required: ["path"]
            )
        ),
        ToolDefinition(
            name: "write_file",
            description: "Write content to a file, creating it if it doesn't exist or overwriting if it does.",
            inputSchema: InputSchema(
                type: "object",
                properties: [
                    "path": PropertySchema(type: "string", description: "The file path to write to", items: nil, enum: nil),
                    "content": PropertySchema(type: "string", description: "The content to write to the file", items: nil, enum: nil)
                ],
                required: ["path", "content"]
            )
        ),
        ToolDefinition(
            name: "edit_file",
            description: "Edit a file by replacing a specific string with new content. The old_string must match exactly.",
            inputSchema: InputSchema(
                type: "object",
                properties: [
                    "path": PropertySchema(type: "string", description: "The file path to edit", items: nil, enum: nil),
                    "old_string": PropertySchema(type: "string", description: "The exact string to find and replace", items: nil, enum: nil),
                    "new_string": PropertySchema(type: "string", description: "The string to replace it with", items: nil, enum: nil)
                ],
                required: ["path", "old_string", "new_string"]
            )
        ),
        ToolDefinition(
            name: "list_files",
            description: "List files in a directory, optionally with a glob pattern.",
            inputSchema: InputSchema(
                type: "object",
                properties: [
                    "path": PropertySchema(type: "string", description: "The directory path to list (defaults to working directory)", items: nil, enum: nil),
                    "pattern": PropertySchema(type: "string", description: "Optional glob pattern to filter files (e.g., '*.swift')", items: nil, enum: nil)
                ],
                required: nil
            )
        ),
        ToolDefinition(
            name: "search_files",
            description: "Search for a pattern in files using grep.",
            inputSchema: InputSchema(
                type: "object",
                properties: [
                    "pattern": PropertySchema(type: "string", description: "The regex pattern to search for", items: nil, enum: nil),
                    "path": PropertySchema(type: "string", description: "The directory or file to search in (defaults to working directory)", items: nil, enum: nil),
                    "file_pattern": PropertySchema(type: "string", description: "Optional file pattern to limit search (e.g., '*.swift')", items: nil, enum: nil)
                ],
                required: ["pattern"]
            )
        ),
        ToolDefinition(
            name: "send_sms",
            description: "Send an SMS text message using Twilio.",
            inputSchema: InputSchema(
                type: "object",
                properties: [
                    "to": PropertySchema(type: "string", description: "The phone number to send to (E.164 format)", items: nil, enum: nil),
                    "message": PropertySchema(type: "string", description: "The message body", items: nil, enum: nil)
                ],
                required: ["to", "message"]
            )
        )
    ]

    private let systemPrompt = """
    You are Claude, an AI coding assistant. You help users with software engineering tasks by reading, writing, and editing code files, and running shell commands.

    Guidelines:
    - Always read files before editing them to understand the current state
    - Use edit_file for targeted changes, write_file for new files or complete rewrites
    - Run bash commands to test your changes when appropriate
    - Be concise but thorough in your explanations
    - If you encounter errors, diagnose and fix them

    Working directory: {WORKING_DIR}
    """

    init(workingDirectory: URL) {
        self.workingDirectory = workingDirectory

        // Load API key from environment or keychain
        if let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] {
            self.apiKey = key
        } else if let key = Self.loadAPIKeyFromKeychain() {
            self.apiKey = key
        } else {
            self.apiKey = ""
            print("⚠️ No ANTHROPIC_API_KEY found. Set it in environment or keychain.")
        }
    }

    private static func loadAPIKeyFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ClaudeUI",
            kSecAttrAccount as String: "anthropic_api_key",
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecSuccess, let data = result as? Data {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    static func saveAPIKeyToKeychain(_ key: String) -> Bool {
        let data = key.data(using: .utf8)!

        // Delete existing
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ClaudeUI",
            kSecAttrAccount as String: "anthropic_api_key"
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        // Add new
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ClaudeUI",
            kSecAttrAccount as String: "anthropic_api_key",
            kSecValueData as String: data
        ]

        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    func sendMessage(_ userMessage: String) async {
        guard !apiKey.isEmpty else {
            eventPublisher.send(.error("No API key configured. Please set ANTHROPIC_API_KEY environment variable."))
            return
        }

        isProcessing = true

        // Add user message to history
        conversationHistory.append(MessageParam(role: "user", content: .text(userMessage)))

        // Run the agentic loop
        await runAgentLoop()

        isProcessing = false
        eventPublisher.send(.done)
    }

    private func runAgentLoop() async {
        var iterations = 0
        let maxIterations = 50

        while iterations < maxIterations {
            iterations += 1

            do {
                let response = try await callAPI()

                // Process response content
                var hasToolUse = false
                var toolResults: [ContentBlock] = []
                var assistantContent: [ContentBlock] = []

                for block in response.content {
                    switch block {
                    case .text(let text):
                        assistantContent.append(block)
                        eventPublisher.send(.text(text))

                    case .toolUse(let id, let name, let input):
                        hasToolUse = true
                        assistantContent.append(block)

                        let inputDict = input.mapValues { $0.value }
                        currentToolCall = name
                        eventPublisher.send(.toolCall(name: name, input: inputDict))

                        // Execute the tool
                        let result = await executeTool(name: name, input: input)
                        eventPublisher.send(.toolResult(name: name, output: result.output, isError: result.isError))

                        toolResults.append(.toolResult(toolUseId: id, content: result.output, isError: result.isError))
                        currentToolCall = nil

                    case .toolResult:
                        break // Shouldn't appear in response
                    }
                }

                // Add assistant message to history
                conversationHistory.append(MessageParam(role: "assistant", content: .blocks(assistantContent)))

                // Update cost
                if let usage = response.usage {
                    // Sonnet pricing: $3/M input, $15/M output
                    let inputCost = Double(usage.inputTokens) * 0.000003
                    let outputCost = Double(usage.outputTokens) * 0.000015
                    totalCost += inputCost + outputCost
                }

                // If there were tool uses, add results and continue
                if hasToolUse {
                    conversationHistory.append(MessageParam(role: "user", content: .blocks(toolResults)))
                    continue
                }

                // No tool use, we're done
                break

            } catch {
                eventPublisher.send(.error("API Error: \(error.localizedDescription)"))
                break
            }
        }

        if iterations >= maxIterations {
            eventPublisher.send(.error("Reached maximum iterations (\(maxIterations))"))
        }
    }

    private func callAPI() async throws -> APIResponse {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let systemWithDir = systemPrompt.replacingOccurrences(of: "{WORKING_DIR}", with: workingDirectory.path)

        let body = APIRequest(
            model: model,
            maxTokens: maxTokens,
            messages: conversationHistory,
            tools: tools,
            system: systemWithDir
        )

        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "ClaudeAgent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        if httpResponse.statusCode != 200 {
            let errorText = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "ClaudeAgent", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "API Error (\(httpResponse.statusCode)): \(errorText)"])
        }

        return try JSONDecoder().decode(APIResponse.self, from: data)
    }

    // MARK: - Tool Execution

    private func executeTool(name: String, input: [String: AnyCodable]) async -> AgentToolResult {
        switch name {
        case "bash":
            return await executeBash(input)
        case "read_file":
            return executeReadFile(input)
        case "write_file":
            return executeWriteFile(input)
        case "edit_file":
            return executeEditFile(input)
        case "list_files":
            return executeListFiles(input)
        case "search_files":
            return await executeSearchFiles(input)
        case "send_sms":
            return await executeSendSMS(input)
        default:
            return AgentToolResult(output: "Unknown tool: \(name)", isError: true)
        }
    }

    private func executeBash(_ input: [String: AnyCodable]) async -> AgentToolResult {
        guard let command = input["command"]?.stringValue else {
            return AgentToolResult(output: "Missing 'command' parameter", isError: true)
        }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/bash")
                task.arguments = ["-c", command]
                task.currentDirectoryURL = self.workingDirectory

                let pipe = Pipe()
                let errorPipe = Pipe()
                task.standardOutput = pipe
                task.standardError = errorPipe

                do {
                    try task.run()
                    task.waitUntilExit()

                    let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
                    let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()

                    let output = String(data: outputData, encoding: .utf8) ?? ""
                    let error = String(data: errorData, encoding: .utf8) ?? ""

                    let combined = output + (error.isEmpty ? "" : "\nSTDERR:\n\(error)")
                    let isError = task.terminationStatus != 0

                    continuation.resume(returning: AgentToolResult(output: combined.isEmpty ? "(no output)" : combined, isError: isError))
                } catch {
                    continuation.resume(returning: AgentToolResult(output: "Failed to execute: \(error.localizedDescription)", isError: true))
                }
            }
        }
    }

    private func executeReadFile(_ input: [String: AnyCodable]) -> AgentToolResult {
        guard let pathStr = input["path"]?.stringValue else {
            return AgentToolResult(output: "Missing 'path' parameter", isError: true)
        }

        let path = resolvePath(pathStr)

        do {
            let content = try String(contentsOfFile: path, encoding: .utf8)
            return AgentToolResult(output: content, isError: false)
        } catch {
            return AgentToolResult(output: "Failed to read file: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeWriteFile(_ input: [String: AnyCodable]) -> AgentToolResult {
        guard let pathStr = input["path"]?.stringValue,
              let content = input["content"]?.stringValue else {
            return AgentToolResult(output: "Missing 'path' or 'content' parameter", isError: true)
        }

        let path = resolvePath(pathStr)

        do {
            // Create directory if needed
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

            try content.write(toFile: path, atomically: true, encoding: .utf8)
            return AgentToolResult(output: "Successfully wrote to \(pathStr)", isError: false)
        } catch {
            return AgentToolResult(output: "Failed to write file: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeEditFile(_ input: [String: AnyCodable]) -> AgentToolResult {
        guard let pathStr = input["path"]?.stringValue,
              let oldString = input["old_string"]?.stringValue,
              let newString = input["new_string"]?.stringValue else {
            return AgentToolResult(output: "Missing required parameters", isError: true)
        }

        let path = resolvePath(pathStr)

        do {
            var content = try String(contentsOfFile: path, encoding: .utf8)

            guard content.contains(oldString) else {
                return AgentToolResult(output: "Could not find the specified string in file. Make sure old_string matches exactly.", isError: true)
            }

            content = content.replacingOccurrences(of: oldString, with: newString)
            try content.write(toFile: path, atomically: true, encoding: .utf8)

            return AgentToolResult(output: "Successfully edited \(pathStr)", isError: false)
        } catch {
            return AgentToolResult(output: "Failed to edit file: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeListFiles(_ input: [String: AnyCodable]) -> AgentToolResult {
        let pathStr = input["path"]?.stringValue ?? "."
        let pattern = input["pattern"]?.stringValue

        let path = resolvePath(pathStr)

        do {
            var files = try FileManager.default.contentsOfDirectory(atPath: path)

            if let pattern = pattern {
                let regex = try NSRegularExpression(pattern: pattern.replacingOccurrences(of: "*", with: ".*"))
                files = files.filter { file in
                    let range = NSRange(file.startIndex..., in: file)
                    return regex.firstMatch(in: file, range: range) != nil
                }
            }

            return AgentToolResult(output: files.joined(separator: "\n"), isError: false)
        } catch {
            return AgentToolResult(output: "Failed to list files: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeSearchFiles(_ input: [String: AnyCodable]) async -> AgentToolResult {
        guard let pattern = input["pattern"]?.stringValue else {
            return AgentToolResult(output: "Missing 'pattern' parameter", isError: true)
        }

        let pathStr = input["path"]?.stringValue ?? "."
        let filePattern = input["file_pattern"]?.stringValue

        let path = resolvePath(pathStr)

        var command = "grep -rn '\(pattern.replacingOccurrences(of: "'", with: "'\\''"))' '\(path)'"
        if let fp = filePattern {
            command += " --include='\(fp)'"
        }
        command += " 2>/dev/null | head -100"

        return await executeBash(["command": AnyCodable(command)])
    }

    private func executeSendSMS(_ input: [String: AnyCodable]) async -> AgentToolResult {
        guard let to = input["to"]?.stringValue,
              let message = input["message"]?.stringValue else {
            return AgentToolResult(output: "Missing 'to' or 'message' parameter", isError: true)
        }

        guard let sid = ProcessInfo.processInfo.environment["TWILIO_ACCOUNT_SID"],
              let token = ProcessInfo.processInfo.environment["TWILIO_AUTH_TOKEN"],
              let from = ProcessInfo.processInfo.environment["TWILIO_PHONE_NUMBER"] else {
            return AgentToolResult(output: "Missing Twilio environment variables (TWILIO_ACCOUNT_SID, TWILIO_AUTH_TOKEN, TWILIO_PHONE_NUMBER)", isError: true)
        }

        let url = "https://api.twilio.com/2010-04-01/Accounts/\(sid)/Messages.json"
        
        // Escape quotes for bash
        let escapedBody = message.replacingOccurrences(of: "'", with: "'\\''")
        let command = "curl -X POST '\(url)' --data-urlencode 'To=\(to)' --data-urlencode 'From=\(from)' --data-urlencode 'Body=\(message)' -u '\(sid):\(token)'"
        
        return await executeBash(["command": AnyCodable(command)])
    }

    private func resolvePath(_ path: String) -> String {
        if path.hasPrefix("/") {
            return path
        }
        return workingDirectory.appendingPathComponent(path).path
    }

    func clearHistory() {
        conversationHistory.removeAll()
        totalCost = 0.0
    }
}
