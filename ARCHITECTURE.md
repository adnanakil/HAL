# HAL Architecture

HAL is a macOS-native autonomous AI agent built with SwiftUI. It combines multi-provider LLM inference (Claude + Gemini) with a multi-agent system for executing real-world tasks — messaging, browsing, email, calendar, shell commands, and file operations.

---

## System Overview

```
┌─────────────────────────────────────────────────────────┐
│                    HAL.app (macOS)                       │
│                                                         │
│  ┌──────────────┐  ┌──────────────┐  ┌───────────────┐  │
│  │  SwiftUI     │  │  AppDelegate │  │  Session       │  │
│  │  ContentView │  │  (A2A init)  │  │  Manager       │  │
│  └──────┬───────┘  └──────────────┘  └───────────────┘  │
│         │                                                │
│  ┌──────▼──────────────────────────────────────────────┐ │
│  │                  Agent (MainActor)                   │ │
│  │                                                     │ │
│  │  ┌─────────┐ ┌──────────┐ ┌───────────────────────┐│ │
│  │  │ Claude  │ │ Gemini   │ │     Tool Registry     ││ │
│  │  │ API     │ │ API      │ │                       ││ │
│  │  │ (SSE)   │ │ (SSE)    │ │  bash, read_file,    ││ │
│  │  └────┬────┘ └────┬─────┘ │  write_file, edit,   ││ │
│  │       └─────┬─────┘       │  glob, grep, web,    ││ │
│  │             │             │  browser, delegate,   ││ │
│  │      ┌──────▼──────┐     │  text_message,        ││ │
│  │      │ Agent Loop  │     │  calendar, memory,    ││ │
│  │      │ (max 50     │◄────│  todo_write, skill,   ││ │
│  │      │  iterations)│     │  process, schedule,   ││ │
│  │      └─────────────┘     │  subagent, learn_rule ││ │
│  │                          └───────────────────────┘│ │
│  │  ┌────────────┐ ┌────────────┐ ┌───────────────┐  │ │
│  │  │ Plan       │ │ Memory     │ │ Context       │  │ │
│  │  │ Manager    │ │ Manager    │ │ Compactor     │  │ │
│  │  └────────────┘ └────────────┘ └───────────────┘  │ │
│  │  ┌────────────┐ ┌────────────┐ ┌───────────────┐  │ │
│  │  │ Process    │ │ Task       │ │ Subagent      │  │ │
│  │  │ Manager    │ │ Scheduler  │ │ Registry      │  │ │
│  │  └────────────┘ └────────────┘ └───────────────┘  │ │
│  │  ┌────────────┐ ┌────────────┐ ┌───────────────┐  │ │
│  │  │ Skill      │ │ Identity   │ │ Meta Watcher  │  │ │
│  │  │ Loader     │ │ Manager    │ │               │  │ │
│  │  └────────────┘ └────────────┘ └───────────────┘  │ │
│  └─────────────────────────────────────────────────────┘ │
│                                                         │
│  ┌─────────────────────────────────────────────────────┐ │
│  │              A2A Orchestrator                       │ │
│  │                                                     │ │
│  │  ┌──────────┐ ┌──────────┐ ┌──────────┐            │ │
│  │  │ Texting  │ │ Browser  │ │ Email    │            │ │
│  │  │ :9800    │ │ :9801    │ │ :9802    │            │ │
│  │  └──────────┘ └──────────┘ └──────────┘            │ │
│  │  ┌──────────┐ ┌──────────┐ ┌──────────┐            │ │
│  │  │ Calendar │ │ Shell    │ │ File     │            │ │
│  │  │ :9803    │ │ :9804    │ │ :9805    │            │ │
│  │  └──────────┘ └──────────┘ └──────────┘            │ │
│  └─────────────────────────────────────────────────────┘ │
└─────────────────────────────────────────────────────────┘
```

---

## Layer 1: The Main Agent

**File**: `ClaudeUI/Agent/Agent.swift`

The `Agent` class is the central orchestrator. It is `@MainActor` and `ObservableObject`, driving both LLM inference and UI state.

