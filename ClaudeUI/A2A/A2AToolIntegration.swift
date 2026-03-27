import Foundation

/// Extension to integrate A2A specialized agents as tools in the existing ToolRegistry
extension ToolRegistry {

    /// Register all A2A agent tools
    func registerA2ATools() {
        // Ensure orchestrator is initialized (may already be from AppDelegate)
        Task { @MainActor in
            A2AOrchestrator.shared.initialize()
        }

        // Delegate tool - routes to appropriate specialized agent
        // Build description dynamically including custom agents
        let delegateDescription = Self.buildDelegateDescription()
        let agentEnumValues = Self.buildAgentEnumValues()

        register(Tool(
            definition: ToolDefinition(
                name: "delegate",
                description: delegateDescription,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "task": ToolProperty(
                            type: "string",
                            description: "The task to delegate in natural language",
                            items: nil,
                            enumValues: nil
                        ),
                        "agent": ToolProperty(
                            type: "string",
                            description: "Optional: specific agent to use",
                            items: nil,
                            enumValues: agentEnumValues
                        ),
                        "working_directory": ToolProperty(
                            type: "string",
                            description: "Working directory for the agent (used by Claude Code Agent)",
                            items: nil,
                            enumValues: nil
                        )
                    ],
                    required: ["task"]
                ),
                category: .subagent
            ),
            execute: { input in
                await A2AToolExecutor.executeDelegate(input)
            }
        ))

        // Text messaging tool
        register(Tool(
            definition: ToolDefinition(
                name: "text_message",
                description: """
                Send or read text messages via iMessage, SMS, or RCS.
                Actions:
                - send: Send a text message to a phone number
                - read: Read messages from a conversation
                - list: List recent conversations
                """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(
                            type: "string",
                            description: "Action to perform",
                            items: nil,
                            enumValues: ["send", "read", "list"]
                        ),
                        "to": ToolProperty(
                            type: "string",
                            description: "Phone number (E.164 format, e.g., +14155551234) - required for send",
                            items: nil,
                            enumValues: nil
                        ),
                        "message": ToolProperty(
                            type: "string",
                            description: "Message text - required for send",
                            items: nil,
                            enumValues: nil
                        ),
                        "chat_id": ToolProperty(
                            type: "string",
                            description: "Chat ID for reading specific conversation",
                            items: nil,
                            enumValues: nil
                        )
                    ],
                    required: ["action"]
                ),
                category: .web
            ),
            execute: { input in
                await A2AToolExecutor.executeTextMessage(input)
            }
        ))

        // Calendar tool
        register(Tool(
            definition: ToolDefinition(
                name: "calendar",
                description: """
                Manage calendar events using Apple Calendar.
                Actions:
                - list: Show upcoming events (today, tomorrow, or week)
                - create: Create a new event
                - check: Check availability at a specific time
                """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(
                            type: "string",
                            description: "Calendar action",
                            items: nil,
                            enumValues: ["list", "create", "check"]
                        ),
                        "title": ToolProperty(
                            type: "string",
                            description: "Event title (for create)",
                            items: nil,
                            enumValues: nil
                        ),
                        "date": ToolProperty(
                            type: "string",
                            description: "Date/time in natural language (e.g., 'tomorrow at 2pm', 'Friday at 10am')",
                            items: nil,
                            enumValues: nil
                        ),
                        "range": ToolProperty(
                            type: "string",
                            description: "Time range for listing events",
                            items: nil,
                            enumValues: ["today", "tomorrow", "week"]
                        )
                    ],
                    required: ["action"]
                ),
                category: .skill
            ),
            execute: { input in
                await A2AToolExecutor.executeCalendar(input)
            }
        ))

        // Manage Agents - create, update, delete custom agents and tools
        register(Tool(
            definition: ToolDefinition(
                name: "manage_agents",
                description: """
                Create, manage, and test custom AI agents and their tools. Use this to build new specialist agents that can be delegated to.

                Agent actions:
                - create_agent: Create a new custom specialist agent
                - update_agent: Update an existing custom agent's config
                - delete_agent: Remove a custom agent (cannot delete built-in agents)
                - list_agents: List all agents (built-in + custom) with status
                - enable_agent / disable_agent: Toggle a custom agent on/off

                Tool actions:
                - create_tool: Create a new custom tool (shell command or Python snippet)
                - update_tool: Update a custom tool's implementation
                - delete_tool: Remove a custom tool (also removes from agents)
                - list_tools: List all custom tools
                - test_tool: Execute a tool with test input and return the result

                Workflow for creating a new agent:
                1. Create custom tools first (if needed) with create_tool
                2. Test tools with test_tool to verify they work
                3. Create the agent with create_agent, referencing the tools
                4. The agent is immediately available for delegation
                """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(
                            type: "string",
                            description: "Action to perform",
                            items: nil,
                            enumValues: ["create_agent", "update_agent", "delete_agent", "list_agents", "enable_agent", "disable_agent", "create_tool", "update_tool", "delete_tool", "list_tools", "test_tool"]
                        ),
                        // Agent fields
                        "agent_id": ToolProperty(
                            type: "string",
                            description: "Agent ID (lowercase, hyphenated, e.g., 'stock-analyst')",
                            items: nil, enumValues: nil
                        ),
                        "agent_name": ToolProperty(
                            type: "string",
                            description: "Human-readable agent name (e.g., 'Stock Analyst')",
                            items: nil, enumValues: nil
                        ),
                        "model": ToolProperty(
                            type: "string",
                            description: "LLM model to use: sonnet, opus, flash, pro",
                            items: nil, enumValues: nil
                        ),
                        "system_prompt": ToolProperty(
                            type: "string",
                            description: "System prompt for the agent",
                            items: nil, enumValues: nil
                        ),
                        "tools": ToolProperty(
                            type: "string",
                            description: "Comma-separated built-in tool IDs (web_search, web_fetch, shell_exec, create_file, read_file)",
                            items: nil, enumValues: nil
                        ),
                        "custom_tools": ToolProperty(
                            type: "string",
                            description: "Comma-separated custom tool IDs",
                            items: nil, enumValues: nil
                        ),
                        "routing_keywords": ToolProperty(
                            type: "string",
                            description: "Comma-separated keywords that trigger routing to this agent",
                            items: nil, enumValues: nil
                        ),
                        "routing_description": ToolProperty(
                            type: "string",
                            description: "Description of when to route to this agent",
                            items: nil, enumValues: nil
                        ),
                        "max_iterations": ToolProperty(
                            type: "integer",
                            description: "Maximum tool-use iterations (default 10)",
                            items: nil, enumValues: nil
                        ),
                        // Tool fields
                        "tool_id": ToolProperty(
                            type: "string",
                            description: "Tool ID (lowercase, underscored, e.g., 'get_stock_price')",
                            items: nil, enumValues: nil
                        ),
                        "tool_name": ToolProperty(
                            type: "string",
                            description: "Tool function name",
                            items: nil, enumValues: nil
                        ),
                        "tool_description": ToolProperty(
                            type: "string",
                            description: "What the tool does",
                            items: nil, enumValues: nil
                        ),
                        "tool_params": ToolProperty(
                            type: "string",
                            description: "JSON string defining parameters: {\"param_name\": {\"type\": \"string\", \"description\": \"...\", \"required\": true}}",
                            items: nil, enumValues: nil
                        ),
                        "implementation_type": ToolProperty(
                            type: "string",
                            description: "How the tool runs: shell or python",
                            items: nil, enumValues: nil
                        ),
                        "command": ToolProperty(
                            type: "string",
                            description: "Shell command template (use {param} for substitution) or Python code (receives 'params' dict, set 'result' variable)",
                            items: nil, enumValues: nil
                        ),
                        "timeout": ToolProperty(
                            type: "integer",
                            description: "Execution timeout in seconds (shell max 60, python max 30)",
                            items: nil, enumValues: nil
                        ),
                        // Test fields
                        "test_input": ToolProperty(
                            type: "string",
                            description: "JSON string of test parameters for test_tool action",
                            items: nil, enumValues: nil
                        )
                    ],
                    required: ["action"]
                ),
                category: .subagent
            ),
            execute: { input in
                await A2AToolExecutor.executeManageAgents(input)
            }
        ))

        print("[ToolRegistry] Registered A2A tools: delegate, text_message, calendar, manage_agents")
    }

    // MARK: - Dynamic Delegate Description

    /// Build the delegate tool description including custom agents
    static func buildDelegateDescription() -> String {
        var desc = """
        Delegate a task to a specialized AI agent. Each agent has its own LLM with domain expertise and tools.

        Available specialized agents:
        • Texting Agent - Send/read iMessages, SMS, RCS messages
        • Browser Agent - Navigate web, search, fill forms, extract content
        • Email Agent - Read/send/search emails via Apple Mail
        • Calendar Agent - View/create events, check availability
        • Shell Agent - Execute shell commands safely
        • File Agent - Read/write/search/edit files
        • Brainstorm Agent - Creative thinking, generate ideas, explore concepts
        • Create Agent - Write content, scripts, documents
        • Claude Code Agent - FULL coding agent (Claude Code CLI). Write code, build projects, fix bugs, refactor, run tests. Use for ANY coding or software engineering task.
        """

        let customAgents = CustomAgentStore.shared.enabledAgents()
        if !customAgents.isEmpty {
            desc += "\n\n        Custom agents:"
            for agent in customAgents {
                desc += "\n        • \(agent.name) - \(agent.routingDescription) (keywords: \(agent.routingKeywords.joined(separator: ", ")))"
            }
        }

        desc += "\n\n        For coding/development tasks, ALWAYS use Claude Code Agent."
        desc += "\n        Use manage_agents tool to create new custom agents."
        return desc
    }

    /// Build the enum values for the agent parameter
    static func buildAgentEnumValues() -> [String] {
        var values = ["Texting Agent", "Browser Agent", "Email Agent", "Calendar Agent",
                      "Shell Agent", "File Agent", "Brainstorm Agent", "Create Agent", "Claude Code Agent"]
        for agent in CustomAgentStore.shared.enabledAgents() {
            values.append(agent.name)
        }
        return values
    }
}

