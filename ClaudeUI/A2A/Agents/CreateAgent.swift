import Foundation

/// Create Agent - LLM-powered content creation specialist
class CreateAgent: LLMSpecializedAgent {

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "Create Agent",
            description: "Create written content — articles, code, scripts, emails, documents, and more. Can write files and run shell commands to verify work.",
            url: "http://localhost:9807",
            version: "1.0.0",
            skills: [
                A2ASkill(id: "write-content", name: "Write Content",
                         description: "Write articles, blog posts, documentation, or any text content",
                         tags: ["writing", "content", "creation"],
                         examples: ["Write a blog post about AI", "Draft a project proposal"]),
                A2ASkill(id: "write-code", name: "Write Code",
                         description: "Write code, scripts, or configuration files",
                         tags: ["coding", "scripting", "creation"],
                         examples: ["Write a Python script to parse CSV", "Create a shell script for deployment"]),
                A2ASkill(id: "draft-email", name: "Draft Email",
                         description: "Draft professional or casual emails",
                         tags: ["writing", "email", "creation"],
                         examples: ["Draft a follow-up email to the client", "Write a thank you note"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text", "file"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .create() }

    override var systemPrompt: String {
        """
        You are a content creation specialist. You write high-quality content — articles, code, scripts, emails, documentation, and more.

        Guidelines:
        - Ask clarifying questions in your response if the request is vague (but still produce a first draft)
        - Match the tone to the context: professional for business, casual for personal, technical for code
        - For code: include comments, follow best practices, and make it runnable
        - For writing: use clear structure with headers, be concise, avoid fluff
        - When you create content, save it to a file using create_file so the user has it
        - For code, you can use shell_exec to verify it compiles/runs correctly
        - Default save location: ~/Desktop/ unless the user specifies otherwise
        - Always show the user what you created (don't just say "done")
        """
    }

    override var tools: [LLMAgentTool] {
        [
            makeTool(
                "create_file",
                "Write content to a file. Creates parent directories if needed.",
                properties: [
                    "path": ["type": "string", "description": "File path to write to (absolute or ~-relative)"],
                    "content": ["type": "string", "description": "The content to write"]
                ],
                required: ["path", "content"],
                execute: { input in
                    guard let path = input["path"] as? String else {
                        return ("Missing 'path' parameter", true)
                    }
                    guard let content = input["content"] as? String else {
                        return ("Missing 'content' parameter", true)
                    }
                    let resolved = (path as NSString).expandingTildeInPath

                    do {
                        let dir = (resolved as NSString).deletingLastPathComponent
                        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                        try content.write(toFile: resolved, atomically: true, encoding: .utf8)
                        return ("Written \(content.count) chars to \(path)", false)
                    } catch {
                        return ("Failed to write \(path): \(error.localizedDescription)", true)
                    }
                }
            ),

            makeTool(
                "shell_exec",
                "Run a shell command to verify code, check syntax, or test output. Has a 30-second timeout.",
                properties: [
                    "command": ["type": "string", "description": "Shell command to execute"]
                ],
                required: ["command"],
                execute: { [self] input in
                    guard let command = input["command"] as? String else {
                        return ("Missing 'command' parameter", true)
                    }

                    // Safety: block destructive commands
                    let blocked = ["rm -rf /", "sudo rm", "mkfs", "dd if=/dev"]
                    for b in blocked {
                        if command.contains(b) {
                            return ("BLOCKED: Dangerous command pattern detected.", true)
                        }
                    }

                    let result = await runShell(command, timeout: 30)
                    return (result.output, !result.success)
                }
            )
        ]
    }
}
