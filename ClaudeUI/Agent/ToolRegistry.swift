import Foundation
import Security

/// Registry of all available tools for the agent
class ToolRegistry {

    // MARK: - Keychain Helper

    private static func loadAPIKeyFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ClaudeUI",
            kSecAttrAccount as String: "anthropic_api_key",
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecSuccess, let data = result as? Data {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }
    private var tools: [String: Tool] = [:]
    private let workingDirectory: URL
    weak var processManager: ProcessManager?

    init(workingDirectory: URL, processManager: ProcessManager? = nil) {
        self.workingDirectory = workingDirectory
        self.processManager = processManager
        registerBuiltinTools()
        registerA2ATools()  // Register specialized A2A agent tools
    }

    // MARK: - Tool Protocol

    struct Tool {
        let definition: ToolDefinition
        let execute: ([String: JSONValue]) async -> ToolExecutionResult
    }

    // MARK: - Registration

    func register(_ tool: Tool) {
        tools[tool.definition.name] = tool
    }

    func get(_ name: String) -> Tool? {
        tools[name]
    }

    func all() -> [ToolDefinition] {
        tools.values.map { $0.definition }
    }

    /// Filter tools to only include allowed ones (used for specialized subagents)
    func filterToAllowed(_ allowed: Set<String>) {
        tools = tools.filter { allowed.contains($0.key) }
    }

    func allForAPI() -> [[String: Any]] {
        tools.values.map { tool in
            [
                "name": tool.definition.name,
                "description": tool.definition.description,
                "input_schema": [
                    "type": tool.definition.inputSchema.type,
                    "properties": tool.definition.inputSchema.properties.mapValues { prop in
                        var dict: [String: Any] = ["type": prop.type]
                        if let desc = prop.description { dict["description"] = desc }
                        if let enumVals = prop.enumValues { dict["enum"] = enumVals }
                        return dict
                    },
                    "required": tool.definition.inputSchema.required ?? []
                ] as [String: Any]
            ]
        }
    }

    /// Non-destructive filter: returns API tool definitions only for tools whose name is in the set
    func forAPI(allowedNames: Set<String>) -> [[String: Any]] {
        tools.values.filter { allowedNames.contains($0.definition.name) }.map { tool in
            [
                "name": tool.definition.name,
                "description": tool.definition.description,
                "input_schema": [
                    "type": tool.definition.inputSchema.type,
                    "properties": tool.definition.inputSchema.properties.mapValues { prop in
                        var dict: [String: Any] = ["type": prop.type]
                        if let desc = prop.description { dict["description"] = desc }
                        if let enumVals = prop.enumValues { dict["enum"] = enumVals }
                        return dict
                    },
                    "required": tool.definition.inputSchema.required ?? []
                ] as [String: Any]
            ]
        }
    }

    // MARK: - Execution

    func execute(_ name: String, input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let tool = tools[name] else {
            return .error("Unknown tool: \(name)")
        }
        return await tool.execute(input)
    }

    // MARK: - Built-in Tools