### Properties

| Property | Type | Purpose |
|----------|------|---------|
| `selectedProvider` | `AIProvider` | `.claude` or `.gemini` |
| `selectedModel` | `ClaudeModel` | `.sonnet` or `.opus` |
| `selectedGeminiModel` | `GeminiModel` | `.flash3` or `.pro3` |
| `conversationHistory` | `[Message]` | Full message history |
| `toolRegistry` | `ToolRegistry` | All registered tools |
| `planManager` | `PlanManager` | Plan creation/tracking |
| `memoryManager` | `MemoryManager` | Persistent memory |
| `identityManager` | `IdentityManager` | SOUL.md, USER.md, AGENTS.md |
| `contextCompactor` | `ContextCompactor` | Auto-compaction |
| `processManager` | `ProcessManager` | Background processes |
| `taskScheduler` | `TaskScheduler` | Delayed/periodic tasks |
| `subagentRegistry` | `SubagentRegistry` | Sub-agent spawning |
| `skillLoader` | `SkillLoader` | Custom skill loading |
| `contextTokensUsed` | `Int` | Current token usage |
| `contextTokensMax` | `Int` | 200,000 token window |

### Agent Loop

The core execution cycle in `runAgentLoop()`:

```
User message added to conversationHistory
          │
          ▼
┌─────────────────────────────┐
│  Build system prompt        │
│  + context + identity       │
└────────────┬────────────────┘
             │
             ▼
┌─────────────────────────────┐
│  Call streaming API         │◄──────────────┐
│  (Claude SSE or Gemini SSE) │               │
└────────────┬────────────────┘               │
             │                                │
             ▼                                │
┌─────────────────────────────┐               │
│  Stream text deltas to UI   │               │
│  Accumulate tool call JSON  │               │
└────────────┬────────────────┘               │
             │                                │
             ▼                                │
        Tool calls?                           │
        ┌───┴───┐                             │
       Yes      No                            │
        │        │                            │
        ▼        ▼                            │
  ┌──────────┐  Complete                      │
  │ Execute  │  (run Meta                     │
  │ each tool│   Watcher)                     │
  │ via      │                                │
  │ Registry │                                │
  └────┬─────┘                                │
       │                                      │
       ▼                                      │
  Add tool results                            │
  to history ─────────────────────────────────┘
  (next iteration, max 50)
```

Each iteration:
1. Calls the selected LLM via streaming SSE
2. Publishes text deltas to the UI in real-time
3. Accumulates tool call JSON during streaming
4. After stream completes, executes each tool call via `ToolRegistry`
5. Appends tool results to conversation history
6. If tools were called, loops back for another iteration
7. If no tools, the agent is done — runs the Meta Watcher

### Streaming API

Both providers use Server-Sent Events (SSE):

**Claude** (`api.anthropic.com/v1/messages`):
- Events: `message_start`, `content_block_start`, `content_block_delta`, `content_block_stop`, `message_delta`, `message_stop`
- Supports: text blocks, tool_use blocks, thinking blocks
- Cost tracking per message (input/output tokens)

**Gemini** (`generativelanguage.googleapis.com/v1beta`):
- Models: `gemini-3-flash-preview`, `gemini-3-pro-preview`
- Converts conversation to Gemini format (`user`/`model` roles)
- Supports: text, functionCall, thoughtSignature

### System Prompt

`buildSystemPrompt()` constructs the system prompt with:
- Working directory context
- File operation guidelines (always read before edit)
- Bash usage rules (timeout, background execution)
- Available autonomous capabilities
- Tool routing rules (use `text_message` not osascript, etc.)
- Planning, memory, and self-learning instructions
- Sub-agent spawning guidelines
- Learned rules from the memory system

---

## Layer 2: Specialized A2A Agents

Six domain-expert agents run as in-process HTTP servers, communicating via JSON-RPC 2.0 over the A2A (Agent-to-Agent) protocol.

### Agent Overview

