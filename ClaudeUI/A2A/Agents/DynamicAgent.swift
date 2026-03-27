import Foundation

/// A dynamically-configured LLM agent created from a CustomAgentDefinition.
/// Users can create these at runtime via the manage_agents tool.
class DynamicAgent: LLMSpecializedAgent {

    private let definition: CustomAgentDefinition

    init(definition: CustomAgentDefinition) {
        self.definition = definition
    }

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: definition.name,
            description: definition.routingDescription,
            url: "http://localhost:0",  // Port assigned by registry
            version: "1.0.0",
            skills: [
                A2ASkill(
                    id: definition.id,
                    name: definition.name,
                    description: definition.routingDescription,
                    tags: definition.routingKeywords,
                    examples: []
                )
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text"],
            capabilities: A2AAgentCard.A2ACapabilities(
                streaming: false,
                pushNotifications: false,
                extendedAgentCard: false
            )
        )
    }

    override var agentConfig: LLMAgentConfig {
        let model: String
        switch definition.model.lowercased() {
        case "sonnet", "claude-sonnet":
            model = "claude-sonnet-4-20250514"
        case "opus", "claude-opus":
            model = "claude-opus-4-6"
        case "flash", "gemini-flash":
            model = "gemini-3-flash-preview"
        case "pro", "gemini-pro":
            model = "gemini-3-pro-preview"
        default:
            model = "claude-sonnet-4-20250514"
        }
        return LLMAgentConfig(
            model: model,
            maxTokens: 4096,
            maxIterations: definition.maxIterations,
            temperature: 0.5
        )
    }

    override var systemPrompt: String {
        definition.systemPrompt
    }

    override var tools: [LLMAgentTool] {
        var agentTools: [LLMAgentTool] = []

        // Add built-in tools the agent is configured to use
        for toolName in definition.tools {
            if let tool = Self.builtInToolFactory(toolName, agent: self) {
                agentTools.append(tool)
            }
        }

        // Add custom tools
        for toolId in definition.customTools {
            if let customTool = CustomToolStore.shared.get(toolId), customTool.enabled {
                agentTools.append(makeCustomTool(customTool))
            }
        }

        // Custom agents do NOT get the delegate tool (prevents circular delegation)
        return agentTools
    }

    // MARK: - Custom Tool Builder

    private func makeCustomTool(_ toolDef: CustomToolDefinition) -> LLMAgentTool {
        var properties: [String: [String: Any]] = [:]
        for (key, prop) in toolDef.parameters.properties {
            var propDict: [String: Any] = ["type": prop.type]
            if let desc = prop.description { propDict["description"] = desc }
            if let enums = prop.enumValues { propDict["enum"] = enums }
            properties[key] = propDict
        }

        return makeTool(
            toolDef.name,
            toolDef.description,
            properties: properties,
            required: toolDef.parameters.required,
            execute: { input in
                // Convert JSONValue inputs to string params
                var params: [String: String] = [:]
                for (key, value) in input {
                    if let str = value as? String {
                        params[key] = str
                    } else {
                        params[key] = "\(value)"
                    }
                }
                return await CustomToolStore.shared.execute(toolDef.id, params: params)
            }
        )
    }

    // MARK: - Built-in Tool Factory

    /// Creates LLMAgentTool wrappers for common built-in tools
    private static func builtInToolFactory(_ name: String, agent: DynamicAgent) -> LLMAgentTool? {
        switch name {
        case "web_search":
            return agent.makeTool(
                "web_search",
                "Search the web for information.",
                properties: [
                    "query": ["type": "string", "description": "Search query"]
                ],
                required: ["query"],
                execute: { input in
                    guard let query = input["query"] as? String else {
                        return ("Missing 'query' parameter", true)
                    }
                    let result = await agent.runShell(
                        "curl -s 'https://lite.duckduckgo.com/lite/?q=\(query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query)' | sed 's/<[^>]*>//g' | head -100",
                        timeout: 15
                    )
                    return (result.output, !result.success)
                }
            )

        case "web_fetch":
            return agent.makeTool(
                "web_fetch",
                "Fetch content from a URL.",
                properties: [
                    "url": ["type": "string", "description": "URL to fetch"]
                ],
                required: ["url"],
                execute: { input in
                    guard let url = input["url"] as? String else {
                        return ("Missing 'url' parameter", true)
                    }
                    let result = await agent.runShell(
                        "curl -sL --max-time 15 '\(url)' | head -c 50000",
                        timeout: 20
                    )
                    return (result.output, !result.success)
                }
            )

        case "shell_exec":
            return agent.makeTool(
                "shell_exec",
                "Run a shell command. 30-second timeout.",
                properties: [
                    "command": ["type": "string", "description": "Shell command to execute"]
                ],
                required: ["command"],
                execute: { input in
                    guard let command = input["command"] as? String else {
                        return ("Missing 'command' parameter", true)
                    }
                    let blocked = ["rm -rf /", "sudo rm", "mkfs", "dd if=/dev"]
                    for b in blocked {
                        if command.contains(b) {
                            return ("BLOCKED: Dangerous command pattern detected.", true)
                        }
                    }
                    let result = await agent.runShell(command, timeout: 30)
                    return (result.output, !result.success)
                }
            )

        case "create_file":
            return agent.makeTool(
                "create_file",
                "Write content to a file.",
                properties: [
                    "path": ["type": "string", "description": "File path"],
                    "content": ["type": "string", "description": "Content to write"]
                ],
                required: ["path", "content"],
                execute: { input in
                    guard let path = input["path"] as? String,
                          let content = input["content"] as? String else {
                        return ("Missing path or content", true)
                    }
                    let resolved = (path as NSString).expandingTildeInPath
                    do {
                        let dir = (resolved as NSString).deletingLastPathComponent
                        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                        try content.write(toFile: resolved, atomically: true, encoding: .utf8)
                        return ("Written \(content.count) chars to \(path)", false)
                    } catch {
                        return ("Failed: \(error.localizedDescription)", true)
                    }
                }
            )

        case "read_file":
            return agent.makeTool(
                "read_file",
                "Read the contents of a file.",
                properties: [
                    "path": ["type": "string", "description": "File path to read"]
                ],
                required: ["path"],
                execute: { input in
                    guard let path = input["path"] as? String else {
                        return ("Missing 'path' parameter", true)
                    }
                    let resolved = (path as NSString).expandingTildeInPath
                    do {
                        let content = try String(contentsOfFile: resolved, encoding: .utf8)
                        let truncated = content.count > 10000 ? String(content.prefix(10000)) + "\n...(truncated)" : content
                        return (truncated, false)
                    } catch {
                        return ("Failed to read: \(error.localizedDescription)", true)
                    }
                }
            )

        default:
            return nil
        }
    }
}
