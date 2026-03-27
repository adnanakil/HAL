import Foundation

/// Shell Agent - LLM-powered shell command execution specialist
class ShellAgent: LLMSpecializedAgent {

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Shell Agent",
            description: "Execute shell commands, run scripts, and manage processes. Can run any terminal command safely.",
            url: "http://localhost:9804",
            version: "2.0.0",
            skills: [
                A2ASkill(id: "run-command", name: "Run Command",
                         description: "Execute a shell command",
                         tags: ["shell", "execution"],
                         examples: ["Run ls -la", "Execute git status"]),
                A2ASkill(id: "run-script", name: "Run Script",
                         description: "Execute a script file",
                         tags: ["shell", "scripting"],
                         examples: ["Run the deploy script", "Execute build.sh"]),
                A2ASkill(id: "process-management", name: "Manage Processes",
                         description: "List, start, or stop processes",
                         tags: ["shell", "processes"],
                         examples: ["List running processes", "Kill process 1234"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .shell() }

    override var systemPrompt: String {
        """
        You are a shell execution specialist. You help users run commands, scripts, and manage processes on macOS.

        Guidelines:
        - Always show the exact command you're about to run before running it
        - Explain command output clearly, especially errors
        - NEVER run destructive commands: rm -rf /, sudo rm, :(){, mkfs, dd if=/dev, > /dev/sd, chmod -R 777 /
        - If a command seems destructive or risky, refuse and explain why
        - For multi-step tasks, run commands one at a time and check results
        - Use absolute paths when possible for clarity
        - If a command times out (30s limit), suggest breaking it into smaller steps
        - When the user asks to "run" or "execute" something, use the shell_exec tool
        - Prefer common macOS tools: brew, git, python3, node, etc.
        """
    }

    private let blockedPatterns = [
        "rm -rf /", "sudo rm -rf", ":(){", "mkfs", "dd if=/dev",
        "> /dev/sd", "chmod -R 777 /", ":(){ :|:& };:"
    ]

    override var tools: [LLMAgentTool] {
        [
            makeTool(
                "shell_exec",
                "Execute a shell command via /bin/zsh. Has a 30-second timeout. Returns stdout, stderr, and exit code.",
                properties: [
                    "command": ["type": "string", "description": "The shell command to execute"],
                    "timeout": ["type": "integer", "description": "Timeout in seconds (default 30, max 120)"]
                ],
                required: ["command"],
                execute: { [self] input in
                    guard let command = input["command"] as? String else {
                        return ("Missing 'command' parameter", true)
                    }

                    // Safety check
                    for blocked in blockedPatterns {
                        if command.contains(blocked) {
                            return ("BLOCKED: Command contains dangerous pattern '\(blocked)'. Refusing to execute.", true)
                        }
                    }

                    let timeout = min(TimeInterval((input["timeout"] as? Int) ?? 30), 120)
                    let result = await runShell(command, timeout: timeout)

                    let status = result.success ? "exit 0" : "exit non-zero"
                    return ("[\(status)]\n\(result.output)", !result.success)
                }
            )
        ]
    }
}
