import SwiftUI
import Combine

struct AgentChatView: View {
    let workingDirectory: String?
    @StateObject private var agent: Agent
    @State private var inputText = ""
    @State private var events: [AgentEventItem] = []
    @State private var isShowingAPIKeySheet = false
    @State private var isPlanPanelExpanded = false
    @State private var isGettingSecondOpinion = false
    @State private var isWatcherPanelExpanded = false
    @State private var isCompacting = false
    @FocusState private var isInputFocused: Bool


    init(workingDirectory: String? = nil) {
        self.workingDirectory = workingDirectory
        let url = workingDirectory.flatMap { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
        self._agent = StateObject(wrappedValue: Agent(workingDirectory: url))
    }

    /// Initialize with a shared agent (used for SMS session to show real-time agent activity)
    init(agent: Agent) {
        self.workingDirectory = agent.workingDirectory.path
        self._agent = StateObject(wrappedValue: agent)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header with status
            headerView

            Divider()

            // Plan panel (collapsible)
            if agent.currentPlan != nil {
                planPanelView
                Divider()
            }

            // Watcher panel (collapsible)
            if !agent.watcherOutputs.isEmpty || agent.watcherEnabled {
                watcherPanelView
                Divider()
            }

            // Chat messages
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(events) { event in
                            EventView(event: event)
                        }

                        if agent.isProcessing {
                            ProcessingIndicator(toolName: agent.currentToolCall)
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("bottom")
                    }
                    .padding()
                }
                .onChange(of: events.count) { _, _ in
                    withAnimation {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
            }

            Divider()

            // Input area
            inputView
        }
        .onAppear {
            setupEventSubscription()
            isInputFocused = true
            // Load restored messages directly into events array
            let restored = agent.getRestoredMessages()
            for msg in restored {
                if msg.role == "user" && !msg.isToolCall {
                    events.append(AgentEventItem(type: .userMessage(msg.content)))
                } else if msg.role == "assistant" && !msg.isToolCall {
                    events.append(AgentEventItem(type: .assistantMessage(msg.content)))
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("HALQuickAction"))) { notification in
            if let prompt = notification.object as? String {
                // Trigger the quick action
                events.append(AgentEventItem(type: .userMessage(prompt)))
                Task {
                    await agent.run(prompt)
                }
            }
        }
        .sheet(isPresented: $isShowingAPIKeySheet) {
            APIKeySheet(isPresented: $isShowingAPIKeySheet, provider: agent.selectedProvider)
        }
    }

    private var headerView: some View {
        VStack(spacing: 0) {
            HStack {
                // Status indicator
                HStack(spacing: 6) {
                    Circle()
                        .fill(agent.isProcessing ? Color.orange : Color.green)
                        .frame(width: 8, height: 8)

                    Text(agent.currentPhase.rawValue.capitalized)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(agent.isProcessing ? .orange : .green)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(agent.isProcessing ? Color.orange.opacity(0.1) : Color.green.opacity(0.1))
                .cornerRadius(6)

                Spacer()

                // Provider picker
                Picker("", selection: $agent.selectedProvider) {
                    ForEach(AIProvider.allCases, id: \.self) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 130)
                .disabled(agent.isProcessing)
                .help("Select AI provider")

                // Model picker (changes based on provider)
                if agent.selectedProvider == .claude {
                    Picker("", selection: $agent.selectedModel) {
                        ForEach(ClaudeModel.allCases, id: \.self) { model in
                            Text(model.shortName).tag(model)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 120)
                    .disabled(agent.isProcessing)
                    .help("Select Claude model")
                } else {
                    Picker("", selection: $agent.selectedGeminiModel) {
                        ForEach(GeminiModel.allCases, id: \.self) { model in
                            Text(model.shortName).tag(model)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 160)
                    .disabled(agent.isProcessing)
                    .help("Select Gemini model")
                }

                // Delegate mode toggle
                Button(action: { agent.delegateMode.toggle() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "person.2.fill")
                            .font(.caption)
                        Text("Delegate")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(agent.delegateMode ? Color.orange.opacity(0.3) : Color.gray.opacity(0.1))
                    .foregroundColor(agent.delegateMode ? .orange : .secondary)
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .disabled(agent.isProcessing)
                .help("Delegate mode: only coordinate and delegate, no direct tool execution")

                // Cost tracker
                HStack(spacing: 4) {
                    Image(systemName: "dollarsign.circle")
                        .font(.caption)
                    Text("\(agent.totalCost, specifier: "%.4f")")
                        .font(.system(size: 11, design: .monospaced))
                }
                .foregroundColor(.secondary)

                // Context window usage
                HStack(spacing: 4) {
                    Image(systemName: "chart.bar.fill")
                        .font(.caption)
                    Text("\(Int(agent.contextUsagePercent))%")
                        .font(.system(size: 11, design: .monospaced))
                    // Mini progress bar
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(Color.gray.opacity(0.3))
                            Rectangle()
                                .fill(contextColor(for: agent.contextWarningLevel))
                                .frame(width: geo.size.width * CGFloat(agent.contextUsagePercent / 100))
                        }
                        .cornerRadius(2)
                    }
                    .frame(width: 40, height: 6)
                }
                .foregroundColor(contextColor(for: agent.contextWarningLevel))
                .help("Context window: \(agent.contextTokensUsed.formatted()) / \(agent.contextTokensMax.formatted()) tokens")

                // Current tool indicator
                if let tool = agent.currentToolCall {
                    HStack(spacing: 4) {
                        ProgressView()
                            .scaleEffect(0.6)
                        Text(tool)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.2))
                    .cornerRadius(6)
                }

                // Compact button - summarize with Gemini Flash
                Button(action: compactWithGemini) {
                    HStack(spacing: 4) {
                        if isCompacting {
                            ProgressView()
                                .scaleEffect(0.5)
                        } else {
                            Image(systemName: "arrow.down.doc")
                                .font(.caption)
                        }
                        Text("Compact")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.blue.opacity(0.2))
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .disabled(agent.isProcessing || isCompacting || events.count < 3)
                .help("Summarize context with Gemini Flash")

                // Second Opinion button
                Button(action: getSecondOpinion) {
                    HStack(spacing: 4) {
                        if isGettingSecondOpinion {
                            ProgressView()
                                .scaleEffect(0.5)
                        } else {
                            Image(systemName: "person.2.fill")
                                .font(.caption)
                        }
                        Text("2nd Opinion")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.purple.opacity(0.2))
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .disabled(agent.isProcessing || isGettingSecondOpinion || getLastAssistantMessage() == nil)
                .help("Get review from \(agent.selectedProvider == .claude ? "Gemini" : "Claude")")

                // Clear history button
                Button(action: clearSession) {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .disabled(agent.isProcessing)
                .help("Clear session history")

                // Settings button
                Button(action: { isShowingAPIKeySheet = true }) {
                    Image(systemName: "key.fill")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Configure API Key")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            // Working directory bar
            if let dir = workingDirectory {
                HStack {
                    Image(systemName: "folder.fill")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(dir)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.1))
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
    }

    private var planPanelView: some View {
        VStack(spacing: 0) {
            // Header row - always visible, clickable to expand/collapse
            Button(action: { withAnimation(.easeInOut(duration: 0.2)) { isPlanPanelExpanded.toggle() } }) {
                HStack {
                    Image(systemName: isPlanPanelExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(width: 16)

                    Image(systemName: "checklist")
                        .font(.caption)
                        .foregroundColor(.accentColor)

                    if let plan = agent.currentPlan {
                        Text(plan.title)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)

                        Spacer()

                        // Progress indicator
                        let completed = plan.steps.filter { $0.status == .completed }.count
                        let total = plan.steps.count
                        Text("\(completed)/\(total)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(.secondary)

                        // Progress bar
                        ProgressView(value: plan.progress)
                            .frame(width: 60)
                            .tint(plan.progress == 1.0 ? .green : .accentColor)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)

            // Expanded content - step list
            if isPlanPanelExpanded, let plan = agent.currentPlan {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
                        HStack(spacing: 8) {
                            // Status icon
                            Image(systemName: stepStatusIcon(step.status))
                                .font(.system(size: 10))
                                .foregroundColor(stepStatusColor(step.status))
                                .frame(width: 14)

                            // Step number
                            Text("\(index + 1).")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundColor(.secondary)
                                .frame(width: 16, alignment: .trailing)

                            // Step title
                            Text(step.title)
                                .font(.system(size: 11))
                                .foregroundColor(step.status == .completed ? .secondary : .primary)
                                .strikethrough(step.status == .completed || step.status == .skipped)
                                .lineLimit(1)

                            Spacer()

                            // Result preview if completed
                            if let result = step.result, !result.isEmpty {
                                Text(result.prefix(30) + (result.count > 30 ? "..." : ""))
                                    .font(.system(size: 9))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 2)
                        .background(step.status == .inProgress ? Color.accentColor.opacity(0.1) : Color.clear)
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
    }

    private func stepStatusIcon(_ status: PlanStepStatus) -> String {
        switch status {
        case .pending: return "circle"
        case .inProgress: return "circle.dotted"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "arrow.right.circle"
        }
    }

    private var watcherPanelView: some View {
        VStack(spacing: 0) {
            // Header row - always visible, clickable to expand/collapse
            Button(action: { withAnimation(.easeInOut(duration: 0.2)) { isWatcherPanelExpanded.toggle() } }) {
                HStack {
                    Image(systemName: isWatcherPanelExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(width: 16)

                    Image(systemName: "eye.fill")
                        .font(.caption)
                        .foregroundColor(.cyan)

                    Text("Meta Watcher")
                        .font(.system(size: 11, weight: .medium))

                    if agent.isWatcherRunning {
                        ProgressView()
                            .scaleEffect(0.5)
                    }

                    Spacer()

                    // Toggle watcher on/off
                    Toggle("", isOn: $agent.watcherEnabled)
                        .toggleStyle(.switch)
                        .scaleEffect(0.6)
                        .labelsHidden()

                    // Status summary
                    let warnings = agent.watcherOutputs.filter { $0.status == .warning || $0.status == .error }.count
                    let learnings = agent.watcherOutputs.filter { $0.status == .learning }.count

                    if warnings > 0 {
                        Text("\(warnings)⚠️")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                    }
                    if learnings > 0 {
                        Text("\(learnings)📝")
                            .font(.system(size: 10))
                            .foregroundColor(.green)
                    }

                    Text("\(agent.watcherOutputs.count)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)

            // Expanded content - watcher outputs
            if isWatcherPanelExpanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if agent.watcherOutputs.isEmpty {
                            Text("No observations yet. The watcher will analyze conversations as they happen.")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .italic()
                                .padding(.horizontal, 12)
                        } else {
                            ForEach(agent.watcherOutputs.reversed()) { output in
                                WatcherOutputRow(output: output)
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
                .frame(maxHeight: 150)
            }
        }
        .background(Color.cyan.opacity(0.05))
    }

    private func stepStatusColor(_ status: PlanStepStatus) -> Color {
        switch status {
        case .pending: return .secondary
        case .inProgress: return .orange
        case .completed: return .green
        case .failed: return .red
        case .skipped: return .gray
        }
    }

    private var inputView: some View {
        HStack(spacing: 12) {
            TextField("Ask Claude to help with code...", text: $inputText)
                .textFieldStyle(.plain)
                .font(.body)
                .focused($isInputFocused)
                .onSubmit(sendMessage)
                .disabled(agent.isProcessing)

            if agent.isProcessing {
                // Stop button when processing
                Button(action: stopGeneration) {
                    Image(systemName: "stop.fill")
                        .font(.title2)
                        .foregroundColor(.red)
                }
                .buttonStyle(.plain)
                .help("Stop generation")
            } else {
                // Send button when idle
                Button(action: sendMessage) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundColor(inputText.isEmpty ? .secondary : .accentColor)
                }
                .buttonStyle(.plain)
                .disabled(inputText.isEmpty)
            }
        }
        .padding()
        .background(Color(NSColor.controlBackgroundColor))
    }

    private func stopGeneration() {
        agent.stop()
        // Finalize any streaming message
        finalizeStreamingMessage()
        events.append(AgentEventItem(type: .thinking("Generation stopped")))
    }

    private func sendMessage() {
        guard !inputText.isEmpty else { return }
        let message = inputText
        inputText = ""

        events.append(AgentEventItem(type: .userMessage(message)))

        Task {
            await agent.run(message)
        }
    }

    private func setupEventSubscription() {
        Task {
            for await event in agent.eventPublisher.values {
                switch event {
                case .started:
                    break

                case .thinking(let text):
                    events.append(AgentEventItem(type: .thinking(text)))

                case .textDelta(let delta):
                    // Streaming: append to current streaming message or create new one
                    if let lastIndex = events.lastIndex(where: {
                        if case .streamingMessage = $0.type { return true }
                        return false
                    }) {
                        // Append to existing streaming message
                        if case .streamingMessage(let current) = events[lastIndex].type {
                            events[lastIndex] = AgentEventItem(type: .streamingMessage(current + delta))
                        }
                    } else {
                        // Start new streaming message
                        events.append(AgentEventItem(type: .streamingMessage(delta)))
                    }

                case .planCreated(let plan):
                    events.append(AgentEventItem(type: .planCreated(plan.title, plan.steps.count)))

                case .planStepStarted(let step):
                    events.append(AgentEventItem(type: .thinking("Starting: \(step.title)")))

                case .planStepCompleted(let step):
                    events.append(AgentEventItem(type: .thinking("Completed: \(step.title)")))

                case .toolCallStarted(let name, let input):
                    // Finalize any streaming message before tool call
                    finalizeStreamingMessage()
                    events.append(AgentEventItem(type: .toolCall(name: name, input: formatInput(input))))

                case .toolCallCompleted(let name, let result):
                    events.append(AgentEventItem(type: .toolResult(name: name, output: result.output, isError: result.isError)))

                case .subagentSpawned(_, let task):
                    events.append(AgentEventItem(type: .thinking("Spawning subagent for: \(task)")))

                case .subagentCompleted(_, _):
                    events.append(AgentEventItem(type: .thinking("Subagent completed")))

                case .memoryUpdated(let entry):
                    events.append(AgentEventItem(type: .thinking("Remembered: \(entry.content.prefix(50))...")))

                case .skillLoaded(let skillId):
                    events.append(AgentEventItem(type: .thinking("Loaded skill: \(skillId)")))

                case .response(let text):
                    // Final response - replace streaming message with final
                    finalizeStreamingMessage()
                    if !text.isEmpty {
                        events.append(AgentEventItem(type: .assistantMessage(text)))
                    }

                case .error(let error):
                    finalizeStreamingMessage()
                    events.append(AgentEventItem(type: .error(error)))

                case .completed:
                    finalizeStreamingMessage()

                case .sessionRestored(let messages):
                    // Display restored conversation history
                    for msg in messages {
                        if msg.role == "user" && !msg.isToolCall {
                            events.append(AgentEventItem(type: .userMessage(msg.content)))
                        } else if msg.role == "assistant" && !msg.isToolCall {
                            events.append(AgentEventItem(type: .assistantMessage(msg.content)))
                        } else if msg.isToolCall, let toolName = msg.toolName {
                            events.append(AgentEventItem(type: .toolCall(name: toolName, input: "")))
                        }
                    }
                }
            }
        }
    }

    /// Convert any pending streaming message to a finalized assistant message
    private func finalizeStreamingMessage() {
        if let lastIndex = events.lastIndex(where: {
            if case .streamingMessage = $0.type { return true }
            return false
        }) {
            if case .streamingMessage(let text) = events[lastIndex].type {
                events[lastIndex] = AgentEventItem(type: .assistantMessage(text))
            }
        }
    }

    private func formatInput(_ input: [String: Any]) -> String {
        input.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
    }

    private func contextColor(for level: Agent.ContextWarning) -> Color {
        switch level {
        case .low: return .green
        case .medium: return .yellow
        case .high: return .orange
        case .critical: return .red
        }
    }

    private func clearSession() {
        // Clear UI events
        events.removeAll()

        // Clear agent's conversation history
        agent.clearHistory()

        // Clear watcher outputs
        agent.watcherOutputs.removeAll()

        // Add a system message
        events.append(AgentEventItem(type: .thinking("Session cleared")))
    }

    /// Get the last assistant message from the events
    private func getLastAssistantMessage() -> String? {
        for event in events.reversed() {
            if case .assistantMessage(let text) = event.type {
                return text
            }
        }
        return nil
    }

    /// Request a second opinion from the other AI provider and feed it back into the conversation
    private func getSecondOpinion() {
        guard let lastMessage = getLastAssistantMessage() else { return }

        isGettingSecondOpinion = true
        let otherProvider = agent.selectedProvider == .claude ? "Gemini" : "Claude"

        // Add a thinking indicator
        events.append(AgentEventItem(type: .thinking("Getting second opinion from \(otherProvider)...")))

        Task {
            let review = await agent.getSecondOpinion(on: lastMessage)

            await MainActor.run {
                isGettingSecondOpinion = false

                // Show the review first
                events.append(AgentEventItem(type: .secondOpinion(provider: otherProvider, content: review)))

                // Now feed the feedback back to the original model
                let feedbackMessage = """
                \(otherProvider) has reviewed your response and has this feedback:

                ---
                \(review)
                ---

                Please reflect on this feedback, then continue with your next step. If the feedback raises valid concerns, address them. If you disagree with any points, briefly explain why, then proceed.
                """

                // Add as user message in UI
                events.append(AgentEventItem(type: .userMessage("[\(otherProvider) Feedback Injected]")))

                // Send to agent
                Task {
                    await agent.run(feedbackMessage)
                }
            }
        }
    }

    /// Compact context using Gemini Flash to extract learnings, goals, and accomplishments
    private func compactWithGemini() {
        isCompacting = true
        events.append(AgentEventItem(type: .thinking("Compacting context with Gemini Flash...")))

        Task {
            do {
                // Get Gemini API key
                guard let geminiKey = ProcessInfo.processInfo.environment["GEMINI_API_KEY"]
                    ?? UserDefaults.standard.string(forKey: "gemini_api_key"),
                    !geminiKey.isEmpty else {
                    throw NSError(domain: "Compact", code: -1, userInfo: [NSLocalizedDescriptionKey: "Gemini API key not configured"])
                }

                // Build conversation text from events
                var conversationText = ""
                for event in events {
                    switch event.type {
                    case .userMessage(let text):
                        conversationText += "USER: \(text)\n\n"
                    case .assistantMessage(let text):
                        conversationText += "ASSISTANT: \(text)\n\n"
                    case .toolCall(let name, let input):
                        conversationText += "TOOL CALL [\(name)]: \(input.prefix(200))\n\n"
                    case .toolResult(let name, let output, _):
                        conversationText += "TOOL RESULT [\(name)]: \(output.prefix(500))\n\n"
                    default:
                        break
                    }
                }

                // Call Gemini Flash API
                let modelId = "gemini-2.0-flash"
                guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent?key=\(geminiKey)") else {
                    throw NSError(domain: "Compact", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
                }

                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")

                let prompt = """
                Analyze this conversation and extract:

                ## Main Learnings
                What key information, facts, or insights were discovered?

                ## Goals
                What is the user trying to accomplish? What are the current objectives?

                ## Accomplishments
                What has been completed or achieved so far?

                ## Current State
                Where are we now? What's the next step?

                Be concise but comprehensive. Focus on actionable information needed to continue the work.

                CONVERSATION:
                \(conversationText)
                """

                let body: [String: Any] = [
                    "contents": [
                        ["parts": [["text": prompt]]]
                    ],
                    "generationConfig": [
                        "maxOutputTokens": 2000,
                        "temperature": 0.3
                    ]
                ]

                request.httpBody = try JSONSerialization.data(withJSONObject: body)

                let (data, response) = try await URLSession.shared.data(for: request)

                guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                    let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
                    throw NSError(domain: "Compact", code: -1, userInfo: [NSLocalizedDescriptionKey: "Gemini API error: \(errorBody.prefix(200))"])
                }

                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let candidates = json["candidates"] as? [[String: Any]],
                      let firstCandidate = candidates.first,
                      let content = firstCandidate["content"] as? [String: Any],
                      let parts = content["parts"] as? [[String: Any]],
                      let firstPart = parts.first,
                      let summary = firstPart["text"] as? String else {
                    throw NSError(domain: "Compact", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini response"])
                }

                await MainActor.run {
                    isCompacting = false

                    // Clear old events and add summary
                    let oldCount = events.count
                    events.removeAll()

                    // Add compaction summary as the new starting point
                    events.append(AgentEventItem(type: .compactionSummary(summary, oldCount)))
                }

            } catch {
                await MainActor.run {
                    isCompacting = false
                    events.append(AgentEventItem(type: .error("Compaction failed: \(error.localizedDescription)")))
                }
            }
        }
    }
}

// MARK: - Event Types

struct AgentEventItem: Identifiable {
    let id = UUID()
    let timestamp = Date()
    let type: EventType

    enum EventType {
        case userMessage(String)
        case assistantMessage(String)
        case streamingMessage(String)   // Message being streamed (shows cursor)
        case thinking(String)
        case toolCall(name: String, input: String)
        case toolResult(name: String, output: String, isError: Bool)
        case planCreated(String, Int) // title, stepCount
        case error(String)
        case secondOpinion(provider: String, content: String)
        case compactionSummary(String, Int) // summary, messagesCompacted
    }
}

// MARK: - Event View

struct EventView: View {
    let event: AgentEventItem

    var body: some View {
        switch event.type {
        case .userMessage(let text):
            UserMessageView(text: text)

        case .assistantMessage(let text):
            AssistantMessageView(text: text)

        case .streamingMessage(let text):
            StreamingMessageView(text: text)

        case .thinking(let text):
            ThinkingView(text: text)

        case .toolCall(let name, let input):
            ToolCallView(name: name, input: input)

        case .toolResult(let name, let output, let isError):
            ToolResultView(name: name, output: output, isError: isError)

        case .planCreated(let title, let stepCount):
            PlanCreatedView(title: title, stepCount: stepCount)

        case .error(let error):
            ErrorView(error: error)

        case .secondOpinion(let provider, let content):
            SecondOpinionView(provider: provider, content: content)

        case .compactionSummary(let summary, let count):
            CompactionSummaryView(summary: summary, messagesCompacted: count)
        }
    }
}

struct CompactionSummaryView: View {
    let summary: String
    let messagesCompacted: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "arrow.down.doc.fill")
                    .foregroundColor(.blue)
                Text("Context Compacted")
                    .font(.headline)
                Spacer()
                Text("\(messagesCompacted) messages → summary")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            Text(summary)
                .font(.body)
                .textSelection(.enabled)
        }
        .padding(12)
        .background(Color.blue.opacity(0.1))
        .cornerRadius(12)
    }
}

struct UserMessageView: View {
    let text: String

    var body: some View {
        HStack {
            Spacer()
            Text(text)
                .padding(12)
                .background(Color.accentColor.opacity(0.2))
                .cornerRadius(12)
        }
    }
}

struct AssistantMessageView: View {
    let text: String

    var body: some View {
        HStack(alignment: .top) {
            MarkdownTextView(text: text)
                .textSelection(.enabled)
                .padding(12)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(12)
            Spacer()
        }
    }
}

struct StreamingMessageView: View {
    let text: String
    @State private var showCursor = true

    var body: some View {
        HStack(alignment: .top) {
            HStack(alignment: .bottom, spacing: 0) {
                MarkdownTextView(text: text)
                    .textSelection(.enabled)

                // Blinking cursor
                Text("▌")
                    .foregroundColor(.accentColor)
                    .opacity(showCursor ? 1 : 0)
                    .animation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true), value: showCursor)
            }
            .padding(12)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(12)
            Spacer()
        }
        .onAppear {
            showCursor = true
        }
    }
}

// MARK: - Markdown Text View

struct MarkdownTextView: View {
    let text: String

    var body: some View {
        // Simple text display - no complex parsing to avoid SwiftUI layout loops
        Text(text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct ThinkingView: View {
    let text: String

    var body: some View {
        HStack {
            Image(systemName: "brain")
                .foregroundColor(.purple)
            Text(text)
                .font(.caption)
                .foregroundColor(.secondary)
                .italic()
            Spacer()
        }
        .padding(.horizontal, 12)
    }
}

struct ToolCallView: View {
    let name: String
    let input: String
    @State private var isExpanded = true // Start expanded by default

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: { isExpanded.toggle() }) {
                HStack {
                    Image(systemName: iconForTool(name))
                        .foregroundColor(.orange)
                        .font(.system(size: 14))
                    Text(name)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                // Show input parameters
                VStack(alignment: .leading, spacing: 4) {
                    Text("Input:")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(input)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.primary.opacity(0.9))
                        .textSelection(.enabled)
                        .lineLimit(10)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.2))
                .cornerRadius(6)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.15))
        .cornerRadius(10)
    }

    private func iconForTool(_ name: String) -> String {
        switch name {
        case "bash": return "terminal"
        case "read_file": return "doc.text"
        case "write_file": return "doc.badge.plus"
        case "edit_file": return "pencil"
        case "glob", "list_files": return "folder"
        case "grep", "search_files": return "magnifyingglass"
        case "todo_write": return "checklist"
        case "memory": return "brain"
        case "skill": return "lightbulb"
        case "task": return "arrow.triangle.branch"
        default: return "wrench"
        }
    }
}

struct ToolResultView: View {
    let name: String
    let output: String
    let isError: Bool
    @State private var isExpanded = true // Start expanded by default

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: { isExpanded.toggle() }) {
                HStack {
                    Image(systemName: isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundColor(isError ? .red : .green)
                        .font(.system(size: 14))
                    Text("\(name)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Text(isError ? "failed" : "completed")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(output.count) chars")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded && !output.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Output:")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    ScrollView {
                        Text(String(output.prefix(3000)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(isError ? .red.opacity(0.9) : .primary.opacity(0.9))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 250)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.2))
                .cornerRadius(6)
            }
        }
        .padding(10)
        .background(isError ? Color.red.opacity(0.15) : Color.green.opacity(0.1))
        .cornerRadius(10)
    }
}

struct ErrorView: View {
    let error: String

    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
                .foregroundColor(.red)
            Text(error)
                .foregroundColor(.red)
            Spacer()
        }
        .padding(12)
        .background(Color.red.opacity(0.1))
        .cornerRadius(8)
    }
}

struct SecondOpinionView: View {
    let provider: String
    let content: String
    @State private var isExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: { isExpanded.toggle() }) {
                HStack {
                    Image(systemName: "person.2.fill")
                        .foregroundColor(.purple)
                        .font(.system(size: 14))
                    Text("Second Opinion from \(provider)")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)

            if isExpanded {
                Text(content)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.purple.opacity(0.05))
                    .cornerRadius(6)
            }
        }
        .padding(12)
        .background(Color.purple.opacity(0.15))
        .cornerRadius(10)
    }
}

struct PlanCreatedView: View {
    let title: String
    let stepCount: Int

    var body: some View {
        HStack {
            Image(systemName: "list.bullet.clipboard")
                .foregroundColor(.blue)
            VStack(alignment: .leading) {
                Text("Plan: \(title)")
                    .font(.caption.bold())
                Text("\(stepCount) steps")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(Color.blue.opacity(0.1))
        .cornerRadius(8)
    }
}

struct ProcessingIndicator: View {
    let toolName: String?

    var body: some View {
        HStack {
            ProgressView()
                .scaleEffect(0.7)
            Text(toolName ?? "Thinking...")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
    }
}

// MARK: - Watcher Output Row

struct WatcherOutputRow: View {
    let output: Agent.WatcherOutput

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            // Status icon
            Text(output.status.rawValue)
                .font(.system(size: 12))
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                // Timestamp and message
                HStack {
                    Text(output.timestamp, style: .time)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)

                    Text(output.message)
                        .font(.system(size: 10))
                        .foregroundColor(statusColor)
                        .lineLimit(2)
                }

                // Suggestion if present
                if let suggestion = output.suggestion {
                    Text("💡 \(suggestion)")
                        .font(.system(size: 9))
                        .foregroundColor(.orange)
                        .italic()
                }

                // Learn content if present
                if let learn = output.learnContent {
                    Text("📝 \(learn.prefix(100))...")
                        .font(.system(size: 9))
                        .foregroundColor(.green)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(backgroundColor)
    }

    private var statusColor: Color {
        switch output.status {
        case .ok: return .primary
        case .warning: return .orange
        case .error: return .red
        case .learning: return .green
        case .correction: return .blue
        }
    }

    private var backgroundColor: Color {
        switch output.status {
        case .ok: return .clear
        case .warning: return .orange.opacity(0.1)
        case .error: return .red.opacity(0.1)
        case .learning: return .green.opacity(0.1)
        case .correction: return .blue.opacity(0.1)
        }
    }
}

// MARK: - API Key Sheet

struct APIKeySheet: View {
    @Binding var isPresented: Bool
    let provider: AIProvider
    @State private var apiKey = ""
    @State private var saveStatus = ""

    private var providerName: String {
        switch provider {
        case .claude: return "Anthropic"
        case .gemini: return "Google Gemini"
        }
    }

    private var placeholder: String {
        switch provider {
        case .claude: return "sk-ant-..."
        case .gemini: return "AIza..."
        }
    }

    var body: some View {
        VStack(spacing: 20) {
            Text("Configure \(providerName) API Key")
                .font(.headline)

            Text("Enter your \(providerName) API key. It will be stored securely in the macOS Keychain.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            SecureField(placeholder, text: $apiKey)
                .textFieldStyle(.roundedBorder)

            if !saveStatus.isEmpty {
                Text(saveStatus)
                    .font(.caption)
                    .foregroundColor(saveStatus.contains("Success") ? .green : .red)
            }

            HStack {
                Button("Cancel") {
                    isPresented = false
                }
                .keyboardShortcut(.escape)

                Spacer()

                Button("Save") {
                    let success: Bool
                    switch provider {
                    case .claude:
                        success = Agent.saveAPIKeyToKeychain(apiKey)
                    case .gemini:
                        success = Agent.saveGeminiKeyToKeychain(apiKey)
                    }

                    if success {
                        saveStatus = "Success! Restart the session to use the new key."
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            isPresented = false
                        }
                    } else {
                        saveStatus = "Failed to save key"
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(apiKey.isEmpty)
            }
        }
        .padding()
        .frame(width: 400)
    }
}

