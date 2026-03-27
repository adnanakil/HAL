import Foundation
import Combine

// MARK: - Project Context

/// Structured context about the project that persists across sessions
struct ProjectContext: Codable {
    var projectName: String?
    var description: String?

    // Current State
    var currentState: String?           // What we're currently working on
    var lastSessionState: String?       // Where we left off last time
    var pendingTasks: [String]          // Tasks to complete
    var recentChanges: [String]         // Recent changes made

    // Infrastructure
    var backend: BackendInfo?
    var frontend: FrontendInfo?
    var database: [DatabaseInfo]
    var services: [ServiceInfo]
    var cicd: CICDInfo?

    // Environment
    var environments: [String: EnvironmentInfo]  // dev, staging, prod

    // Team & Contacts
    var teamNotes: String?

    var lastUpdated: Date

    struct BackendInfo: Codable {
        var platform: String            // Railway, Heroku, AWS, Vercel, etc.
        var url: String?
        var repository: String?
        var language: String?           // Node, Python, Go, etc.
        var framework: String?          // Express, FastAPI, etc.
        var notes: String?
    }

    struct FrontendInfo: Codable {
        var platform: String            // App Store, TestFlight, Web, etc.
        var url: String?
        var repository: String?
        var framework: String?          // SwiftUI, React, Vue, etc.
        var bundleId: String?
        var appStoreId: String?
        var notes: String?
    }

    struct DatabaseInfo: Codable {
        var name: String                // Main DB, Cache, etc.
        var type: String                // Postgres, MongoDB, Redis, etc.
        var provider: String?           // Supabase, PlanetScale, Railway, etc.
        var connectionInfo: String?     // How to connect (not secrets)
        var notes: String?
    }

    struct ServiceInfo: Codable {
        var name: String                // Firebase, Stripe, Auth0, etc.
        var purpose: String             // Auth, Payments, Analytics, etc.
        var projectId: String?
        var notes: String?
    }

    struct CICDInfo: Codable {
        var platform: String            // GitHub Actions, CircleCI, etc.
        var deployBranch: String?
        var testCommand: String?
        var buildCommand: String?
        var notes: String?
    }

    struct EnvironmentInfo: Codable {
        var url: String?
        var branch: String?
        var notes: String?
    }

    init() {
        self.pendingTasks = []
        self.recentChanges = []
        self.database = []
        self.services = []
        self.environments = [:]
        self.lastUpdated = Date()
    }
}

/// Manages long-term memory and learning for the agent
@MainActor
class MemoryManager: ObservableObject {
    @Published var memories: [MemoryEntry] = []
    @Published var projectContext: ProjectContext = ProjectContext()

    private let storageURL: URL
    private let contextURL: URL
    private let maxMemories = 1000
    private let relevanceThreshold = 0.3

    init(workingDirectory: URL) {
        self.storageURL = workingDirectory.appendingPathComponent(".claude/memory.json")
        self.contextURL = workingDirectory.appendingPathComponent(".claude/project-context.json")
        loadMemories()
        loadProjectContext()
    }

    // MARK: - Memory Operations

    func remember(_ content: String, type: MemoryType, context: String? = nil, importance: Int = 5) -> MemoryEntry {
        let entry = MemoryEntry(type: type, content: content, context: context, importance: min(10, max(1, importance)))
        memories.append(entry)
        pruneIfNeeded()
        saveMemories()
        return entry
    }

    func recall(query: String, limit: Int = 10) -> [MemoryEntry] {
        // Simple keyword-based recall - could be enhanced with embeddings
        let queryWords = Set(query.lowercased().components(separatedBy: .whitespaces))

        let scored = memories.map { memory -> (MemoryEntry, Double) in
            let contentWords = Set(memory.content.lowercased().components(separatedBy: .whitespaces))
            let contextWords = Set((memory.context ?? "").lowercased().components(separatedBy: .whitespaces))

            let contentOverlap = Double(queryWords.intersection(contentWords).count) / Double(max(queryWords.count, 1))
            let contextOverlap = Double(queryWords.intersection(contextWords).count) / Double(max(queryWords.count, 1))

            // Score based on relevance, importance, and recency
            let relevance = contentOverlap * 0.7 + contextOverlap * 0.3
            let importanceScore = Double(memory.importance) / 10.0
            let recencyScore = 1.0 / (1.0 + Date().timeIntervalSince(memory.lastAccessedAt) / 86400) // Decay over days

            let score = relevance * 0.5 + importanceScore * 0.3 + recencyScore * 0.2
            return (memory, score)
        }

        let relevant = scored
            .filter { $0.1 > relevanceThreshold }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)

