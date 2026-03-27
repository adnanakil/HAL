import Foundation
import Combine

/// Registry of all available A2A specialized agents
/// The main orchestrator uses this to discover and call agents
@MainActor
class A2AAgentRegistry: ObservableObject {
    static let shared = A2AAgentRegistry()

    @Published var registeredAgents: [String: A2AAgentCard] = [:]
    @Published var runningServers: [String: A2AServer] = [:]

    /// Keep references to agent instances (needed for setting properties like working directory)
    var agentInstances: [String: SpecializedAgent] = [:]

    // Base port for specialized agents (each gets +1)
    private var nextPort: UInt16 = 9800

    // MARK: - Built-in Agent Definitions

    /// Creates and returns all built-in specialized agents
    func createBuiltInAgents() -> [SpecializedAgent] {
        return [
            TextingAgent(),
            BrowserAgent(),
            EmailAgent(),
            CalendarAgent(),
            ShellAgent(),
            FileAgent(),
            BrainstormAgent(),
            CreateAgent(),
            ClaudeCodeAgent()
        ]
    }

    // MARK: - Registration

    /// Register an agent and optionally start its server
    func register(_ agent: SpecializedAgent, startServer: Bool = true) {
        let card = agent.agentCard

        // Register the card and keep agent reference
        registeredAgents[card.name] = card
        agentInstances[card.name] = agent
        print("[A2A Registry] Registered: \(card.name)")

        // Start server if requested
        if startServer {
            let port = nextPort
            nextPort += 1

            // Update card URL with actual port
            var updatedCard = card
            updatedCard = A2AAgentCard(
                name: card.name,
                description: card.description,
                url: "http://localhost:\(port)",
                version: card.version,
                skills: card.skills,
                supportedInputModes: card.supportedInputModes,
                supportedOutputModes: card.supportedOutputModes,
                capabilities: card.capabilities
            )
            registeredAgents[card.name] = updatedCard

            // Create and start server
            let server = A2AServer(agentCard: updatedCard, port: port)
            server.setTaskHandler(agent.handleTask)
            server.start()

            runningServers[card.name] = server
            print("[A2A Registry] Started server for \(card.name) on port \(port)")
        }
    }

    /// Unregister an agent by name (for dynamic agents)
    func unregister(_ name: String) {
        if let server = runningServers[name] {
            server.stop()
            runningServers.removeValue(forKey: name)
        }
        registeredAgents.removeValue(forKey: name)
        agentInstances.removeValue(forKey: name)
        print("[A2A Registry] Unregistered: \(name)")
    }

    /// Register an external agent by URL
    func registerExternal(url: String) async throws {
        let card = try await A2AClient.discoverAgent(url: url)
        registeredAgents[card.name] = card
        print("[A2A Registry] Registered external agent: \(card.name) at \(url)")
    }

    // MARK: - Discovery

    /// Find an agent by name
    func findAgent(name: String) -> A2AAgentCard? {
        return registeredAgents[name]
    }

    /// Find agents that have a specific skill
    func findAgentsWithSkill(skillId: String) -> [A2AAgentCard] {
        return registeredAgents.values.filter { card in
            card.skills.contains { $0.id == skillId }
        }
    }

    /// Find agents by tag
    func findAgentsByTag(tag: String) -> [A2AAgentCard] {
        return registeredAgents.values.filter { card in
            card.skills.contains { $0.tags.contains(tag) }
        }
    }

    /// Get all registered agent cards
    func getAllAgents() -> [A2AAgentCard] {
        return Array(registeredAgents.values)
    }

    // MARK: - Calling Agents

    /// Send a task to a specific agent
    func sendTask(to agentName: String, message: String, contextId: String? = nil) async throws -> A2ATask {
        guard let card = registeredAgents[agentName] else {
            throw A2ARegistryError.agentNotFound(agentName)
        }

        return try await A2AClient.sendMessage(
            to: card.url,
            message: message,
            contextId: contextId
        )
    }

