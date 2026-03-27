# HAL - Autonomous AI Agent Framework

A macOS-native autonomous AI agent framework with multi-provider LLM support, Agent-to-Agent (A2A) orchestration, and real-world tool integration.

HAL is a multi-layered agent system that can reason, plan, use tools, spawn sub-agents, and interact with the real world through iMessage, calendar, email, web browsing, and more.

## Architecture

```
┌────────────────────────────────────────────────────┐
│              Main Agent (Swift/macOS)               │
│  LLM inference (Claude/Gemini) + Tool execution    │
│  Context compaction + Memory + Planning            │
├──────────┬──────────────────┬──────────────────────┤
│ToolRegistry│ A2A Orchestrator │    HAL Daemon       │
│ Built-in   │ Specialized      │    HTTP :9999       │
│ + Custom   │ agents :9800+    │    Task queue       │
└──────────┴──────────────────┴──────────────────────┘
         │
    A2A Agents (JSON-RPC 2.0 over HTTP)
    ├── Texting    :9800  (iMessage/SMS/RCS)
    ├── Browser    :9801  (Playwright)
    ├── Email      :9802  (Mail.app)
    ├── Calendar   :9803  (EventKit)
    ├── Shell      :9804  (/bin/zsh)
    ├── File       :9805  (FileManager)
    ├── Brainstorm :9806  (LLM creative)
    ├── Create     :9807  (LLM content)
    └── ClaudeCode :9808  (LLM coding)
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for a deep dive.

## Features

- **Multi-Provider LLM**: Claude (Sonnet/Opus) and Gemini (Flash/Pro) with streaming SSE
- **A2A Protocol**: 9 specialized agents communicating via JSON-RPC 2.0
- **Tool Registry**: Extensible tool system with built-in, A2A, and custom tools
- **Sub-Agent Spawning**: Async parallel sub-agents for explore, plan, bash, code review
- **Context Compaction**: Auto-summarization at 70% of 200k token window
- **Persistent Memory**: Facts, preferences, patterns learned across sessions
- **Planning System**: Structured plans with second opinions from alternate providers
- **Custom Agents & Tools**: Define your own via JSON configuration
- **iMessage Bridge**: Python agent that watches chat.db and responds via iMessage
- **HTTP Daemon**: Accept tasks via HTTP on port 9999
- **SMS Interface**: Twilio integration for SMS-based interaction

## Requirements

- macOS 14.0+
- Xcode 15.0+
- Node.js 18+ (for browser agent)
- Python 3.10+ (for iMessage bridge)
- At least one LLM API key (Anthropic or Google)

## Quick Start

1. **Clone and configure:**
   ```bash
   git clone https://github.com/YOUR_USERNAME/HAL.git
   cd HAL
   cp .env.example .env
   # Edit .env with your API keys
   ```

2. **Install dependencies:**
   ```bash
   # Browser agent (Playwright)
   cd ClaudeUI/Resources && npm install && cd ../..

   # Python agent
   pip install google-generativeai requests

   # Pages (optional)
   cd hal/hal-pages && npm install && cd ../..
   ```

3. **Build the macOS app:**
   - Open `ClaudeUI.xcodeproj` in Xcode
   - Select your development team
   - Build and run (Cmd+R)

4. **Run the iMessage agent (optional):**
   ```bash
   python3 hal/hal_agent.py
   ```

## Configuration

### Environment Variables

Copy `.env.example` to `.env` and fill in your keys. See the file for all available options.

### Custom Agents

Define custom agents in `~/.hal/custom_agents.json`. Each agent specifies:
- `model` - LLM to use (flash/pro)
- `system_prompt` - Agent instructions
- `tools` - Built-in tools to enable
- `custom_tools` - Custom tool IDs
- `routing_keywords` - Keywords for auto-routing

See `hal/custom_agents.json` for examples (Scholar, Image Generator, Places, Docs).

### Custom Tools

Define custom tools in `~/.hal/custom_tools.json`. Each tool specifies:
- `parameters` - JSON Schema for tool inputs
- `implementation` - Shell command to execute

See `hal/custom_tools.json` for examples (image generation, places search, pages).

## Project Structure

```
ClaudeUI/
├── Agent/              # Core agent orchestrator
│   ├── Agent.swift          # Main agent loop & LLM inference
│   ├── ToolRegistry.swift   # Tool management & execution
│   ├── SubagentRegistry.swift  # Sub-agent spawning
│   ├── ContextCompactor.swift  # Token window management
│   ├── MemoryManager.swift     # Persistent learning
│   ├── PlanManager.swift       # Planning system
│   └── HALDaemon.swift         # HTTP task daemon
├── A2A/                # Agent-to-Agent protocol
│   ├── A2AProtocol.swift    # Message types & task states
│   ├── A2AServer.swift      # Per-agent HTTP listener
│   ├── A2AClient.swift      # Agent communication client
│   ├── A2AOrchestrator.swift  # Central orchestrator
│   └── Agents/              # 9 specialized agents
hal/
├── hal_agent.py        # iMessage automation agent
├── hal_bridge.py       # Cloud bridge
├── custom_agents.json  # Example custom agent definitions
├── custom_tools.json   # Example custom tool definitions
├── generate_image.py   # Image generation tool
├── search_places.py    # Google Places tool
└── pages_tool.py       # Shareable pages tool
twilio_interface/       # SMS interface via Twilio
```

## License

MIT - see [LICENSE](LICENSE)