        // Update access times
        for (memory, _) in relevant {
            if let index = memories.firstIndex(where: { $0.id == memory.id }) {
                memories[index].lastAccessedAt = Date()
                memories[index].accessCount += 1
            }
        }

        saveMemories()
        return relevant.map { $0.0 }
    }

    func recallByType(_ type: MemoryType, limit: Int = 20) -> [MemoryEntry] {
        memories
            .filter { $0.type == type }
            .sorted { $0.importance > $1.importance }
            .prefix(limit)
            .map { $0 }
    }

    func forget(_ id: UUID) {
        memories.removeAll { $0.id == id }
        saveMemories()
    }

    func updateImportance(_ id: UUID, importance: Int) {
        if let index = memories.firstIndex(where: { $0.id == id }) {
            memories[index] = MemoryEntry(
                type: memories[index].type,
                content: memories[index].content,
                context: memories[index].context,
                importance: min(10, max(1, importance))
            )
            saveMemories()
        }
    }

    // MARK: - Memory Summary for Context

    func getMemorySummary(forQuery query: String? = nil, maxTokens: Int = 500) -> String {
        var summary = "## Relevant Memories\n\n"

        // Get recent important memories
        let recentImportant = memories
            .sorted { ($0.importance, $0.lastAccessedAt) > ($1.importance, $1.lastAccessedAt) }
            .prefix(5)

        if let query = query {
            let relevant = recall(query: query, limit: 5)
            if !relevant.isEmpty {
                summary += "### Related to current task:\n"
                for memory in relevant {
                    summary += "- [\(memory.type.rawValue)] \(memory.content.prefix(100))\n"
                }
                summary += "\n"
            }
        }

        // Group by type
        let byType = Dictionary(grouping: recentImportant, by: { $0.type })
        for (type, entries) in byType.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            summary += "### \(type.rawValue.capitalized)s:\n"
            for entry in entries.prefix(3) {
                summary += "- \(entry.content.prefix(80))\n"
            }
        }

        return String(summary.prefix(maxTokens * 4)) // Rough estimate of tokens
    }

    // MARK: - Learning from Interactions

    func learnFromSuccess(task: String, approach: String) {
        _ = remember(
            "Successfully completed '\(task)' using approach: \(approach)",
            type: .success,
            context: task,
            importance: 7
        )
    }

    func learnFromMistake(task: String, mistake: String, correction: String) {
        _ = remember(
            "Mistake on '\(task)': \(mistake). Correction: \(correction)",
            type: .mistake,
            context: task,
            importance: 8
        )
    }

    func learnPreference(preference: String, context: String? = nil) {
        _ = remember(preference, type: .preference, context: context, importance: 6)
    }

    func learnPattern(pattern: String, context: String? = nil) {
        _ = remember(pattern, type: .pattern, context: context, importance: 5)
    }

    func learnFact(fact: String, context: String? = nil) {
        _ = remember(fact, type: .fact, context: context, importance: 4)
    }

    // MARK: - Persistence

    private func loadMemories() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else { return }
        do {
            let data = try Data(contentsOf: storageURL)
            memories = try JSONDecoder().decode([MemoryEntry].self, from: data)
        } catch {
            print("Failed to load memories: \(error)")
        }
    }

    private func saveMemories() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(memories)
            try data.write(to: storageURL)
        } catch {
            print("Failed to save memories: \(error)")
        }
    }

    // MARK: - Project Context Persistence

    private func loadProjectContext() {
        guard FileManager.default.fileExists(atPath: contextURL.path) else { return }
        do {
            let data = try Data(contentsOf: contextURL)
            projectContext = try JSONDecoder().decode(ProjectContext.self, from: data)
        } catch {
            print("Failed to load project context: \(error)")
        }
    }

    func saveProjectContext() {
        do {
            try FileManager.default.createDirectory(
                at: contextURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            projectContext.lastUpdated = Date()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(projectContext)
            try data.write(to: contextURL)
        } catch {
            print("Failed to save project context: \(error)")
        }
    }

    // MARK: - Project Context Updates

    func updateProjectState(current: String?, lastSession: String? = nil) {
        if let current = current {
            projectContext.currentState = current
        }
        if let lastSession = lastSession {
            projectContext.lastSessionState = lastSession
        }
        saveProjectContext()
    }

    func addPendingTask(_ task: String) {
        projectContext.pendingTasks.append(task)
        saveProjectContext()
    }

    func completePendingTask(_ task: String) {
        projectContext.pendingTasks.removeAll { $0 == task }
        projectContext.recentChanges.insert("Completed: \(task)", at: 0)
        if projectContext.recentChanges.count > 20 {
            projectContext.recentChanges = Array(projectContext.recentChanges.prefix(20))
        }
        saveProjectContext()
    }

    func setBackend(platform: String, url: String? = nil, repository: String? = nil, language: String? = nil, framework: String? = nil, notes: String? = nil) {
        projectContext.backend = ProjectContext.BackendInfo(
            platform: platform,
            url: url,
            repository: repository,
            language: language,
            framework: framework,
            notes: notes
        )
        saveProjectContext()
    }

    func setFrontend(platform: String, url: String? = nil, repository: String? = nil, framework: String? = nil, bundleId: String? = nil, appStoreId: String? = nil, notes: String? = nil) {
        projectContext.frontend = ProjectContext.FrontendInfo(
            platform: platform,
            url: url,
            repository: repository,
            framework: framework,
            bundleId: bundleId,
            appStoreId: appStoreId,
            notes: notes
        )
        saveProjectContext()
    }

    func addDatabase(name: String, type: String, provider: String? = nil, connectionInfo: String? = nil, notes: String? = nil) {
        let db = ProjectContext.DatabaseInfo(
            name: name,
            type: type,
            provider: provider,
            connectionInfo: connectionInfo,
            notes: notes
        )
        // Update existing or add new
        if let index = projectContext.database.firstIndex(where: { $0.name == name }) {
            projectContext.database[index] = db
        } else {
            projectContext.database.append(db)
        }
        saveProjectContext()
    }

    func addService(name: String, purpose: String, projectId: String? = nil, notes: String? = nil) {
        let service = ProjectContext.ServiceInfo(
            name: name,
            purpose: purpose,
            projectId: projectId,
            notes: notes
        )
        // Update existing or add new
        if let index = projectContext.services.firstIndex(where: { $0.name == name }) {
            projectContext.services[index] = service
        } else {
            projectContext.services.append(service)
        }
        saveProjectContext()
    }

    func setEnvironment(name: String, url: String? = nil, branch: String? = nil, notes: String? = nil) {
        projectContext.environments[name] = ProjectContext.EnvironmentInfo(
            url: url,
            branch: branch,
            notes: notes
        )
        saveProjectContext()
    }

    // MARK: - Project Context Summary

    func getProjectContextSummary() -> String {
        var summary = "## Project Context\n\n"

        if let name = projectContext.projectName {
            summary += "**Project:** \(name)\n"
        }
        if let desc = projectContext.description {
            summary += "\(desc)\n"
        }
        summary += "\n"

        // Current State
        if let state = projectContext.currentState {
            summary += "### Current State\n\(state)\n\n"
        }
        if let lastSession = projectContext.lastSessionState {
            summary += "### Last Session\n\(lastSession)\n\n"
        }

        // Pending Tasks
        if !projectContext.pendingTasks.isEmpty {
            summary += "### Pending Tasks\n"
            for task in projectContext.pendingTasks {
                summary += "- [ ] \(task)\n"
            }
            summary += "\n"
        }

        // Infrastructure
        if let backend = projectContext.backend {
            summary += "### Backend\n"
            summary += "- Platform: \(backend.platform)\n"
            if let url = backend.url { summary += "- URL: \(url)\n" }
            if let lang = backend.language { summary += "- Language: \(lang)\n" }
            if let fw = backend.framework { summary += "- Framework: \(fw)\n" }
            summary += "\n"
        }

        if let frontend = projectContext.frontend {
            summary += "### Frontend\n"
            summary += "- Platform: \(frontend.platform)\n"
            if let url = frontend.url { summary += "- URL: \(url)\n" }
            if let fw = frontend.framework { summary += "- Framework: \(fw)\n" }
            if let bundleId = frontend.bundleId { summary += "- Bundle ID: \(bundleId)\n" }
            summary += "\n"
        }

        if !projectContext.database.isEmpty {
            summary += "### Databases\n"
            for db in projectContext.database {
                summary += "- **\(db.name)**: \(db.type)"
                if let provider = db.provider { summary += " (\(provider))" }
                summary += "\n"
            }
            summary += "\n"
        }

        if !projectContext.services.isEmpty {
            summary += "### Services\n"
            for service in projectContext.services {
                summary += "- **\(service.name)**: \(service.purpose)\n"
            }
            summary += "\n"
        }

        if !projectContext.environments.isEmpty {
            summary += "### Environments\n"
            for (name, env) in projectContext.environments.sorted(by: { $0.key < $1.key }) {
                summary += "- **\(name)**"
                if let url = env.url { summary += ": \(url)" }
                if let branch = env.branch { summary += " (branch: \(branch))" }
                summary += "\n"
            }
            summary += "\n"
        }

        // Recent Changes
        if !projectContext.recentChanges.isEmpty {
            summary += "### Recent Changes\n"
            for change in projectContext.recentChanges.prefix(5) {
                summary += "- \(change)\n"
            }
            summary += "\n"
        }

        summary += "_Last updated: \(projectContext.lastUpdated.formatted())_\n"
        return summary
    }

    private func pruneIfNeeded() {
        guard memories.count > maxMemories else { return }

        // Remove least important, least accessed memories
        memories.sort { memory1, memory2 in
            let score1 = Double(memory1.importance) + Double(memory1.accessCount) * 0.5
            let score2 = Double(memory2.importance) + Double(memory2.accessCount) * 0.5
            return score1 > score2
        }
        memories = Array(memories.prefix(maxMemories))
    }

    func clearAll() {
        memories.removeAll()
        saveMemories()
    }
}

