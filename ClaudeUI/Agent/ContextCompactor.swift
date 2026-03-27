import Foundation

/// Manages context window and automatic compaction when approaching limits
@MainActor
class ContextCompactor {

    // MARK: - Configuration

    struct Config {
        var maxContextTokens: Int = 100_000      // Approximate context window
        var compactionThreshold: Double = 0.7    // Compact when 70% full
        var targetAfterCompaction: Double = 0.4  // Target 40% after compaction
        var minMessagesToKeep: Int = 8           // Always keep last N messages
        var summaryMaxTokens: Int = 3000         // Max tokens for summary
    }

    private let config: Config
    private let apiKey: String
    private let geminiApiKey: String
    private let model: String

    init(apiKey: String, geminiApiKey: String = "", model: String = "claude-sonnet-4-20250514", config: Config = Config()) {
        self.apiKey = apiKey
        self.geminiApiKey = geminiApiKey
        self.model = model
        self.config = config
    }

    // MARK: - Token Estimation

    /// Rough token estimation (4 chars per token average)
    func estimateTokens(_ text: String) -> Int {
        return max(1, text.count / 4)
    }

    func estimateTokens(for messages: [[String: Any]]) -> Int {
        var total = 0
        for message in messages {
            if let content = message["content"] as? String {
                total += estimateTokens(content)
            } else if let content = message["content"] as? [[String: Any]] {
                for block in content {
                    if let text = block["text"] as? String {
                        total += estimateTokens(text)
                    } else if let input = block["input"] as? [String: Any] {
                        // Tool inputs
                        let jsonStr = (try? JSONSerialization.data(withJSONObject: input))
                            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        total += estimateTokens(jsonStr)
                    }
                    if let content = block["content"] as? String {
                        // Tool results
                        total += estimateTokens(content)
                    }
                }
            }
        }
        return total
    }

    // MARK: - Compaction Check

    /// Check if compaction is needed
    func needsCompaction(messages: [[String: Any]], systemPromptTokens: Int) -> Bool {
        let messageTokens = estimateTokens(for: messages)
        let totalTokens = messageTokens + systemPromptTokens
        let threshold = Int(Double(config.maxContextTokens) * config.compactionThreshold)
        return totalTokens > threshold
    }

    // MARK: - Safe Split Point

    /// Find a split point that doesn't break tool_use/tool_result pairs
    /// Returns the number of messages to keep from the end
    private func findSafeSplitPoint(messages: [[String: Any]], minKeep: Int) -> Int {
        var keepCount = minKeep

        // Make sure we don't start with a user message containing tool_result
        // that would lose its matching tool_use
        while keepCount < messages.count {
            let splitIndex = messages.count - keepCount
            let firstKeptMessage = messages[splitIndex]

            // Check if first kept message is a user message with tool_result
            if let role = firstKeptMessage["role"] as? String, role == "user" {
                if let content = firstKeptMessage["content"] as? [[String: Any]] {
                    let hasToolResult = content.contains { block in
                        (block["type"] as? String) == "tool_result"
                    }
                    if hasToolResult {
                        // Need to also keep the previous assistant message with tool_use
                        keepCount += 1
                        continue
                    }
                }
            }

            // Also check if we're splitting right after an assistant message with tool_use
            // (the tool_result would be in the next message which we're keeping)
            if splitIndex > 0 {
                let lastSummarizedMessage = messages[splitIndex - 1]
                if let role = lastSummarizedMessage["role"] as? String, role == "assistant" {
                    if let content = lastSummarizedMessage["content"] as? [[String: Any]] {
                        let hasToolUse = content.contains { block in
                            (block["type"] as? String) == "tool_use"
                        }
                        if hasToolUse {
                            // The tool_result is in the kept section, but tool_use would be summarized
                            // Keep this assistant message too
                            keepCount += 1
                            continue
                        }
                    }
                }
            }

            // Found a safe split point
            break
        }

        return min(keepCount, messages.count)
    }

    // MARK: - Compaction

