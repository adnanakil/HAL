import Foundation
import Security

// MARK: - Configuration

/// Configuration for a specialized LLM agent
struct LLMAgentConfig {
    let model: String
    let maxTokens: Int
    let maxIterations: Int
    let temperature: Double

    static func texting() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 4096, maxIterations: 5, temperature: 0.3)
    }
    static func browser() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 4096, maxIterations: 10, temperature: 0.5)
    }
    static func email() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 4096, maxIterations: 5, temperature: 0.5)
    }
    static func calendar() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 4096, maxIterations: 5, temperature: 0.3)
    }
    static func shell() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 4096, maxIterations: 8, temperature: 0.3)
    }
    static func file() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 4096, maxIterations: 8, temperature: 0.3)
    }
    static func brainstorm() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 8192, maxIterations: 3, temperature: 0.8)
    }
    static func create() -> LLMAgentConfig {
        LLMAgentConfig(model: "claude-sonnet-4-20250514", maxTokens: 8192, maxIterations: 5, temperature: 0.7)
    }
}

// MARK: - Tool Definition

/// A lightweight tool definition for specialized agents
struct LLMAgentTool {
    let name: String
    let description: String
    let inputSchema: [String: Any]
    let execute: ([String: Any]) async -> (output: String, isError: Bool)

    func toAPIFormat() -> [String: Any] {
        return [
            "name": name,
            "description": description,
            "input_schema": inputSchema
        ]
    }
}

// MARK: - Base Class

/// Base class for LLM-powered specialized agents.
/// Subclasses override: agentCard, systemPrompt, tools, agentConfig
class LLMSpecializedAgent: SpecializedAgent {

    // MARK: - Subclass Interface (override these)

    var agentCard: A2AAgentCard { fatalError("Subclass must override agentCard") }
    var systemPrompt: String { fatalError("Subclass must override systemPrompt") }
    var tools: [LLMAgentTool] { [] }
    var agentConfig: LLMAgentConfig { .shell() }

    // MARK: - API Keys

    private lazy var apiKey: String = { Self.loadAPIKey() }()
    private lazy var geminiApiKey: String = { Self.loadGeminiAPIKey() }()