| Agent | Port | Backend | Skills |
|-------|------|---------|--------|
| **Texting** | 9800 | `imsg` CLI | send, read, list conversations |
| **Browser** | 9801 | Playwright (Node.js) | navigate, search, screenshot, extract, interact |
| **Email** | 9802 | AppleScript/Mail.app | read, send, summarize inbox |
| **Calendar** | 9803 | EventKit | list events, create events, check availability |
| **Shell** | 9804 | `/bin/zsh` | run commands, run scripts, process management |
| **File** | 9805 | FileManager | read, write, search, list, edit files |

### Lifecycle

All agents start at **app launch** via `AppDelegate.applicationDidFinishLaunching()`:

```swift
// ClaudeUIApp.swift
func applicationDidFinishLaunching(_ notification: Notification) {
    A2AOrchestrator.shared.initialize()
}
```

This calls `A2AAgentRegistry.initializeBuiltInAgents()`, which:
1. Creates all 6 agent instances
2. For each agent, creates an `A2AServer` on the next available port (starting at 9800)
3. Sets the agent's `handleTask` method as the server's request handler
4. Starts `NWListener` (Network.framework) on the assigned port

### A2A Protocol

Each agent exposes:
- **Discovery**: `GET /.well-known/agent.json` → returns `A2AAgentCard` with name, skills, capabilities
- **Task execution**: `POST /` with JSON-RPC 2.0 → `message/send` method

**Task states**: `submitted` → `working` → `completed` | `failed` | `canceled`

**Message format**:
```json
{
  "jsonrpc": "2.0",
  "id": "<uuid>",
  "method": "message/send",
  "params": {
    "message": {
      "role": "user",
      "parts": [{ "type": "text", "text": "send to +1415... saying hello" }]
    },
    "taskId": "<uuid>"
  }
}
```

### Agent Implementations

**TextingAgent**: Parses natural language for phone numbers (regex `\+?\d{10,15}`) and message text. Executes `~/.local/bin/imsg` CLI for iMessage/SMS/RCS.

**BrowserAgent**: Launches a Node.js Playwright process (`browser-agent.js`). Supports navigation, search, screenshots, content extraction, and form interaction.

**ShellAgent**: Runs commands via `Process()` with `/bin/zsh -c`. Has a safety blocklist (`rm -rf /`, `sudo rm`, `mkfs`, etc.) and a 30-second timeout.

**CalendarAgent**: Uses EventKit for calendar access. Parses natural language dates.

**EmailAgent**: Placeholder — intended to use AppleScript with Mail.app or Gmail/Outlook APIs.

**FileAgent**: Uses `FileManager` and Swift file APIs for read/write/search/list operations.

---

## Layer 3: Tools (The Glue)

### ToolRegistry

**File**: `ClaudeUI/Agent/ToolRegistry.swift`

Central registry mapping tool names to executors. Initialized with the Agent, registers all tools, and serializes their definitions for the LLM API's `tools` parameter.

```swift
class ToolRegistry {
    private var tools: [String: Tool] = [:]

    struct Tool {
        let definition: ToolDefinition  // name, description, inputSchema
        let execute: ([String: JSONValue]) async -> ToolExecutionResult
    }
}
```

### Tool Categories

**Built-in tools** (registered by `registerBuiltinTools()`):

| Tool | Category | Purpose |
|------|----------|---------|
| `bash` | execution | Shell command execution |
| `read_file` | filesystem | Read file contents |
| `write_file` | filesystem | Create/overwrite files |
| `edit_file` | filesystem | Find-and-replace edits |
| `apply_patch` | filesystem | Apply unified diffs |
| `glob` | filesystem | File pattern matching |
| `grep` | filesystem | Content search |
| `web_fetch` | web | HTTP GET with content extraction |
| `web_search` | web | Web search |
| `browser` | web | Playwright browser control |
| `image` | web | Vision analysis |

**Meta tools** (registered by `registerMetaTools()` when planning enabled):

| Tool | Purpose |
|------|---------|
| `todo_write` | Create and manage execution plans |
| `learn_rule` | Save facts, patterns, preferences, mistakes |
| `specialized_agent` | Spawn explore/plan/bash/codeReview sub-agents |