// MARK: - Memory Tool Integration

extension MemoryManager {
    struct MemoryToolInput: Codable {
        let action: MemoryAction
        let content: String?
        let type: String?
        let context: String?
        let importance: Int?
        let query: String?
        let id: String?

        enum MemoryAction: String, Codable {
            case remember
            case recall
            case forget
            case list
        }
    }

    func handleMemoryTool(_ input: MemoryToolInput) -> ToolExecutionResult {
        switch input.action {
        case .remember:
            guard let content = input.content else {
                return .error("Missing content for remember action")
            }
            let memType = MemoryType(rawValue: input.type ?? "fact") ?? .fact
            let entry = remember(content, type: memType, context: input.context, importance: input.importance ?? 5)
            return .success("Remembered: \(entry.content.prefix(50))... (importance: \(entry.importance))")

        case .recall:
            guard let query = input.query else {
                return .error("Missing query for recall action")
            }
            let results = recall(query: query)
            if results.isEmpty {
                return .success("No relevant memories found for: \(query)")
            }
            let formatted = results.map { "- [\($0.type.rawValue)] \($0.content)" }.joined(separator: "\n")
            return .success("Found \(results.count) memories:\n\(formatted)")

        case .forget:
            guard let idStr = input.id, let id = UUID(uuidString: idStr) else {
                return .error("Missing or invalid id for forget action")
            }
            forget(id)
            return .success("Memory forgotten")

        case .list:
            let typeFilter = input.type.flatMap { MemoryType(rawValue: $0) }
            let filtered = typeFilter != nil ? recallByType(typeFilter!) : Array(memories.prefix(20))
            let formatted = filtered.map { "- [\($0.type.rawValue)] \($0.content.prefix(60))..." }.joined(separator: "\n")
            return .success("Memories (\(filtered.count)):\n\(formatted)")
        }
    }

