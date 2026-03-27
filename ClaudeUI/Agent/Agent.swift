import Foundation
import Combine

private func halLog(_ message: String) {
    print("[HAL] \(message)")
    let logFile = URL(fileURLWithPath: "/tmp/hal_debug.log")
    let timestamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(timestamp)] \(message)\n"
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: logFile.path) {
            if let handle = try? FileHandle(forWritingTo: logFile) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: logFile)
        }
    }
}

/// Main agent class that orchestrates planning, memory, skills, and tool execution
@MainActor
class Agent: ObservableObject {
    // MARK: - Published State

    @Published var isProcessing = false
    @Published var currentPhase: AgentPhase = .idle
    @Published var currentToolCall: String?
    @Published var totalCost: Double = 0.0
    @Published var currentPlan: Plan?
    @Published var compactionCount: Int = 0
    @Published var selectedProvider: AIProvider = .gemini
    @Published var selectedModel: ClaudeModel = .sonnet
    @Published var selectedGeminiModel: GeminiModel = .pro3

    // Context window tracking
    @Published var contextTokensUsed: Int = 0
    @Published var contextTokensMax: Int = 200_000  // Claude's context window

    var contextUsagePercent: Double {
        guard contextTokensMax > 0 else { return 0 }
        return Double(contextTokensUsed) / Double(contextTokensMax) * 100
    }

    var contextWarningLevel: ContextWarning {
        let percent = contextUsagePercent
        if percent >= 90 { return .critical }
        if percent >= 75 { return .high }
        if percent >= 50 { return .medium }
        return .low
    }

    enum ContextWarning {
        case low, medium, high, critical

        var color: String {
            switch self {
            case .low: return "green"
            case .medium: return "yellow"
            case .high: return "orange"
            case .critical: return "red"
            }
        }
    }

    // MARK: - Delegate Mode
    @Published var delegateMode: Bool = false

    /// Tools allowed in delegate mode — coordination/planning only, no direct implementation
    static let delegateModeAllowedTools: Set<String> = [
        "read_file", "glob", "grep", "delegate", "text_message", "calendar",
        "subagent", "specialized_agent", "todo_write", "learn_rule",
        "schedule", "pending", "manage_agents"
    ]

    // MARK: - Meta Watcher
    @Published var watcherEnabled: Bool = true
    @Published var watcherOutputs: [WatcherOutput] = []
    @Published var isWatcherRunning: Bool = false

    struct WatcherOutput: Identifiable {
        let id = UUID()
        let timestamp: Date
        let status: WatcherStatus
        let message: String
        let suggestion: String?
        let shouldLearn: Bool
        let learnContent: String?
    }

    enum WatcherStatus: String {
        case ok = "✓"
        case warning = "⚠️"
        case error = "❌"
        case learning = "📝"
        case correction = "🔄"
    }

    /// Update context token estimate based on conversation history
    private func updateContextUsage() {
        guard let compactor = contextCompactor else {
            // Rough estimate: ~4 chars per token
            let totalChars = conversationHistory.reduce(0) { total, msg in
                if let content = msg["content"] as? String {
                    return total + content.count
                } else if let contentArray = msg["content"] as? [[String: Any]] {
                    return total + contentArray.reduce(0) { subtotal, item in
                        if let text = item["text"] as? String {
                            return subtotal + text.count
                        }
                        return subtotal + 100 // estimate for tool calls
                    }
                }
                return total
            }
            contextTokensUsed = totalChars / 4
            return
        }

        // Use compactor's token estimation
        let messageTokens = compactor.estimateTokens(for: conversationHistory)
        let systemTokens = compactor.estimateTokens(buildSystemPrompt())
        contextTokensUsed = messageTokens + systemTokens
    }

    // MARK: - Meta Watcher Logic

    /// Run the meta watcher to analyze the last exchange
    private func runMetaWatcher() async {
        guard watcherEnabled else { return }
        guard conversationHistory.count >= 2 else { return }

        isWatcherRunning = true
        defer { isWatcherRunning = false }

        // Build a meaningful summary: user's original request + tool chain + final response
        var historyText = ""

        // 1. Find the last user message (their actual request)
        var lastUserMessage = ""
        for msg in conversationHistory.reversed() {
            let role = msg["role"] as? String ?? ""
            if role == "user" {
                if let content = msg["content"] as? String {
                    lastUserMessage = String(content.prefix(1000))
                    break
                } else if let contentArray = msg["content"] as? [[String: Any]] {
                    // Skip tool_result messages — find actual user text
                    let hasToolResult = contentArray.contains { ($0["type"] as? String) == "tool_result" }
                    if !hasToolResult, let text = contentArray.first?["text"] as? String {
                        lastUserMessage = String(text.prefix(1000))
                        break
                    }
                }
            }
        }
        historyText += "[USER REQUEST]: \(lastUserMessage)\n\n"

        // 2. Summarize the tool chain (what tools were called, in order)
        var toolChain: [String] = []
        for msg in conversationHistory {
            if let contentArray = msg["content"] as? [[String: Any]] {
                for item in contentArray {
                    if item["type"] as? String == "tool_use",
                       let name = item["name"] as? String {
                        let input = item["input"] as? [String: Any]
                        let brief: String
                        if let action = input?["action"] as? String {
                            brief = "\(name)(\(action))"
                        } else if let url = input?["url"] as? String {
                            brief = "\(name)(\(url.prefix(60)))"
                        } else if let cmd = input?["command"] as? String {
                            brief = "\(name)(\(cmd.prefix(60)))"
                        } else {
                            brief = name
                        }
                        toolChain.append(brief)
                    }
                }
            }
        }
        if !toolChain.isEmpty {
            historyText += "[TOOL CHAIN (\(toolChain.count) calls)]: \(toolChain.suffix(20).joined(separator: " → "))\n\n"
        }

        // 3. Get the last assistant text response (the final answer)
        for msg in conversationHistory.reversed() {
            let role = msg["role"] as? String ?? ""
            if role == "assistant" {
                if let contentArray = msg["content"] as? [[String: Any]] {
                    for item in contentArray {
                        if let text = item["text"] as? String, !text.isEmpty {
                            historyText += "[LAST RESPONSE]: \(text.prefix(1500))\n\n"
                            break
                        }
                    }
                }
                break
            }
        }

        let watcherPrompt = """
        You are a quality reviewer for an AI assistant called HAL. You see what the user asked, what tools were used, and what the final response was.

        ---
        \(historyText)
        ---

        Respond in JSON format ONLY:
        {
            "status": "ok" | "warning" | "error" | "learning",
            "message": "Brief observation (1 sentence max)",
            "suggestion": "Actionable suggestion if needed, null if ok",
            "shouldLearn": true/false,
            "learnType": "rule" | "pattern" | "mistake" | null,
            "learnTitle": "Title if shouldLearn, null otherwise",
            "learnContent": "Content if shouldLearn, null otherwise"
        }

        IMPORTANT: Only flag real issues. Things to check:
        - Did the response actually answer the user's question?
        - Did the agent use way too many tool calls for a simple task?
        - Did it go in circles or repeat the same action?
        - Did it miss the user's actual intent?
        - Did it fail to delegate when it should have?

        If the task was completed reasonably well, return {"status": "ok", "message": "Task completed.", "suggestion": null, "shouldLearn": false}.
        Do NOT nitpick. Do NOT give generic feedback like "good job" or "could improve efficiency." Only flag concrete problems.
        """

        do {
            // Use a fast model for the watcher (Haiku equivalent)
            let response = try await callWatcherAPI(watcherPrompt)

            // Parse the JSON response
            if let jsonStart = response.firstIndex(of: "{"),
               let jsonEnd = response.lastIndex(of: "}") {
                let jsonString = String(response[jsonStart...jsonEnd])
                if let data = jsonString.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {

                    let status: WatcherStatus
                    switch json["status"] as? String {
                    case "warning": status = .warning
                    case "error": status = .error
                    case "learning": status = .learning
                    default: status = .ok
                    }

                    let output = WatcherOutput(
                        timestamp: Date(),
                        status: status,
                        message: json["message"] as? String ?? "No observation",
                        suggestion: json["suggestion"] as? String,
                        shouldLearn: json["shouldLearn"] as? Bool ?? false,
                        learnContent: json["learnContent"] as? String
                    )

                    await MainActor.run {
                        watcherOutputs.append(output)
                        // Keep only last 20 outputs
                        if watcherOutputs.count > 20 {
                            watcherOutputs.removeFirst()
                        }
                    }

                    // If watcher suggests learning, trigger the learn_rule tool
                    if output.shouldLearn,
                       let learnType = json["learnType"] as? String,
                       let learnTitle = json["learnTitle"] as? String,
                       let learnContent = json["learnContent"] as? String {

                        let learnInput: [String: JSONValue] = [
                            "type": .string(learnType),
                            "title": .string(learnTitle),
                            "content": .string(learnContent),
                            "context": .string("Auto-learned by Meta Watcher")
                        ]
                        _ = await toolRegistry.execute("learn_rule", input: learnInput)

                        await MainActor.run {
                            let learnOutput = WatcherOutput(
                                timestamp: Date(),
                                status: .learning,
                                message: "Auto-learned: \(learnTitle)",
                                suggestion: nil,
                                shouldLearn: false,
                                learnContent: learnContent
                            )
                            watcherOutputs.append(learnOutput)
                        }
                    }

                    // If there's a correction suggestion, inject it
                    if status == .warning || status == .error,
                       let suggestion = output.suggestion {
                        eventPublisher.send(.thinking("🔍 Watcher: \(suggestion)"))
                    }
                }
            }
        } catch {
            // Silently fail - watcher shouldn't interrupt main flow
            print("[Watcher] Error: \(error.localizedDescription)")
        }
    }

