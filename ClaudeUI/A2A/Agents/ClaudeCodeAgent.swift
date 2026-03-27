import Foundation

/// Claude Code Agent - Delegates coding tasks to the Claude Code CLI (`claude -p`)
/// Unlike other agents, this one does NOT run its own LLM loop.
/// It passes the task directly to the Claude Code CLI which has its own full agent with
/// file editing, bash, search, and all coding tools built in.
class ClaudeCodeAgent: SpecializedAgent {

    /// Working directory for Claude Code to operate in (set by orchestrator)
    var workingDirectory: String?

    private static let claudePaths = [
        "\(NSHomeDirectory())/.local/bin/claude",
        "/usr/local/bin/claude",
        "/opt/homebrew/bin/claude"
    ]

    private static func findClaude() -> String? {
        for path in claudePaths {
            if FileManager.default.fileExists(atPath: path) {
                return path
            }
        }
        return nil
    }

    var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Claude Code Agent",
            description: "Full-powered coding agent via Claude Code CLI. Can read/write/edit files, run terminal commands, search codebases, create projects, fix bugs, refactor code, and run tests. Operates in a working directory with full filesystem access.",
            url: "http://localhost:9808",
            version: "1.0.0",
            skills: [
                A2ASkill(id: "code", name: "Write Code",
                         description: "Write new code, functions, classes, or entire projects",
                         tags: ["coding", "development"],
                         examples: ["Write a Python script that fetches weather data", "Create a Swift class for API networking"]),
                A2ASkill(id: "fix", name: "Fix Bugs",
                         description: "Debug and fix code issues",
                         tags: ["coding", "debug"],
                         examples: ["Fix the crash in main.swift", "Debug why the API returns 401"]),
                A2ASkill(id: "refactor", name: "Refactor Code",
                         description: "Refactor and improve existing code",
                         tags: ["coding", "refactor"],
                         examples: ["Refactor this class to use async/await", "Extract the validation logic into a separate module"]),
                A2ASkill(id: "build", name: "Build & Test",
                         description: "Build projects, run tests, fix build errors",
                         tags: ["coding", "build", "test"],
                         examples: ["Build the project and fix any errors", "Run the test suite"]),
                A2ASkill(id: "project", name: "Project Setup",
                         description: "Create new projects, add dependencies, configure tools",
                         tags: ["coding", "project"],
                         examples: ["Create a new SwiftUI app", "Add Alamofire dependency"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    func handleTask(_ message: A2AMessage) async throws -> A2AMessage {
        guard let userText = message.parts.first?.text else {
            return A2AMessage(role: .agent, text: "Error: No message content received")
        }

        guard let claudePath = Self.findClaude() else {
            return A2AMessage(role: .agent, text: "Error: Claude Code CLI not found. Install with: npm install -g @anthropic-ai/claude-code")
        }

        let result = await runClaudeCode(claudePath: claudePath, prompt: userText)
        return A2AMessage(role: .agent, text: result)
    }

    // MARK: - Claude Code Execution

    private func runClaudeCode(claudePath: String, prompt: String) async -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: claudePath)

        var args = [
            "--print",                          // Non-interactive mode
            "--output-format", "text",          // Plain text output
            "--dangerously-skip-permissions",   // Autonomous operation
            "--no-session-persistence",         // Don't save to sessions dir
            "--model", "sonnet",                // Use Sonnet for speed
        ]

        // Set working directory if available
        if let dir = workingDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: dir)
        }

        // Add the prompt as the final argument
        args.append(prompt)
        process.arguments = args

        // Inherit env so Claude Code can find API keys, node, etc.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "") + ":/usr/local/bin:/opt/homebrew/bin:\(NSHomeDirectory())/.local/bin"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()

            // Timeout after 5 minutes for complex coding tasks
            let timeoutTask = Task {
                try await Task.sleep(nanoseconds: 300_000_000_000)
                if process.isRunning {
                    process.terminate()
                }
            }

            process.waitUntilExit()
            timeoutTask.cancel()

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()

            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""

            if process.terminationStatus == 0 {
                if stdout.isEmpty {
                    return "Task completed (no output)"
                }
                // Truncate very long output
                if stdout.count > 15000 {
                    return String(stdout.prefix(15000)) + "\n\n...(output truncated)"
                }
                return stdout
            } else {
                var error = "Claude Code exited with status \(process.terminationStatus)"
                if !stderr.isEmpty {
                    error += "\n\nstderr:\n\(stderr.prefix(5000))"
                }
                if !stdout.isEmpty {
                    error += "\n\nstdout:\n\(stdout.prefix(5000))"
                }
                return error
            }
        } catch {
            return "Failed to run Claude Code: \(error.localizedDescription)"
        }
    }
}