    /// Compact conversation history by summarizing older messages
    func compact(messages: [[String: Any]]) async throws -> CompactionResult {
        guard messages.count > config.minMessagesToKeep else {
            return CompactionResult(
                compactedMessages: messages,
                summary: nil,
                originalTokens: estimateTokens(for: messages),
                compactedTokens: estimateTokens(for: messages),
                messagesRemoved: 0
            )
        }

        let originalTokens = estimateTokens(for: messages)

        // Find a safe split point that doesn't break tool_use/tool_result pairs
        let keepCount = findSafeSplitPoint(messages: messages, minKeep: config.minMessagesToKeep)
        let messagesToSummarize = Array(messages.dropLast(keepCount))
        let messagesToKeep = Array(messages.suffix(keepCount))

        guard !messagesToSummarize.isEmpty else {
            return CompactionResult(
                compactedMessages: messages,
                summary: nil,
                originalTokens: originalTokens,
                compactedTokens: originalTokens,
                messagesRemoved: 0
            )
        }

        // Generate summary of older messages
        let summary = try await generateSummary(for: messagesToSummarize)

        // Create new message list with summary
        var compactedMessages: [[String: Any]] = []

        // Add summary as a user message followed by assistant acknowledgment
        // This prevents the agent from treating the summary as a new request
        compactedMessages.append([
            "role": "user",
            "content": "[CONTEXT RESTORED — Earlier conversation was compacted to save space]\n\n\(summary)\n\n[END CONTEXT — Continue working on the task above. Do NOT re-plan or re-explain. Just pick up where you left off and keep executing.]"
        ])
        compactedMessages.append([
            "role": "assistant",
            "content": "Understood, continuing where I left off."
        ])

        // Add kept messages
        compactedMessages.append(contentsOf: messagesToKeep)

        let compactedTokens = estimateTokens(for: compactedMessages)

        return CompactionResult(
            compactedMessages: compactedMessages,
            summary: summary,
            originalTokens: originalTokens,
            compactedTokens: compactedTokens,
            messagesRemoved: messagesToSummarize.count
        )
    }

    // MARK: - Summary Generation

    private func generateSummary(for messages: [[String: Any]]) async throws -> String {
        // Format messages for summary
        var conversationText = ""
        for message in messages {
            let role = message["role"] as? String ?? "unknown"

            if let content = message["content"] as? String {
                conversationText += "\(role.uppercased()): \(content)\n\n"
            } else if let content = message["content"] as? [[String: Any]] {
                for block in content {
                    if let text = block["text"] as? String {
                        conversationText += "\(role.uppercased()): \(text)\n\n"
                    } else if let name = block["name"] as? String {
                        // Tool use — include the input for context
                        let input = block["input"] as? [String: Any]
                        let inputStr: String
                        if let input = input,
                           let data = try? JSONSerialization.data(withJSONObject: input, options: []),
                           let str = String(data: data, encoding: .utf8) {
                            inputStr = String(str.prefix(300))
                        } else {
                            inputStr = ""
                        }
                        conversationText += "\(role.uppercased()) [Tool: \(name)] Input: \(inputStr)\n\n"
                    } else if block["type"] as? String == "tool_result" {
                        let output = block["content"] as? String ?? ""
                        let isError = block["is_error"] as? Bool ?? false
                        let truncated = String(output.prefix(800))
                        let prefix = isError ? "TOOL ERROR" : "TOOL RESULT"
                        conversationText += "\(prefix): \(truncated)\n\n"
                    }
                }
            }
        }

        let summaryPrompt = """
        You are summarizing a conversation between a user and an AI agent so the agent can continue working \
        after context compaction. The agent MUST be able to pick up exactly where it left off.

        Write the summary in this EXACT format:

        ## USER'S ORIGINAL REQUEST
        [What the user asked for — quote their words if possible]

        ## WHAT HAS BEEN DONE SO FAR
        [Bullet list of completed actions, tool calls made, results obtained]

        ## CURRENT STATE
        [What was happening at the end — what tool was just called, what was the result, what's next]

        ## KEY FACTS
        [Important details: file paths, names, phone numbers, URLs, error messages, etc.]

        ## WHAT TO DO NEXT
        [The immediate next step the agent should take to continue the task]

        CRITICAL RULES:
        - Preserve ALL specific details: names, numbers, paths, URLs, IDs
        - Preserve the user's exact intent — don't generalize
        - Note which tools/agents were used successfully and which failed
        - If the agent was delegating to specialized agents (Texting, Email, Browser, etc.), note that
        - Do NOT be vague. Be specific about what was done and what remains.

        CONVERSATION:
        \(conversationText)
        """

        // Try Anthropic first, fall back to Gemini
        if !apiKey.isEmpty {
            if let summary = try? await callAnthropicSummary(prompt: summaryPrompt) {
                return summary
            }
            print("[Compactor] Anthropic failed, trying Gemini fallback...")
        }

        if !geminiApiKey.isEmpty {
            if let summary = try? await callGeminiSummary(prompt: summaryPrompt) {
                return summary
            }
        }

        // Both failed — generate a basic local summary as last resort
        print("[Compactor] All API calls failed, using local fallback summary")
        return generateLocalSummary(from: conversationText)
    }

