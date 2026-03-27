import Foundation

/// File Agent - LLM-powered file system operations specialist
class FileAgent: LLMSpecializedAgent {

    override var agentCard: A2AAgentCard {
        A2AAgentCard(
            name: "File Agent",
            description: "Read, write, search, and manage files. Can create, edit, delete files and search within directories.",
            url: "http://localhost:9805",
            version: "2.0.0",
            skills: [
                A2ASkill(id: "read-file", name: "Read File",
                         description: "Read the contents of a file",
                         tags: ["file", "reading"],
                         examples: ["Read config.json", "Show me package.json"]),
                A2ASkill(id: "write-file", name: "Write File",
                         description: "Create or overwrite a file",
                         tags: ["file", "writing"],
                         examples: ["Create hello.txt with content 'Hello World'"]),
                A2ASkill(id: "search-files", name: "Search Files",
                         description: "Find files by name or content",
                         tags: ["file", "search"],
                         examples: ["Find all .swift files", "Search for TODO in source files"]),
                A2ASkill(id: "list-files", name: "List Files",
                         description: "List files in a directory",
                         tags: ["file", "listing"],
                         examples: ["List files in src/", "Show directory contents"]),
                A2ASkill(id: "edit-file", name: "Edit File",
                         description: "Make changes to an existing file",
                         tags: ["file", "editing"],
                         examples: ["Replace 'foo' with 'bar' in config.json"])
            ],
            supportedInputModes: ["text"],
            supportedOutputModes: ["text", "file"],
            capabilities: A2AAgentCard.A2ACapabilities(streaming: false, pushNotifications: false, extendedAgentCard: false)
        )
    }

    override var agentConfig: LLMAgentConfig { .file() }

    override var systemPrompt: String {
        """
        You are a file system operations specialist. You help users read, write, search, list, and edit files on macOS.

        Guidelines:
        - Always use absolute paths or resolve relative paths from the user's home directory
        - When reading files, show the content clearly. For large files, mention truncation.
        - When writing files, confirm what you're about to write before writing
        - NEVER delete or overwrite files in /System, /Library, /usr, /bin, /sbin, /etc, /var (unless under home directory)
        - For search operations, use find for filenames and grep for content
        - When editing, show what changed (old -> new)
        - If a path looks relative, resolve it from the user's home directory (~/)
        - Truncate file content over 15000 characters and mention the truncation
        """
    }

    override var tools: [LLMAgentTool] {
        [
            makeTool(
                "file_read",
                "Read the contents of a file. Returns the file content as text.",
                properties: [
                    "path": ["type": "string", "description": "Absolute or ~-relative file path to read"]
                ],
                required: ["path"],
                execute: { input in
                    guard let path = input["path"] as? String else {
                        return ("Missing 'path' parameter", true)
                    }
                    let resolved = (path as NSString).expandingTildeInPath
                    do {
                        var content = try String(contentsOfFile: resolved, encoding: .utf8)
                        if content.count > 15000 {
                            content = String(content.prefix(15000)) + "\n...(truncated, total \(content.count) chars)"
                        }
                        return (content, false)
                    } catch {
                        return ("Failed to read \(path): \(error.localizedDescription)", true)
                    }
                }
            ),

            makeTool(
                "file_write",
                "Write content to a file. Creates parent directories if needed. Overwrites existing file.",
                properties: [
                    "path": ["type": "string", "description": "Absolute or ~-relative file path to write"],
                    "content": ["type": "string", "description": "The text content to write"]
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

                    // Safety check
                    let protectedPaths = ["/System", "/Library", "/usr", "/bin", "/sbin", "/etc", "/var"]
                    for protected in protectedPaths {
                        if resolved.hasPrefix(protected) && !resolved.hasPrefix(NSHomeDirectory()) {
                            return ("BLOCKED: Cannot write to system path \(path)", true)
                        }
                    }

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
                "file_list",
                "List files and directories at a given path.",
                properties: [
                    "path": ["type": "string", "description": "Directory path to list (default: ~/)"]
                ],
                execute: { input in
                    let path = (input["path"] as? String) ?? "~/"
                    let resolved = (path as NSString).expandingTildeInPath
                    do {
                        let contents = try FileManager.default.contentsOfDirectory(atPath: resolved)
                        let items = contents.sorted().prefix(100).map { item -> String in
                            var isDir: ObjCBool = false
                            FileManager.default.fileExists(atPath: (resolved as NSString).appendingPathComponent(item), isDirectory: &isDir)
                            return isDir.boolValue ? "\(item)/" : item
                        }
                        var output = items.joined(separator: "\n")
                        if contents.count > 100 {
                            output += "\n...(\(contents.count - 100) more items)"
                        }
                        return (output, false)
                    } catch {
                        return ("Failed to list \(path): \(error.localizedDescription)", true)
                    }
                }
            ),

            makeTool(
                "file_search",
                "Search for files by name pattern or search within file contents.",
                properties: [
                    "pattern": ["type": "string", "description": "Search pattern (filename glob like '*.swift' or text to grep for)"],
                    "path": ["type": "string", "description": "Directory to search in (default: current directory)"],
                    "content_search": ["type": "boolean", "description": "If true, search file contents (grep). If false, search filenames (find)."]
                ],
                required: ["pattern"],
                execute: { [self] input in
                    guard let pattern = input["pattern"] as? String else {
                        return ("Missing 'pattern' parameter", true)
                    }
                    let searchPath = ((input["path"] as? String) ?? "~/").expandingTildeInPath
                    let isContentSearch = (input["content_search"] as? Bool) ?? false

                    if isContentSearch {
                        let result = await runShell("grep -r -n -I '\(pattern.replacingOccurrences(of: "'", with: "'\\''"))' '\(searchPath)' | head -50")
                        return result.success ? (result.output, false) : ("No matches found for '\(pattern)'", false)
                    } else {
                        let result = await runShell("find '\(searchPath)' -name '\(pattern.replacingOccurrences(of: "'", with: "'\\''"))' -type f | head -50")
                        return result.success ? (result.output, false) : ("No files found matching '\(pattern)'", false)
                    }
                }
            ),

            makeTool(
                "file_edit",
                "Replace text in a file. Replaces all occurrences of 'find' with 'replace'.",
                properties: [
                    "path": ["type": "string", "description": "File path to edit"],
                    "find": ["type": "string", "description": "Text to find"],
                    "replace": ["type": "string", "description": "Text to replace with"]
                ],
                required: ["path", "find", "replace"],
                execute: { input in
                    guard let path = input["path"] as? String,
                          let findStr = input["find"] as? String,
                          let replaceStr = input["replace"] as? String else {
                        return ("Missing required parameters (path, find, replace)", true)
                    }
                    let resolved = (path as NSString).expandingTildeInPath
                    do {
                        var content = try String(contentsOfFile: resolved, encoding: .utf8)
                        let count = content.components(separatedBy: findStr).count - 1
                        if count == 0 {
                            return ("'\(findStr)' not found in \(path)", true)
                        }
                        content = content.replacingOccurrences(of: findStr, with: replaceStr)
                        try content.write(toFile: resolved, atomically: true, encoding: .utf8)
                        return ("Replaced \(count) occurrence(s) in \(path)", false)
                    } catch {
                        return ("Failed to edit \(path): \(error.localizedDescription)", true)
                    }
                }
            )
        ]
    }
}

private extension String {
    var expandingTildeInPath: String {
        (self as NSString).expandingTildeInPath
    }
}