// MARK: - A2A Tool Executor

/// Executor for A2A tools - handles async orchestrator calls
enum A2AToolExecutor {

    static func executeDelegate(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard case .string(let taskDescription) = input["task"] else {
            return .error("Missing required 'task' parameter")
        }

        let agentName: String?
        if case .string(let name) = input["agent"] {
            agentName = name
        } else {
            agentName = nil
        }

        // Pass working directory to Claude Code Agent if provided
        let workingDir: String?
        if case .string(let dir) = input["working_directory"] {
            workingDir = dir
        } else {
            workingDir = nil
        }

        let taskResult = await withCheckedContinuation { continuation in
            Task { @MainActor in
                // Set working directory on Claude Code Agent before dispatch
                if let dir = workingDir,
                   let ccAgent = A2AAgentRegistry.shared.agentInstances["Claude Code Agent"] as? ClaudeCodeAgent {
                    ccAgent.workingDirectory = dir
                }
                let result = await A2AOrchestrator.shared.executeTask(task: taskDescription, agentName: agentName)
                continuation.resume(returning: result)
            }
        }

        if taskResult.success {
            var output = taskResult.output
            if let agent = taskResult.agent {
                output = "[\(agent)]\n\n\(output)"
            }
            return .success(output)
        } else {
            return .error(taskResult.output)
        }
    }