    private static let keysDirectory: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("ClaudeUI/keys")
    }()

    private static func loadAPIKey() -> String {
        // 1. Environment variable
        if let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !key.isEmpty {
            return key
        }
        // 2. File-based storage (same as Agent class)
        let file = keysDirectory.appendingPathComponent(".anthropic")
        if let data = try? Data(contentsOf: file),
           let encoded = String(data: data, encoding: .utf8),
           let decoded = Data(base64Encoded: encoded),
           let key = String(data: decoded, encoding: .utf8), !key.isEmpty {
            return key
        }
        return ""
    }

    private static func loadGeminiAPIKey() -> String {
        if let key = ProcessInfo.processInfo.environment["GEMINI_API_KEY"], !key.isEmpty {
            return key
        }
        let file = keysDirectory.appendingPathComponent(".gemini")
        if let data = try? Data(contentsOf: file),
           let encoded = String(data: data, encoding: .utf8),
           let decoded = Data(base64Encoded: encoded),
           let key = String(data: decoded, encoding: .utf8), !key.isEmpty {
            return key
        }
        return ""
    }

    // MARK: - SpecializedAgent Protocol

    func handleTask(_ message: A2AMessage) async throws -> A2AMessage {
        guard let userText = message.parts.first?.text else {
            return A2AMessage(role: .agent, text: "Error: No message content received")
        }

        guard !apiKey.isEmpty || !geminiApiKey.isEmpty else {
            return A2AMessage(role: .agent, text: "Error: No API key configured (neither Anthropic nor Gemini)")
        }

        let result = await runAgentLoop(userMessage: userText)
        return A2AMessage(role: .agent, text: result)
    }

    // MARK: - Agent Loop

    /// Which provider to use for the current loop
    private enum LLMProvider {
        case anthropic
        case gemini
    }

    private func runAgentLoop(userMessage: String) async -> String {
        let config = agentConfig

        // Try Anthropic first, fall back to Gemini on failure
        if !apiKey.isEmpty {
            let result = await runAgentLoopWith(provider: .anthropic, userMessage: userMessage, config: config)
            if !result.hasPrefix("Error: API error") && !result.contains("credit balance") && !result.contains("invalid_request_error") && !result.contains("authentication_error") {
                return result
            }
            // Anthropic failed — try Gemini
            print("[LLMSpecializedAgent] Anthropic failed, falling back to Gemini...")
            if !geminiApiKey.isEmpty {
                return await runAgentLoopWith(provider: .gemini, userMessage: userMessage, config: config)
            }
            return result // No Gemini key, return original error
        } else if !geminiApiKey.isEmpty {
            // No Anthropic key at all, use Gemini directly
            return await runAgentLoopWith(provider: .gemini, userMessage: userMessage, config: config)
        } else {
            return "Error: No API keys configured (neither Anthropic nor Gemini)"
        }
    }

    private func runAgentLoopWith(provider: LLMProvider, userMessage: String, config: LLMAgentConfig) async -> String {
        switch provider {
        case .anthropic:
            return await runAnthropicLoop(userMessage: userMessage, config: config)
        case .gemini:
            return await runGeminiLoop(userMessage: userMessage, config: config)
        }
    }

    private func runAnthropicLoop(userMessage: String, config: LLMAgentConfig) async -> String {
        var messages: [[String: Any]] = [
            ["role": "user", "content": userMessage]
        ]
        var iterations = 0

        while iterations < config.maxIterations {
            iterations += 1

            do {
                let response = try await callAnthropicAPI(messages: messages, config: config)

                guard let content = response["content"] as? [[String: Any]] else {
                    return "Error: Invalid API response format"
                }

                var hasToolUse = false
                var responseText = ""
                var assistantContent: [[String: Any]] = []
                var toolResults: [[String: Any]] = []

                for block in content {
                    guard let blockType = block["type"] as? String else { continue }

                    switch blockType {
                    case "text":
                        if let text = block["text"] as? String {
                            responseText += text
                        }
                        assistantContent.append(block)

                    case "tool_use":
                        hasToolUse = true
                        assistantContent.append(block)

                        let toolId = block["id"] as? String ?? UUID().uuidString
                        let toolName = block["name"] as? String ?? ""
                        let toolInput = block["input"] as? [String: Any] ?? [:]

                        let result = await executeTool(name: toolName, input: toolInput)

                        toolResults.append([
                            "type": "tool_result",
                            "tool_use_id": toolId,
                            "content": result.output,
                            "is_error": result.isError
                        ])

                    default:
                        assistantContent.append(block)
                    }
                }

                messages.append(["role": "assistant", "content": assistantContent])

                if hasToolUse {
                    messages.append(["role": "user", "content": toolResults])
                    continue
                }

                return responseText.isEmpty ? "Task completed." : responseText

            } catch {
                return "Error: \(error.localizedDescription)"
            }
        }

        return "Reached maximum iterations (\(config.maxIterations))"
    }

    private func runGeminiLoop(userMessage: String, config: LLMAgentConfig) async -> String {
        // Build Gemini conversation with system instruction preamble
        var contents: [[String: Any]] = [
            ["role": "user", "parts": [["text": "System instructions:\n\(systemPrompt)\n\nNow I will provide the conversation."]]],
            ["role": "model", "parts": [["text": "I understand. I'll follow these instructions."]]],
            ["role": "user", "parts": [["text": userMessage]]]
        ]

        var iterations = 0

        while iterations < config.maxIterations {
            iterations += 1

            do {
                let response = try await callGeminiAPI(contents: contents, config: config)

                guard let candidates = response["candidates"] as? [[String: Any]],
                      let firstCandidate = candidates.first,
                      let content = firstCandidate["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]] else {
                    return "Error: Invalid Gemini response format"
                }

                var hasToolUse = false
                var responseText = ""
                var modelParts: [[String: Any]] = []
                var toolResponseParts: [[String: Any]] = []

                for part in parts {
                    if let text = part["text"] as? String {
                        responseText += text
                        modelParts.append(part)
                    } else if let functionCall = part["functionCall"] as? [String: Any],
                              let name = functionCall["name"] as? String {
                        hasToolUse = true
                        modelParts.append(part)

                        let args = functionCall["args"] as? [String: Any] ?? [:]
                        let result = await executeTool(name: name, input: args)

                        toolResponseParts.append([
                            "functionResponse": [
                                "name": name,
                                "response": ["result": result.output]
                            ]
                        ])
                    } else {
                        modelParts.append(part)
                    }
                }

                contents.append(["role": "model", "parts": modelParts])

                if hasToolUse {
                    contents.append(["role": "user", "parts": toolResponseParts])
                    continue
                }

                return responseText.isEmpty ? "Task completed." : responseText

            } catch {
                return "Error: \(error.localizedDescription)"
            }
        }

        return "Reached maximum iterations (\(config.maxIterations))"
    }

    // MARK: - Tool Execution

    private func executeTool(name: String, input: [String: Any]) async -> (output: String, isError: Bool) {
        guard let tool = tools.first(where: { $0.name == name }) else {
            return ("Unknown tool: \(name)", true)
        }
        return await tool.execute(input)
    }

    // MARK: - Anthropic API Call (non-streaming)

    private func callAnthropicAPI(messages: [[String: Any]], config: LLMAgentConfig) async throws -> [String: Any] {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 120

        var body: [String: Any] = [
            "model": config.model,
            "max_tokens": config.maxTokens,
            "temperature": config.temperature,
            "system": systemPrompt,
            "messages": messages
        ]

        let agentTools = tools
        if !agentTools.isEmpty {
            body["tools"] = agentTools.map { $0.toAPIFormat() }
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "LLMSpecializedAgent", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        if httpResponse.statusCode != 200 {
            let errorText = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "LLMSpecializedAgent", code: httpResponse.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "API error (\(httpResponse.statusCode)): \(errorText)"])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "LLMSpecializedAgent", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid JSON response"])
        }

        return json
    }

    // MARK: - Gemini API Call (non-streaming)

    private func callGeminiAPI(contents: [[String: Any]], config: LLMAgentConfig) async throws -> [String: Any] {
        let modelId = "gemini-3-flash-preview"
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent?key=\(geminiApiKey)")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120

        var body: [String: Any] = [
            "contents": contents,
            "generationConfig": [
                "maxOutputTokens": config.maxTokens,
                "temperature": config.temperature
            ]
        ]

        // Convert tools to Gemini format
        let geminiTools = buildGeminiTools()
        if !geminiTools.isEmpty {
            body["tools"] = geminiTools
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "LLMSpecializedAgent", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        if httpResponse.statusCode != 200 {
            let errorText = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "LLMSpecializedAgent", code: httpResponse.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Gemini API error (\(httpResponse.statusCode)): \(errorText)"])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "LLMSpecializedAgent", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid JSON response"])
        }

        return json
    }

    /// Convert agent tools to Gemini function declarations format
    private func buildGeminiTools() -> [[String: Any]] {
        let agentTools = tools
        guard !agentTools.isEmpty else { return [] }

        var functionDeclarations: [[String: Any]] = []

        for tool in agentTools {
            var functionDecl: [String: Any] = [
                "name": tool.name,
                "description": tool.description
            ]

            // Convert input_schema to Gemini parameters format
            var parameters: [String: Any] = [:]
            if let type = tool.inputSchema["type"] as? String {
                parameters["type"] = type.uppercased()
            }
            if let properties = tool.inputSchema["properties"] as? [String: Any] {
                var geminiProps: [String: Any] = [:]
                for (propName, propValue) in properties {
                    if let propDict = propValue as? [String: Any] {
                        var geminiProp: [String: Any] = [:]
                        if let pType = propDict["type"] as? String {
                            geminiProp["type"] = pType.uppercased()
                        }
                        if let desc = propDict["description"] as? String {
                            geminiProp["description"] = desc
                        }
                        if let enumVals = propDict["enum"] as? [String] {
                            geminiProp["enum"] = enumVals
                        }
                        geminiProps[propName] = geminiProp
                    }
                }
                parameters["properties"] = geminiProps
            }
            if let required = tool.inputSchema["required"] as? [String] {
                parameters["required"] = required
            }

            functionDecl["parameters"] = parameters
            functionDeclarations.append(functionDecl)
        }

        return [["functionDeclarations": functionDeclarations]]
    }

    // MARK: - Shell Helpers

    /// Run a CLI command with arguments
    func runCommand(_ args: [String], timeout: TimeInterval = 30) async -> (success: Bool, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        do {
            try process.run()

            let timeoutTask = Task {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if process.isRunning { process.terminate() }
            }

            process.waitUntilExit()
            timeoutTask.cancel()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            return (process.terminationStatus == 0, output)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Run a shell command string via /bin/zsh
    func runShell(_ command: String, timeout: TimeInterval = 30) async -> (success: Bool, output: String) {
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
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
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

            return (process.terminationStatus == 0, output)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: - Tool Builder Helper

    /// Convenience for building LLMAgentTool with less boilerplate
    func makeTool(
        _ name: String,
        _ description: String,
        properties: [String: [String: Any]] = [:],
        required: [String] = [],
        execute: @escaping ([String: Any]) async -> (output: String, isError: Bool)
    ) -> LLMAgentTool {
        LLMAgentTool(
            name: name,
            description: description,
            inputSchema: [
                "type": "object",
                "properties": properties,
                "required": required
            ],
            execute: execute
        )
    }
}