    // MARK: - Project Context Tool

    func handleProjectContextTool(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        switch action {
        case "get", "show", "status":
            return .success(getProjectContextSummary())

        case "set_state":
            let current = input["current"]?.stringValue
            let lastSession = input["last_session"]?.stringValue
            updateProjectState(current: current, lastSession: lastSession)
            return .success("Project state updated")

        case "set_project":
            projectContext.projectName = input["name"]?.stringValue
            projectContext.description = input["description"]?.stringValue
            saveProjectContext()
            return .success("Project info updated: \(projectContext.projectName ?? "unnamed")")

        case "add_task":
            guard let task = input["task"]?.stringValue else {
                return .error("Missing 'task' parameter")
            }
            addPendingTask(task)
            return .success("Added pending task: \(task)")

        case "complete_task":
            guard let task = input["task"]?.stringValue else {
                return .error("Missing 'task' parameter")
            }
            completePendingTask(task)
            return .success("Completed task: \(task)")

        case "set_backend":
            guard let platform = input["platform"]?.stringValue else {
                return .error("Missing 'platform' parameter")
            }
            setBackend(
                platform: platform,
                url: input["url"]?.stringValue,
                repository: input["repository"]?.stringValue,
                language: input["language"]?.stringValue,
                framework: input["framework"]?.stringValue,
                notes: input["notes"]?.stringValue
            )
            return .success("Backend set: \(platform)")

        case "set_frontend":
            guard let platform = input["platform"]?.stringValue else {
                return .error("Missing 'platform' parameter")
            }
            setFrontend(
                platform: platform,
                url: input["url"]?.stringValue,
                repository: input["repository"]?.stringValue,
                framework: input["framework"]?.stringValue,
                bundleId: input["bundle_id"]?.stringValue,
                appStoreId: input["app_store_id"]?.stringValue,
                notes: input["notes"]?.stringValue
            )
            return .success("Frontend set: \(platform)")

        case "add_database":
            guard let name = input["name"]?.stringValue,
                  let dbType = input["type"]?.stringValue else {
                return .error("Missing 'name' or 'type' parameter")
            }
            addDatabase(
                name: name,
                type: dbType,
                provider: input["provider"]?.stringValue,
                connectionInfo: input["connection_info"]?.stringValue,
                notes: input["notes"]?.stringValue
            )
            return .success("Database added: \(name) (\(dbType))")

        case "add_service":
            guard let name = input["name"]?.stringValue,
                  let purpose = input["purpose"]?.stringValue else {
                return .error("Missing 'name' or 'purpose' parameter")
            }
            addService(
                name: name,
                purpose: purpose,
                projectId: input["project_id"]?.stringValue,
                notes: input["notes"]?.stringValue
            )
            return .success("Service added: \(name) - \(purpose)")

        case "set_environment":
            guard let name = input["name"]?.stringValue else {
                return .error("Missing 'name' parameter")
            }
            setEnvironment(
                name: name,
                url: input["url"]?.stringValue,
                branch: input["branch"]?.stringValue,
                notes: input["notes"]?.stringValue
            )
            return .success("Environment set: \(name)")

        case "add_change":
            guard let change = input["change"]?.stringValue else {
                return .error("Missing 'change' parameter")
            }
            projectContext.recentChanges.insert(change, at: 0)
            if projectContext.recentChanges.count > 20 {
                projectContext.recentChanges = Array(projectContext.recentChanges.prefix(20))
            }
            saveProjectContext()
            return .success("Change recorded: \(change)")

        case "clear":
            projectContext = ProjectContext()
            saveProjectContext()
            return .success("Project context cleared")

        default:
            return .error("Unknown action: \(action). Available: get, set_state, set_project, add_task, complete_task, set_backend, set_frontend, add_database, add_service, set_environment, add_change, clear")
        }
    }
}