    private func registerBuiltinTools() {
        // Bash
        register(Tool(
            definition: ToolDefinition(
                name: "bash",
                description: "Execute a bash command. Use for running shell commands, scripts, git operations, etc. For long-running commands (servers, watch modes), use background=true.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "command": ToolProperty(type: "string", description: "The bash command to execute", items: nil, enumValues: nil),
                        "timeout": ToolProperty(type: "integer", description: "Timeout in seconds (default 120, max 600)", items: nil, enumValues: nil),
                        "background": ToolProperty(type: "boolean", description: "Run in background (for servers/long tasks). Returns process ID immediately.", items: nil, enumValues: nil)
                    ],
                    required: ["command"]
                ),
                category: .execution
            ),
            execute: { [weak self] input in
                await self?.executeBash(input) ?? .error("Registry deallocated")
            }
        ))

        // Read File
        register(Tool(
            definition: ToolDefinition(
                name: "read_file",
                description: "Read the contents of a file.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "path": ToolProperty(type: "string", description: "File path (relative or absolute)", items: nil, enumValues: nil),
                        "offset": ToolProperty(type: "integer", description: "Line number to start reading from (optional)", items: nil, enumValues: nil),
                        "limit": ToolProperty(type: "integer", description: "Max lines to read (optional)", items: nil, enumValues: nil)
                    ],
                    required: ["path"]
                ),
                category: .filesystem
            ),
            execute: { [weak self] input in
                self?.executeReadFile(input) ?? .error("Registry deallocated")
            }
        ))

        // Write File
        register(Tool(
            definition: ToolDefinition(
                name: "write_file",
                description: "Write content to a file, creating it if needed or overwriting if it exists.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "path": ToolProperty(type: "string", description: "File path to write to", items: nil, enumValues: nil),
                        "content": ToolProperty(type: "string", description: "Content to write", items: nil, enumValues: nil)
                    ],
                    required: ["path", "content"]
                ),
                category: .filesystem
            ),
            execute: { [weak self] input in
                self?.executeWriteFile(input) ?? .error("Registry deallocated")
            }
        ))

        // Edit File
        register(Tool(
            definition: ToolDefinition(
                name: "edit_file",
                description: "Edit a file by replacing a specific string. The old_string must match exactly.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "path": ToolProperty(type: "string", description: "File path to edit", items: nil, enumValues: nil),
                        "old_string": ToolProperty(type: "string", description: "Exact string to find and replace", items: nil, enumValues: nil),
                        "new_string": ToolProperty(type: "string", description: "Replacement string", items: nil, enumValues: nil)
                    ],
                    required: ["path", "old_string", "new_string"]
                ),
                category: .filesystem
            ),
            execute: { [weak self] input in
                self?.executeEditFile(input) ?? .error("Registry deallocated")
            }
        ))

        // Apply Patch
        register(Tool(
            definition: ToolDefinition(
                name: "apply_patch",
                description: "Apply a unified diff patch to one or more files. Use for multi-hunk or multi-file edits. The patch should be in standard unified diff format (like git diff output).",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "patch": ToolProperty(type: "string", description: "The unified diff patch to apply", items: nil, enumValues: nil)
                    ],
                    required: ["patch"]
                ),
                category: .filesystem
            ),
            execute: { [weak self] input in
                self?.executeApplyPatch(input) ?? .error("Registry deallocated")
            }
        ))

        // Glob (List Files)
        register(Tool(
            definition: ToolDefinition(
                name: "glob",
                description: "Find files matching a glob pattern.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "pattern": ToolProperty(type: "string", description: "Glob pattern (e.g., '**/*.swift')", items: nil, enumValues: nil),
                        "path": ToolProperty(type: "string", description: "Directory to search in (optional)", items: nil, enumValues: nil)
                    ],
                    required: ["pattern"]
                ),
                category: .filesystem
            ),
            execute: { [weak self] input in
                await self?.executeGlob(input) ?? .error("Registry deallocated")
            }
        ))

        // Grep (Search)
        register(Tool(
            definition: ToolDefinition(
                name: "grep",
                description: "Search for a pattern in files.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "pattern": ToolProperty(type: "string", description: "Regex pattern to search for", items: nil, enumValues: nil),
                        "path": ToolProperty(type: "string", description: "Directory or file to search (optional)", items: nil, enumValues: nil),
                        "include": ToolProperty(type: "string", description: "File pattern to include (e.g., '*.swift')", items: nil, enumValues: nil)
                    ],
                    required: ["pattern"]
                ),
                category: .filesystem
            ),
            execute: { [weak self] input in
                await self?.executeGrep(input) ?? .error("Registry deallocated")
            }
        ))

        // Web Fetch
        register(Tool(
            definition: ToolDefinition(
                name: "web_fetch",
                description: "Fetch content from a URL. Returns the page content converted to readable text/markdown. Use for documentation, API references, or web research.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "url": ToolProperty(type: "string", description: "The URL to fetch", items: nil, enumValues: nil),
                        "max_chars": ToolProperty(type: "integer", description: "Maximum characters to return (default 50000)", items: nil, enumValues: nil)
                    ],
                    required: ["url"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeWebFetch(input) ?? .error("Registry deallocated")
            }
        ))

        // Web Search
        register(Tool(
            definition: ToolDefinition(
                name: "web_search",
                description: "Search the web for information. Returns search results with titles, URLs, and snippets.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "query": ToolProperty(type: "string", description: "The search query", items: nil, enumValues: nil),
                        "count": ToolProperty(type: "integer", description: "Number of results (1-10, default 5)", items: nil, enumValues: nil)
                    ],
                    required: ["query"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeWebSearch(input) ?? .error("Registry deallocated")
            }
        ))

        // Image Analysis
        register(Tool(
            definition: ToolDefinition(
                name: "image",
                description: "Analyze an image using vision. Can describe images, read text (OCR), identify objects, analyze screenshots, etc.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "path": ToolProperty(type: "string", description: "Path to the image file", items: nil, enumValues: nil),
                        "prompt": ToolProperty(type: "string", description: "What to analyze or ask about the image (default: describe the image)", items: nil, enumValues: nil)
                    ],
                    required: ["path"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeImageAnalysis(input) ?? .error("Registry deallocated")
            }
        ))

        // Browser Control (Playwright/Chromium)
        register(Tool(
            definition: ToolDefinition(
                name: "browser",
                description: """
                    Control a Chromium browser via Playwright. A browser window will open.
                    Actions:
                    - navigate: Go to URL (also aliased as 'open')
                    - screenshot: Capture current page
                    - click: Click element by CSS selector or x,y coordinates
                    - type: Type text into a form field (requires selector)
                    - scroll: Scroll the page (direction: up/down)
                    - content: Get page text content
                    - html: Get page HTML source
                    - links: Get all links on page
                    - forms: Get all form elements (inputs, buttons)
                    - javascript: Run JS code on page
                    - close: Close browser

                    Workflow: navigate -> screenshot -> links/forms -> click -> screenshot
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Browser action", items: nil, enumValues: ["navigate", "open", "screenshot", "click", "type", "scroll", "content", "html", "links", "forms", "javascript", "close"]),
                        "url": ToolProperty(type: "string", description: "URL to navigate to", items: nil, enumValues: nil),
                        "selector": ToolProperty(type: "string", description: "CSS selector for click/type (e.g., 'button.submit', '#email', 'a[href*=unsubscribe]')", items: nil, enumValues: nil),
                        "text": ToolProperty(type: "string", description: "Text to type into field", items: nil, enumValues: nil),
                        "script": ToolProperty(type: "string", description: "JavaScript code to run", items: nil, enumValues: nil),
                        "direction": ToolProperty(type: "string", description: "Scroll direction: up or down", items: nil, enumValues: ["up", "down"]),
                        "x": ToolProperty(type: "integer", description: "X coordinate for click", items: nil, enumValues: nil),
                        "y": ToolProperty(type: "integer", description: "Y coordinate for click", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeBrowser(input) ?? .error("Registry deallocated")
            }
        ))

        // Firebase
        register(Tool(
            definition: ToolDefinition(
                name: "firebase",
                description: """
                    Interact with Firebase services. Actions:
                    - projects: List Firebase projects
                    - use: Select a project
                    - deploy: Deploy to Firebase (hosting, functions, rules, etc.)
                    - functions_log: View Cloud Functions logs
                    - firestore_get: Get a Firestore document
                    - firestore_set: Set/update a Firestore document
                    - firestore_delete: Delete a Firestore document
                    - firestore_query: Query Firestore collection
                    - auth_list: List users
                    - auth_create: Create a user
                    - auth_delete: Delete a user
                    - hosting_disable: Disable hosting
                    - emulators: Start local emulators
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Firebase action", items: nil, enumValues: ["projects", "use", "deploy", "functions_log", "firestore_get", "firestore_set", "firestore_delete", "firestore_query", "auth_list", "auth_create", "auth_delete", "hosting_disable", "emulators"]),
                        "project": ToolProperty(type: "string", description: "Project ID (for use action)", items: nil, enumValues: nil),
                        "target": ToolProperty(type: "string", description: "Deploy target: hosting, functions, firestore, storage, etc.", items: nil, enumValues: nil),
                        "collection": ToolProperty(type: "string", description: "Firestore collection path", items: nil, enumValues: nil),
                        "document": ToolProperty(type: "string", description: "Firestore document ID", items: nil, enumValues: nil),
                        "data": ToolProperty(type: "string", description: "JSON data for set operations", items: nil, enumValues: nil),
                        "query": ToolProperty(type: "string", description: "Query filter (field=value)", items: nil, enumValues: nil),
                        "email": ToolProperty(type: "string", description: "User email (for auth)", items: nil, enumValues: nil),
                        "password": ToolProperty(type: "string", description: "User password (for auth create)", items: nil, enumValues: nil),
                        "uid": ToolProperty(type: "string", description: "User UID (for auth delete)", items: nil, enumValues: nil),
                        "limit": ToolProperty(type: "integer", description: "Limit results", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeFirebase(input) ?? .error("Registry deallocated")
            }
        ))

        // Google Analytics
        register(Tool(
            definition: ToolDefinition(
                name: "analytics",
                description: """
                    Interact with Google Analytics. Actions:
                    - accounts: List GA4 accounts/properties
                    - realtime: Get realtime active users
                    - report: Run an analytics report
                    - events: List recent events
                    - track: Send a tracking event (Measurement Protocol)
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Analytics action", items: nil, enumValues: ["accounts", "realtime", "report", "events", "track"]),
                        "property_id": ToolProperty(type: "string", description: "GA4 property ID (e.g., 123456789)", items: nil, enumValues: nil),
                        "metric": ToolProperty(type: "string", description: "Metric to report (activeUsers, sessions, etc.)", items: nil, enumValues: nil),
                        "dimension": ToolProperty(type: "string", description: "Dimension to group by (country, deviceCategory, etc.)", items: nil, enumValues: nil),
                        "start_date": ToolProperty(type: "string", description: "Start date (YYYY-MM-DD or 7daysAgo)", items: nil, enumValues: nil),
                        "end_date": ToolProperty(type: "string", description: "End date (YYYY-MM-DD or today)", items: nil, enumValues: nil),
                        "event_name": ToolProperty(type: "string", description: "Event name for tracking", items: nil, enumValues: nil),
                        "event_params": ToolProperty(type: "string", description: "JSON event parameters", items: nil, enumValues: nil),
                        "measurement_id": ToolProperty(type: "string", description: "Measurement ID (G-XXXXXXXX) for tracking", items: nil, enumValues: nil),
                        "api_secret": ToolProperty(type: "string", description: "API secret for Measurement Protocol", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeAnalytics(input) ?? .error("Registry deallocated")
            }
        ))

        // Railway
        register(Tool(
            definition: ToolDefinition(
                name: "railway",
                description: """
                    Interact with Railway.app for deployments. Actions:
                    - status: Show project status
                    - projects: List projects
                    - services: List services in current project
                    - deploy: Trigger a deployment
                    - logs: View service logs
                    - variables: List environment variables
                    - variable_set: Set an environment variable
                    - variable_delete: Delete an environment variable
                    - up: Deploy local directory
                    - down: Remove deployment
                    - run: Run a command in the service environment
                    - domain: Add a custom domain
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Railway action", items: nil, enumValues: ["status", "projects", "services", "deploy", "logs", "variables", "variable_set", "variable_delete", "up", "down", "run", "domain"]),
                        "service": ToolProperty(type: "string", description: "Service name", items: nil, enumValues: nil),
                        "name": ToolProperty(type: "string", description: "Variable name or domain", items: nil, enumValues: nil),
                        "value": ToolProperty(type: "string", description: "Variable value", items: nil, enumValues: nil),
                        "command": ToolProperty(type: "string", description: "Command to run", items: nil, enumValues: nil),
                        "lines": ToolProperty(type: "integer", description: "Number of log lines", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeRailway(input) ?? .error("Registry deallocated")
            }
        ))

        // Xcode - Full App Publishing Cycle
        register(Tool(
            definition: ToolDefinition(
                name: "xcode",
                description: """
                    Full Xcode build and App Store publishing cycle. Actions:

                    BUILD & TEST:
                    - build: Build the project/workspace
                    - test: Run unit/UI tests
                    - clean: Clean build folder
                    - schemes: List available schemes
                    - destinations: List available simulators/devices

                    ARCHIVE & EXPORT:
                    - archive: Create an archive for distribution
                    - export: Export archive to IPA/app
                    - validate: Validate app before upload

                    APP STORE CONNECT:
                    - upload: Upload to App Store Connect
                    - testflight: Upload to TestFlight
                    - notarize: Notarize a macOS app
                    - staple: Staple notarization ticket

                    SIGNING & PROFILES:
                    - profiles: List provisioning profiles
                    - certificates: List signing certificates
                    - capabilities: Show app capabilities

                    INFO:
                    - info: Show project/target info
                    - version: Get/set version and build number
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Xcode action", items: nil, enumValues: ["build", "test", "clean", "schemes", "destinations", "archive", "export", "validate", "upload", "testflight", "notarize", "staple", "profiles", "certificates", "capabilities", "info", "version"]),
                        "project": ToolProperty(type: "string", description: "Path to .xcodeproj", items: nil, enumValues: nil),
                        "workspace": ToolProperty(type: "string", description: "Path to .xcworkspace", items: nil, enumValues: nil),
                        "scheme": ToolProperty(type: "string", description: "Build scheme", items: nil, enumValues: nil),
                        "configuration": ToolProperty(type: "string", description: "Build configuration (Debug/Release)", items: nil, enumValues: ["Debug", "Release"]),
                        "destination": ToolProperty(type: "string", description: "Build destination (e.g., 'platform=iOS Simulator,name=iPhone 15')", items: nil, enumValues: nil),
                        "archive_path": ToolProperty(type: "string", description: "Path for archive output", items: nil, enumValues: nil),
                        "export_path": ToolProperty(type: "string", description: "Path for export output", items: nil, enumValues: nil),
                        "export_options": ToolProperty(type: "string", description: "Path to ExportOptions.plist", items: nil, enumValues: nil),
                        "ipa_path": ToolProperty(type: "string", description: "Path to IPA file for upload", items: nil, enumValues: nil),
                        "app_path": ToolProperty(type: "string", description: "Path to .app bundle", items: nil, enumValues: nil),
                        "api_key": ToolProperty(type: "string", description: "App Store Connect API Key ID", items: nil, enumValues: nil),
                        "api_issuer": ToolProperty(type: "string", description: "App Store Connect API Issuer ID", items: nil, enumValues: nil),
                        "api_key_path": ToolProperty(type: "string", description: "Path to API key .p8 file", items: nil, enumValues: nil),
                        "apple_id": ToolProperty(type: "string", description: "Apple ID email (for altool)", items: nil, enumValues: nil),
                        "app_password": ToolProperty(type: "string", description: "App-specific password", items: nil, enumValues: nil),
                        "team_id": ToolProperty(type: "string", description: "Development team ID", items: nil, enumValues: nil),
                        "bundle_id": ToolProperty(type: "string", description: "App bundle identifier", items: nil, enumValues: nil),
                        "version": ToolProperty(type: "string", description: "Marketing version (e.g., 1.0.0)", items: nil, enumValues: nil),
                        "build_number": ToolProperty(type: "string", description: "Build number", items: nil, enumValues: nil),
                        "target": ToolProperty(type: "string", description: "Build target", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .execution
            ),
            execute: { [weak self] input in
                await self?.executeXcode(input) ?? .error("Registry deallocated")
            }
        ))

        // Mail
        register(Tool(
            definition: ToolDefinition(
                name: "mail",
                description: """
                    Control the macOS Mail app. Actions:
                    - send: Compose and send an email
                    - inbox: List recent inbox messages
                    - unread: List unread messages
                    - read: Read a specific email by index or subject search
                    - search: Search emails by subject AND/OR sender (use 'query' for subject, 'from' for sender)
                    - reply: Reply to an email
                    - accounts: List mail accounts
                    - mailboxes: List mailboxes/folders

                    Tips:
                    - Use 'from' parameter to filter by sender (e.g., from: "porsche" finds emails from Porsche)
                    - Use 'query' to search subjects (e.g., query: "macan")
                    - Combine both: from: "porsche", query: "macan" finds Porsche emails about Macan
                    """,
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Mail action", items: nil, enumValues: ["send", "inbox", "unread", "read", "search", "reply", "accounts", "mailboxes"]),
                        "to": ToolProperty(type: "string", description: "Recipient email address(es), comma-separated", items: nil, enumValues: nil),
                        "cc": ToolProperty(type: "string", description: "CC recipients", items: nil, enumValues: nil),
                        "subject": ToolProperty(type: "string", description: "Email subject", items: nil, enumValues: nil),
                        "body": ToolProperty(type: "string", description: "Email body content", items: nil, enumValues: nil),
                        "query": ToolProperty(type: "string", description: "Search query for subject", items: nil, enumValues: nil),
                        "from": ToolProperty(type: "string", description: "Filter by sender name or email (e.g., 'porsche' or 'john@example.com')", items: nil, enumValues: nil),
                        "index": ToolProperty(type: "integer", description: "Message index (1-based)", items: nil, enumValues: nil),
                        "limit": ToolProperty(type: "integer", description: "Number of messages to return (default 10)", items: nil, enumValues: nil),
                        "account": ToolProperty(type: "string", description: "Mail account name", items: nil, enumValues: nil),
                        "mailbox": ToolProperty(type: "string", description: "Mailbox name (INBOX, Sent, etc.)", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeMail(input) ?? .error("Registry deallocated")
            }
        ))

        // Learn Rule - Self-writing rules system
        register(Tool(
            definition: ToolDefinition(
                name: "learn_rule",
                description: "Save a learned rule, pattern, or skill for future reference. Use this when you discover something important about the codebase, make a mistake to avoid, or learn a useful technique. Rules persist across sessions.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "type": ToolProperty(type: "string", description: "Type of learning", items: nil, enumValues: ["rule", "pattern", "mistake", "skill", "preference"]),
                        "title": ToolProperty(type: "string", description: "Short title for the rule (e.g., 'Always check for null in migrations')", items: nil, enumValues: nil),
                        "content": ToolProperty(type: "string", description: "Detailed description of the rule, pattern, or skill", items: nil, enumValues: nil),
                        "context": ToolProperty(type: "string", description: "Optional context about when this applies (e.g., 'When working with PostgreSQL')", items: nil, enumValues: nil)
                    ],
                    required: ["type", "title", "content"]
                ),
                category: .memory
            ),
            execute: { [weak self] input in
                await self?.executeLearnRule(input) ?? .error("Registry deallocated")
            }
        ))

        // Gmail CLI - Using gogcli for Gmail operations
        register(Tool(
            definition: ToolDefinition(
                name: "gmail",
                description: "Interact with Gmail using the gog CLI. Search, read, send, delete emails, manage labels. Requires initial setup: run 'gog auth add your@gmail.com' in terminal first.",
                inputSchema: ToolInputSchema(
                    type: "object",
                    properties: [
                        "action": ToolProperty(type: "string", description: "Gmail action", items: nil, enumValues: ["search", "read", "send", "delete", "labels", "trash", "unread", "starred"]),
                        "query": ToolProperty(type: "string", description: "Gmail search query (e.g., 'from:example.com', 'is:unread', 'subject:invoice', 'newer_than:7d')", items: nil, enumValues: nil),
                        "message_id": ToolProperty(type: "string", description: "Message or thread ID for read/delete actions", items: nil, enumValues: nil),
                        "to": ToolProperty(type: "string", description: "Recipient email for send action", items: nil, enumValues: nil),
                        "subject": ToolProperty(type: "string", description: "Email subject for send action", items: nil, enumValues: nil),
                        "body": ToolProperty(type: "string", description: "Email body for send action", items: nil, enumValues: nil),
                        "limit": ToolProperty(type: "integer", description: "Max results to return (default 10)", items: nil, enumValues: nil),
                        "account": ToolProperty(type: "string", description: "Gmail account to use (if multiple configured)", items: nil, enumValues: nil)
                    ],
                    required: ["action"]
                ),
                category: .web
            ),
            execute: { [weak self] input in
                await self?.executeGmailCLI(input) ?? .error("Registry deallocated")
            }
        ))
    }

    // MARK: - Tool Implementations

    private func executeBash(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let command = input["command"]?.stringValue else {
            return .error("Missing 'command' parameter")
        }

        // Check for background mode - explicit or auto-detected
        let explicitBackground = input["background"]?.boolValue ?? false
        let autoBackground = shouldAutoBackground(command)
        let background = explicitBackground || autoBackground

        if background {
            guard let pm = processManager else {
                return .error("ProcessManager not available for background execution")
            }
            // Strip trailing & if present (we handle backgrounding ourselves)
            let cleanCommand = command.trimmingCharacters(in: .whitespaces)
                .hasSuffix("&") ? String(command.dropLast()).trimmingCharacters(in: .whitespaces) : command

            let processId = await pm.startProcess(command: cleanCommand, workingDirectory: workingDirectory)
            let reason = autoBackground && !explicitBackground ? " (auto-detected as long-running)" : ""
            return .success("""
                Started background process\(reason): \(processId.uuidString)
                Use the 'process' tool with action 'poll' to check status.
                Use action 'log' to get output, 'kill' to terminate.
                """)
        }

        // Get timeout (default 120s, max 600s)
        let timeoutSeconds = min(input["timeout"]?.intValue ?? 120, 600)

        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [workingDirectory] in
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/bash")
                task.arguments = ["-c", command]
                task.currentDirectoryURL = workingDirectory

                let outPipe = Pipe()
                let errPipe = Pipe()
                task.standardOutput = outPipe
                task.standardError = errPipe

                // Track if we've already resumed
                var hasResumed = false
                let resumeLock = NSLock()

                func safeResume(_ result: ToolExecutionResult) {
                    resumeLock.lock()
                    defer { resumeLock.unlock() }
                    guard !hasResumed else { return }
                    hasResumed = true
                    continuation.resume(returning: result)
                }

                do {
                    try task.run()

                    // Set up timeout
                    let timeoutWorkItem = DispatchWorkItem {
                        if task.isRunning {
                            task.terminate()
                            safeResume(.error("Command timed out after \(timeoutSeconds)s. For long-running commands (servers, watch modes), use background=true."))
                        }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timeoutWorkItem)

                    task.waitUntilExit()
                    timeoutWorkItem.cancel()

                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()

                    let output = String(data: outData, encoding: .utf8) ?? ""
                    let error = String(data: errData, encoding: .utf8) ?? ""

                    let combined = output + (error.isEmpty ? "" : "\nSTDERR:\n\(error)")
                    let isError = task.terminationStatus != 0

                    safeResume(ToolExecutionResult(
                        output: combined.isEmpty ? "(no output)" : String(combined.prefix(50000)),
                        isError: isError
                    ))
                } catch {
                    safeResume(.error("Failed: \(error.localizedDescription)"))
                }
            }
        }
    }

    private func executeReadFile(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let pathStr = input["path"]?.stringValue else {
            return .error("Missing 'path' parameter")
        }

        let path = resolvePath(pathStr)
        let offset = input["offset"]?.intValue ?? 0
        let limit = input["limit"]?.intValue

        do {
            let content = try String(contentsOfFile: path, encoding: .utf8)
            let lines = content.components(separatedBy: "\n")

            let startLine = max(0, offset)
            let endLine = limit != nil ? min(startLine + limit!, lines.count) : lines.count

            guard startLine < lines.count else {
                return .error("Offset \(offset) exceeds file length (\(lines.count) lines)")
            }

            let selectedLines = lines[startLine..<endLine]
            let numbered = selectedLines.enumerated().map { (idx, line) in
                String(format: "%6d│\t%@", startLine + idx + 1, line)
            }.joined(separator: "\n")

            return .success(numbered)
        } catch {
            return .error("Failed to read: \(error.localizedDescription)")
        }
    }

    private func executeWriteFile(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let pathStr = input["path"]?.stringValue,
              let content = input["content"]?.stringValue else {
            return .error("Missing 'path' or 'content' parameter")
        }

        let path = resolvePath(pathStr)

        do {
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try content.write(toFile: path, atomically: true, encoding: .utf8)
            return .success("Wrote \(content.count) characters to \(pathStr)")
        } catch {
            return .error("Failed to write: \(error.localizedDescription)")
        }
    }

    private func executeEditFile(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let pathStr = input["path"]?.stringValue,
              let oldString = input["old_string"]?.stringValue,
              let newString = input["new_string"]?.stringValue else {
            return .error("Missing required parameters")
        }

        let path = resolvePath(pathStr)

        do {
            var content = try String(contentsOfFile: path, encoding: .utf8)

            guard content.contains(oldString) else {
                return .error("Could not find the specified string in file")
            }

            let occurrences = content.components(separatedBy: oldString).count - 1
            content = content.replacingOccurrences(of: oldString, with: newString)
            try content.write(toFile: path, atomically: true, encoding: .utf8)

            return .success("Replaced \(occurrences) occurrence(s) in \(pathStr)")
        } catch {
            return .error("Failed to edit: \(error.localizedDescription)")
        }
    }

    private func executeApplyPatch(_ input: [String: JSONValue]) -> ToolExecutionResult {
        guard let patch = input["patch"]?.stringValue else {
            return .error("Missing 'patch' parameter")
        }

        let lines = patch.components(separatedBy: "\n")
        var currentFile: String?
        var hunks: [(file: String, oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, lines: [String])] = []
        var currentHunkLines: [String] = []
        var currentHunkInfo: (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int)?

        // Parse the unified diff
        for line in lines {
            if line.hasPrefix("--- ") {
                // Start of a new file diff - ignore this line, use +++ for the target
                continue
            } else if line.hasPrefix("+++ ") {
                // Target file path
                var path = String(line.dropFirst(4))
                // Remove "b/" prefix if present (git format)
                if path.hasPrefix("b/") {
                    path = String(path.dropFirst(2))
                }
                // Remove timestamp if present
                if let tabIndex = path.firstIndex(of: "\t") {
                    path = String(path[..<tabIndex])
                }
                currentFile = path.trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("@@ ") {
                // Save previous hunk if exists
                if let file = currentFile, let info = currentHunkInfo, !currentHunkLines.isEmpty {
                    hunks.append((file: file, oldStart: info.oldStart, oldCount: info.oldCount,
                                  newStart: info.newStart, newCount: info.newCount, lines: currentHunkLines))
                }
                currentHunkLines = []

                // Parse hunk header: @@ -oldStart,oldCount +newStart,newCount @@
                let pattern = #"@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#
                if let regex = try? NSRegularExpression(pattern: pattern),
                   let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let oldStart = Int(line[Range(match.range(at: 1), in: line)!]) ?? 1
                    let oldCount = match.range(at: 2).location != NSNotFound
                        ? Int(line[Range(match.range(at: 2), in: line)!]) ?? 1 : 1
                    let newStart = Int(line[Range(match.range(at: 3), in: line)!]) ?? 1
                    let newCount = match.range(at: 4).location != NSNotFound
                        ? Int(line[Range(match.range(at: 4), in: line)!]) ?? 1 : 1
                    currentHunkInfo = (oldStart, oldCount, newStart, newCount)
                }
            } else if line.hasPrefix("+") || line.hasPrefix("-") || line.hasPrefix(" ") {
                currentHunkLines.append(line)
            }
        }

        // Save last hunk
        if let file = currentFile, let info = currentHunkInfo, !currentHunkLines.isEmpty {
            hunks.append((file: file, oldStart: info.oldStart, oldCount: info.oldCount,
                          newStart: info.newStart, newCount: info.newCount, lines: currentHunkLines))
        }

        if hunks.isEmpty {
            return .error("No valid hunks found in patch")
        }

        // Group hunks by file
        var fileHunks: [String: [(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, lines: [String])]] = [:]
        for hunk in hunks {
            fileHunks[hunk.file, default: []].append((hunk.oldStart, hunk.oldCount, hunk.newStart, hunk.newCount, hunk.lines))
        }

        var results: [String] = []

        // Apply patches to each file
        for (filePath, hunks) in fileHunks {
            let fullPath = resolvePath(filePath)

            do {
                var fileLines: [String]
                if FileManager.default.fileExists(atPath: fullPath) {
                    let content = try String(contentsOfFile: fullPath, encoding: .utf8)
                    fileLines = content.components(separatedBy: "\n")
                } else {
                    // New file
                    fileLines = []
                }

                // Apply hunks in reverse order to preserve line numbers
                let sortedHunks = hunks.sorted { $0.oldStart > $1.oldStart }

                for hunk in sortedHunks {
                    let startIndex = max(0, hunk.oldStart - 1)

                    // Build the new lines for this hunk
                    var newLines: [String] = []
                    for hunkLine in hunk.lines {
                        if hunkLine.hasPrefix("+") {
                            newLines.append(String(hunkLine.dropFirst()))
                        } else if hunkLine.hasPrefix(" ") {
                            newLines.append(String(hunkLine.dropFirst()))
                        }
                        // Lines starting with "-" are removed (not added to newLines)
                    }

                    // Calculate how many lines to remove
                    let linesToRemove = hunk.oldCount

                    // Replace the lines
                    let endIndex = min(startIndex + linesToRemove, fileLines.count)
                    if startIndex <= fileLines.count {
                        fileLines.replaceSubrange(startIndex..<endIndex, with: newLines)
                    }
                }

                // Write the file
                let newContent = fileLines.joined(separator: "\n")
                let dir = (fullPath as NSString).deletingLastPathComponent
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try newContent.write(toFile: fullPath, atomically: true, encoding: .utf8)

                results.append("✓ \(filePath): applied \(hunks.count) hunk(s)")
            } catch {
                results.append("✗ \(filePath): \(error.localizedDescription)")
            }
        }

        return .success(results.joined(separator: "\n"))
    }

    private func executeGlob(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let pattern = input["pattern"]?.stringValue else {
            return .error("Missing 'pattern' parameter")
        }

        let pathStr = input["path"]?.stringValue ?? "."
        let searchPath = resolvePath(pathStr)

        // Use find command for glob matching
        let command = "find '\(searchPath)' -type f -name '\(pattern.replacingOccurrences(of: "**", with: "*"))' 2>/dev/null | head -100"
        return await executeBash(["command": .string(command)])
    }

    private func executeGrep(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let pattern = input["pattern"]?.stringValue else {
            return .error("Missing 'pattern' parameter")
        }

        let pathStr = input["path"]?.stringValue ?? "."
        let searchPath = resolvePath(pathStr)

        var command = "grep -rn '\(pattern.replacingOccurrences(of: "'", with: "'\\''"))' '\(searchPath)'"
        if let include = input["include"]?.stringValue {
            command += " --include='\(include)'"
        }
        command += " 2>/dev/null | head -100"

        return await executeBash(["command": .string(command)])
    }

    // MARK: - Learn Rule Implementation

    private static var rulesDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let rulesDir = appSupport.appendingPathComponent("ClaudeUI/rules", isDirectory: true)
        try? FileManager.default.createDirectory(at: rulesDir, withIntermediateDirectories: true)
        return rulesDir
    }

    private static var rulesFile: URL {
        rulesDirectory.appendingPathComponent("learned_rules.json")
    }

    struct LearnedRule: Codable {
        let id: UUID
        let type: String
        let title: String
        let content: String
        let context: String?
        let createdAt: Date
    }

    private func executeLearnRule(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let type = input["type"]?.stringValue,
              let title = input["title"]?.stringValue,
              let content = input["content"]?.stringValue else {
            return .error("Missing required parameters: type, title, content")
        }

        let context = input["context"]?.stringValue

        // Load existing rules
        var rules: [LearnedRule] = []
        if let data = try? Data(contentsOf: Self.rulesFile),
           let existingRules = try? JSONDecoder().decode([LearnedRule].self, from: data) {
            rules = existingRules
        }

        // Check for duplicate titles
        if rules.contains(where: { $0.title.lowercased() == title.lowercased() }) {
            return .success("Rule with title '\(title)' already exists. Use a different title to add a new rule.")
        }

        // Add new rule
        let newRule = LearnedRule(
            id: UUID(),
            type: type,
            title: title,
            content: content,
            context: context,
            createdAt: Date()
        )
        rules.append(newRule)

        // Save rules
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(rules)
            try data.write(to: Self.rulesFile)

            // Also write to CLAUDE.md format for easy reading
            try writeRulesToMarkdown(rules)

            return .success("✅ Learned: \(type.capitalized) - \(title)\n\nThis rule has been saved and will be available in future sessions.")
        } catch {
            return .error("Failed to save rule: \(error.localizedDescription)")
        }
    }

    private func writeRulesToMarkdown(_ rules: [LearnedRule]) throws {
        var md = "# Learned Rules\n\n"
        md += "_Auto-generated by HAL. Do not edit directly._\n\n"

        let groupedRules = Dictionary(grouping: rules) { $0.type }

        for (type, typeRules) in groupedRules.sorted(by: { $0.key < $1.key }) {
            md += "## \(type.capitalized)s\n\n"
            for rule in typeRules {
                md += "### \(rule.title)\n\n"
                md += rule.content + "\n\n"
                if let context = rule.context {
                    md += "_Context: \(context)_\n\n"
                }
            }
        }

        let mdFile = Self.rulesDirectory.appendingPathComponent("CLAUDE.md")
        try md.write(to: mdFile, atomically: true, encoding: .utf8)
    }

    /// Load learned rules as a string for the system prompt
    static func loadLearnedRulesForPrompt() -> String? {
        guard let data = try? Data(contentsOf: rulesFile),
              let rules = try? JSONDecoder().decode([LearnedRule].self, from: data),
              !rules.isEmpty else {
            return nil
        }

        var result = "\n\n## Learned Rules & Patterns\n\n"
        result += "You have learned the following from past sessions. Apply them when relevant:\n\n"

        let groupedRules = Dictionary(grouping: rules) { $0.type }

        for (type, typeRules) in groupedRules.sorted(by: { $0.key < $1.key }) {
            result += "### \(type.capitalized)s\n"
            for rule in typeRules {
                result += "- **\(rule.title)**: \(rule.content)"
                if let context = rule.context {
                    result += " (Context: \(context))"
                }
                result += "\n"
            }
            result += "\n"
        }

        return result
    }

    // MARK: - Gmail CLI Implementation

    private func logGmail(_ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let logLine = "[\(timestamp)] [GMAIL] \(message)\n"
        let logFile = URL(fileURLWithPath: "/tmp/hal_gmail.log")
        if let data = logLine.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logFile.path) {
                if let handle = try? FileHandle(forWritingTo: logFile) {
                    handle.seekToEndOfFile()
                    handle.write(data)
                    try? handle.close()
                }
            } else {
                try? data.write(to: logFile)
            }
        }
    }

    private func executeGmailCLI(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        logGmail("executeGmailCLI called")

        guard let action = input["action"]?.stringValue else {
            logGmail("ERROR: Missing action parameter")
            return .error("Missing 'action' parameter")
        }

        logGmail("Action: \(action)")

        let limit = input["limit"]?.intValue ?? 10
        let account = input["account"]?.stringValue ?? ""

        // Build environment with account
        var env = ProcessInfo.processInfo.environment
        env["GOG_ACCOUNT"] = account

        logGmail("Account: \(account), Limit: \(limit)")

        switch action {
        case "search":
            guard let query = input["query"]?.stringValue else {
                return .error("Missing 'query' parameter for search action")
            }
            logGmail("Search query: \(query)")
            return await runGogCommand(["gmail", "search", query, "--max", "\(limit)", "--json"], env: env)

        case "read":
            guard let messageId = input["message_id"]?.stringValue else {
                return .error("Missing 'message_id' parameter for read action")
            }
            logGmail("Read message: \(messageId)")
            return await runGogCommand(["gmail", "thread", messageId, "--plain"], env: env)

        case "send":
            guard let to = input["to"]?.stringValue,
                  let subject = input["subject"]?.stringValue,
                  let body = input["body"]?.stringValue else {
                return .error("Missing required parameters for send action: to, subject, body")
            }
            return await runGogCommand(["gmail", "send", "--to", to, "--subject", subject, "--body", body], env: env)

        case "delete":
            guard let messageId = input["message_id"]?.stringValue else {
                return .error("Missing 'message_id' parameter for delete action")
            }
            return await runGogCommand(["gmail", "trash", messageId], env: env)

        case "trash":
            guard let messageId = input["message_id"]?.stringValue else {
                return .error("Missing 'message_id' parameter for trash action")
            }
            return await runGogCommand(["gmail", "trash", messageId], env: env)

        case "labels":
            return await runGogCommand(["gmail", "labels", "--json"], env: env)

        case "unread":
            return await runGogCommand(["gmail", "search", "is:unread", "--max", "\(limit)", "--json"], env: env)

        case "starred":
            return await runGogCommand(["gmail", "search", "is:starred", "--max", "\(limit)", "--json"], env: env)

        default:
            return .error("Unknown gmail action: \(action). Available: search, read, send, delete, labels, trash, unread, starred")
        }
    }

    private func runGogCommand(_ args: [String], env: [String: String]) async -> ToolExecutionResult {
        logGmail("runGogCommand called with args: \(args.joined(separator: " "))")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/gog")
        process.arguments = args
        process.environment = env

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        logGmail("Starting process...")

        do {
            try process.run()
            logGmail("Process started, PID: \(process.processIdentifier)")
        } catch {
            logGmail("ERROR: Failed to start: \(error.localizedDescription)")
            return .error("Failed to start gog: \(error.localizedDescription). Install with: brew install steipete/tap/gogcli")
        }

        // Poll for completion with timeout
        let timeoutSeconds = 30
        var pollCount = 0
        for _ in 0..<(timeoutSeconds * 10) {
            if !process.isRunning { break }
            pollCount += 1
            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
        }

        logGmail("Process finished after \(pollCount) polls, isRunning: \(process.isRunning)")

        if process.isRunning {
            logGmail("ERROR: Timeout, terminating process")
            process.terminate()
            return .error("Gmail command timed out after \(timeoutSeconds) seconds")
        }

        logGmail("Reading output pipes...")

        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()

        logGmail("Output size: \(outputData.count) bytes, Error size: \(errorData.count) bytes")

        let output = String(data: outputData, encoding: .utf8) ?? ""
        let errorOutput = String(data: errorData, encoding: .utf8) ?? ""

        logGmail("Exit status: \(process.terminationStatus)")

        if process.terminationStatus != 0 {
            if errorOutput.contains("no credentials") || errorOutput.contains("auth") {
                logGmail("ERROR: Not authenticated")
                return .error("Gmail not authenticated. Run 'gog auth add your@gmail.com' in Terminal first.")
            }
            logGmail("ERROR: CLI error - \(errorOutput.prefix(200))")
            return .error("Gmail CLI error: \(errorOutput.isEmpty ? output : errorOutput)")
        }

        // Truncate very large outputs
        let maxLen = 50000
        let result = output.count > maxLen ? String(output.prefix(maxLen)) + "\n... (truncated)" : output
        logGmail("SUCCESS: Returning \(result.count) chars")
        return .success(result.isEmpty ? "Command completed" : result)
    }

    private func resolvePath(_ path: String) -> String {
        if path.hasPrefix("/") {
            return path
        }
        return workingDirectory.appendingPathComponent(path).path
    }

    // MARK: - Web Tools

    private func executeWebFetch(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let urlString = input["url"]?.stringValue else {
            return .error("Missing 'url' parameter")
        }

        guard let url = URL(string: urlString) else {
            return .error("Invalid URL: \(urlString)")
        }

        let maxChars = input["max_chars"]?.intValue ?? 50000

        do {
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 30

            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                return .error("Invalid response")
            }

            guard httpResponse.statusCode == 200 else {
                return .error("HTTP \(httpResponse.statusCode)")
            }

            guard let html = String(data: data, encoding: .utf8) else {
                return .error("Could not decode response as UTF-8")
            }

            // Convert HTML to readable text
            let text = htmlToText(html)
            let truncated = String(text.prefix(maxChars))

            return .success("URL: \(urlString)\n\n\(truncated)")
        } catch {
            return .error("Fetch failed: \(error.localizedDescription)")
        }
    }

    private func executeWebSearch(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let query = input["query"]?.stringValue else {
            return .error("Missing 'query' parameter")
        }

        let count = min(max(input["count"]?.intValue ?? 5, 1), 10)

        // Use DuckDuckGo HTML (no API key required)
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let searchUrl = "https://html.duckduckgo.com/html/?q=\(encoded)"

        guard let url = URL(string: searchUrl) else {
            return .error("Failed to construct search URL")
        }

        do {
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15

            let (data, _) = try await URLSession.shared.data(for: request)

            guard let html = String(data: data, encoding: .utf8) else {
                return .error("Could not decode search results")
            }

            // Parse DuckDuckGo HTML results
            let results = parseDuckDuckGoResults(html, maxResults: count)

            if results.isEmpty {
                return .success("No results found for: \(query)")
            }

            var output = "Search results for: \(query)\n\n"
            for (index, result) in results.enumerated() {
                output += "\(index + 1). \(result.title)\n"
                output += "   URL: \(result.url)\n"
                output += "   \(result.snippet)\n\n"
            }

            return .success(output)
        } catch {
            return .error("Search failed: \(error.localizedDescription)")
        }
    }

    // MARK: - HTML Parsing Helpers

    private func htmlToText(_ html: String) -> String {
        var text = html

        // Remove script and style blocks
        text = text.replacingOccurrences(of: "<script[^>]*>[\\s\\S]*?</script>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "<style[^>]*>[\\s\\S]*?</style>", with: "", options: .regularExpression)

        // Convert common elements to markdown-ish format
        text = text.replacingOccurrences(of: "<h1[^>]*>", with: "\n# ", options: .regularExpression)
        text = text.replacingOccurrences(of: "<h2[^>]*>", with: "\n## ", options: .regularExpression)
        text = text.replacingOccurrences(of: "<h3[^>]*>", with: "\n### ", options: .regularExpression)
        text = text.replacingOccurrences(of: "</h[1-6]>", with: "\n", options: .regularExpression)

        text = text.replacingOccurrences(of: "<li[^>]*>", with: "\n• ", options: .regularExpression)
        text = text.replacingOccurrences(of: "<br[^>]*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<p[^>]*>", with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "</p>", with: "\n", options: .regularExpression)

        // Remove all remaining tags
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)

        // Decode HTML entities
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        text = text.replacingOccurrences(of: "&lt;", with: "<")
        text = text.replacingOccurrences(of: "&gt;", with: ">")
        text = text.replacingOccurrences(of: "&quot;", with: "\"")
        text = text.replacingOccurrences(of: "&#39;", with: "'")

        // Clean up whitespace
        text = text.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "\n[ \\t]+", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct SearchResult {
        let title: String
        let url: String
        let snippet: String
    }

    private func parseDuckDuckGoResults(_ html: String, maxResults: Int) -> [SearchResult] {
        var results: [SearchResult] = []

        // DuckDuckGo HTML results are in <a class="result__a"> with <a class="result__snippet">
        let resultPattern = "<a[^>]*class=\"result__a\"[^>]*href=\"([^\"]+)\"[^>]*>([^<]+)</a>"
        let snippetPattern = "<a[^>]*class=\"result__snippet\"[^>]*>([^<]+)</a>"

        guard let resultRegex = try? NSRegularExpression(pattern: resultPattern, options: .caseInsensitive),
              let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: .caseInsensitive) else {
            return results
        }

        let range = NSRange(html.startIndex..., in: html)
        let resultMatches = resultRegex.matches(in: html, options: [], range: range)
        let snippetMatches = snippetRegex.matches(in: html, options: [], range: range)

        for (index, match) in resultMatches.prefix(maxResults).enumerated() {
            guard let urlRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else {
                continue
            }

            var url = String(html[urlRange])
            let title = String(html[titleRange]).trimmingCharacters(in: .whitespacesAndNewlines)

            // DuckDuckGo wraps URLs - extract the actual URL
            if url.contains("uddg="), let actualUrl = url.components(separatedBy: "uddg=").last?
                .components(separatedBy: "&").first?
                .removingPercentEncoding {
                url = actualUrl
            }

            var snippet = ""
            if index < snippetMatches.count {
                if let snippetRange = Range(snippetMatches[index].range(at: 1), in: html) {
                    snippet = String(html[snippetRange])
                        .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }

            results.append(SearchResult(title: title, url: url, snippet: snippet))
        }

        return results
    }

    /// Detects commands that should automatically run in background
    private func shouldAutoBackground(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespaces)

        // Explicit background request with &
        if trimmed.hasSuffix("&") {
            return true
        }

        // Known long-running server/watcher patterns
        let serverPatterns = [
            "npm start",
            "npm run dev",
            "npm run serve",
            "npm run watch",
            "yarn start",
            "yarn dev",
            "pnpm start",
            "pnpm dev",
            "node server",
            "nodemon",
            "python -m http.server",
            "python -m SimpleHTTPServer",
            "python manage.py runserver",  // Django
            "flask run",
            "uvicorn",
            "gunicorn",
            "rails server",
            "rails s",
            "php -S",                       // PHP built-in server
            "cargo run",                    // Often long-running
            "go run",                       // Often long-running
            "docker-compose up",
            "docker compose up",
            "kubectl port-forward",
            "ngrok",
            "live-server",
            "http-server",
            "serve -s",
            "vite",
            "webpack serve",
            "next dev",
            "gatsby develop",
            "hugo server",
            "jekyll serve",
        ]

        let lowercased = trimmed.lowercased()
        for pattern in serverPatterns {
            if lowercased.contains(pattern.lowercased()) {
                return true
            }
        }

        return false
    }

    // MARK: - Image Analysis

    private func executeImageAnalysis(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let pathStr = input["path"]?.stringValue else {
            return .error("Missing 'path' parameter")
        }

        let path = resolvePath(pathStr)
        let prompt = input["prompt"]?.stringValue ?? "Describe this image in detail."

        guard FileManager.default.fileExists(atPath: path) else {
            return .error("Image file not found: \(path)")
        }

        // Read the image and convert to base64
        guard let imageData = FileManager.default.contents(atPath: path) else {
            return .error("Could not read image file")
        }

        let base64Image = imageData.base64EncodedString()

        // Determine media type from extension
        let ext = (path as NSString).pathExtension.lowercased()
        let mediaType: String
        switch ext {
        case "png": mediaType = "image/png"
        case "gif": mediaType = "image/gif"
        case "webp": mediaType = "image/webp"
        default: mediaType = "image/jpeg"
        }

        // Call Claude API with vision
        guard let apiKey = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] ??
              Self.loadAPIKeyFromKeychain() else {
            return .error("No API key available for image analysis")
        }

        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 60

        let body: [String: Any] = [
            "model": "claude-sonnet-4-20250514",
            "max_tokens": 4096,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": mediaType,
                                "data": base64Image
                            ]
                        ],
                        [
                            "type": "text",
                            "text": prompt
                        ]
                    ]
                ]
            ]
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                let errorText = String(data: data, encoding: .utf8) ?? "Unknown error"
                return .error("Image analysis failed: \(errorText)")
            }

            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = json["content"] as? [[String: Any]],
                  let firstBlock = content.first,
                  let text = firstBlock["text"] as? String else {
                return .error("Could not parse image analysis response")
            }

            return .success(text)
        } catch {
            return .error("Image analysis failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Browser Control (Playwright)

    private func executeBrowser(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        // Path to browser agent script (use source directory where playwright is installed)
        let scriptPath = Bundle.main.path(forResource: "browser-agent", ofType: "js")
            ?? (Bundle.main.resourcePath.map { $0 + "/browser-agent.js" } ?? "browser-agent.js")

        switch action {
        case "open", "navigate":
            guard let urlStr = input["url"]?.stringValue else {
                return .error("Missing 'url' parameter")
            }
            return await runBrowserAgent(scriptPath, args: ["navigate", urlStr])

        case "screenshot":
            let result = await runBrowserAgent(scriptPath, args: ["screenshot"])
            // Parse the result to get the path
            if !result.isError,
               let data = result.output.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let path = json["path"] as? String {
                return .success("Screenshot saved to: \(path)\nUse the 'read' tool to view it.")
            }
            return result

        case "click":
            if let selector = input["selector"]?.stringValue {
                return await runBrowserAgent(scriptPath, args: ["click", selector])
            } else if let x = input["x"]?.intValue, let y = input["y"]?.intValue {
                return await runBrowserAgent(scriptPath, args: ["click-xy", String(x), String(y)])
            } else {
                return .error("Provide 'selector' (CSS selector) or 'x' and 'y' coordinates")
            }

        case "type":
            guard let selector = input["selector"]?.stringValue,
                  let text = input["text"]?.stringValue else {
                return .error("Missing 'selector' and 'text' parameters")
            }
            return await runBrowserAgent(scriptPath, args: ["type", selector, text])

        case "scroll", "scroll_down", "scroll_up":
            let direction = action == "scroll_up" ? "up" : (input["direction"]?.stringValue ?? "down")
            return await runBrowserAgent(scriptPath, args: ["scroll", direction])

        case "content", "get_text":
            return await runBrowserAgent(scriptPath, args: ["content"])

        case "html", "get_source":
            return await runBrowserAgent(scriptPath, args: ["html"])

        case "javascript", "evaluate":
            guard let script = input["script"]?.stringValue else {
                return .error("Missing 'script' parameter")
            }
            return await runBrowserAgent(scriptPath, args: ["evaluate", script])

        case "links":
            return await runBrowserAgent(scriptPath, args: ["links"])

        case "forms":
            return await runBrowserAgent(scriptPath, args: ["forms"])

        case "close":
            return await runBrowserAgent(scriptPath, args: ["close"])

        default:
            return .error("Unknown browser action: \(action). Available: open/navigate, screenshot, click, type, scroll, content, html, javascript, links, forms, close")
        }
    }

    private func runBrowserAgent(_ scriptPath: String, args: [String]) async -> ToolExecutionResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/node")
        process.arguments = [scriptPath] + args
        process.currentDirectoryURL = Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            return .error("Failed to start browser agent: \(error.localizedDescription)")
        }

        // Wait with timeout
        for _ in 0..<600 {  // 60 seconds max
            if !process.isRunning { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        if process.isRunning {
            process.terminate()
            return .error("Browser command timed out")
        }

        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()

        let output = String(data: outputData, encoding: .utf8) ?? ""
        let errorOutput = String(data: errorData, encoding: .utf8) ?? ""

        if process.terminationStatus != 0 {
            return .error("Browser error: \(errorOutput.isEmpty ? output : errorOutput)")
        }

        // Parse JSON output
        if let data = output.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? String {
                return .error(error)
            }
            // Format nicely for the agent
            if let content = json["content"] as? String {
                return .success(content)
            }
            if let links = json["links"] as? [[String: Any]] {
                let formatted = links.map { "- \($0["text"] ?? ""): \($0["href"] ?? "")" }.joined(separator: "\n")
                return .success("Links on page:\n\(formatted)")
            }
            if let forms = json["forms"] as? [[String: Any]] {
                let formatted = forms.map {
                    let tag = $0["tag"] as? String ?? ""
                    let type = $0["type"] as? String ?? ""
                    let name = $0["name"] as? String ?? $0["id"] as? String ?? ""
                    let placeholder = $0["placeholder"] as? String ?? ""
                    return "- <\(tag)> type=\(type) name=\(name) placeholder=\(placeholder)"
                }.joined(separator: "\n")
                return .success("Form elements:\n\(formatted)")
            }
            // Default: return pretty JSON
            if let prettyData = try? JSONSerialization.data(withJSONObject: json, options: .prettyPrinted),
               let prettyString = String(data: prettyData, encoding: .utf8) {
                return .success(prettyString)
            }
        }

        return .success(output)
    }

    private func runAppleScript(_ script: String) async -> ToolExecutionResult {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                task.arguments = ["-e", script]

                let outPipe = Pipe()
                let errPipe = Pipe()
                task.standardOutput = outPipe
                task.standardError = errPipe

                do {
                    try task.run()
                    task.waitUntilExit()

                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()

                    let output = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let error = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                    if task.terminationStatus != 0 {
                        continuation.resume(returning: .error(error.isEmpty ? "AppleScript failed" : error))
                    } else {
                        continuation.resume(returning: .success(output.isEmpty ? "OK" : output))
                    }
                } catch {
                    continuation.resume(returning: .error("Failed to run AppleScript: \(error.localizedDescription)"))
                }
            }
        }
    }

    // MARK: - Firebase

    private func executeFirebase(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        switch action {
        case "projects":
            return await executeBash(["command": .string("firebase projects:list")])

        case "use":
            guard let project = input["project"]?.stringValue else {
                return .error("Missing 'project' parameter")
            }
            return await executeBash(["command": .string("firebase use \(project)")])

        case "deploy":
            let target = input["target"]?.stringValue ?? ""
            let cmd = target.isEmpty ? "firebase deploy" : "firebase deploy --only \(target)"
            return await executeBash(["command": .string(cmd), "timeout": .int(300)])

        case "functions_log":
            let limit = input["limit"]?.intValue ?? 50
            return await executeBash(["command": .string("firebase functions:log --limit \(limit)")])

        case "firestore_get":
            guard let collection = input["collection"]?.stringValue,
                  let document = input["document"]?.stringValue else {
                return .error("Missing 'collection' or 'document' parameter")
            }
            return await executeBash(["command": .string("firebase firestore:document:get \(collection)/\(document)")])

        case "firestore_set":
            guard let collection = input["collection"]?.stringValue,
                  let document = input["document"]?.stringValue,
                  let data = input["data"]?.stringValue else {
                return .error("Missing 'collection', 'document', or 'data' parameter")
            }
            let escaped = data.replacingOccurrences(of: "'", with: "'\\''")
            return await executeBash(["command": .string("firebase firestore:document:set \(collection)/\(document) '\(escaped)'")])

        case "firestore_delete":
            guard let collection = input["collection"]?.stringValue,
                  let document = input["document"]?.stringValue else {
                return .error("Missing 'collection' or 'document' parameter")
            }
            return await executeBash(["command": .string("firebase firestore:document:delete \(collection)/\(document) --force")])

        case "firestore_query":
            guard let collection = input["collection"]?.stringValue else {
                return .error("Missing 'collection' parameter")
            }
            // Note: Firebase CLI doesn't have a direct query command, use emulator or admin SDK
            return await executeBash(["command": .string("firebase firestore:indexes --json")])

        case "auth_list":
            let limit = input["limit"]?.intValue ?? 100
            return await executeBash(["command": .string("firebase auth:export --limit \(limit) /dev/stdout --format json 2>/dev/null | head -100")])

        case "auth_create":
            guard let email = input["email"]?.stringValue,
                  let password = input["password"]?.stringValue else {
                return .error("Missing 'email' or 'password' parameter")
            }
            return await executeBash(["command": .string("firebase auth:import --hash-algo=STANDARD_SCRYPT <(echo '[{\"localId\":\"auto\",\"email\":\"\(email)\",\"passwordHash\":\"\(password)\"}]') 2>&1")])

        case "auth_delete":
            guard let uid = input["uid"]?.stringValue else {
                return .error("Missing 'uid' parameter")
            }
            return await executeBash(["command": .string("firebase auth:delete \(uid)")])

        case "hosting_disable":
            return await executeBash(["command": .string("firebase hosting:disable --force")])

        case "emulators":
            return await executeBash(["command": .string("firebase emulators:start"), "background": .bool(true)])

        default:
            return .error("Unknown Firebase action: \(action)")
        }
    }

    // MARK: - Google Analytics

    private func executeAnalytics(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        switch action {
        case "accounts":
            // Use gcloud to list GA4 accounts (requires gcloud CLI with analytics API enabled)
            return await executeBash(["command": .string("""
                gcloud alpha analytics accounts list --format=json 2>/dev/null || echo '{"error": "Install gcloud CLI and enable Analytics API"}'
                """)])

        case "realtime":
            guard let propertyId = input["property_id"]?.stringValue else {
                return .error("Missing 'property_id' parameter")
            }
            // Use GA4 Data API via gcloud
            return await executeBash(["command": .string("""
                curl -s -H "Authorization: Bearer $(gcloud auth print-access-token)" \\
                "https://analyticsdata.googleapis.com/v1beta/properties/\(propertyId):runRealtimeReport" \\
                -d '{"metrics":[{"name":"activeUsers"}]}'
                """)])

        case "report":
            guard let propertyId = input["property_id"]?.stringValue else {
                return .error("Missing 'property_id' parameter")
            }
            let metric = input["metric"]?.stringValue ?? "activeUsers"
            let dimension = input["dimension"]?.stringValue ?? "date"
            let startDate = input["start_date"]?.stringValue ?? "7daysAgo"
            let endDate = input["end_date"]?.stringValue ?? "today"

            return await executeBash(["command": .string("""
                curl -s -H "Authorization: Bearer $(gcloud auth print-access-token)" \\
                -H "Content-Type: application/json" \\
                "https://analyticsdata.googleapis.com/v1beta/properties/\(propertyId):runReport" \\
                -d '{"dateRanges":[{"startDate":"\(startDate)","endDate":"\(endDate)"}],"metrics":[{"name":"\(metric)"}],"dimensions":[{"name":"\(dimension)"}]}'
                """)])

        case "events":
            guard let propertyId = input["property_id"]?.stringValue else {
                return .error("Missing 'property_id' parameter")
            }
            return await executeBash(["command": .string("""
                curl -s -H "Authorization: Bearer $(gcloud auth print-access-token)" \\
                "https://analyticsdata.googleapis.com/v1beta/properties/\(propertyId):runReport" \\
                -d '{"dateRanges":[{"startDate":"7daysAgo","endDate":"today"}],"metrics":[{"name":"eventCount"}],"dimensions":[{"name":"eventName"}]}'
                """)])

        case "track":
            guard let measurementId = input["measurement_id"]?.stringValue,
                  let apiSecret = input["api_secret"]?.stringValue,
                  let eventName = input["event_name"]?.stringValue else {
                return .error("Missing 'measurement_id', 'api_secret', or 'event_name' parameter")
            }
            let params = input["event_params"]?.stringValue ?? "{}"
            return await executeBash(["command": .string("""
                curl -s -X POST "https://www.google-analytics.com/mp/collect?measurement_id=\(measurementId)&api_secret=\(apiSecret)" \\
                -H "Content-Type: application/json" \\
                -d '{"client_id":"agent_\(UUID().uuidString.prefix(8))","events":[{"name":"\(eventName)","params":\(params)}]}'
                """)])

        default:
            return .error("Unknown Analytics action: \(action)")
        }
    }

    // MARK: - Railway

    private func executeRailway(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        switch action {
        case "status":
            return await executeBash(["command": .string("railway status")])

        case "projects":
            return await executeBash(["command": .string("railway list")])

        case "services":
            return await executeBash(["command": .string("railway service")])

        case "deploy":
            return await executeBash(["command": .string("railway up --detach"), "timeout": .int(300)])

        case "logs":
            let service = input["service"]?.stringValue
            let lines = input["lines"]?.intValue ?? 100
            var cmd = "railway logs --tail \(lines)"
            if let svc = service {
                cmd += " --service \(svc)"
            }
            return await executeBash(["command": .string(cmd)])

        case "variables":
            let service = input["service"]?.stringValue
            var cmd = "railway variables"
            if let svc = service {
                cmd += " --service \(svc)"
            }
            return await executeBash(["command": .string(cmd)])

        case "variable_set":
            guard let name = input["name"]?.stringValue,
                  let value = input["value"]?.stringValue else {
                return .error("Missing 'name' or 'value' parameter")
            }
            let service = input["service"]?.stringValue
            var cmd = "railway variables set \(name)='\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
            if let svc = service {
                cmd += " --service \(svc)"
            }
            return await executeBash(["command": .string(cmd)])

        case "variable_delete":
            guard let name = input["name"]?.stringValue else {
                return .error("Missing 'name' parameter")
            }
            let service = input["service"]?.stringValue
            var cmd = "railway variables delete \(name)"
            if let svc = service {
                cmd += " --service \(svc)"
            }
            return await executeBash(["command": .string(cmd)])

        case "up":
            return await executeBash(["command": .string("railway up"), "timeout": .int(300)])

        case "down":
            return await executeBash(["command": .string("railway down --yes")])

        case "run":
            guard let command = input["command"]?.stringValue else {
                return .error("Missing 'command' parameter")
            }
            let service = input["service"]?.stringValue
            var cmd = "railway run \(command)"
            if let svc = service {
                cmd = "railway run --service \(svc) \(command)"
            }
            return await executeBash(["command": .string(cmd)])

        case "domain":
            guard let domain = input["name"]?.stringValue else {
                return .error("Missing 'name' parameter for domain")
            }
            return await executeBash(["command": .string("railway domain \(domain)")])

        default:
            return .error("Unknown Railway action: \(action)")
        }
    }

    // MARK: - Xcode

    private func executeXcode(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        // Build common xcodebuild arguments
        func buildArgs() -> String {
            var args: [String] = []
            if let workspace = input["workspace"]?.stringValue {
                args.append("-workspace '\(workspace)'")
            } else if let project = input["project"]?.stringValue {
                args.append("-project '\(project)'")
            }
            if let scheme = input["scheme"]?.stringValue {
                args.append("-scheme '\(scheme)'")
            }
            if let config = input["configuration"]?.stringValue {
                args.append("-configuration \(config)")
            }
            if let destination = input["destination"]?.stringValue {
                args.append("-destination '\(destination)'")
            }
            return args.joined(separator: " ")
        }

        switch action {
        // BUILD & TEST
        case "build":
            let args = buildArgs()
            let destination = input["destination"]?.stringValue ?? "generic/platform=iOS"
            return await executeBash(["command": .string("xcodebuild \(args) -destination '\(destination)' build 2>&1"), "timeout": .int(600)])

        case "test":
            let args = buildArgs()
            return await executeBash(["command": .string("xcodebuild \(args) test 2>&1"), "timeout": .int(600)])

        case "clean":
            let args = buildArgs()
            return await executeBash(["command": .string("xcodebuild \(args) clean 2>&1")])

        case "schemes":
            var cmd = "xcodebuild -list"
            if let workspace = input["workspace"]?.stringValue {
                cmd += " -workspace '\(workspace)'"
            } else if let project = input["project"]?.stringValue {
                cmd += " -project '\(project)'"
            }
            return await executeBash(["command": .string(cmd)])

        case "destinations":
            return await executeBash(["command": .string("xcrun simctl list devices available --json | head -200")])

        // ARCHIVE & EXPORT
        case "archive":
            let args = buildArgs()
            guard let archivePath = input["archive_path"]?.stringValue else {
                return .error("Missing 'archive_path' parameter")
            }
            return await executeBash(["command": .string("xcodebuild \(args) -archivePath '\(archivePath)' archive 2>&1"), "timeout": .int(900)])

        case "export":
            guard let archivePath = input["archive_path"]?.stringValue,
                  let exportPath = input["export_path"]?.stringValue else {
                return .error("Missing 'archive_path' or 'export_path' parameter")
            }
            let exportOptions = input["export_options"]?.stringValue ?? "ExportOptions.plist"
            return await executeBash(["command": .string("xcodebuild -exportArchive -archivePath '\(archivePath)' -exportPath '\(exportPath)' -exportOptionsPlist '\(exportOptions)' 2>&1"), "timeout": .int(600)])

        case "validate":
            guard let ipaPath = input["ipa_path"]?.stringValue else {
                return .error("Missing 'ipa_path' parameter")
            }
            // Use App Store Connect API authentication
            if let apiKey = input["api_key"]?.stringValue,
               let apiIssuer = input["api_issuer"]?.stringValue {
                return await executeBash(["command": .string("xcrun altool --validate-app -f '\(ipaPath)' -t ios --apiKey \(apiKey) --apiIssuer \(apiIssuer) 2>&1")])
            }
            // Fallback to Apple ID authentication
            guard let appleId = input["apple_id"]?.stringValue,
                  let appPassword = input["app_password"]?.stringValue else {
                return .error("Missing authentication: provide api_key+api_issuer or apple_id+app_password")
            }
            return await executeBash(["command": .string("xcrun altool --validate-app -f '\(ipaPath)' -t ios -u '\(appleId)' -p '\(appPassword)' 2>&1")])

        // APP STORE CONNECT
        case "upload", "testflight":
            guard let ipaPath = input["ipa_path"]?.stringValue else {
                return .error("Missing 'ipa_path' parameter")
            }
            // Use App Store Connect API authentication
            if let apiKey = input["api_key"]?.stringValue,
               let apiIssuer = input["api_issuer"]?.stringValue {
                return await executeBash(["command": .string("xcrun altool --upload-app -f '\(ipaPath)' -t ios --apiKey \(apiKey) --apiIssuer \(apiIssuer) 2>&1"), "timeout": .int(1800)])
            }
            // Fallback to Apple ID authentication
            guard let appleId = input["apple_id"]?.stringValue,
                  let appPassword = input["app_password"]?.stringValue else {
                return .error("Missing authentication: provide api_key+api_issuer or apple_id+app_password")
            }
            return await executeBash(["command": .string("xcrun altool --upload-app -f '\(ipaPath)' -t ios -u '\(appleId)' -p '\(appPassword)' 2>&1"), "timeout": .int(1800)])

        case "notarize":
            guard let appPath = input["app_path"]?.stringValue else {
                return .error("Missing 'app_path' parameter")
            }
            if let apiKey = input["api_key"]?.stringValue,
               let apiIssuer = input["api_issuer"]?.stringValue,
               let apiKeyPath = input["api_key_path"]?.stringValue {
                // Zip the app first, then submit
                let zipPath = "/tmp/\(UUID().uuidString).zip"
                return await executeBash(["command": .string("""
                    ditto -c -k --keepParent '\(appPath)' '\(zipPath)' && \
                    xcrun notarytool submit '\(zipPath)' --key '\(apiKeyPath)' --key-id '\(apiKey)' --issuer '\(apiIssuer)' --wait 2>&1
                    """), "timeout": .int(1800)])
            }
            guard let appleId = input["apple_id"]?.stringValue,
                  let appPassword = input["app_password"]?.stringValue,
                  let teamId = input["team_id"]?.stringValue else {
                return .error("Missing authentication: provide api credentials or apple_id+app_password+team_id")
            }
            let zipPath = "/tmp/\(UUID().uuidString).zip"
            return await executeBash(["command": .string("""
                ditto -c -k --keepParent '\(appPath)' '\(zipPath)' && \
                xcrun notarytool submit '\(zipPath)' --apple-id '\(appleId)' --password '\(appPassword)' --team-id '\(teamId)' --wait 2>&1
                """), "timeout": .int(1800)])

        case "staple":
            guard let appPath = input["app_path"]?.stringValue else {
                return .error("Missing 'app_path' parameter")
            }
            return await executeBash(["command": .string("xcrun stapler staple '\(appPath)' 2>&1")])

        // SIGNING & PROFILES
        case "profiles":
            return await executeBash(["command": .string("security find-identity -v -p codesigning && echo '\\n--- Provisioning Profiles ---' && ls -la ~/Library/MobileDevice/Provisioning\\ Profiles/ 2>/dev/null | head -20")])

        case "certificates":
            return await executeBash(["command": .string("security find-identity -v -p codesigning")])

        case "capabilities":
            guard let bundleId = input["bundle_id"]?.stringValue else {
                return .error("Missing 'bundle_id' parameter")
            }
            // Show entitlements from a built app or provisioning profile
            return await executeBash(["command": .string("""
                echo "Searching for capabilities in provisioning profiles..." && \
                find ~/Library/MobileDevice/Provisioning\\ Profiles -name "*.mobileprovision" -exec sh -c 'security cms -D -i "{}" 2>/dev/null | grep -A 50 "Entitlements" | head -60' \\; 2>/dev/null | head -100
                """)])

        // INFO
        case "info":
            var cmd = "xcodebuild -showBuildSettings"
            if let workspace = input["workspace"]?.stringValue {
                cmd += " -workspace '\(workspace)'"
            } else if let project = input["project"]?.stringValue {
                cmd += " -project '\(project)'"
            }
            if let scheme = input["scheme"]?.stringValue {
                cmd += " -scheme '\(scheme)'"
            }
            return await executeBash(["command": .string("\(cmd) 2>&1 | head -100")])

        case "version":
            // Get or set version
            if let version = input["version"]?.stringValue {
                // Set version using agvtool
                var cmds = ["cd '\(workingDirectory.path)'"]
                cmds.append("xcrun agvtool new-marketing-version \(version)")
                if let buildNumber = input["build_number"]?.stringValue {
                    cmds.append("xcrun agvtool new-version -all \(buildNumber)")
                }
                return await executeBash(["command": .string(cmds.joined(separator: " && "))])
            } else {
                // Get current version
                return await executeBash(["command": .string("cd '\(workingDirectory.path)' && xcrun agvtool what-marketing-version && xcrun agvtool what-version")])
            }

        default:
            return .error("Unknown Xcode action: \(action)")
        }
    }

    // MARK: - Mail Tool

    private func executeMail(_ input: [String: JSONValue]) async -> ToolExecutionResult {
        guard let action = input["action"]?.stringValue else {
            return .error("Missing 'action' parameter")
        }

        let limit = input["limit"]?.intValue ?? 10
        let account = input["account"]?.stringValue
        let mailbox = input["mailbox"]?.stringValue ?? "INBOX"

        switch action {
        case "send":
            guard let to = input["to"]?.stringValue,
                  let subject = input["subject"]?.stringValue,
                  let body = input["body"]?.stringValue else {
                return .error("Missing required parameters: 'to', 'subject', 'body'")
            }
            let cc = input["cc"]?.stringValue ?? ""

            // Escape special characters for AppleScript
            let escapedBody = body.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let escapedSubject = subject.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")

            var script = """
                tell application "Mail"
                    set newMessage to make new outgoing message with properties {subject:"\(escapedSubject)", content:"\(escapedBody)", visible:true}
                    tell newMessage
                """

            // Add recipients
            for recipient in to.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                script += """

                        make new to recipient at end of to recipients with properties {address:"\(recipient)"}
                    """
            }

            // Add CC if provided
            if !cc.isEmpty {
                for recipient in cc.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                    script += """

                        make new cc recipient at end of cc recipients with properties {address:"\(recipient)"}
                        """
                }
            }

            script += """

                    end tell
                    send newMessage
                end tell
                return "Email sent successfully to: \(to)"
                """

            return await runAppleScript(script)

        case "inbox", "unread":
            let unreadOnly = action == "unread"

            var script: String
            if let acc = account {
                // Specific account requested - use direct index access for speed
                script = """
                    with timeout of 30 seconds
                        tell application "Mail"
                            set msgList to {}
                            try
                                set targetMailbox to mailbox "\(mailbox)" of account "\(acc)"
                                set totalMsgs to count of messages of targetMailbox
                                set maxToCheck to \(min(limit * 2, 50))
                                if totalMsgs < maxToCheck then set maxToCheck to totalMsgs
                                repeat with i from 1 to maxToCheck
                                    if (count of msgList) ≥ \(limit) then exit repeat
                                    set m to message i of targetMailbox
                                    \(unreadOnly ? "if read status of m is false then" : "")
                                        set senderName to sender of m
                                        set msgSubject to subject of m
                                        set msgDate to date received of m as string
                                        set isRead to "unread"
                                        if read status of m then set isRead to "read"
                                        set end of msgList to (i as string) & ". [" & isRead & "] From: " & senderName & " | Subject: " & msgSubject & " | Date: " & msgDate
                                    \(unreadOnly ? "end if" : "")
                                end repeat
                            end try
                                return "No \(unreadOnly ? "unread " : "")messages found"
                            end if
                            set AppleScript's text item delimiters to linefeed
                            return msgList as string
                        end tell
                    end timeout
                    """
            } else {
                // No account specified - use first account with timeout and index access
                script = """
                    with timeout of 30 seconds
                        tell application "Mail"
                            set msgList to {}
                            set globalCount to 0
                            repeat with acct in accounts
                                if globalCount ≥ \(limit) then exit repeat
                                try
                                    set acctName to name of acct
                                    set targetMailbox to mailbox "\(mailbox)" of acct
                                    set totalMsgs to count of messages of targetMailbox
                                    set maxToCheck to \(min(limit * 2, 30))
                                    if totalMsgs < maxToCheck then set maxToCheck to totalMsgs
                                    repeat with i from 1 to maxToCheck
                                        if globalCount ≥ \(limit) then exit repeat
                                        set m to message i of targetMailbox
                                        \(unreadOnly ? "if read status of m is false then" : "")
                                            set globalCount to globalCount + 1
                                            set senderName to sender of m
                                            set msgSubject to subject of m
                                            set msgDate to date received of m as string
                                            set isRead to "unread"
                                            if read status of m then set isRead to "read"
                                            set end of msgList to (globalCount as string) & ". [" & isRead & "] [" & acctName & "] From: " & senderName & " | Subject: " & msgSubject & " | Date: " & msgDate
                                        \(unreadOnly ? "end if" : "")
                                    end repeat
                                end try
                            end repeat
                            if (count of msgList) = 0 then
                                return "No \(unreadOnly ? "unread " : "")messages found in any account"
                            end if
                            set AppleScript's text item delimiters to linefeed
                            return msgList as string
                        end tell
                    end timeout
                    """
            }

            return await runAppleScript(script)

        case "read":
            let index = input["index"]?.intValue ?? 1
            let searchSubject = input["subject"]?.stringValue

            var script: String
            if let subj = searchSubject {
                let escapedSubj = subj.replacingOccurrences(of: "\"", with: "\\\"")
                if let acc = account {
                    script = """
                        with timeout of 30 seconds
                            tell application "Mail"
                                set targetMailbox to mailbox "\(mailbox)" of account "\(acc)"
                                set totalMsgs to count of messages of targetMailbox
                                repeat with i from 1 to (totalMsgs min 100)
                                    set m to message i of targetMailbox
                                    if subject of m contains "\(escapedSubj)" then
                                        set msgContent to content of m
                                        set msgSubject to subject of m
                                        set msgSender to sender of m
                                        set msgDate to date received of m as string
                                        return "From: " & msgSender & linefeed & "Subject: " & msgSubject & linefeed & "Date: " & msgDate & linefeed & linefeed & msgContent
                                    end if
                                end repeat
                                return "No message found with subject containing: \(escapedSubj)"
                            end tell
                        end timeout
                        """
                } else {
                    script = """
                        with timeout of 30 seconds
                            tell application "Mail"
                                repeat with acct in accounts
                                    try
                                        set targetMailbox to mailbox "\(mailbox)" of acct
                                        set totalMsgs to count of messages of targetMailbox
                                        repeat with i from 1 to (totalMsgs min 50)
                                            set m to message i of targetMailbox
                                            if subject of m contains "\(escapedSubj)" then
                                                set msgContent to content of m
                                                set msgSubject to subject of m
                                                set msgSender to sender of m
                                                set msgDate to date received of m as string
                                                return "From: " & msgSender & linefeed & "Subject: " & msgSubject & linefeed & "Date: " & msgDate & linefeed & linefeed & msgContent
                                            end if
                                        end repeat
                                    end try
                                end repeat
                                return "No message found with subject containing: \(escapedSubj)"
                            end tell
                        end timeout
                        """
                }
            } else {
                if let acc = account {
                    script = """
                        with timeout of 30 seconds
                            tell application "Mail"
                                set targetMailbox to mailbox "\(mailbox)" of account "\(acc)"
                                set totalMsgs to count of messages of targetMailbox
                                if totalMsgs < \(index) then
                                    return "Message index \(index) not found. Only " & totalMsgs & " messages available."
                                end if
                                set m to message \(index) of targetMailbox
                                set msgContent to content of m
                                set msgSubject to subject of m
                                set msgSender to sender of m
                                set msgDate to date received of m as string
                                return "From: " & msgSender & linefeed & "Subject: " & msgSubject & linefeed & "Date: " & msgDate & linefeed & linefeed & msgContent
                            end tell
                        end timeout
                        """
                } else {
                    // Without account, use first account's inbox
                    script = """
                        with timeout of 30 seconds
                            tell application "Mail"
                                repeat with acct in accounts
                                    try
                                        set targetMailbox to mailbox "\(mailbox)" of acct
                                        set totalMsgs to count of messages of targetMailbox
                                        if totalMsgs ≥ \(index) then
                                            set m to message \(index) of targetMailbox
                                            set msgContent to content of m
                                            set msgSubject to subject of m
                                            set msgSender to sender of m
                                            set msgDate to date received of m as string
                                            return "From: " & msgSender & linefeed & "Subject: " & msgSubject & linefeed & "Date: " & msgDate & linefeed & linefeed & msgContent
                                        end if
                                    end try
                                end repeat
                                return "Message index \(index) not found."
                            end tell
                        end timeout
                        """
                }
            }

            return await runAppleScript(script)

        case "search":
            let subjectQuery = input["query"]?.stringValue
            let fromQuery = input["from"]?.stringValue

            guard subjectQuery != nil || fromQuery != nil else {
                return .error("Missing 'query' (subject) or 'from' (sender) parameter for search. Provide at least one.")
            }

            let escapedSubject = subjectQuery?.replacingOccurrences(of: "\"", with: "\\\"") ?? ""
            let escapedFrom = fromQuery?.replacingOccurrences(of: "\"", with: "\\\"") ?? ""

            // Build the match condition
            var matchCondition = ""
            if !escapedSubject.isEmpty && !escapedFrom.isEmpty {
                matchCondition = "(msgSubject contains \"\(escapedSubject)\") and (senderName contains \"\(escapedFrom)\")"
            } else if !escapedSubject.isEmpty {
                matchCondition = "msgSubject contains \"\(escapedSubject)\""
            } else {
                matchCondition = "senderName contains \"\(escapedFrom)\""
            }

            let searchDesc = [subjectQuery.map { "subject: \($0)" }, fromQuery.map { "from: \($0)" }]
                .compactMap { $0 }.joined(separator: ", ")

            var script: String
            if let acc = account {
                script = """
                    with timeout of 45 seconds
                        tell application "Mail"
                            set msgList to {}
                            set targetMailbox to mailbox "\(mailbox)" of account "\(acc)"
                            set totalMsgs to count of messages of targetMailbox
                            set maxToCheck to totalMsgs
                            if maxToCheck > 200 then set maxToCheck to 200
                            repeat with i from 1 to maxToCheck
                                if (count of msgList) ≥ \(limit) then exit repeat
                                set m to message i of targetMailbox
                                set msgSubject to subject of m
                                set senderName to sender of m
                                if \(matchCondition) then
                                    set msgDate to date received of m as string
                                    set end of msgList to (i as string) & ". From: " & senderName & " | Subject: " & msgSubject & " | Date: " & msgDate
                                end if
                            end repeat
                            if (count of msgList) = 0 then
                                return "No messages found matching: \(searchDesc)"
                            end if
                            set AppleScript's text item delimiters to linefeed
                            return msgList as string
                        end tell
                    end timeout
                    """
            } else {
                script = """
                    with timeout of 45 seconds
                        tell application "Mail"
                            set msgList to {}
                            set globalCount to 0
                            repeat with acct in accounts
                                if (count of msgList) ≥ \(limit) then exit repeat
                                try
                                    set acctName to name of acct
                                    set targetMailbox to mailbox "\(mailbox)" of acct
                                    set totalMsgs to count of messages of targetMailbox
                                    set maxToCheck to totalMsgs
                                    if maxToCheck > 100 then set maxToCheck to 100
                                    repeat with i from 1 to maxToCheck
                                        if (count of msgList) ≥ \(limit) then exit repeat
                                        set m to message i of targetMailbox
                                        set msgSubject to subject of m
                                        set senderName to sender of m
                                        if \(matchCondition) then
                                            set globalCount to globalCount + 1
                                            set msgDate to date received of m as string
                                            set end of msgList to (globalCount as string) & ". [" & acctName & "] From: " & senderName & " | Subject: " & msgSubject & " | Date: " & msgDate
                                        end if
                                    end repeat
                                end try
                            end repeat
                            if (count of msgList) = 0 then
                                return "No messages found matching: \(searchDesc)"
                            end if
                            set AppleScript's text item delimiters to linefeed
                            return msgList as string
                        end tell
                    end timeout
                    """
            }

            return await runAppleScript(script)

        case "reply":
            let index = input["index"]?.intValue ?? 1
            guard let body = input["body"]?.stringValue else {
                return .error("Missing 'body' parameter for reply")
            }
            let escapedBody = body.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")

            var script: String
            if let acc = account {
                script = """
                    with timeout of 60 seconds
                        tell application "Mail"
                            set targetMailbox to mailbox "\(mailbox)" of account "\(acc)"
                            set totalMsgs to count of messages of targetMailbox
                            if totalMsgs < \(index) then
                                return "Message index \(index) not found."
                            end if
                            set originalMsg to message \(index) of targetMailbox
                            set originalSubject to subject of originalMsg
                            set originalSender to sender of originalMsg
                            set replyMsg to reply originalMsg with opening window
                            tell replyMsg
                                set content to "\(escapedBody)" & linefeed & linefeed & content
                            end tell
                            send replyMsg
                            return "Reply sent to: " & originalSender & " | Re: " & originalSubject
                        end tell
                    end timeout
                    """
            } else {
                script = """
                    with timeout of 60 seconds
                        tell application "Mail"
                            repeat with acct in accounts
                                try
                                    set targetMailbox to mailbox "\(mailbox)" of acct
                                    set totalMsgs to count of messages of targetMailbox
                                    if totalMsgs ≥ \(index) then
                                        set originalMsg to message \(index) of targetMailbox
                                        set originalSubject to subject of originalMsg
                                        set originalSender to sender of originalMsg
                                        set replyMsg to reply originalMsg with opening window
                                        tell replyMsg
                                            set content to "\(escapedBody)" & linefeed & linefeed & content
                                        end tell
                                        send replyMsg
                                        return "Reply sent to: " & originalSender & " | Re: " & originalSubject
                                    end if
                                end try
                            end repeat
                            return "Message index \(index) not found."
                        end tell
                    end timeout
                    """
            }

            return await runAppleScript(script)

        case "accounts":
            let script = """
                with timeout of 15 seconds
                    tell application "Mail"
                        set acctList to {}
                        repeat with a in accounts
                            set acctName to name of a
                            set acctEmail to email addresses of a
                            set acctEnabled to enabled of a
                            set enabledStr to "disabled"
                            if acctEnabled then set enabledStr to "enabled"
                            set end of acctList to acctName & " (" & enabledStr & "): " & (acctEmail as string)
                        end repeat
                        set AppleScript's text item delimiters to linefeed
                        return acctList as string
                    end tell
                end timeout
                """

            return await runAppleScript(script)

        case "mailboxes":
            var script: String
            if let acc = account {
                script = """
                    with timeout of 20 seconds
                        tell application "Mail"
                            set boxList to {}
                            set boxes to mailboxes of account "\(acc)"
                            repeat with b in boxes
                                set boxName to name of b
                                set end of boxList to boxName
                            end repeat
                            set AppleScript's text item delimiters to linefeed
                            return boxList as string
                        end tell
                    end timeout
                    """
            } else {
                script = """
                    with timeout of 20 seconds
                        tell application "Mail"
                            set boxList to {}
                            repeat with acct in accounts
                                set acctName to name of acct
                                set end of boxList to "--- " & acctName & " ---"
                                set boxes to mailboxes of acct
                                repeat with b in boxes
                                    set boxName to name of b
                                    set end of boxList to "  " & boxName
                                end repeat
                            end repeat
                            set AppleScript's text item delimiters to linefeed
                            return boxList as string
                        end tell
                    end timeout
                    """
            }

            return await runAppleScript(script)

        default:
            return .error("Unknown mail action: \(action). Available: send, inbox, unread, read, search, reply, accounts, mailboxes")
        }
    }
}