**Autonomous tools** (registered by `registerAutonomousTools()`):

| Tool | Source | Purpose |
|------|--------|---------|
| `process` | ProcessManager | Manage background processes |
| `schedule` | TaskScheduler | Schedule delayed/periodic tasks |
| `subagent` | SubagentRegistry | Spawn async parallel agents |

**A2A tools** (registered by `registerA2ATools()` in `A2AToolIntegration.swift`):

| Tool | Routes to | Purpose |
|------|-----------|---------|
| `delegate` | Auto-routed | Generic delegation to best agent |
| `text_message` | Texting Agent | Send/read/list messages |
| `calendar` | Calendar Agent | List/create/check events |

### Tool Execution Flow

When the LLM calls a tool like `text_message`:

```
LLM response: tool_use "text_message" {action: "send", to: "+1...", message: "hello"}
    │
    ▼
ToolRegistry.execute("text_message", input)
    │
    ▼
A2AToolExecutor.executeTextMessage(input)
    │  Builds natural language: "send to +1... saying hello"
    ▼
A2AOrchestrator.executeTask(task, agentName: "Texting Agent")
    │
    ▼
A2AAgentRegistry.sendTask(to: "Texting Agent", message: task)
    │
    ▼
A2AClient.sendMessage(to: "http://localhost:9800", message: task)
    │  HTTP POST with JSON-RPC 2.0
    ▼
A2AServer on port 9800 receives request
    │
    ▼
TextingAgent.handleTask(message)
    │  Parses phone number + message text
    │  Runs: imsg send --to +1... --text "hello"
    ▼
Returns A2AMessage → A2ATask → A2ATaskResult → ToolExecutionResult
    │
    ▼
Result added to conversationHistory as tool_result
    │
    ▼
Agent loop continues (next LLM call with result)
```

### Auto-Routing (delegate tool)

The `delegate` tool auto-routes based on keyword matching:

| Keywords | Agent |
|----------|-------|
| text, sms, message, imessage | Texting Agent |
| browse, web, search, google | Browser Agent |
| email, mail, inbox | Email Agent |
| calendar, schedule, meeting, event | Calendar Agent |
| run, execute, command, terminal, shell | Shell Agent |
| file, read, write, create, edit | File Agent |

---

## Supporting Systems

### Context Compaction

**File**: `ClaudeUI/Agent/ContextCompactor.swift`

Manages the 200k token context window:

| Parameter | Value |
|-----------|-------|
| Max context tokens | 100,000 |
| Compaction threshold | 70% (70k tokens) |
| Target after compaction | 40% (40k tokens) |
| Min messages to keep | 4 |

When triggered:
1. Finds a safe split point (preserving tool_use/tool_result pairs)
2. Summarizes older messages via Claude API
3. Replaces old messages with a summary message
4. Keeps the most recent messages intact

### Meta Watcher

Runs after each agent loop completion:
1. Analyzes the last 6 conversation exchanges
2. Calls a fast model (Claude Haiku-class) with a structured analysis prompt
3. Detects: circular reasoning, missed solutions, mistakes, quality issues
4. Returns JSON with status (`ok`/`warning`/`error`/`learning`) and suggestion
5. Auto-triggers `learn_rule` if a learnable pattern is detected
6. Stores up to 20 analysis entries

### Memory System

**File**: `ClaudeUI/Agent/MemoryManager.swift`

Persists knowledge across sessions:

| Memory Type | Purpose |
|-------------|---------|
| `fact` | Learned facts about the codebase |
| `preference` | User preferences |
| `pattern` | Coding patterns observed |
| `mistake` | Mistakes to avoid |
| `success` | Successful approaches |
| `context` | Project context |

Stored as JSON on disk. Loaded into system prompt on session start.

### Identity System

**File**: `ClaudeUI/Agent/IdentityManager.swift` (referenced from Agent)

Three identity files shape the agent's behavior:
- **SOUL.md** — Core personality and behavioral guidelines
- **USER.md** — User profile, preferences, working style
- **AGENTS.md** — Guidelines for sub-agent coordination

### Planning System