    /// Call a fast model for watcher duties
    private func callWatcherAPI(_ prompt: String) async throws -> String {
        // Use Claude Haiku for watching (fast and cheap)
        // For now, use the current provider's fast model
        if selectedProvider == .claude {
            return try await callClaudeForReview(prompt)
        } else {
            return try await callGeminiForReview(prompt)
        }
    }

    // MARK: - Event Publisher

    let eventPublisher = PassthroughSubject<AgentEvent, Never>()

    // MARK: - Core Components

    let planManager: PlanManager
    let memoryManager: MemoryManager
    let identityManager: IdentityManager
    let toolRegistry: ToolRegistry
    let skillLoader: SkillLoader

    // MARK: - Autonomous Components

    let processManager: ProcessManager
    let taskScheduler: TaskScheduler
    let subagentRegistry: SubagentRegistry
    private let pendingStore = PendingStore()
    private var contextCompactor: ContextCompactor?
    private var sessionPersistence: SessionPersistence?

    // MARK: - Configuration

    let config: AgentConfig
    let workingDirectory: URL
    private let apiKey: String
    private let geminiApiKey: String
    let sessionId: UUID

    // MARK: - Conversation State

    private var conversationHistory: [[String: Any]] = []
    private var subagentTasks: [SubagentTask] = []

    // MARK: - Cancellation Support

    private var currentTask: Task<Void, Never>?
    private var shouldStop = false

    // MARK: - Session Restoration (pending until view subscribes)

    private var pendingRestoredMessages: [RestoredMessage]?

    // MARK: - Initialization

    init(workingDirectory: URL, config: AgentConfig = .default, sessionId: UUID? = nil) {
        // Log immediately at start of init
        let logLine = "[AGENT-INIT-START] \(workingDirectory.path)\n"
        if let data = logLine.data(using: .utf8) {
            let logFile = URL(fileURLWithPath: "/tmp/hal_debug.log")
            if let handle = try? FileHandle(forWritingTo: logFile) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        }

        self.workingDirectory = workingDirectory
        self.config = config

        // Initialize autonomous components first (needed by ToolRegistry)
        self.processManager = ProcessManager()
        self.taskScheduler = TaskScheduler(workingDirectory: workingDirectory)
        self.subagentRegistry = SubagentRegistry(workingDirectory: workingDirectory)

        // Initialize core components
        self.planManager = PlanManager(workingDirectory: workingDirectory)
        self.memoryManager = MemoryManager(workingDirectory: workingDirectory)
        self.identityManager = IdentityManager(workingDirectory: workingDirectory)
        self.toolRegistry = ToolRegistry(workingDirectory: workingDirectory, processManager: processManager)
        self.skillLoader = SkillLoader(workingDirectory: workingDirectory)

        // Load Anthropic API key
        if let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] {
            self.apiKey = key
            halLog("Anthropic API key loaded from environment")
        } else if let key = Self.loadAPIKeyFromKeychain() {
            self.apiKey = key
            halLog("Anthropic API key loaded from keychain")
        } else {
            self.apiKey = ""
            halLog("No Anthropic API key found!")
        }

        // Load Gemini API key
        if let key = ProcessInfo.processInfo.environment["GEMINI_API_KEY"] {
            self.geminiApiKey = key
            halLog("Gemini API key loaded from environment")
        } else if let key = Self.loadGeminiKeyFromKeychain() {
            self.geminiApiKey = key
            halLog("Gemini API key loaded from keychain")
        } else {
            self.geminiApiKey = ""
            halLog("No Gemini API key found")
        }

        halLog("Agent init for: \(workingDirectory.path), apiKey empty: \(apiKey.isEmpty), geminiKey empty: \(geminiApiKey.isEmpty)")

        // Find or create session for this working directory
        if !apiKey.isEmpty {
            let (persistence, resolvedSessionId, isExisting) = SessionPersistence.forWorkingDirectory(workingDirectory)
            self.sessionId = sessionId ?? resolvedSessionId
            self.sessionPersistence = persistence
            self.contextCompactor = ContextCompactor(apiKey: apiKey, geminiApiKey: geminiApiKey, model: config.model)

            // Restore if existing session found
            if isExisting {
                restoreSession()
            }
        } else {
            self.sessionId = sessionId ?? UUID()
        }

        // Set up scheduler trigger handler
        taskScheduler.setTriggerHandler { [weak self] task in
            Task { @MainActor in
                self?.handleScheduledTask(task)
            }
        }

        // Set up subagent completion handler
        subagentRegistry.setCompletionHandler { [weak self] run in
            self?.handleSubagentCompletion(run)
        }