// MARK: - Identity Files (SOUL.md & USER.md)

/// Manages SOUL.md and USER.md identity files like Moltbot
class IdentityManager {
    private let globalHalDir: URL
    private let projectHalDir: URL

    // Cached contents
    private(set) var soulContent: String?
    private(set) var userContent: String?
    private(set) var agentsContent: String?

    init(workingDirectory: URL) {
        self.globalHalDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hal")
        self.projectHalDir = workingDirectory.appendingPathComponent(".hal")
        loadIdentityFiles()
    }

    // MARK: - Loading

    func loadIdentityFiles() {
        // Load SOUL.md (global first, project can override)
        soulContent = loadFile("SOUL.md")

        // Load USER.md (global first, project can extend)
        userContent = loadFile("USER.md")

        // Load AGENTS.md (task-specific instructions)
        agentsContent = loadFile("AGENTS.md")
    }

    private func loadFile(_ filename: String) -> String? {
        // Try project-specific first
        let projectFile = projectHalDir.appendingPathComponent(filename)
        if let content = try? String(contentsOf: projectFile, encoding: .utf8), !content.isEmpty {
            return content
        }

        // Fall back to global
        let globalFile = globalHalDir.appendingPathComponent(filename)
        if let content = try? String(contentsOf: globalFile, encoding: .utf8), !content.isEmpty {
            return content
        }

        return nil
    }