    // MARK: - Anthropic Summary Call

    private func callAnthropicSummary(prompt: String) async throws -> String {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let body: [String: Any] = [
            "model": model,
            "max_tokens": config.summaryMaxTokens,
            "messages": [
                ["role": "user", "content": prompt]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            print("[Compactor] Anthropic error: \(errorBody)")
            throw CompactionError.summaryGenerationFailed
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let firstBlock = content.first,
              let summary = firstBlock["text"] as? String else {
            throw CompactionError.invalidResponse
        }

        return summary
    }

    // MARK: - Gemini Summary Call

    private func callGeminiSummary(prompt: String) async throws -> String {
        let modelId = "gemini-3-flash-preview"
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelId):generateContent?key=\(geminiApiKey)")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: Any] = [
            "contents": [
                ["role": "user", "parts": [["text": prompt]]]
            ],
            "generationConfig": [
                "maxOutputTokens": config.summaryMaxTokens,
                "temperature": 0.3
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            print("[Compactor] Gemini error: \(errorBody)")
            throw CompactionError.summaryGenerationFailed
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first,
              let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              let firstPart = parts.first,
              let summary = firstPart["text"] as? String else {
            throw CompactionError.invalidResponse
        }

        return summary
    }

    // MARK: - Local Fallback Summary

    /// When both APIs fail, extract key info locally without LLM
    private func generateLocalSummary(from conversationText: String) -> String {
        let lines = conversationText.components(separatedBy: "\n")
        var userMessages: [String] = []
        var toolCalls: [String] = []
        var errors: [String] = []

        for line in lines {
            if line.hasPrefix("USER:") {
                userMessages.append(String(line.dropFirst(5).prefix(200)))
            } else if line.contains("[Tool:") {
                toolCalls.append(String(line.prefix(150)))
            } else if line.hasPrefix("TOOL ERROR:") {
                errors.append(String(line.prefix(200)))
            }
        }

        var summary = "## USER'S ORIGINAL REQUEST\n"
        summary += userMessages.first ?? "(unknown)"
        summary += "\n\n## WHAT HAS BEEN DONE SO FAR\n"
        for tool in toolCalls.suffix(20) {
            summary += "- \(tool)\n"
        }
        if !errors.isEmpty {
            summary += "\n## ERRORS\n"
            for error in errors.suffix(5) {
                summary += "- \(error)\n"
            }
        }
        summary += "\n## WHAT TO DO NEXT\nContinue working on the user's request."
        return summary
    }
}

// MARK: - Result Types

struct CompactionResult {
    let compactedMessages: [[String: Any]]
    let summary: String?
    let originalTokens: Int
    let compactedTokens: Int
    let messagesRemoved: Int

    var compressionRatio: Double {
        guard originalTokens > 0 else { return 1.0 }
        return Double(compactedTokens) / Double(originalTokens)
    }
}

enum CompactionError: Error {
    case summaryGenerationFailed
    case invalidResponse
}