**File**: `ClaudeUI/Agent/PlanManager.swift`

For complex tasks, the agent can:
1. Create a structured plan with steps
2. Get a "second opinion" from the alternate provider (Claude reviews Gemini's plan, or vice versa)
3. Track step-by-step progress
4. Update plan status as work proceeds

Plan states: `pending` → `inProgress` → `completed` | `failed`

### Sub-Agent System

**File**: `ClaudeUI/Agent/SubagentRegistry.swift`

The main agent can spawn specialized sub-agents:

| Type | Max Iterations | Purpose |
|------|---------------|---------|
| `general-purpose` | 50 | Multi-step with full tool access |
| `Explore` | 20 | Read-only codebase exploration |
| `Plan` | 30 | Architecture/design planning |
| `Bash` | 10 | Command execution specialist |
| `CodeReview` | 15 | Code review specialist |

Each sub-agent is a full `Agent` instance with restricted tool access and its own conversation history.

### Session Persistence

**File**: `ClaudeUI/Agent/SessionPersistence.swift`

Saves and restores conversation state:
- Full message history (including tool calls/results)
- Session metadata
- Restoration on app restart

---

## File Structure

```
ClaudeUI/
├── ClaudeUIApp.swift              # App entry point, A2A init
├── ContentView.swift              # Navigation, session list, daemon UI
├── AgentChatView.swift            # Chat UI, message rendering
│
├── Agent/
│   ├── Agent.swift                # Main agent orchestrator (82KB)
│   ├── AgentTypes.swift           # Enums, configs, type definitions
│   ├── ToolRegistry.swift         # Tool registration & execution (126KB)
│   ├── ContextCompactor.swift     # Context window management
│   ├── MemoryManager.swift        # Persistent memory
│   ├── PlanManager.swift          # Plan creation/tracking
│   ├── ProcessManager.swift       # Background process execution
│   ├── Scheduler.swift            # Task scheduling
│   ├── SessionPersistence.swift   # Conversation persistence
│   ├── SkillLoader.swift          # Custom skill loading
│   ├── SubagentRegistry.swift     # Sub-agent spawning
│   ├── AutonomousFeatures.swift   # Daemon & background features
│   ├── FileSystemWatcher.swift    # File change monitoring
│   └── HALDaemon.swift            # Daemon process management
│
├── A2A/
│   ├── A2AProtocol.swift          # Protocol types (Task, Message, AgentCard)
│   ├── A2AServer.swift            # NWListener HTTP server per agent
│   ├── A2AClient.swift            # HTTP client for JSON-RPC calls
│   ├── A2AAgentRegistry.swift     # Agent lifecycle management
│   ├── A2AOrchestrator.swift      # Task routing & execution
│   ├── A2AToolIntegration.swift   # Registers A2A tools in ToolRegistry
│   └── Agents/
│       ├── TextingAgent.swift     # iMessage/SMS via imsg CLI
│       ├── BrowserAgent.swift     # Playwright browser automation
│       ├── EmailAgent.swift       # Email via AppleScript/APIs
│       ├── CalendarAgent.swift    # EventKit calendar access
│       ├── ShellAgent.swift       # Shell command execution
│       └── FileAgent.swift        # File system operations
│
└── Resources/
    └── browser-agent.js           # Playwright Node.js script
```

---

## Configuration

### Agent Config Defaults

```swift
struct AgentConfig {
    var model: String       = "claude-sonnet-4-20250514"
    var maxTokens: Int      = 8192
    var maxIterations: Int  = 50
    var temperature: Double = 0.7
    var enablePlanning: Bool    = true
    var enableMemory: Bool      = true
    var enableSubagents: Bool   = true
}
```

### Entitlements

The app runs **without App Sandbox** to allow:
- Network listeners (A2A agent servers)
- AppleScript automation (Messages, Mail, Calendar)
- Arbitrary file system access
- Process execution
- Audio input (for future voice features)
- Location services

```xml
com.apple.security.app-sandbox          = false
com.apple.security.automation.apple-events = true
com.apple.security.device.audio-input   = true
com.apple.security.personal-information.location = true
```