    /// Find the best agent for a task and send it
    func routeTask(message: String, contextId: String? = nil) async throws -> (agent: String, task: A2ATask) {
        let lowerMessage = message.lowercased()

        // Check custom agents first (keyword matching)
        for agent in CustomAgentStore.shared.enabledAgents() {
            for keyword in agent.routingKeywords {
                if lowerMessage.contains(keyword.lowercased()) {
                    // Found a matching custom agent
                    let task = try await sendTask(to: agent.name, message: message, contextId: contextId)
                    return (agent.name, task)
                }
            }
        }

        // Built-in keyword routing
        let agentName: String

        if lowerMessage.contains("text") || lowerMessage.contains("sms") || lowerMessage.contains("message") || lowerMessage.contains("imessage") {
            agentName = "Texting Agent"
        } else if lowerMessage.contains("browse") || lowerMessage.contains("web") || lowerMessage.contains("search") || lowerMessage.contains("google") || lowerMessage.contains("website") {
            agentName = "Browser Agent"
        } else if lowerMessage.contains("email") || lowerMessage.contains("mail") || lowerMessage.contains("inbox") {
            agentName = "Email Agent"
        } else if lowerMessage.contains("calendar") || lowerMessage.contains("schedule") || lowerMessage.contains("meeting") || lowerMessage.contains("event") {
            agentName = "Calendar Agent"
        } else if lowerMessage.contains("brainstorm") || lowerMessage.contains("ideas") || lowerMessage.contains("creative") || lowerMessage.contains("think") {
            agentName = "Brainstorm Agent"
        } else if lowerMessage.contains("write") || lowerMessage.contains("draft") || lowerMessage.contains("compose") || lowerMessage.contains("article") || lowerMessage.contains("blog") {
            agentName = "Create Agent"
        } else if lowerMessage.contains("code") || lowerMessage.contains("build") || lowerMessage.contains("implement") || lowerMessage.contains("refactor") || lowerMessage.contains("debug") || lowerMessage.contains("fix bug") || lowerMessage.contains("test") || lowerMessage.contains("project") || lowerMessage.contains("swift") || lowerMessage.contains("python") || lowerMessage.contains("javascript") || lowerMessage.contains("typescript") || lowerMessage.contains("app") || lowerMessage.contains("function") || lowerMessage.contains("class") || lowerMessage.contains("module") {
            agentName = "Claude Code Agent"
        } else if lowerMessage.contains("run") || lowerMessage.contains("execute") || lowerMessage.contains("command") || lowerMessage.contains("terminal") || lowerMessage.contains("shell") {
            agentName = "Shell Agent"
        } else if lowerMessage.contains("file") || lowerMessage.contains("read") || lowerMessage.contains("edit") {
            agentName = "File Agent"
        } else {
            // Default to Claude Code for general tasks
            agentName = "Claude Code Agent"
        }

        let task = try await sendTask(to: agentName, message: message, contextId: contextId)
        return (agentName, task)
    }

    // MARK: - Lifecycle

    /// Start all registered servers
    func startAllServers() {
        for (_, server) in runningServers {
            if !server.isRunning {
                server.start()
            }
        }
    }

    /// Stop all servers
    func stopAllServers() {
        for (_, server) in runningServers {
            server.stop()
        }
    }

    /// Initialize with all built-in agents
    func initializeBuiltInAgents() {
        let agents = createBuiltInAgents()
        for agent in agents {
            register(agent)
        }
        print("[A2A Registry] Initialized \(agents.count) built-in agents")
    }

    /// Initialize custom agents from persistent storage
    func initializeCustomAgents() {
        let customAgents = CustomAgentStore.shared.enabledAgents()
        for agentDef in customAgents {
            let agent = DynamicAgent(definition: agentDef)
            register(agent)
        }
        if !customAgents.isEmpty {
            print("[A2A Registry] Initialized \(customAgents.count) custom agents")
        }
    }
}

// MARK: - Errors

enum A2ARegistryError: Error, LocalizedError {
    case agentNotFound(String)
    case noSuitableAgent

    var errorDescription: String? {
        switch self {
        case .agentNotFound(let name):
            return "Agent not found: \(name)"
        case .noSuitableAgent:
            return "No suitable agent found for this task"
        }
    }
}

// MARK: - Specialized Agent Protocol

/// Protocol for specialized agents to implement
protocol SpecializedAgent {
    var agentCard: A2AAgentCard { get }
    func handleTask(_ message: A2AMessage) async throws -> A2AMessage
}