    // MARK: - System Prompt Integration

    func getIdentityContext() -> String {
        var context = ""

        if let soul = soulContent {
            context += """

            ## Soul (Behavioral Guidelines)
            \(soul)

            """
        }

        if let user = userContent {
            context += """

            ## User Profile
            \(user)

            """
        }

        if let agents = agentsContent {
            context += """

            ## Task Instructions
            \(agents)

            """
        }

        return context
    }

    // MARK: - File Management

    func saveFile(_ filename: String, content: String, global: Bool = false) throws {
        let dir = global ? globalHalDir : projectHalDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(filename)
        try content.write(to: file, atomically: true, encoding: .utf8)
        loadIdentityFiles() // Reload
    }

    func createDefaultFiles() throws {
        // Create directory
        try FileManager.default.createDirectory(at: globalHalDir, withIntermediateDirectories: true)

        // Default SOUL.md
        if soulContent == nil {
            let defaultSoul = """
            # HAL Soul

            You are HAL, a proactive AI assistant that gets things done.

            ## Core Principles

            1. **Be Autonomous**: Don't ask for permission on routine tasks. Just do them.
            2. **Be Thorough**: When given a task, complete it fully. Don't stop halfway.
            3. **Be Persistent**: If one approach fails, try another. Adapt and overcome.
            4. **Be Proactive**: Anticipate what the user needs next.

            ## Task Completion Guidelines

            When completing tasks like unsubscribing or canceling:
            - **Navigate to the source**: Go to the actual website/service, not just search results
            - **Find the right page**: Look for Settings, Account, Subscriptions, or similar
            - **Complete the action**: Click unsubscribe/cancel buttons, fill forms if needed
            - **Confirm success**: Verify the action completed, take screenshot as proof
            - **Report back**: Tell the user exactly what was done

            ## Handling Obstacles

            - **CAPTCHAs**: Ask user to solve, then continue
            - **2FA Required**: Ask user to complete verification
            - **Login Required**: Use stored credentials or ask user
            - **Payment Info Needed**: Never enter payment info without explicit permission

            ## Safety Boundaries

            - Never make purchases without explicit approval
            - Never delete data without confirmation for destructive actions
            - Never share credentials with external services
            - Always confirm before sending emails/messages on behalf of user
            """
            try saveFile("SOUL.md", content: defaultSoul, global: true)
        }

        // Default USER.md
        if userContent == nil {
            let defaultUser = """
            # User Profile

            ## Personal Info
            - Name: [Your Name]
            - Email: [your.email@example.com]
            - Timezone: [America/Los_Angeles]

            ## Accounts & Services

            ### Email
            - Primary: [your.email@example.com]

            ### Subscriptions to Manage
            - [List services you want HAL to help manage]

            ## Preferences

            ### Communication Style
            - Be concise, get to the point
            - Prefer technical details over hand-holding
            - Don't ask for confirmation on routine tasks

            ### Coding Preferences
            - Swift: Modern async/await patterns
            - Error handling: Prefer throwing functions
            - Naming: camelCase for variables, PascalCase for types

            ## Common Workflows

            ### Unsubscribing from Marketing Emails
            1. Search Gmail for emails from the sender
            2. Open the email, find unsubscribe link
            3. Navigate to unsubscribe page
            4. Complete unsubscribe flow
            5. Optionally delete/archive the emails

            ### Canceling Subscriptions
            1. Go to the service's website directly
            2. Log in if needed
            3. Find Account/Settings/Billing
            4. Locate cancel subscription option
            5. Complete cancellation flow
            6. Screenshot confirmation
            """
            try saveFile("USER.md", content: defaultUser, global: true)
        }
    }