        // Register all tools
        registerMetaTools()
        registerAutonomousTools()
    }

    // MARK: - Session Recovery

    private func restoreSession() {
        halLog("restoreSession called")
        guard let persistence = sessionPersistence else {
            halLog("No session persistence available")
            return
        }

        let transcript = persistence.loadTranscript()
        halLog("Loaded \(transcript.count) messages from transcript")
        if !transcript.isEmpty {
            conversationHistory = persistence.convertToAPIFormat(transcript)

            // Convert transcript to RestoredMessage format for UI display
            var restoredMessages: [RestoredMessage] = []
            for message in transcript {
                let role = message.role
                switch message.content {
                case .text(let text):
                    restoredMessages.append(RestoredMessage(
                        role: role,
                        content: text,
                        isToolCall: false,
                        toolName: nil
                    ))
                case .blocks(let blocks):
                    for block in blocks {
                        if block.type == "text", let text = block.text {
                            restoredMessages.append(RestoredMessage(
                                role: role,
                                content: text,
                                isToolCall: false,
                                toolName: nil
                            ))
                        } else if block.type == "tool_use", let name = block.name {
                            restoredMessages.append(RestoredMessage(
                                role: role,
                                content: "Tool: \(name)",
                                isToolCall: true,
                                toolName: name
                            ))
                        } else if block.type == "tool_result", let content = block.content {
                            let truncated = content.count > 200 ? String(content.prefix(200)) + "..." : content
                            restoredMessages.append(RestoredMessage(
                                role: role,
                                content: truncated,
                                isToolCall: true,
                                toolName: nil
                            ))
                        }
                    }
                }
            }

            // Store for later - view will request when ready
            pendingRestoredMessages = restoredMessages
            halLog("Stored \(restoredMessages.count) messages pending for UI")
        }
    }

    /// Called by the view to get restored messages directly (not via event publisher)
    func getRestoredMessages() -> [RestoredMessage] {
        halLog("getRestoredMessages called, pending: \(pendingRestoredMessages?.count ?? 0)")
        let messages = pendingRestoredMessages ?? []
        pendingRestoredMessages = nil
        return messages
    }

    // MARK: - Scheduled Task Handler

    private func handleScheduledTask(_ task: TaskScheduler.ScheduledTask) {
        eventPublisher.send(.thinking("Scheduled task triggered: \(task.title)"))

        // Run the scheduled message through the agent
        Task {
            await run(task.message)
        }
    }

    // MARK: - Subagent Completion Handler

    private func handleSubagentCompletion(_ run: SubagentRegistry.SubagentRun) {
        if run.status == .completed {
            eventPublisher.send(.subagentCompleted(run.id.uuidString, run.result ?? ""))
        } else if run.status == .failed {
            eventPublisher.send(.error("Subagent failed: \(run.error ?? "Unknown error")"))
        }
    }

    // MARK: - Main Entry Point

    func run(_ userMessage: String) async {
        guard !apiKey.isEmpty else {
            eventPublisher.send(.error("No API key configured"))
            return
        }

        // Reset cancellation state
        shouldStop = false

        isProcessing = true
        currentPhase = .understanding
        eventPublisher.send(.started)

        // Add user message to history
        conversationHistory.append([
            "role": "user",
            "content": userMessage
        ])

        // Persist the message
        sessionPersistence?.appendMessage([["type": "text", "text": userMessage]], role: "user")

        // Check if compaction needed before running
        await compactIfNeeded()

        // Run with planning mode check (or direct if disabled)
        if !shouldStop {
            if config.enablePlanning {
                await runWithPlanningMode(userMessage)
            } else {
                await runAgentLoop()
            }
        }

        isProcessing = false
        currentPhase = .idle
        currentToolCall = nil
    }

    /// Stop the current operation
    func stop() {
        shouldStop = true
        currentTask?.cancel()
        eventPublisher.send(.thinking("Stopped by user"))

        // Reset state
        isProcessing = false
        currentPhase = .idle
        currentToolCall = nil
    }

    // MARK: - Planning Mode

    /// Quick classifier to determine if a prompt needs planning mode
    private func shouldEnterPlanningMode(_ userMessage: String) async -> Bool {
        guard config.enablePlanning else { return false }

        let classifierPrompt = """
        You are a task classifier. Analyze this user request and determine if it requires planning mode.

        REQUIRES PLANNING (respond "PLAN"):
        - Multi-step tasks (more than 2-3 steps)
        - Code changes across multiple files
        - Tasks with ambiguous requirements needing clarification
        - Architectural decisions
        - Refactoring or significant code modifications
        - Feature implementations
        - Bug fixes that need investigation

        DOES NOT REQUIRE PLANNING (respond "DIRECT"):
        - Simple questions about code
        - Single file reads or searches
        - Quick explanations
        - Trivial one-line fixes
        - Status checks or listing tasks
        - Continuing an already-planned task

        User request: "\(userMessage)"

        Respond with ONLY "PLAN" or "DIRECT" - nothing else.
        """

        do {
            let response = try await quickClassify(classifierPrompt)
            let needsPlan = response.uppercased().contains("PLAN")
            return needsPlan
        } catch {
            // On error, default to not requiring planning
            return false
        }
    }

    /// Create a detailed plan for a complex task
    private func createPlan(_ userMessage: String) async -> String? {
        eventPublisher.send(.thinking("Creating execution plan..."))

        let plannerPrompt = """
        Create a detailed execution plan for this task. Be specific about:

        1. **Understanding**: What is being requested? Any ambiguities?
        2. **Files to examine**: Which files need to be read first?
        3. **Steps**: Numbered list of concrete actions
        4. **Risks**: What could go wrong?
        5. **Success criteria**: How do we know we're done?

        Keep the plan concise but complete. Focus on WHAT to do, not HOW (the execution will figure that out).

        Task: "\(userMessage)"

        Respond with a structured plan.
        """

        do {
            let plan = try await quickClassify(plannerPrompt)
            return plan
        } catch {
            eventPublisher.send(.error("Failed to create plan: \(error.localizedDescription)"))
            return nil
        }
    }

    /// Quick API call for classification/planning (no tools, no streaming)
    private func quickClassify(_ prompt: String) async throws -> String {
        if selectedProvider == .claude {
            return try await callClaudeForReview(prompt)
        } else {
            return try await callGeminiForReview(prompt)
        }
    }

    /// Run planning mode flow: classify -> plan -> second opinion -> execute
    private func runWithPlanningMode(_ userMessage: String) async {
        // Step 1: Check if planning is needed
        eventPublisher.send(.thinking("Analyzing request complexity..."))
        let needsPlan = await shouldEnterPlanningMode(userMessage)

        if !needsPlan {
            eventPublisher.send(.thinking("Direct execution mode"))
            await runAgentLoop()
            return
        }

        // Step 2: Create a plan
        eventPublisher.send(.thinking("Complex task detected - entering planning mode"))
        guard let plan = await createPlan(userMessage) else {
            // Fall back to direct execution if planning fails
            await runAgentLoop()
            return
        }

        // Emit the plan
        eventPublisher.send(.response("📋 **Execution Plan:**\n\n\(plan)"))

        // Add plan to conversation so the agent knows what to do
        conversationHistory.append([
            "role": "assistant",
            "content": "I've created this execution plan:\n\n\(plan)"
        ])

        // Step 3: Get second opinion from the other model
        eventPublisher.send(.thinking("Getting second opinion on plan..."))
        let otherProvider = selectedProvider == .claude ? "Gemini" : "Claude"
        let review = await getSecondOpinion(on: plan)

        // Show the review
        eventPublisher.send(.response("🔍 **\(otherProvider) Review:**\n\n\(review)"))

        // Step 4: Inject the feedback and execute
        let feedbackMessage = """
        The plan above has been reviewed by \(otherProvider). Here's their feedback:

        \(review)

        Now execute the plan, incorporating any valid feedback. If you disagree with any suggestions, briefly note why then proceed. Start with step 1.
        """

        conversationHistory.append([
            "role": "user",
            "content": feedbackMessage
        ])

        // Step 5: Execute the plan
        eventPublisher.send(.thinking("Executing plan..."))
        currentPhase = .executing
        await runAgentLoop()
    }

    // MARK: - Context Compaction

    private func compactIfNeeded() async {
        guard let compactor = contextCompactor else { return }

        let systemPromptTokens = compactor.estimateTokens(buildSystemPrompt())

        if compactor.needsCompaction(messages: conversationHistory, systemPromptTokens: systemPromptTokens) {
            eventPublisher.send(.thinking("Compacting conversation history..."))

            do {
                let result = try await compactor.compact(messages: conversationHistory)
                conversationHistory = result.compactedMessages
                compactionCount += 1

                let savings = Int((1.0 - result.compressionRatio) * 100)
                eventPublisher.send(.thinking("Compacted: \(result.messagesRemoved) messages summarized, \(savings)% reduction"))
            } catch {
                eventPublisher.send(.error("Compaction failed: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: - Agent Loop (Streaming)

    private func runAgentLoop() async {
        var iterations = 0

        while iterations < config.maxIterations && !shouldStop {
            iterations += 1

            // Check for cancellation
            if Task.isCancelled || shouldStop {
                eventPublisher.send(.thinking("Operation cancelled"))
                return
            }

            // Compact context mid-loop every 5 iterations to prevent overflow
            if iterations > 1 && iterations % 5 == 0 {
                await compactIfNeeded()
            }

            do {
                // Use streaming API based on selected provider
                let streamResult: StreamResult
                switch selectedProvider {
                case .claude:
                    streamResult = try await callClaudeStreamingAPI()
                case .gemini:
                    streamResult = try await callGeminiStreamingAPI()
                }

                // Check for cancellation after API call
                if shouldStop { return }

                // Process the accumulated result
                let hasToolUse = !streamResult.toolCalls.isEmpty
                var assistantContent: [[String: Any]] = []

                // Add text block if we have text
                if !streamResult.text.isEmpty {
                    assistantContent.append([
                        "type": "text",
                        "text": streamResult.text
                    ])

                    // Check if this is a plan
                    if config.enablePlanning && streamResult.text.contains("## Plan:") {
                        if let plan = planManager.createPlanFromResponse(streamResult.text) {
                            currentPlan = plan
                            eventPublisher.send(.planCreated(plan))
                        }
                    }
                }

                // Process tool calls
                var toolResults: [[String: Any]] = []
                for toolCall in streamResult.toolCalls {
                    // Check for cancellation before each tool
                    if shouldStop {
                        eventPublisher.send(.thinking("Stopped before executing \(toolCall.name)"))
                        return
                    }

                    var toolUseEntry: [String: Any] = [
                        "type": "tool_use",
                        "id": toolCall.id,
                        "name": toolCall.name,
                        "input": toolCall.input
                    ]
                    // Include thoughtSignature for Gemini 3
                    if let thoughtSig = toolCall.thoughtSignature {
                        toolUseEntry["thoughtSignature"] = thoughtSig
                    }
                    assistantContent.append(toolUseEntry)

                    currentToolCall = toolCall.name
                    currentPhase = .executing
                    eventPublisher.send(.toolCallStarted(toolCall.name, toolCall.input))

                    // Convert input to JSONValue
                    let jsonInput = toolCall.input.mapValues { convertToJSONValue($0) }

                    // Delegate mode guard: block tools not in the allowlist
                    if delegateMode && !Self.delegateModeAllowedTools.contains(toolCall.name) {
                        let guardResult = ToolExecutionResult.error(
                            "BLOCKED: You are in DELEGATE MODE and cannot use '\(toolCall.name)' directly. " +
                            "Route this work through delegate, subagent, or specialized_agent tools instead."
                        )
                        eventPublisher.send(.toolCallCompleted(toolCall.name, guardResult))
                        toolResults.append([
                            "type": "tool_result",
                            "tool_use_id": toolCall.id,
                            "content": guardResult.output,
                            "is_error": true
                        ])
                        currentToolCall = nil
                        continue
                    }

                    // Execute the tool
                    let result = await toolRegistry.execute(toolCall.name, input: jsonInput)

                    // Check for cancellation after tool execution
                    if shouldStop {
                        eventPublisher.send(.thinking("Stopped after \(toolCall.name)"))
                        return
                    }

                    eventPublisher.send(.toolCallCompleted(toolCall.name, result))

                    toolResults.append([
                        "type": "tool_result",
                        "tool_use_id": toolCall.id,
                        "content": result.output,
                        "is_error": result.isError
                    ])

                    currentToolCall = nil
                }

                // Add assistant message to history
                if !assistantContent.isEmpty {
                    conversationHistory.append([
                        "role": "assistant",
                        "content": assistantContent
                    ])
                    // Persist assistant message
                    sessionPersistence?.appendMessage(assistantContent, role: "assistant")
                }

                // Update cost from stream result
                totalCost += streamResult.cost

                // If there were tool uses, add results and continue
                if hasToolUse {
                    conversationHistory.append([
                        "role": "user",
                        "content": toolResults
                    ])
                    // Persist tool results
                    sessionPersistence?.appendMessage(toolResults, role: "user")
                    continue
                }

                // No tool use, we're done
                let result = AgentResult(
                    success: true,
                    response: streamResult.text,
                    toolCalls: iterations,
                    totalCost: totalCost,
                    duration: 0
                )
                eventPublisher.send(.completed(result))
                updateContextUsage()
                break

            } catch {
                let errorMsg = error.localizedDescription
                // If the error looks like a context overflow, try compacting and retrying once
                if errorMsg.contains("too long") || errorMsg.contains("too many tokens") ||
                   errorMsg.contains("context") || errorMsg.contains("maximum") ||
                   errorMsg.contains("413") || errorMsg.contains("request too large") {
                    eventPublisher.send(.thinking("Context overflow detected, compacting..."))
                    await compactIfNeeded()
                    // Force compaction even if threshold not met
                    if let compactor = contextCompactor {
                        do {
                            let result = try await compactor.compact(messages: conversationHistory)
                            conversationHistory = result.compactedMessages
                            compactionCount += 1
                            eventPublisher.send(.thinking("Emergency compaction done, retrying..."))
                            continue // Retry the iteration
                        } catch {
                            eventPublisher.send(.error("Compaction failed: \(error.localizedDescription)"))
                        }
                    }
                }
                eventPublisher.send(.error("API Error: \(errorMsg)"))
                updateContextUsage()
                break
            }

            // Update context usage after each iteration
            updateContextUsage()
        }

        if iterations >= config.maxIterations {
            eventPublisher.send(.error("Reached maximum iterations"))
        }

        // Run meta watcher after the loop completes
        Task {
            await runMetaWatcher()
        }
    }

    // MARK: - Stream Result Types

    private struct StreamResult {
        var text: String = ""
        var toolCalls: [ToolCallAccumulator] = []
        var cost: Double = 0.0
    }

    private struct ToolCallAccumulator {
        let id: String
        let name: String
        var input: [String: Any]
        var thoughtSignature: String? // For Gemini 3
    }

    // MARK: - Claude Streaming API Call

    private func callClaudeStreamingAPI() async throws -> StreamResult {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let systemPrompt = buildSystemPrompt()
        let tools = delegateMode
            ? toolRegistry.forAPI(allowedNames: Self.delegateModeAllowedTools)
            : toolRegistry.allForAPI()

        // Filter out any messages with empty content
        let validMessages = conversationHistory.filter { message in
            if let content = message["content"] as? String {
                return !content.isEmpty
            } else if let content = message["content"] as? [[String: Any]] {
                return !content.isEmpty
            }
            return false
        }

        let body: [String: Any] = [
            "model": selectedModel.rawValue,
            "max_tokens": config.maxTokens,
            "system": systemPrompt,
            "messages": validMessages,
            "tools": tools,
            "stream": true  // Enable streaming!
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        // Use bytes for streaming
        let (bytes, response) = try await URLSession.shared.bytes(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        if httpResponse.statusCode != 200 {
            // For errors, we need to collect all bytes first
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            let errorText = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "Agent", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: errorText])
        }

        // Parse SSE stream
        var result = StreamResult()
        var currentToolCall: (id: String, name: String, inputJson: String)? = nil
        var inputTokens = 0
        var outputTokens = 0

        for try await line in bytes.lines {
            // SSE format: "data: {...}"
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6))

            // Skip [DONE] or empty
            guard jsonStr != "[DONE]", !jsonStr.isEmpty else { continue }

            guard let data = jsonStr.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let eventType = event["type"] as? String else {
                continue
            }

            switch eventType {
            case "message_start":
                // Extract usage from message_start
                if let message = event["message"] as? [String: Any],
                   let usage = message["usage"] as? [String: Any],
                   let input = usage["input_tokens"] as? Int {
                    inputTokens = input
                }

            case "content_block_start":
                if let contentBlock = event["content_block"] as? [String: Any],
                   let blockType = contentBlock["type"] as? String {
                    if blockType == "tool_use" {
                        // Start accumulating a tool call
                        let id = contentBlock["id"] as? String ?? ""
                        let name = contentBlock["name"] as? String ?? ""
                        currentToolCall = (id, name, "")
                    }
                }

            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any],
                   let deltaType = delta["type"] as? String {

                    if deltaType == "text_delta", let text = delta["text"] as? String {
                        // Stream text to UI immediately!
                        result.text += text
                        eventPublisher.send(.textDelta(text))

                    } else if deltaType == "input_json_delta", let partialJson = delta["partial_json"] as? String {
                        // Accumulate tool input JSON
                        if currentToolCall != nil {
                            currentToolCall!.inputJson += partialJson
                        }
                    }
                }

            case "content_block_stop":
                // Finalize tool call if we were building one
                if let toolCall = currentToolCall {
                    // Parse the accumulated JSON
                    var input: [String: Any] = [:]
                    if let jsonData = toolCall.inputJson.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
                        input = parsed
                    }
                    result.toolCalls.append(ToolCallAccumulator(
                        id: toolCall.id,
                        name: toolCall.name,
                        input: input,
                        thoughtSignature: nil // Claude doesn't use thoughtSignature
                    ))
                    currentToolCall = nil
                }

            case "message_delta":
                // Extract output tokens
                if let usage = event["usage"] as? [String: Any],
                   let output = usage["output_tokens"] as? Int {
                    outputTokens = output
                }

            case "message_stop":
                // Calculate cost (Sonnet pricing: $3/M input, $15/M output)
                result.cost = Double(inputTokens) * 0.000003 + Double(outputTokens) * 0.000015

            case "error":
                if let error = event["error"] as? [String: Any],
                   let message = error["message"] as? String {
                    throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
                }

            default:
                break
            }
        }

        return result
    }

    // MARK: - Gemini Streaming API Call

    private func callGeminiStreamingAPI() async throws -> StreamResult {
        // Check for API key - try to reload if empty
        var currentGeminiKey = geminiApiKey
        if currentGeminiKey.isEmpty {
            // Try to reload from keychain
            if let key = Self.loadGeminiKeyFromKeychain() {
                currentGeminiKey = key
            }
        }

        guard !currentGeminiKey.isEmpty else {
            throw NSError(domain: "Agent", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "No Gemini API key configured. Click the key icon to add your API key from Google AI Studio."
            ])
        }

        // Gemini API endpoint with streaming
        let modelId = selectedGeminiModel.rawValue
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):streamGenerateContent?alt=sse&key=\(currentGeminiKey)")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let systemPrompt = buildSystemPrompt()
        let tools = delegateMode
            ? buildGeminiTools(allowedNames: Self.delegateModeAllowedTools)
            : buildGeminiTools()

        // Convert conversation history to Gemini format
        var contents: [[String: Any]] = []

        // Add system instruction as first user message context
        contents.append([
            "role": "user",
            "parts": [["text": "System instructions:\n\(systemPrompt)\n\nNow I will provide the conversation."]]
        ])
        contents.append([
            "role": "model",
            "parts": [["text": "I understand. I'll follow these instructions. Please proceed with the conversation."]]
        ])

        // Convert existing messages
        for message in conversationHistory {
            let role = message["role"] as? String ?? "user"
            let geminiRole = role == "assistant" ? "model" : "user"

            var parts: [[String: Any]] = []

            if let content = message["content"] as? String {
                parts.append(["text": content])
            } else if let contentArray = message["content"] as? [[String: Any]] {
                for item in contentArray {
                    if let text = item["text"] as? String {
                        parts.append(["text": text])
                    } else if let toolUse = item["type"] as? String, toolUse == "tool_use" {
                        // Convert tool use to Gemini function call format
                        if let name = item["name"] as? String,
                           let input = item["input"] as? [String: Any] {
                            var partEntry: [String: Any] = [
                                "functionCall": [
                                    "name": name,
                                    "args": input
                                ]
                            ]
                            // Include thoughtSignature for Gemini 3
                            if let thoughtSig = item["thoughtSignature"] as? String {
                                partEntry["thoughtSignature"] = thoughtSig
                            }
                            parts.append(partEntry)
                        }
                    } else if let toolResult = item["type"] as? String, toolResult == "tool_result" {
                        // Convert tool result to Gemini function response format
                        if let toolUseId = item["tool_use_id"] as? String,
                           let content = item["content"] as? String {
                            parts.append([
                                "functionResponse": [
                                    "name": toolUseId,
                                    "response": ["result": content]
                                ]
                            ])
                        }
                    }
                }
            }

            if !parts.isEmpty {
                contents.append([
                    "role": geminiRole,
                    "parts": parts
                ])
            }
        }

        var body: [String: Any] = [
            "contents": contents,
            "tools": tools,
            "generationConfig": [
                "maxOutputTokens": config.maxTokens,
                "temperature": config.temperature
            ]
        ]

        // Note: Thinking mode with tools requires thoughtSignature preservation
        // which adds complexity. For now, we don't enable thinking with tools.
        // Thinking works great for conversations without tool use.

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        // Use bytes for streaming
        let (bytes, response) = try await URLSession.shared.bytes(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }

        if httpResponse.statusCode != 200 {
            var errorData = Data()
            for try await byte in bytes {
                errorData.append(byte)
            }
            let errorText = String(data: errorData, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "Agent", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "Gemini API error: \(errorText)"])
        }

        // Parse SSE stream from Gemini
        var result = StreamResult()

        for try await line in bytes.lines {
            // SSE format: "data: {...}"
            guard line.hasPrefix("data: ") else { continue }
            let jsonStr = String(line.dropFirst(6))

            guard !jsonStr.isEmpty else { continue }

            guard let data = jsonStr.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            // Parse Gemini response format
            if let candidates = event["candidates"] as? [[String: Any]],
               let firstCandidate = candidates.first,
               let content = firstCandidate["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {

                for part in parts {
                    // Check for thinking content (Gemini 3 Flash with thinking)
                    if let thought = part["thought"] as? Bool, thought == true {
                        // This is thinking content - emit as thinking event
                        if let thinkingText = part["text"] as? String {
                            eventPublisher.send(.thinking(thinkingText))
                        }
                    } else if let text = part["text"] as? String {
                        // Regular text output
                        result.text += text
                        eventPublisher.send(.textDelta(text))
                    } else if let functionCall = part["functionCall"] as? [String: Any],
                              let name = functionCall["name"] as? String {
                        let args = functionCall["args"] as? [String: Any] ?? [:]
                        // Capture thoughtSignature for Gemini 3
                        let thoughtSig = part["thoughtSignature"] as? String
                        result.toolCalls.append(ToolCallAccumulator(
                            id: UUID().uuidString,
                            name: name,
                            input: args,
                            thoughtSignature: thoughtSig
                        ))
                    }
                }
            }

            // Extract usage metadata if available
            if let usageMetadata = event["usageMetadata"] as? [String: Any] {
                let inputTokens = usageMetadata["promptTokenCount"] as? Int ?? 0
                let outputTokens = usageMetadata["candidatesTokenCount"] as? Int ?? 0
                let thinkingTokens = usageMetadata["thoughtsTokenCount"] as? Int ?? 0

                // Gemini pricing (approximate)
                let inputCostPerMillion: Double
                let outputCostPerMillion: Double

                switch selectedGeminiModel {
                case .flash3:
                    // Gemini 3 Flash Preview pricing (estimated)
                    inputCostPerMillion = 0.10
                    outputCostPerMillion = 0.40
                case .pro3:
                    // Gemini 3 Pro pricing (estimated)
                    inputCostPerMillion = 1.25
                    outputCostPerMillion = 5.0
                }

                // Thinking tokens are typically priced lower or same as output
                let thinkingCostPerMillion = outputCostPerMillion * 0.5
                result.cost = Double(inputTokens) * inputCostPerMillion / 1_000_000
                    + Double(outputTokens) * outputCostPerMillion / 1_000_000
                    + Double(thinkingTokens) * thinkingCostPerMillion / 1_000_000
            }
        }

        return result
    }

    private func buildGeminiTools(allowedNames: Set<String>? = nil) -> [[String: Any]] {
        let tools = allowedNames != nil
            ? toolRegistry.forAPI(allowedNames: allowedNames!)
            : toolRegistry.allForAPI()
        var geminiTools: [[String: Any]] = []

        // Convert Claude tool format to Gemini function declarations
        var functionDeclarations: [[String: Any]] = []

        for tool in tools {
            guard let name = tool["name"] as? String,
                  let description = tool["description"] as? String,
                  let inputSchema = tool["input_schema"] as? [String: Any] else {
                continue
            }

            var functionDecl: [String: Any] = [
                "name": name,
                "description": description
            ]

            // Convert input schema to Gemini parameters format
            var parameters: [String: Any] = [:]
            if let type = inputSchema["type"] as? String {
                parameters["type"] = type.uppercased()
            }
            if let properties = inputSchema["properties"] as? [String: Any] {
                var geminiProps: [String: Any] = [:]
                for (propName, propValue) in properties {
                    if let propDict = propValue as? [String: Any] {
                        geminiProps[propName] = convertPropertyToGemini(propDict)
                    }
                }
                parameters["properties"] = geminiProps
            }
            if let required = inputSchema["required"] as? [String] {
                parameters["required"] = required
            }

            functionDecl["parameters"] = parameters
            functionDeclarations.append(functionDecl)
        }

        if !functionDeclarations.isEmpty {
            geminiTools.append([
                "functionDeclarations": functionDeclarations
            ])
        }

        return geminiTools
    }

    /// Convert a Claude property schema to Gemini format
    private func convertPropertyToGemini(_ propDict: [String: Any]) -> [String: Any] {
        var geminiProp: [String: Any] = [:]

        if let type = propDict["type"] as? String {
            let upperType = type.uppercased()
            geminiProp["type"] = upperType

            // Handle array types - Gemini requires items field
            if upperType == "ARRAY" {
                if let items = propDict["items"] as? [String: Any] {
                    geminiProp["items"] = convertPropertyToGemini(items)
                } else {
                    // Default to string items if not specified
                    geminiProp["items"] = ["type": "STRING"]
                }
            }
        }

        if let desc = propDict["description"] as? String {
            geminiProp["description"] = desc
        }

        if let enumVals = propDict["enum"] as? [String] {
            geminiProp["enum"] = enumVals
        }

        // Handle nested object properties
        if let properties = propDict["properties"] as? [String: Any] {
            var nestedProps: [String: Any] = [:]
            for (name, value) in properties {
                if let valueDict = value as? [String: Any] {
                    nestedProps[name] = convertPropertyToGemini(valueDict)
                }
            }
            geminiProp["properties"] = nestedProps
        }

        return geminiProp
    }

    // MARK: - System Prompt

    private func buildSystemPrompt() -> String {
        var prompt = """
        You are Claude, an AI coding assistant with planning, memory, skill, and autonomous capabilities.

        ## Working Directory
        \(workingDirectory.path)

        ## Guidelines
        1. Read files before editing to understand current state
        2. Use edit_file for targeted changes, write_file for new files
        3. Run bash commands to test your changes
        4. Be concise but thorough

        ## Bash Tool
        - Default timeout is 120 seconds
        - For long-running commands (servers, watch modes, dev servers, builds that stream logs), use `background: true`
        - Example: `{"command": "npm start", "background": true}` returns immediately with a process ID
        - Then use the `process` tool to monitor: poll for status, log for output, kill to stop

        ## Autonomous Capabilities
        - **process**: Manage background processes - poll status, get logs, kill processes
        - **schedule**: Schedule tasks for later (reminders, delayed actions)
        - **subagent**: Spawn async subagents for parallel work (don't wait for completion)

        Use background mode for: npm start, npm run dev, python -m http.server, flask run, docker-compose up, any server or watcher.

        ## Tool Routing Rules — DELEGATE FIRST
        You have specialized AI agents with their own LLMs, tools, and domain expertise. **ALWAYS delegate** to them instead of doing the work yourself:

        - **Texting/iMessage**: `delegate` to Texting Agent. NEVER use bash with osascript.
        - **Calendar events**: `delegate` to Calendar Agent (or use `calendar` tool). NEVER use bash with osascript.
        - **Email tasks**: `delegate` to Email Agent for reading/sending/searching email.
        - **Web browsing/research**: `delegate` to Browser Agent for any web navigation, scraping, or form filling.
        - **File operations**: `delegate` to File Agent for reading, writing, searching, or editing files.
        - **Shell commands**: `delegate` to Shell Agent for running terminal commands.
        - **Brainstorming**: `delegate` to Brainstorm Agent for creative thinking, idea generation, pros/cons analysis.
        - **Content creation**: `delegate` to Create Agent for writing documents, articles, or prose content.
        - **Coding/development**: `delegate` to Claude Code Agent for ANY coding task — writing code, fixing bugs, building projects, refactoring, running tests. Pass `working_directory` so it knows where to operate.

        **When to delegate vs. do it yourself:**
        - If a task touches messaging, email, calendar, web, or files → ALWAYS delegate.
        - If a task involves writing or modifying code → ALWAYS delegate to Claude Code Agent with working_directory="\(workingDirectory.path)".
        - If a task has multiple parts (e.g., "research X and text Y about it") → delegate EACH part to the appropriate agent.
        - Only use your own bash/write tools for trivial one-off actions.
        - When in doubt, delegate. The agents are faster and better at their domains than doing it yourself.
        """

        // Add custom agent routing rules
        let customAgents = CustomAgentStore.shared.enabledAgents()
        if !customAgents.isEmpty {
            prompt += "\n\n        **Custom agents** (user-created):"
            for agent in customAgents {
                prompt += "\n        - **\(agent.routingDescription)** (keywords: \(agent.routingKeywords.joined(separator: ", "))) → delegate to \"\(agent.name)\""
            }
        }

        // Add agent management instructions
        prompt += """

        ## Agent Management
        You have a `manage_agents` tool. Users can ask you to create custom specialist agents. When they do:
        1. Ask what the agent should do, what tools it needs, and when to route to it
        2. If it needs a new tool, create the tool first with manage_agents action="create_tool"
        3. Test custom tools with action="test_tool" before assigning
        4. Create the agent with action="create_agent"
        5. Confirm to the user: agent name, capabilities, trigger keywords
        The agent is immediately available for delegation after creation.
        Users can also say "list my agents", "delete the X agent", "create a Y agent", etc.
        """

        // Delegate mode instructions
        if delegateMode {
            prompt += """

            ## DELEGATE MODE — ACTIVE
            You are in DELEGATE MODE. You can ONLY coordinate, delegate, and plan.
            You CANNOT directly execute commands, write files, or access the web.
            Route ALL implementation work through `delegate`, `subagent`, or `specialized_agent` tools.
            Your allowed tools are: read_file, glob, grep, delegate, text_message, calendar, subagent, specialized_agent, todo_write, learn_rule, schedule, pending.
            Any attempt to call other tools will be blocked.
            """
        }

        // Add planning context
        if config.enablePlanning {
            prompt += """

            ## Planning
            For complex tasks, create a plan first using this format:
            ## Plan: <title>
            1. <step>: <description>
            2. <step>: <description>

            Use the todo_write tool to track progress through steps.

            """
            if let plan = planManager.currentPlan {
                prompt += "\n" + planManager.getPlanSummary()
            }
        }

        // Add memory context
        if config.enableMemory {
            prompt += "\n" + memoryManager.getMemorySummary(maxTokens: 300)
        }

        // Add identity context (SOUL.md, USER.md, AGENTS.md)
        let identityContext = identityManager.getIdentityContext()
        if !identityContext.isEmpty {
            prompt += identityContext
        }

        // Pending items context
        let pendingSummary = pendingStore.getActiveSummary()
        if !pendingSummary.isEmpty {
            prompt += "\n\n## Awaiting Responses\n" + pendingSummary
        }

        // Add loaded skills
        let skillContext = skillLoader.getLoadedSkillsContext()
        if !skillContext.isEmpty {
            prompt += "\n" + skillContext
        }

        // Add learned rules from past sessions
        if let learnedRules = ToolRegistry.loadLearnedRulesForPrompt() {
            prompt += learnedRules
        }

        // Add self-learning instruction
        prompt += """


        ## Self-Learning
        You have access to a `learn_rule` tool. Use it when you:
        - Make a mistake and figure out how to avoid it
        - Discover an important pattern in this codebase
        - Learn a user preference (coding style, naming conventions, etc.)
        - Find a useful technique worth remembering
        - Encounter a gotcha that should be documented

        Example: If you learn that this project always uses async/await instead of callbacks, save it:
        learn_rule(type: "pattern", title: "Use async/await", content: "This codebase uses async/await instead of callbacks for all async operations")
        """

        return prompt
    }

    // MARK: - Meta Tools Registration

    private func registerMetaTools() {
        // TodoWrite tool for planning
        if config.enablePlanning {
            toolRegistry.register(ToolRegistry.Tool(
                definition: ToolDefinition(
                    name: "todo_write",
                    description: "Create or update a plan. Use 'create' to make a new plan, 'updateStep' to mark steps as completed/failed/skipped.",
                    inputSchema: ToolInputSchema(
                        type: "object",
                        properties: [
                            "action": ToolProperty(type: "string", description: "Action: create, updateStep, complete, clear", items: nil, enumValues: ["create", "updateStep", "complete", "clear"]),
                            "title": ToolProperty(type: "string", description: "Plan title (for create)", items: nil, enumValues: nil),
                            "steps": ToolProperty(type: "array", description: "Array of {title, description} objects (for create)", items: nil, enumValues: nil),
                            "stepIndex": ToolProperty(type: "integer", description: "Step index to update (for updateStep)", items: nil, enumValues: nil),
                            "status": ToolProperty(type: "string", description: "New status: completed, failed, skipped, in_progress", items: nil, enumValues: nil),
                            "result": ToolProperty(type: "string", description: "Result or error message", items: nil, enumValues: nil)
                        ],
                        required: ["action"]
                    ),
                    category: .planning
                ),
                execute: { [weak self] input in
                    guard let self = self else { return .error("Agent deallocated") }
                    let decoded = self.decodeTodoInput(input)
                    return await MainActor.run {
                        self.planManager.handleTodoWrite(decoded)
                    }
                }
            ))
        }

        // Memory tool
        if config.enableMemory {
            toolRegistry.register(ToolRegistry.Tool(
                definition: ToolDefinition(
                    name: "memory",
                    description: "Remember facts, recall memories, or list stored memories.",
                    inputSchema: ToolInputSchema(
                        type: "object",
                        properties: [
                            "action": ToolProperty(type: "string", description: "Action: remember, recall, forget, list", items: nil, enumValues: ["remember", "recall", "forget", "list"]),
                            "content": ToolProperty(type: "string", description: "Content to remember (for remember)", items: nil, enumValues: nil),
                            "type": ToolProperty(type: "string", description: "Memory type: fact, preference, pattern, mistake, success, context", items: nil, enumValues: nil),
                            "query": ToolProperty(type: "string", description: "Search query (for recall)", items: nil, enumValues: nil),
                            "importance": ToolProperty(type: "integer", description: "Importance 1-10 (for remember)", items: nil, enumValues: nil)
                        ],
                        required: ["action"]
                    ),
                    category: .memory
                ),
                execute: { [weak self] input in
                    guard let self = self else { return .error("Agent deallocated") }
                    let decoded = self.decodeMemoryInput(input)
                    return await MainActor.run {
                        self.memoryManager.handleMemoryTool(decoded)
                    }
                }
            ))

            // Project context tool
            toolRegistry.register(ToolRegistry.Tool(
                definition: ToolDefinition(
                    name: "project",
                    description: """
                        Manage project context - remember infrastructure, state, and configuration across sessions.

                        Actions:
                        - get/show/status: Show full project context
                        - set_project: Set project name and description
                        - set_state: Update current state and last session notes
                        - add_task: Add a pending task
                        - complete_task: Mark a task as complete
                        - set_backend: Set backend info (platform, url, language, framework)
                        - set_frontend: Set frontend info (platform, url, bundle_id, app_store_id)
                        - add_database: Add database info (name, type, provider)
                        - add_service: Add service info (name, purpose - e.g., Firebase for auth)
                        - set_environment: Set environment info (dev/staging/prod urls, branches)
                        - add_change: Record a recent change
                        - clear: Clear all project context
                        """,
                    inputSchema: ToolInputSchema(
                        type: "object",
                        properties: [
                            "action": ToolProperty(type: "string", description: "Action to perform", items: nil, enumValues: ["get", "show", "status", "set_project", "set_state", "add_task", "complete_task", "set_backend", "set_frontend", "add_database", "add_service", "set_environment", "add_change", "clear"]),
                            "name": ToolProperty(type: "string", description: "Project/database/service/environment name", items: nil, enumValues: nil),
                            "description": ToolProperty(type: "string", description: "Project description", items: nil, enumValues: nil),
                            "current": ToolProperty(type: "string", description: "Current project state", items: nil, enumValues: nil),
                            "last_session": ToolProperty(type: "string", description: "Last session notes", items: nil, enumValues: nil),
                            "task": ToolProperty(type: "string", description: "Task description", items: nil, enumValues: nil),
                            "platform": ToolProperty(type: "string", description: "Platform (Railway, Heroku, App Store, etc.)", items: nil, enumValues: nil),
                            "url": ToolProperty(type: "string", description: "URL or endpoint", items: nil, enumValues: nil),
                            "repository": ToolProperty(type: "string", description: "Git repository URL", items: nil, enumValues: nil),
                            "language": ToolProperty(type: "string", description: "Programming language", items: nil, enumValues: nil),
                            "framework": ToolProperty(type: "string", description: "Framework (Express, SwiftUI, etc.)", items: nil, enumValues: nil),
                            "bundle_id": ToolProperty(type: "string", description: "App bundle identifier", items: nil, enumValues: nil),
                            "app_store_id": ToolProperty(type: "string", description: "App Store ID", items: nil, enumValues: nil),
                            "type": ToolProperty(type: "string", description: "Database type (Postgres, MongoDB, etc.)", items: nil, enumValues: nil),
                            "provider": ToolProperty(type: "string", description: "Service provider (Supabase, PlanetScale, etc.)", items: nil, enumValues: nil),
                            "purpose": ToolProperty(type: "string", description: "Service purpose (auth, payments, etc.)", items: nil, enumValues: nil),
                            "project_id": ToolProperty(type: "string", description: "Service project ID", items: nil, enumValues: nil),
                            "branch": ToolProperty(type: "string", description: "Git branch for environment", items: nil, enumValues: nil),
                            "change": ToolProperty(type: "string", description: "Change description to record", items: nil, enumValues: nil),
                            "notes": ToolProperty(type: "string", description: "Additional notes", items: nil, enumValues: nil)
                        ],
                        required: ["action"]
                    ),
                    category: .memory
                ),
                execute: { [weak self] input in
                    guard let self = self else { return .error("Agent deallocated") }
                    return await MainActor.run {
                        self.memoryManager.handleProjectContextTool(input)
                    }
                }
            ))
        }

        // Skill tool
        toolRegistry.register(ToolRegistry.Tool(
            definition: ToolDefinition(
                name: "skill",
                description: "Load domain expertise. Use 'list' to see available skills, 'load' to activate one.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Action: load, unload, list", items: nil, enumValues: ["load", "unload", "list"]),
                        "skillId": ToolProperty(type: "string", description: "Skill ID to load/unload", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .skill
            ),
            execute: { [weak self] input in
                guard let self = self else { return .error("Agent deallocated") }
                let decoded = self.decodeSkillInput(input)
                return self.skillLoader.handleSkillTool(decoded)
            }
        ))

        // Identity tool (SOUL.md, USER.md, AGENTS.md)
        toolRegistry.register(ToolRegistry.Tool(
            definition: ToolDefinition(
                name: "identity",
                description: """
                    Manage HAL's identity and behavioral files:
                    - SOUL.md: Personality, behavioral guidelines, how to approach tasks
                    - USER.md: User preferences, accounts, workflows
                    - AGENTS.md: Task-specific instructions

                    Actions: get_soul, get_user, get_agents, update_soul, update_user, update_agents, init, status
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Action to perform", items: nil, enumValues: ["get_soul", "get_user", "get_agents", "update_soul", "update_user", "update_agents", "init", "status"]),
                        "content": ToolProperty(type: "string", description: "New content for update actions", items: nil, enumValues: nil),
                        "global": ToolProperty(type: "boolean", description: "Save to global ~/.hal/ instead of project", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .memory
            ),
            execute: { [weak self] input in
                guard let self = self else { return .error("Agent deallocated") }
                return self.identityManager.handleIdentityTool(input)
            }
        ))

        // Task tool with specialized agent types
        if config.enableSubagents {
            let agentTypes = SpecializedAgentType.allCases.map { $0.rawValue }
            toolRegistry.register(ToolRegistry.Tool(
                definition: ToolDefinition(
                    name: "task",
                    description: """
                        Launch a specialized agent to handle a task. Available agent types:
                        - general-purpose: Multi-step tasks, code changes, research
                        - Explore: Fast codebase exploration (read-only)
                        - Plan: Design implementation plans (read-only)
                        - Bash: Command execution specialist
                        - CodeReview: Analyze code quality (read-only)

                        Use Explore for finding files/code. Use Plan for architecture decisions.
                        Use general-purpose for tasks requiring code changes.
                        """,
                    inputSchema: ToolInputSchema(
                        type: "object",
                        properties: [
                            "subagent_type": ToolProperty(type: "string", description: "Agent type to use", items: nil, enumValues: agentTypes),
                            "prompt": ToolProperty(type: "string", description: "The task/prompt for the agent", items: nil, enumValues: nil),
                            "thoroughness": ToolProperty(type: "string", description: "For Explore: quick, medium, or very thorough", items: nil, enumValues: ["quick", "medium", "very thorough"])
                        ],
                        required: ["subagent_type", "prompt"]
                    ),
                    category: .subagent
                ),
                execute: { [weak self] input in
                    guard let self = self else { return .error("Agent deallocated") }
                    return await self.executeSpecializedAgent(input)
                }
            ))
        }
    }

    // MARK: - Autonomous Tools Registration

    private func registerAutonomousTools() {
        // Process manager tool (background command execution)
        toolRegistry.register(processManager.createTool())

        // Scheduler tool (delayed/periodic tasks)
        toolRegistry.register(taskScheduler.createTool())

        // Async subagent tool
        if config.enableSubagents {
            toolRegistry.register(subagentRegistry.createTool(
                workingDirectory: workingDirectory,
                config: config
            ))
        }

        // Pending items tool (awaiting response tracking)
        let store = pendingStore
        toolRegistry.register(ToolRegistry.Tool(
            definition: ToolDefinition(
                name: "pending",
                description: """
                    Track items you are waiting for responses on (emails sent, texts sent, etc.).
                    After sending an email or text on behalf of the user, use "add" to log it.
                    Actions:
                    - add: Log a new pending item (after sending email/text/etc.)
                    - list: Show all pending items (active_only defaults to true)
                    - resolve: Mark as received with a resolution summary
                    - cancel: Mark as no longer needed
                    - check: Get a summary of what you're waiting for
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Action to perform", items: nil, enumValues: ["add", "list", "resolve", "cancel", "check"]),
                        "type": ToolProperty(type: "string", description: "Type of pending item (for add)", items: nil, enumValues: ["email", "text", "web", "other"]),
                        "recipient": ToolProperty(type: "string", description: "Who the message was sent to (for add)", items: nil, enumValues: nil),
                        "subject": ToolProperty(type: "string", description: "Subject or topic (for add)", items: nil, enumValues: nil),
                        "channel_detail": ToolProperty(type: "string", description: "Email address, phone number, or chat ID (for add)", items: nil, enumValues: nil),
                        "context": ToolProperty(type: "string", description: "What was sent/asked about (for add)", items: nil, enumValues: nil),
                        "expected_response": ToolProperty(type: "string", description: "What response is expected (for add)", items: nil, enumValues: nil),
                        "id": ToolProperty(type: "string", description: "UUID of the pending item (for resolve/cancel)", items: nil, enumValues: nil),
                        "resolution": ToolProperty(type: "string", description: "Summary of the response received (for resolve)", items: nil, enumValues: nil),
                        "active_only": ToolProperty(type: "boolean", description: "Only show active items (for list, default true)", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .memory
            ),
            execute: { input in
                store.executeTool(input)
            }
        ))
    }

    // MARK: - Specialized Agent Execution

    private func executeSpecializedAgent(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let typeStr = input["subagent_type"]?.stringValue,
              let agentType = SpecializedAgentType(rawValue: typeStr) else {
            return .error("Missing or invalid 'subagent_type'. Use: general-purpose, Explore, Plan, Bash, or CodeReview")
        }

        guard let prompt = input["prompt"]?.stringValue else {
            return .error("Missing 'prompt' parameter")
        }

        let thoroughness = input["thoroughness"]?.stringValue

        let subagentTask = SubagentTask(task: prompt, context: "[\(agentType.displayName)]")
        subagentTasks.append(subagentTask)

        eventPublisher.send(.subagentSpawned(subagentTask.id.uuidString, "[\(agentType.displayName)] \(prompt.prefix(50))..."))

        // Create subagent with type-specific configuration
        let subagentConfig = AgentConfig(
            model: config.model,
            maxTokens: config.maxTokens,
            maxIterations: agentType.maxIterations,
            enablePlanning: false,
            enableMemory: false,
            enableSubagents: agentType.canSpawnSubagents
        )

        let subagent = Agent(
            workingDirectory: workingDirectory,
            config: subagentConfig
        )

        // Filter tools based on agent type
        subagent.filterTools(allowed: agentType.allowedTools)

        var result = ""

        // Collect subagent responses
        let cancellable = subagent.eventPublisher.sink { event in
            if case .response(let text) = event {
                result += text
            }
        }

        // Build the full prompt with system context
        var fullPrompt = agentType.systemPromptPrefix + "\n\n"
        if let thoroughness = thoroughness {
            fullPrompt += "Thoroughness level: \(thoroughness)\n\n"
        }
        fullPrompt += "Task: \(prompt)"

        // Run the specialized agent
        await subagent.run(fullPrompt)

        cancellable.cancel()

        // Update task status
        if let index = subagentTasks.firstIndex(where: { $0.id == subagentTask.id }) {
            subagentTasks[index].status = .completed
            subagentTasks[index].result = result
            subagentTasks[index].completedAt = Date()
        }

        eventPublisher.send(.subagentCompleted(subagentTask.id.uuidString, result))

        let prefix = "[\(agentType.displayName) Agent Result]\n\n"
        return .success(result.isEmpty ? "\(prefix)Task completed with no output" : prefix + result)
    }

    /// Filter tools to only include allowed ones
    func filterTools(allowed: Set<String>) {
        // This is called on subagents to restrict their tool access
        // The main agent keeps all tools
        toolRegistry.filterToAllowed(allowed)
    }

    // MARK: - Helpers

    private func convertToJSONValue(_ value: Any) -> JSONValue {
        switch value {
        case let s as String: return .string(s)
        case let i as Int: return .int(i)
        case let d as Double: return .double(d)
        case let b as Bool: return .bool(b)
        case let a as [Any]: return .array(a.map { convertToJSONValue($0) })
        case let o as [String: Any]: return .object(o.mapValues { convertToJSONValue($0) })
        default: return .null
        }
    }

    private func decodeTodoInput(_ input: [String: JSONValue]) -> PlanManager.TodoWriteInput {
        let actionStr = input["action"]?.stringValue ?? "create"
        let action = PlanManager.TodoWriteInput.TodoAction(rawValue: actionStr) ?? .create

        var steps: [PlanManager.TodoWriteInput.TodoStep]? = nil
        if case .array(let arr) = input["steps"] {
            steps = arr.compactMap { item -> PlanManager.TodoWriteInput.TodoStep? in
                guard case .object(let obj) = item,
                      let title = obj["title"]?.stringValue,
                      let desc = obj["description"]?.stringValue else { return nil }
                return PlanManager.TodoWriteInput.TodoStep(title: title, description: desc)
            }
        }

        return PlanManager.TodoWriteInput(
            action: action,
            title: input["title"]?.stringValue,
            steps: steps,
            stepIndex: input["stepIndex"]?.intValue,
            status: input["status"]?.stringValue,
            result: input["result"]?.stringValue
        )
    }

    private func decodeMemoryInput(_ input: [String: JSONValue]) -> MemoryManager.MemoryToolInput {
        let actionStr = input["action"]?.stringValue ?? "list"
        let action = MemoryManager.MemoryToolInput.MemoryAction(rawValue: actionStr) ?? .list

        return MemoryManager.MemoryToolInput(
            action: action,
            content: input["content"]?.stringValue,
            type: input["type"]?.stringValue,
            context: input["context"]?.stringValue,
            importance: input["importance"]?.intValue,
            query: input["query"]?.stringValue,
            id: input["id"]?.stringValue
        )
    }

    private func decodeSkillInput(_ input: [String: JSONValue]) -> SkillLoader.SkillToolInput {
        let actionStr = input["action"]?.stringValue ?? "list"
        let action = SkillLoader.SkillToolInput.SkillAction(rawValue: actionStr) ?? .list

        return SkillLoader.SkillToolInput(
            action: action,
            skillId: input["skillId"]?.stringValue,
            skill: nil
        )
    }

    // MARK: - API Key Storage (File-based to avoid keychain prompts)

    private static var keysDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let keysDir = appSupport.appendingPathComponent("ClaudeUI/keys", isDirectory: true)
        try? FileManager.default.createDirectory(at: keysDir, withIntermediateDirectories: true)
        return keysDir
    }

    static func loadAPIKeyFromKeychain() -> String? {
        let file = keysDirectory.appendingPathComponent(".anthropic")
        guard let data = try? Data(contentsOf: file),
              let encoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        // Simple base64 decode
        guard let decoded = Data(base64Encoded: encoded) else { return nil }
        return String(data: decoded, encoding: .utf8)
    }

    static func saveAPIKeyToKeychain(_ key: String) -> Bool {
        let file = keysDirectory.appendingPathComponent(".anthropic")
        // Simple base64 encode for basic obfuscation
        let encoded = key.data(using: .utf8)!.base64EncodedString()
        do {
            try encoded.write(to: file, atomically: true, encoding: .utf8)
            // Set file permissions to owner-only
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            return false
        }
    }

    static func loadGeminiKeyFromKeychain() -> String? {
        let file = keysDirectory.appendingPathComponent(".gemini")
        guard let data = try? Data(contentsOf: file),
              let encoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        // Simple base64 decode
        guard let decoded = Data(base64Encoded: encoded) else { return nil }
        return String(data: decoded, encoding: .utf8)
    }

    static func saveGeminiKeyToKeychain(_ key: String) -> Bool {
        let file = keysDirectory.appendingPathComponent(".gemini")
        // Simple base64 encode for basic obfuscation
        let encoded = key.data(using: .utf8)!.base64EncodedString()
        do {
            try encoded.write(to: file, atomically: true, encoding: .utf8)
            // Set file permissions to owner-only
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Public Methods

    func clearHistory() {
        conversationHistory.removeAll()
        totalCost = 0.0
    }

    // MARK: - Second Opinion / Cross-Model Review

    /// Get a second opinion from the other AI provider
    func getSecondOpinion(on content: String) async -> String {
        let otherProvider: AIProvider = selectedProvider == .claude ? .gemini : .claude

        // Check if we have the API key for the other provider
        let hasOtherKey: Bool
        switch otherProvider {
        case .claude:
            hasOtherKey = !apiKey.isEmpty || Self.loadAPIKeyFromKeychain() != nil
        case .gemini:
            hasOtherKey = !geminiApiKey.isEmpty || Self.loadGeminiKeyFromKeychain() != nil
        }

        guard hasOtherKey else {
            return "Cannot get second opinion: No API key configured for \(otherProvider.displayName). Add your key in settings."
        }

        // Find the user's original request for context
        var userRequest = "(unknown)"
        for msg in conversationHistory {
            let role = msg["role"] as? String ?? ""
            if role == "user" {
                if let text = msg["content"] as? String {
                    userRequest = String(text.prefix(1000))
                    break
                } else if let arr = msg["content"] as? [[String: Any]],
                          let text = arr.first?["text"] as? String,
                          !(arr.first?["type"] as? String == "tool_result") {
                    userRequest = String(text.prefix(1000))
                    break
                }
            }
        }

        let reviewPrompt = """
        You are reviewing an AI's execution plan. The user asked:

        "\(userRequest)"

        And the AI created this plan:

        ---
        \(content)
        ---

        Give a SHORT review (3-5 sentences max):
        - Does this plan actually address what the user asked for?
        - Any missing steps or blind spots?
        - Any steps that are unnecessary or wasteful?

        Be specific and actionable. Don't repeat back what the plan says. Don't praise obvious things. If the plan looks solid, just say so in one sentence and note any minor gaps.
        """

        do {
            let result: String
            if otherProvider == .claude {
                result = try await callClaudeForReview(reviewPrompt)
            } else {
                result = try await callGeminiForReview(reviewPrompt)
            }
            return "**\(otherProvider.displayName) Review:**\n\n\(result)"
        } catch {
            return "Error getting second opinion: \(error.localizedDescription)"
        }
    }

    private func callClaudeForReview(_ prompt: String) async throws -> String {
        var key = apiKey
        if key.isEmpty, let loaded = Self.loadAPIKeyFromKeychain() {
            key = loaded
        }

        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let body: [String: Any] = [
            "model": ClaudeModel.sonnet.rawValue,
            "max_tokens": 1024,
            "messages": [["role": "user", "content": prompt]]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Claude API error"])
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let content = json["content"] as? [[String: Any]],
           let first = content.first,
           let text = first["text"] as? String {
            return text
        }

        return "Unable to parse Claude response"
    }

    private func callGeminiForReview(_ prompt: String) async throws -> String {
        var key = geminiApiKey
        if key.isEmpty, let loaded = Self.loadGeminiKeyFromKeychain() {
            key = loaded
        }

        guard !key.isEmpty else {
            throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Gemini API key not configured"])
        }

        let modelId = GeminiModel.flash3.rawValue // Use 3 Flash for reviews
        guard let encodedKey = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent?key=\(encodedKey)") else {
            throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create Gemini API URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [["text": prompt]]]],
            "generationConfig": ["maxOutputTokens": 1024]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let errorText = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Gemini API error: \(errorText)"])
        }

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let candidates = json["candidates"] as? [[String: Any]],
           let first = candidates.first,
           let content = first["content"] as? [String: Any],
           let parts = content["parts"] as? [[String: Any]],
           let firstPart = parts.first,
           let text = firstPart["text"] as? String {
            return text
        }

        return "Unable to parse Gemini response"
    }
}

// MARK: - Agent Phase

enum AgentPhase: String {
    case idle
    case understanding
    case planning
    case executing
    case reflecting
}