    static func executeTextMessage(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard case .string(let action) = input["action"] else {
            return .error("Missing required 'action' parameter")
        }

        let task: String

        switch action {
        case "send":
            guard case .string(let to) = input["to"] else {
                return .error("Missing 'to' phone number for send action")
            }
            guard case .string(let message) = input["message"] else {
                return .error("Missing 'message' text for send action")
            }
            task = "send to \(to) saying \(message)"

        case "read":
            if case .string(let chatId) = input["chat_id"] {
                task = "read messages from chat \(chatId)"
            } else {
                task = "read recent messages"
            }

        case "list":
            task = "list conversations"

        default:
            return .error("Unknown action: \(action). Use: send, read, or list")
        }

        let taskResult = await withCheckedContinuation { continuation in
            Task { @MainActor in
                let result = await A2AOrchestrator.shared.executeTask(task: task, agentName: "Texting Agent")
                continuation.resume(returning: result)
            }
        }

        if taskResult.success {
            return .success(taskResult.output)
        } else {
            return .error(taskResult.output)
        }
    }

    // MARK: - Manage Agents Executor

    static func executeManageAgents(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard case .string(let action) = input["action"] else {
            return .error("Missing 'action' parameter")
        }

        switch action {

        // MARK: Agent CRUD

        case "create_agent":
            guard case .string(let agentId) = input["agent_id"] else {
                return .error("Missing 'agent_id'")
            }
            guard case .string(let agentName) = input["agent_name"] else {
                return .error("Missing 'agent_name'")
            }
            guard case .string(let systemPrompt) = input["system_prompt"] else {
                return .error("Missing 'system_prompt'")
            }

            let model: String
            if case .string(let m) = input["model"] { model = m } else { model = "sonnet" }

            let toolsList: [String]
            if case .string(let t) = input["tools"] {
                toolsList = t.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            } else { toolsList = [] }

            let customToolsList: [String]
            if case .string(let ct) = input["custom_tools"] {
                customToolsList = ct.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            } else { customToolsList = [] }

            let keywords: [String]
            if case .string(let kw) = input["routing_keywords"] {
                keywords = kw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            } else { keywords = [] }

            let routingDesc: String
            if case .string(let rd) = input["routing_description"] { routingDesc = rd }
            else { routingDesc = agentName }

            let maxIter: Int
            if case .int(let mi) = input["max_iterations"] { maxIter = min(mi, 30) }
            else { maxIter = 10 }

            let definition = CustomAgentDefinition(
                id: agentId.lowercased(),
                name: agentName,
                model: model,
                systemPrompt: systemPrompt,
                tools: toolsList,
                customTools: customToolsList,
                routingKeywords: keywords,
                routingDescription: routingDesc,
                maxIterations: maxIter,
                enabled: true,
                createdBy: "user",
                createdAt: Date()
            )

            let result = CustomAgentStore.shared.add(definition)
            switch result {
            case .success(let agent):
                // Hot-reload: register the new agent
                await registerDynamicAgent(definition: agent)
                return .success("Created agent '\(agent.name)' (id: \(agent.id))\nModel: \(agent.model)\nTools: \(agent.tools.joined(separator: ", "))\nCustom tools: \(agent.customTools.joined(separator: ", "))\nKeywords: \(agent.routingKeywords.joined(separator: ", "))\nAgent is now available for delegation.")
            case .failure(let error):
                return .error("Failed to create agent: \(error.localizedDescription)")
            }

        case "update_agent":
            guard case .string(let agentId) = input["agent_id"] else {
                return .error("Missing 'agent_id'")
            }
            var fields: [String: Any] = [:]
            if case .string(let v) = input["agent_name"] { fields["name"] = v }
            if case .string(let v) = input["model"] { fields["model"] = v }
            if case .string(let v) = input["system_prompt"] { fields["system_prompt"] = v }
            if case .string(let v) = input["tools"] {
                fields["tools"] = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            if case .string(let v) = input["custom_tools"] {
                fields["custom_tools"] = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            if case .string(let v) = input["routing_keywords"] {
                fields["routing_keywords"] = v.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            }
            if case .string(let v) = input["routing_description"] { fields["routing_description"] = v }
            if case .int(let v) = input["max_iterations"] { fields["max_iterations"] = min(v, 30) }
            if case .bool(let v) = input["enabled"] { fields["enabled"] = v }

            let result = CustomAgentStore.shared.update(agentId, fields: fields)
            switch result {
            case .success(let agent):
                await reloadDynamicAgent(definition: agent)
                return .success("Updated agent '\(agent.name)' (id: \(agent.id))")
            case .failure(let error):
                return .error("Failed to update: \(error.localizedDescription)")
            }

        case "delete_agent":
            guard case .string(let agentId) = input["agent_id"] else {
                return .error("Missing 'agent_id'")
            }
            // Save agent name BEFORE deleting (needed for unregister)
            let agentName = CustomAgentStore.shared.get(agentId)?.name
            let result = CustomAgentStore.shared.delete(agentId)
            switch result {
            case .success:
                if let name = agentName {
                    await unregisterDynamicAgentByName(name)
                }
                return .success("Deleted agent '\(agentId)'")
            case .failure(let error):
                return .error("Failed to delete: \(error.localizedDescription)")
            }

        case "list_agents":
            var lines: [String] = []

            // Built-in agents
            lines.append("=== Built-in Agents ===")
            let builtInNames = ["Texting Agent", "Browser Agent", "Email Agent", "Calendar Agent",
                                "Shell Agent", "File Agent", "Brainstorm Agent", "Create Agent", "Claude Code Agent"]
            for name in builtInNames {
                lines.append("  [built-in] \(name)")
            }

            // Custom agents
            let customs = CustomAgentStore.shared.listAll()
            if !customs.isEmpty {
                lines.append("\n=== Custom Agents ===")
                for agent in customs {
                    let status = agent.enabled ? "enabled" : "DISABLED"
                    lines.append("  [\(status)] \(agent.name) (id: \(agent.id))")
                    lines.append("    Model: \(agent.model), Tools: \(agent.tools.count) built-in + \(agent.customTools.count) custom")
                    lines.append("    Keywords: \(agent.routingKeywords.joined(separator: ", "))")
                    lines.append("    Description: \(agent.routingDescription)")
                }
            } else {
                lines.append("\n(No custom agents)")
            }

            return .success(lines.joined(separator: "\n"))

        case "enable_agent":
            guard case .string(let agentId) = input["agent_id"] else {
                return .error("Missing 'agent_id'")
            }
            let result = CustomAgentStore.shared.update(agentId, fields: ["enabled": true])
            switch result {
            case .success(let agent):
                await registerDynamicAgent(definition: agent)
                return .success("Enabled agent '\(agent.name)'")
            case .failure(let error):
                return .error(error.localizedDescription)
            }

        case "disable_agent":
            guard case .string(let agentId) = input["agent_id"] else {
                return .error("Missing 'agent_id'")
            }
            let result = CustomAgentStore.shared.update(agentId, fields: ["enabled": false])
            switch result {
            case .success(let agent):
                await unregisterDynamicAgent(id: agentId)
                return .success("Disabled agent '\(agent.name)'")
            case .failure(let error):
                return .error(error.localizedDescription)
            }

        // MARK: Tool CRUD

        case "create_tool":
            guard case .string(let toolId) = input["tool_id"] else {
                return .error("Missing 'tool_id'")
            }
            let toolName: String
            if case .string(let tn) = input["tool_name"] { toolName = tn } else { toolName = toolId }

            guard case .string(let toolDesc) = input["tool_description"] else {
                return .error("Missing 'tool_description'")
            }
            guard case .string(let implType) = input["implementation_type"] else {
                return .error("Missing 'implementation_type' (shell or python)")
            }
            guard case .string(let command) = input["command"] else {
                return .error("Missing 'command'")
            }

            let timeout: Int
            if case .int(let t) = input["timeout"] { timeout = t } else { timeout = 15 }

            // Parse tool parameters
            var paramSchema = ToolParameterSchema(type: "object", properties: [:], required: [])
            if case .string(let paramsJson) = input["tool_params"],
               let paramsData = paramsJson.data(using: .utf8),
               let paramsDict = try? JSONSerialization.jsonObject(with: paramsData) as? [String: [String: Any]] {
                for (paramName, paramDef) in paramsDict {
                    let pType = paramDef["type"] as? String ?? "string"
                    let pDesc = paramDef["description"] as? String
                    let pEnum = paramDef["enum"] as? [String]
                    paramSchema.properties[paramName] = ToolParameterProperty(type: pType, description: pDesc, enumValues: pEnum)
                    if paramDef["required"] as? Bool == true {
                        paramSchema.required.append(paramName)
                    }
                }
            }

            guard let type = ToolImplementation.ImplementationType(rawValue: implType) else {
                return .error("Invalid implementation_type '\(implType)'. Use 'shell' or 'python'.")
            }

            let toolDef = CustomToolDefinition(
                id: toolId.lowercased(),
                name: toolName,
                description: toolDesc,
                parameters: paramSchema,
                implementation: ToolImplementation(
                    type: type,
                    command: command,
                    timeout: timeout
                ),
                enabled: true
            )

            let result = CustomToolStore.shared.add(toolDef)
            switch result {
            case .success(let tool):
                return .success("Created tool '\(tool.name)' (id: \(tool.id))\nType: \(tool.implementation.type.rawValue)\nTimeout: \(tool.implementation.timeout)s\nTool is ready to be assigned to agents.")
            case .failure(let error):
                return .error("Failed to create tool: \(error.localizedDescription)")
            }

        case "update_tool":
            guard case .string(let toolId) = input["tool_id"] else {
                return .error("Missing 'tool_id'")
            }
            var fields: [String: Any] = [:]
            if case .string(let v) = input["tool_name"] { fields["name"] = v }
            if case .string(let v) = input["tool_description"] { fields["description"] = v }
            if case .string(let v) = input["implementation_type"] { fields["implementation_type"] = v }
            if case .string(let v) = input["command"] { fields["command"] = v }
            if case .int(let v) = input["timeout"] { fields["timeout"] = v }

            let result = CustomToolStore.shared.update(toolId, fields: fields)
            switch result {
            case .success(let tool):
                return .success("Updated tool '\(tool.name)'")
            case .failure(let error):
                return .error(error.localizedDescription)
            }

        case "delete_tool":
            guard case .string(let toolId) = input["tool_id"] else {
                return .error("Missing 'tool_id'")
            }
            let result = CustomToolStore.shared.delete(toolId)
            switch result {
            case .success:
                return .success("Deleted tool '\(toolId)' and removed from all agents")
            case .failure(let error):
                return .error(error.localizedDescription)
            }

        case "list_tools":
            let tools = CustomToolStore.shared.listAll()
            if tools.isEmpty {
                return .success("No custom tools defined yet.\nUse action='create_tool' to create one.")
            }
            var lines: [String] = ["Custom Tools:"]
            for tool in tools {
                let status = tool.enabled ? "enabled" : "DISABLED"
                lines.append("  [\(status)] \(tool.name) (id: \(tool.id))")
                lines.append("    Type: \(tool.implementation.type.rawValue), Timeout: \(tool.implementation.timeout)s")
                lines.append("    Description: \(tool.description)")
                lines.append("    Params: \(tool.parameters.properties.keys.sorted().joined(separator: ", "))")
            }
            return .success(lines.joined(separator: "\n"))

        case "test_tool":
            guard case .string(let toolId) = input["tool_id"] else {
                return .error("Missing 'tool_id'")
            }
            var testParams: [String: String] = [:]
            if case .string(let testJson) = input["test_input"],
               let data = testJson.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (k, v) in parsed {
                    testParams[k] = "\(v)"
                }
            }
            let result = await CustomToolStore.shared.execute(toolId, params: testParams)
            if result.isError {
                return .error("Test failed:\n\(result.output)")
            } else {
                return .success("Test succeeded:\n\(result.output)")
            }

        default:
            return .error("Unknown action: \(action)")
        }
    }

    // MARK: - Dynamic Agent Registration Helpers

    private static func registerDynamicAgent(definition: CustomAgentDefinition) async {
        await MainActor.run {
            let agent = DynamicAgent(definition: definition)
            A2AAgentRegistry.shared.register(agent)
            print("[ManageAgents] Registered dynamic agent: \(definition.name)")
        }
    }

    private static func reloadDynamicAgent(definition: CustomAgentDefinition) async {
        await unregisterDynamicAgent(id: definition.id)
        if definition.enabled {
            await registerDynamicAgent(definition: definition)
        }
    }

    private static func unregisterDynamicAgent(id: String) async {
        await MainActor.run {
            let registry = A2AAgentRegistry.shared
            if let agentDef = CustomAgentStore.shared.get(id) {
                registry.unregister(agentDef.name)
            }
        }
    }

    private static func unregisterDynamicAgentByName(_ name: String) async {
        await MainActor.run {
            A2AAgentRegistry.shared.unregister(name)
            print("[ManageAgents] Unregistered dynamic agent: \(name)")
        }
    }

    static func executeCalendar(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard case .string(let action) = input["action"] else {
            return .error("Missing required 'action' parameter")
        }

        let task: String

        switch action {
        case "list":
            let range: String
            if case .string(let r) = input["range"] {
                range = r
            } else {
                range = "today"
            }
            task = "show events \(range)"

        case "create":
            let title: String
            if case .string(let t) = input["title"] {
                title = t
            } else {
                title = "New Event"
            }
            let date: String
            if case .string(let d) = input["date"] {
                date = d
            } else {
                date = "tomorrow"
            }
            task = "create event called \(title) \(date)"

        case "check":
            let date: String
            if case .string(let d) = input["date"] {
                date = d
            } else {
                date = "today"
            }
            task = "am I free \(date)"

        default:
            return .error("Unknown action: \(action). Use: list, create, or check")
        }

        let taskResult = await withCheckedContinuation { continuation in
            Task { @MainActor in
                let result = await A2AOrchestrator.shared.executeTask(task: task, agentName: "Calendar Agent")
                continuation.resume(returning: result)
            }
        }

        if taskResult.success {
            return .success(taskResult.output)
        } else {
            return .error(taskResult.output)
        }
    }
}