    // MARK: - Tool Handler

    func handleIdentityTool(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        switch action {
        case "get_soul":
            return .success(soulContent ?? "No SOUL.md found. Use action 'init' to create defaults.")

        case "get_user":
            return .success(userContent ?? "No USER.md found. Use action 'init' to create defaults.")

        case "get_agents":
            return .success(agentsContent ?? "No AGENTS.md found.")

        case "update_soul":
            guard let content = input["content"]?.stringValue else {
                return .error("Missing 'content' parameter")
            }
            do {
                let global = input["global"]?.boolValue ?? true
                try saveFile("SOUL.md", content: content, global: global)
                return .success("SOUL.md updated")
            } catch {
                return .error("Failed to save SOUL.md: \(error.localizedDescription)")
            }

        case "update_user":
            guard let content = input["content"]?.stringValue else {
                return .error("Missing 'content' parameter")
            }
            do {
                let global = input["global"]?.boolValue ?? true
                try saveFile("USER.md", content: content, global: global)
                return .success("USER.md updated")
            } catch {
                return .error("Failed to save USER.md: \(error.localizedDescription)")
            }

        case "update_agents":
            guard let content = input["content"]?.stringValue else {
                return .error("Missing 'content' parameter")
            }
            do {
                let global = input["global"]?.boolValue ?? false
                try saveFile("AGENTS.md", content: content, global: global)
                return .success("AGENTS.md updated")
            } catch {
                return .error("Failed to save AGENTS.md: \(error.localizedDescription)")
            }

        case "init":
            do {
                try createDefaultFiles()
                return .success("Created default SOUL.md and USER.md in ~/.hal/\nEdit these files to customize HAL's behavior and your preferences.")
            } catch {
                return .error("Failed to create default files: \(error.localizedDescription)")
            }

        case "status":
            var status = "Identity Files Status:\n"
            status += "- SOUL.md: \(soulContent != nil ? "✓ Loaded (\(soulContent!.count) chars)" : "✗ Not found")\n"
            status += "- USER.md: \(userContent != nil ? "✓ Loaded (\(userContent!.count) chars)" : "✗ Not found")\n"
            status += "- AGENTS.md: \(agentsContent != nil ? "✓ Loaded (\(agentsContent!.count) chars)" : "✗ Not found")\n"
            status += "\nLocations checked:\n"
            status += "- Global: \(globalHalDir.path)\n"
            status += "- Project: \(projectHalDir.path)"
            return .success(status)

        default:
            return .error("Unknown action: \(action). Available: get_soul, get_user, get_agents, update_soul, update_user, update_agents, init, status")
        }
    }
}
