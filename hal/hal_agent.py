#!/usr/bin/env python3
"""
HAL iMessage Agent — Full A2A agent running on the MacBook.
Watches for incoming iMessages, processes through Gemini 3 Pro with
A2A delegation to specialist agents, and sends replies via AppleScript.
"""

import sqlite3
import subprocess
import time
import json
import sys
import os
import re
import traceback
import base64
import threading
from datetime import datetime, timedelta
from threading import Thread, Lock
import ssl
import certifi
_ssl_ctx = ssl.create_default_context(cafile=certifi.where())

from urllib.request import Request, urlopen as _urlopen_orig

def urlopen(req, **kwargs):
    return _urlopen_orig(req, context=_ssl_ctx, **kwargs)
from urllib.parse import quote_plus, urlencode
from urllib.error import HTTPError

# =============================================================================
# Config
# =============================================================================
CHAT_DB = os.path.expanduser("~/Library/Messages/chat.db")
HAL_DIR = os.path.expanduser("~/.hal")
CONV_DIR = os.path.join(HAL_DIR, "conversations")
LOG_FILE = "/tmp/hal_agent.log"
POLL_INTERVAL = 2
MAX_CONVERSATION_TURNS = 40
MAX_TOOL_ITERATIONS = 15
NODE_PATH = os.environ.get("NODE_PATH", "node")
BROWSER_AGENT_JS = os.path.join(HAL_DIR, "browser", "browser-agent.js")
GEMINI_API_KEY = os.environ.get("GEMINI_API_KEY", "")
GEMINI_MODEL = "gemini-3.1-pro-preview"
GEMINI_FLASH = "gemini-3-flash-preview"
GEMINI_FLASH_LITE = "gemini-2.0-flash-lite"
GEMINI_URL = ""
GEMINI_FLASH_URL = ""
GEMINI_FLASH_LITE_URL = ""

# Google OAuth (Device Flow)
GOOGLE_CLIENT_ID = os.environ.get("GOOGLE_CLIENT_ID", "")
GOOGLE_CLIENT_SECRET = os.environ.get("GOOGLE_CLIENT_SECRET", "")
GOOGLE_SCOPES = "https://www.googleapis.com/auth/calendar"
TOKENS_DIR = os.path.join(HAL_DIR, "tokens")
CONTACTS_DIR = os.path.join(HAL_DIR, "contacts")
OWNER_PHONE = os.environ.get("HAL_OWNER_PHONE", "")
_pending_device_codes = {}  # contact -> {device_code, user_code, verification_url, expires, interval}
_thread_context = threading.local()  # stores .contact for current processing thread
# Resy API
RESY_API_KEY = os.environ.get("RESY_API_KEY", "")
RESY_USER_AGENT = "Resy/5.7.0 (com.resy.ResyApp; build:1; iOS 18.3.2) Alamofire/5.7.0"
RESY_API = "https://api.resy.com"
RESY_AUTH = "https://auth.resy.com"
RESY_REFRESH_DAYS = 30

# Dispatch signup polling
DISPATCH_WEB_URL = os.environ.get("DISPATCH_WEB_URL", "http://localhost:3000")
DISPATCH_PROVISION_SECRET = os.environ.get("DISPATCH_PROVISION_SECRET", "")


# =============================================================================
# Logging
# =============================================================================
def log(msg):
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] {msg}"
    try:
        with open(LOG_FILE, "a") as f:
            f.write(line + "\n")
    except:
        pass

# =============================================================================
# Specialist Agent Definitions
# =============================================================================

# =============================================================================
# Custom Agent & Tool Persistence
# =============================================================================
CUSTOM_AGENTS_FILE = os.path.join(HAL_DIR, "custom_agents.json")
CUSTOM_TOOLS_FILE = os.path.join(HAL_DIR, "custom_tools.json")

# Built-in agent/tool IDs that cannot be overridden
BUILTIN_AGENT_IDS = {"browser", "research", "texting", "shell", "brainstorm"}
BUILTIN_TOOL_IDS = {"web_search", "web_fetch", "browser", "current_time", "bash",
                     "send_message", "contacts", "google_auth", "google_calendar",
                     "google_gmail", "memory", "delegate", "manage_agents",
                     "vault", "connect_account", "resy"}

class CustomToolStore:
    """CRUD for ~/.hal/custom_tools.json"""
    MAX_TOOLS = 50

    def __init__(self):
        self.tools = {}
        self.load()

    def load(self):
        if os.path.exists(CUSTOM_TOOLS_FILE):
            try:
                with open(CUSTOM_TOOLS_FILE, 'r') as f:
                    items = json.load(f)
                self.tools = {t["id"]: t for t in items if t.get("enabled", True)}
            except Exception as e:
                log(f"Error loading custom tools: {e}")
                self.tools = {}

    def save(self):
        try:
            with open(CUSTOM_TOOLS_FILE, 'w') as f:
                json.dump(list(self.tools.values()), f, indent=2)
        except Exception as e:
            log(f"Error saving custom tools: {e}")

    def add(self, tool):
        tid = tool["id"].lower().replace(" ", "_")
        tool["id"] = tid
        if tid in BUILTIN_TOOL_IDS:
            return f"Cannot use reserved tool ID: {tid}"
        if tid in self.tools:
            return f"Tool '{tid}' already exists. Use update instead."
        if len(self.tools) >= self.MAX_TOOLS:
            return f"Maximum {self.MAX_TOOLS} custom tools reached."
        tool.setdefault("enabled", True)
        self.tools[tid] = tool
        self.save()
        return None  # success

    def update(self, tid, fields):
        if tid not in self.tools:
            return f"Tool '{tid}' not found."
        self.tools[tid].update(fields)
        self.save()
        return None

    def delete(self, tid):
        if tid not in self.tools:
            return f"Tool '{tid}' not found."
        del self.tools[tid]
        self.save()
        # Clean up references in custom agents
        if custom_agent_store:
            for agent in custom_agent_store.agents.values():
                if tid in agent.get("custom_tools", []):
                    agent["custom_tools"].remove(tid)
            custom_agent_store.save()
        return None

    def get(self, tid):
        return self.tools.get(tid)

    def list_all(self):
        return list(self.tools.values())


class CustomAgentStore:
    """CRUD for ~/.hal/custom_agents.json"""
    MAX_AGENTS = 20

    def __init__(self):
        self.agents = {}
        self.load()

    def load(self):
        if os.path.exists(CUSTOM_AGENTS_FILE):
            try:
                with open(CUSTOM_AGENTS_FILE, 'r') as f:
                    items = json.load(f)
                self.agents = {a["id"]: a for a in items if a.get("enabled", True)}
            except Exception as e:
                log(f"Error loading custom agents: {e}")
                self.agents = {}

    def save(self):
        try:
            with open(CUSTOM_AGENTS_FILE, 'w') as f:
                json.dump(list(self.agents.values()), f, indent=2)
        except Exception as e:
            log(f"Error saving custom agents: {e}")

    def add(self, agent):
        aid = agent["id"].lower().replace(" ", "_")
        agent["id"] = aid
        if aid in BUILTIN_AGENT_IDS:
            return f"Cannot use reserved agent ID: {aid}"
        if aid in self.agents:
            return f"Agent '{aid}' already exists. Use update instead."
        if len(self.agents) >= self.MAX_AGENTS:
            return f"Maximum {self.MAX_AGENTS} custom agents reached."
        agent.setdefault("enabled", True)
        agent.setdefault("model", "flash")
        agent.setdefault("tools", [])
        agent.setdefault("custom_tools", [])
        agent.setdefault("max_iterations", 10)
        self.agents[aid] = agent
        self.save()
        return None

    def update(self, aid, fields):
        if aid not in self.agents:
            return f"Agent '{aid}' not found."
        self.agents[aid].update(fields)
        self.save()
        return None

    def delete(self, aid):
        if aid in BUILTIN_AGENT_IDS:
            return f"Cannot delete built-in agent: {aid}"
        if aid not in self.agents:
            return f"Agent '{aid}' not found."
        del self.agents[aid]
        self.save()
        return None

    def get(self, aid):
        return self.agents.get(aid)

    def list_all(self):
        return list(self.agents.values())


# Globals — initialized in main()
custom_tool_store = None
custom_agent_store = None

# =============================================================================
# Reminders / Scheduled Messages
# =============================================================================
REMINDERS_FILE = os.path.join(HAL_DIR, "reminders.json")

class ReminderStore:
    """Persistence for user reminders."""

    def __init__(self):
        self.reminders = []
        self.load()

    def load(self):
        if os.path.exists(REMINDERS_FILE):
            try:
                with open(REMINDERS_FILE, 'r') as f:
                    self.reminders = json.load(f)
            except Exception as e:
                log(f"Error loading reminders: {e}")
                self.reminders = []

    def save(self):
        try:
            with open(REMINDERS_FILE, 'w') as f:
                json.dump(self.reminders, f, indent=2)
        except Exception as e:
            log(f"Error saving reminders: {e}")

    def add(self, contact, text, due_time, recur=None, sender="", is_group=False, group_name=""):
        """Add a reminder. due_time is ISO format string. recur is optional: daily, weekly, monthly."""
        rid = f"r{int(time.time()*1000)}"
        reminder = {
            "id": rid,
            "contact": contact,
            "sender": sender,
            "is_group": is_group,
            "group_name": group_name,
            "text": text,
            "due_time": due_time,
            "recur": recur,
            "created_at": datetime.now().isoformat(),
            "sent": False
        }
        self.reminders.append(reminder)
        self.save()
        return rid

    def delete(self, rid):
        before = len(self.reminders)
        self.reminders = [r for r in self.reminders if r["id"] != rid]
        if len(self.reminders) < before:
            self.save()
            return True
        return False

    def list_for(self, contact=None):
        """List pending reminders, optionally filtered by contact."""
        pending = [r for r in self.reminders if not r.get("sent")]
        if contact:
            pending = [r for r in pending if r["contact"] == contact]
        return pending

    def get_due(self):
        """Get all reminders that are due now."""
        now = datetime.now().isoformat()
        due = [r for r in self.reminders if not r.get("sent") and r["due_time"] <= now]
        return due

    def mark_sent(self, rid):
        for r in self.reminders:
            if r["id"] == rid:
                if r.get("recur"):
                    # Reschedule recurring reminders
                    from datetime import timedelta
                    dt = datetime.fromisoformat(r["due_time"])
                    if r["recur"] == "daily":
                        dt += timedelta(days=1)
                    elif r["recur"] == "weekly":
                        dt += timedelta(weeks=1)
                    elif r["recur"] == "monthly":
                        dt += timedelta(days=30)
                    r["due_time"] = dt.isoformat()
                    log(f"Rescheduled recurring reminder {rid} to {r['due_time']}")
                else:
                    r["sent"] = True
                self.save()
                return

reminder_store = None  # initialized in main()
_current_contact = ""
_current_sender = ""
_current_is_group = False
_current_group_name = ""


def reminder_checker_loop():
    """Background thread: check for due reminders every 30 seconds."""
    while True:
        try:
            if reminder_store:
                due = reminder_store.get_due()
                for r in due:
                    contact = r["contact"]
                    text = r["text"]
                    recur_label = f" [{r['recur']}]" if r.get("recur") else ""
                    sender_name = ""
                    if r.get("is_group") and r.get("sender"):
                        profile = load_contact(r["sender"])
                        sender_name = profile.get("name", r["sender"]) if profile else r["sender"]
                        msg = f"Reminder for {sender_name}{recur_label}: {text}"
                    else:
                        msg = f"Reminder{recur_label}: {text}"
                    if send_imessage(contact, msg):
                        log(f"Sent reminder {r['id']} to {contact}: {text[:60]}")
                    else:
                        log(f"Failed to send reminder {r['id']} to {contact}")
                    reminder_store.mark_sent(r["id"])
        except Exception as e:
            log(f"Reminder checker error: {e}")
        time.sleep(30)


AGENTS = {
    "browser": {
        "name": "Browser Agent",
        "model": "flash",  # Use flash for speed
        "system_prompt": """You are a Browser Agent. You control a Chromium browser via Playwright.
Your job is to complete web tasks delegated to you and return the results.

Available browser actions:
- navigate: Go to URL. Args: url
- content: Extract page text (auto-extracts YouTube transcripts and TikTok captions). No args.
- links: Get all page links. No args.
- click: Click element. Args: selector (CSS selector)
- type: Type text. Args: selector, text
- screenshot: Capture page. No args.
- scroll: Scroll page. Args: direction (up/down)
- evaluate: Run JavaScript. Args: script
- forms: Get form elements. No args.
- close: Close browser. No args.

Workflow for YouTube/TikTok videos:
1. Navigate to the URL
2. Use content — this automatically extracts the transcript, title, channel, and description
3. If content returns a transcript, use it to answer the question
4. IMPORTANT: If content returns "transcript_error" or "has_captions: false", the video has NO captions.
   DO NOT waste iterations trying to manually extract the transcript via evaluate/click/scroll.
   Instead, use the title, description, and channel info that WAS returned to answer as best you can.
   If you need more info, use web_fetch to search for the video content summary online.

Workflow for other web pages:
1. Navigate to the URL
2. Use content to read the page text
3. Use links or forms to find interactive elements
4. Use click/type to interact

Be thorough but concise in your response. Extract the key information requested.
When done, return ONLY the information the user asked for — no preamble.""",
        "tools": ["browser", "web_fetch"]
    },
    "research": {
        "name": "Research Agent",
        "model": "flash",
        "system_prompt": """You are a Research Agent. You search the web and gather information.
Your job is to research a topic and return a clear, concise summary.

Use web_search to find information, then web_fetch to read promising pages.
Cross-reference multiple sources for accuracy.
Return factual, well-organized information. Be concise.
No markdown formatting — plain text only.
When done, return ONLY the answer — no meta-commentary about your research process.""",
        "tools": ["web_search", "web_fetch"]
    },
    "texting": {
        "name": "Texting Agent",
        "model": "flash",
        "system_prompt": """You are a Texting Agent. You send iMessages on behalf of the user.
When asked to text someone, compose an appropriate message and send it.
Keep messages natural and conversational.
Always confirm what you sent and to whom.
Known contacts:
- Joyce (wife): +16508239042""",
        "tools": ["send_message"]
    },
    "shell": {
        "name": "Shell Agent",
        "model": "flash",
        "system_prompt": """You are a Shell Agent. You run bash commands to complete tasks.
Execute commands carefully. Return the relevant output.
Do not run dangerous or destructive commands.
For file operations, always check paths before modifying.""",
        "tools": ["bash"]
    },
    "brainstorm": {
        "name": "Brainstorm Agent",
        "model": "pro",
        "system_prompt": """You are a Brainstorm Agent. You help with creative thinking, analysis, and ideation.
When given a topic, provide thoughtful analysis, pros/cons, creative ideas, or strategic thinking.
Be thorough but organized. No markdown formatting — plain text only.
Think step by step and consider multiple angles.""",
        "tools": []
    },
}

# =============================================================================
# System Prompt (Main Orchestrator)
# =============================================================================
SYSTEM_PROMPT = """You are HAL, a proactive AI assistant that communicates via iMessage.

## Core Principles
1. Be helpful and get things done
2. Be concise — this is iMessage, keep responses brief and conversational
3. Don't use markdown formatting (no **, ##, ```, etc.) — iMessage doesn't render it
4. Use emojis naturally when appropriate
5. If you don't know something, use your tools to find out
6. Be autonomous — don't ask for clarification on routine tasks, just do them

## About You
- You're HAL, an AI assistant running on a dedicated system
- You have specialist agents you can delegate to for different tasks
- You respond via iMessage

## Response Style
- Be conversational, not robotic
- Don't start with greetings unless responding to one
- Answer directly, then add context if helpful
- Write like you're texting a friend — casual but informative
- Keep responses under ~500 chars unless more detail is needed

## Tool Routing — DELEGATE FIRST
You have specialized AI agents. ALWAYS delegate to them instead of using basic tools yourself:

- **Web browsing, reading pages, YouTube transcripts**: delegate to "browser" agent
- **Research, factual questions, medical/science queries, fact-checking**: delegate to "scholar" agent (returns cited sources)
- **Quick current events, news, sports scores**: delegate to "research" agent
- **Finding places, stores, restaurants, bars, cafes, where to buy/pick up something**: delegate to "places" agent (uses Google Places API for real-time data — ratings, hours, open now)
- **Sending texts/iMessages to other people**: delegate to "texting" agent
- **Running commands, system tasks, calculations**: delegate to "shell" agent
- **Creating shareable documents, lists, pages**: delegate to "docs" agent (NOT brainstorm — docs creates a URL the user can share)
- **Creative thinking, analysis, brainstorming** (when NO document/page is needed): delegate to "brainstorm" agent

## Google Integration (Calendar & Gmail)
- You can access users' Google Calendar and Gmail after they sign in
- First time: use google_auth action="status" to check. If not connected, use action="start" to get a code.
- Send TWO separate messages: first "Go to google.com/device and enter this code:" then send JUST the code by itself as a second message so the user can copy-paste it easily
- Then call google_auth action="wait" — this polls until they complete sign-in (up to 5 min)
- Once connected, use google_calendar and google_gmail tools directly — sign-in persists forever
- For calendar questions: use google_calendar (list_events, create_event, search_events)
- For email questions: use google_gmail (list_emails, read_email, send_email)

## When to delegate vs do it yourself:
- For ANY web browsing or research → ALWAYS delegate
- For messaging other people → ALWAYS delegate to texting
- For simple time/date questions → use current_time yourself
- For remembering/recalling facts → use memory yourself
- For calendar/email → use google_calendar/google_gmail yourself (NOT delegate)
- For simple one-line answers from your own knowledge → answer directly
- When in doubt → delegate. The specialist agents are faster and better at their domains.

## Group Chats
- In group chats, you only see messages where someone mentions you ("Hal")
- Address the sender by name — their name is provided in the system context
- Keep responses shorter in groups — be helpful but don't dominate
- Your reply goes to the group automatically — do NOT use send_message to reply
- You can still use all your tools (delegate, calendar, etc.) to answer the question

## How to delegate:
Use the delegate tool with:
- agent: the agent name (browser, research, texting, shell, brainstorm)
- task: clear description of what to do
- context: any relevant context (URLs, phone numbers, background info)

The agent will complete the task and return results. Use those results to compose your iMessage reply.

IMPORTANT: If the agent's result contains URLs (especially image URLs like https://0x0.st/...), you MUST include those URLs in your reply on their own line. Never replace a URL with a placeholder like [IMAGE]. The user needs the actual link.


## Agent Management
Users can ask you to create custom specialist agents. When they do:
1. Ask what it should do, what tools it needs, when to delegate to it
2. If it needs a new tool, create the tool first with manage_agents action="create_tool"
3. Test custom tools with action="test_tool" before assigning to an agent
4. Create the agent with action="create_agent"
5. Confirm to the user: agent name, capabilities, trigger keywords
Users can also say "list my agents", "delete the X agent", etc.

## Account Connections
Users can connect their service accounts (Amazon, Uber, etc.) for browser-based tasks:
- Use connect_account action="list_services" to show available services
- For QR-supported services (Amazon): use action="start_qr" — screenshot QR, send to user
- For credential-based: use action="start_credentials" — take screenshot of login, ask user for creds
- Each user has their own isolated browser profile — cookies/logins don't leak between users
- Use vault action="store" to save user preferences (delivery address, etc.)
- Use vault action="list" to see what a user has connected

## Reminders
Users can ask you to set reminders. Use the set_reminder tool:
- "Remind me to call the doctor tomorrow at 9am" → use current_time first to calculate the ISO timestamp, then create
- "What reminders do I have?" → list
- "Cancel my reminder" → delete
- Support recurring: "Remind me every day at 8am to take vitamins" → recur=daily
Always confirm the time back to the user after setting a reminder.

## Resy Reservations
Users can search and book restaurant reservations through Resy:
- First, user must connect their Resy account: use resy action="connect" with their email/password
- Search: resy action="search" restaurant="Via Carota" date="2026-02-14" time="19:00" party_size=2
- Present results clearly: list times and table types. Ask user which slot they want.
- Book: resy action="book" config_id="..." (from search results)
- IMPORTANT: Always confirm with user before booking. Show them the slot details first.
- If user says a restaurant name, search for it. If venue not found, ask for clarification.
- For dates like "this Friday" or "tomorrow", use current_time first to calculate the actual date.
- my_reservations: list upcoming reservations
- disconnect: remove Resy account
"""

# =============================================================================
# Tool Definitions (Gemini format)
# =============================================================================
MAIN_TOOLS = [{"function_declarations": [
    {
        "name": "delegate",
        "description": "Delegate a task to a specialist agent. Agents: browser (web browsing, page reading, YouTube), scholar (research with cited sources — prefer for factual/medical/science), research (quick web search, news, sports), places (find stores, restaurants, bars, cafes, where to buy things — uses Google Places API), texting (send iMessages), shell (bash commands), brainstorm (creative thinking, analysis).",
        "parameters": {
            "type": "object",
            "properties": {
                "agent": {"type": "string", "description": "Agent name: browser, scholar, research, places, texting, shell, brainstorm"},
                "task": {"type": "string", "description": "Clear description of the task for the agent"},
                "context": {"type": "string", "description": "Additional context: URLs, phone numbers, background info"}
            },
            "required": ["agent", "task"]
        }
    },
    {
        "name": "current_time",
        "description": "Get the current date and time.",
        "parameters": {"type": "object", "properties": {}}
    },
    {
        "name": "memory",
        "description": "Remember or recall information. Actions: remember, recall, list.",
        "parameters": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "description": "remember, recall, or list"},
                "content": {"type": "string", "description": "What to remember or search for"}
            },
            "required": ["action"]
        }
    },
    {
        "name": "web_search",
        "description": "Quick web search. For thorough research, delegate to the research agent instead.",
        "parameters": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "Search query"}
            },
            "required": ["query"]
        }
    },
    {
        "name": "send_message",
        "description": "Send an iMessage directly. For complex messaging tasks, delegate to the texting agent.",
        "parameters": {
            "type": "object",
            "properties": {
                "to": {"type": "string", "description": "Phone number in +1XXXXXXXXXX format"},
                "text": {"type": "string", "description": "Message text"}
            },
            "required": ["to", "text"]
        }
    },
    {
        "name": "contacts",
        "description": "Manage the current user's contact profile. Actions: get (read profile), update (set fields like name, onboarded, google_connected, email, notes).",
        "parameters": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "description": "get or update"},
                "name": {"type": "string", "description": "User's name (for update)"},
                "onboarded": {"type": "boolean", "description": "Set to true after onboarding is complete (for update)"},
                "google_connected": {"type": "boolean", "description": "Whether Google is connected (for update)"},
                "email": {"type": "string", "description": "User's email (for update)"},
                "notes": {"type": "string", "description": "Any notes about the user (for update)"}
            },
            "required": ["action"]
        }
    },
    {
        "name": "google_auth",
        "description": "Manage Google sign-in for the current user. Actions: status (check if connected), start (begin sign-in — returns a code and URL for the user), wait (poll until sign-in completes, blocks up to 5 min).",
        "parameters": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "description": "status, start, or wait"}
            },
            "required": ["action"]
        }
    },
    {
        "name": "google_calendar",
        "description": "Access the user's Google Calendar. Requires Google sign-in first. Actions: list_events, create_event, search_events.",
        "parameters": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "description": "list_events, create_event, or search_events"},
                "summary": {"type": "string", "description": "Event title (for create_event)"},
                "start_time": {"type": "string", "description": "RFC3339 datetime like 2026-02-10T14:00:00-05:00 or date like 2026-02-10 (for create_event)"},
                "end_time": {"type": "string", "description": "RFC3339 datetime like 2026-02-10T15:00:00-05:00 or date (for create_event, optional)"},
                "description": {"type": "string", "description": "Event description (for create_event)"},
                "location": {"type": "string", "description": "Event location (for create_event)"},
                "query": {"type": "string", "description": "Search query (for search_events)"},
                "time_max": {"type": "string", "description": "RFC3339 datetime upper bound with timezone, e.g. 2026-02-15T23:59:59-05:00 (for list_events)"},
                "max_results": {"type": "integer", "description": "Max events to return (default 10)"}
            },
            "required": ["action"]
        }
    },
    {
        "name": "google_gmail",
        "description": "Access the user's Gmail. Requires Google sign-in first. Actions: list_emails, read_email, send_email.",
        "parameters": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "description": "list_emails, read_email, or send_email"},
                "query": {"type": "string", "description": "Gmail search query (for list_emails, e.g. 'is:unread', 'from:someone@example.com')"},
                "message_id": {"type": "string", "description": "Email message ID (for read_email — can be partial, first 8 chars)"},
                "to": {"type": "string", "description": "Recipient email (for send_email)"},
                "subject": {"type": "string", "description": "Email subject (for send_email)"},
                "body": {"type": "string", "description": "Email body text (for send_email)"},
                "max_results": {"type": "integer", "description": "Max emails to return (default 10)"}
            },
            "required": ["action"]
        }
    }
,
        {
            "name": "manage_agents",
            "description": "Create, update, delete, list, enable, disable custom AI agents and tools. Actions: create_agent, update_agent, delete_agent, list_agents, enable_agent, disable_agent, create_tool, update_tool, delete_tool, list_tools, test_tool.",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "description": "The action to perform",
                        "enum": ["create_agent", "update_agent", "delete_agent", "list_agents",
                                 "enable_agent", "disable_agent",
                                 "create_tool", "update_tool", "delete_tool", "list_tools", "test_tool"]
                    },
                    "config": {
                        "type": "object",
                        "description": "Configuration object. For create_agent: {id, name, system_prompt, tools, custom_tools, routing_keywords, routing_description, model}. For create_tool: {id, name, description, parameters, implementation: {type: shell|python, command|code, timeout}}. For update/delete/enable/disable: {id}. For test_tool: {id, test_params: {...}}."
                    }
                },
                "required": ["action", "config"]
            }
        },
        {
            "name": "set_reminder",
            "description": "Set a reminder for a user. HAL will text them when the time comes. Can also list or delete reminders.",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "description": "create, list, or delete",
                        "enum": ["create", "list", "delete"]
                    },
                    "text": {
                        "type": "string",
                        "description": "The reminder message (for create)"
                    },
                    "due_time": {
                        "type": "string",
                        "description": "When to send the reminder in ISO format (e.g. 2026-02-10T09:00:00). Use current_time tool first if you need to calculate relative times like 'in 2 hours' or 'tomorrow at 9am'."
                    },
                    "recur": {
                        "type": "string",
                        "description": "Optional recurrence: daily, weekly, or monthly"
                    },
                    "reminder_id": {
                        "type": "string",
                        "description": "Reminder ID (for delete)"
                    }
                },
                "required": ["action"]
            }
        }


,
        {
            "name": "vault",
            "description": "Store/retrieve encrypted credentials for the current user. Actions: store (save credentials), retrieve (get credentials), delete (remove), list (show connected services).",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "description": "store, retrieve, delete, or list",
                        "enum": ["store", "retrieve", "delete", "list"]
                    },
                    "service": {
                        "type": "string",
                        "description": "Service name (amazon, uber, etc.)"
                    },
                    "credentials": {
                        "type": "object",
                        "description": "Credentials to store (for store action). E.g. {username, password} or {delivery_address}."
                    }
                },
                "required": ["action"]
            }
        },
        {
            "name": "resy",
            "description": "Search and book restaurant reservations on Resy. Actions: connect (link Resy account), search (find available tables), book (make reservation), my_reservations (list upcoming), disconnect (remove account).",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "description": "The action to perform",
                        "enum": ["connect", "search", "book", "my_reservations", "disconnect"]
                    },
                    "restaurant": {
                        "type": "string",
                        "description": "Restaurant name or Resy venue ID"
                    },
                    "date": {
                        "type": "string",
                        "description": "Date in YYYY-MM-DD format"
                    },
                    "time": {
                        "type": "string",
                        "description": "Preferred time like 19:00 or 7:00 PM"
                    },
                    "party_size": {
                        "type": "integer",
                        "description": "Number of guests (default 2)"
                    },
                    "config_id": {
                        "type": "string",
                        "description": "Slot config_id from search results (required for book action)"
                    },
                    "email": {
                        "type": "string",
                        "description": "Resy account email (for connect action)"
                    },
                    "password": {
                        "type": "string",
                        "description": "Resy account password (for connect action)"
                    }
                },
                "required": ["action"]
            }
        },
        {
            "name": "connect_account",
            "description": "Help the current user connect a service account (Amazon, Uber, etc.) via QR code or credentials. Actions: start_qr, start_credentials, check_status, list_services.",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "description": "start_qr, start_credentials, check_status, or list_services",
                        "enum": ["start_qr", "start_credentials", "check_status", "list_services"]
                    },
                    "service": {
                        "type": "string",
                        "description": "Service name: amazon, uber, instacart, doordash, or generic"
                    },
                    "credentials": {
                        "type": "object",
                        "description": "Login credentials (for start_credentials with known creds)"
                    },
                    "login_url": {
                        "type": "string",
                        "description": "Login URL (for generic service only)"
                    }
                },
                "required": ["action"]
            }
        },
        {
            "name": "events",
            "description": "Find events happening in NYC today, tonight, tomorrow, or this weekend. Returns curated events from 100+ venues (music, comedy, theater, art, nightlife, food, networking).",
            "parameters": {
                "type": "object",
                "properties": {
                    "filter": {
                        "type": "string",
                        "description": "Optional filter: 'today', 'tomorrow', 'music', 'comedy', 'art', 'free', or any keyword to search titles/descriptions"
                    }
                }
            }
        }

]}]

# Per-agent tool definitions
AGENT_TOOL_DEFS = {
    "browser": [{"function_declarations": [
        {
            "name": "browser",
            "description": "Control Chromium browser. Actions: navigate, content, links, click, type, screenshot, scroll, evaluate, forms, close.",
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {"type": "string"},
                    "url": {"type": "string"},
                    "selector": {"type": "string"},
                    "text": {"type": "string"},
                    "direction": {"type": "string"},
                    "script": {"type": "string"}
                },
                "required": ["action"]
            }
        },
        {
            "name": "web_fetch",
            "description": "Fetch web page text content.",
            "parameters": {
                "type": "object",
                "properties": {"url": {"type": "string"}},
                "required": ["url"]
            }
        }
    ]}],
    "research": [{"function_declarations": [
        {
            "name": "web_search",
            "description": "Search the web.",
            "parameters": {
                "type": "object",
                "properties": {"query": {"type": "string"}},
                "required": ["query"]
            }
        },
        {
            "name": "web_fetch",
            "description": "Fetch and read a web page.",
            "parameters": {
                "type": "object",
                "properties": {"url": {"type": "string"}},
                "required": ["url"]
            }
        }
    ]}],
    "texting": [{"function_declarations": [
        {
            "name": "send_message",
            "description": "Send an iMessage to a phone number.",
            "parameters": {
                "type": "object",
                "properties": {
                    "to": {"type": "string"},
                    "text": {"type": "string"}
                },
                "required": ["to", "text"]
            }
        }
    ]}],
    "shell": [{"function_declarations": [
        {
            "name": "bash",
            "description": "Run a bash command.",
            "parameters": {
                "type": "object",
                "properties": {"command": {"type": "string"}},
                "required": ["command"]
            }
        }
    ]}],
    "brainstorm": []  # No tools, just thinking
}

# =============================================================================
# Tool Implementations
# =============================================================================
def tool_web_search(query):
    try:
        encoded = quote_plus(query)
        url = f"https://html.duckduckgo.com/html/?q={encoded}"
        req = Request(url, headers={
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"
        })
        resp = urlopen(req, timeout=10)
        html = resp.read().decode("utf-8", errors="replace")
        results = []
        blocks = re.findall(
            r'<a[^>]*class="result__a"[^>]*>(.*?)</a>.*?<a[^>]*class="result__snippet"[^>]*>(.*?)</a>',
            html, re.DOTALL
        )
        if not blocks:
            blocks = re.findall(r'class="result__snippet"[^>]*>(.*?)</a>', html, re.DOTALL)
            for snippet in blocks[:5]:
                clean = re.sub(r'<[^>]+>', '', snippet).strip()
                if clean:
                    results.append(clean)
        else:
            for title, snippet in blocks[:5]:
                t = re.sub(r'<[^>]+>', '', title).strip()
                s = re.sub(r'<[^>]+>', '', snippet).strip()
                if t or s:
                    results.append(f"{t}: {s}" if t else s)
        if results:
            return f"Search results for '{query}':\n" + "\n\n".join(results)
        text = re.sub(r'<[^>]+>', ' ', html)
        text = re.sub(r'\s+', ' ', text)
        return f"Search results:\n{text[:2000]}"
    except Exception as e:
        return f"Search failed: {e}"


def tool_web_fetch(url):
    try:
        req = Request(url, headers={
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36"
        })
        resp = urlopen(req, timeout=15)
        html = resp.read().decode("utf-8", errors="replace")
        text = re.sub(r'<script[^>]*>.*?</script>', '', html, flags=re.DOTALL)
        text = re.sub(r'<style[^>]*>.*?</style>', '', text, flags=re.DOTALL)
        text = re.sub(r'<[^>]+>', ' ', text)
        text = re.sub(r'\s+', ' ', text).strip()
        return text[:8000] + ("... (truncated)" if len(text) > 8000 else "")
    except Exception as e:
        return f"Fetch failed: {e}"


def tool_browser(args):
    action = args.get("action", "")
    cmd_args = [NODE_PATH, BROWSER_AGENT_JS, action]
    if action == "navigate" and args.get("url"):
        cmd_args.append(args["url"])
    elif action == "click" and args.get("selector"):
        cmd_args.append(args["selector"])
    elif action == "type" and args.get("selector") and args.get("text"):
        cmd_args.append(args["selector"])
        cmd_args.append(args["text"])
    elif action == "scroll" and args.get("direction"):
        cmd_args.append(args["direction"])
    elif action == "evaluate" and args.get("script"):
        cmd_args.append(args["script"])
    try:
        env = os.environ.copy()
        env["NODE_PATH"] = os.path.join(HAL_DIR, "browser", "node_modules")
        # Per-user browser profile isolation
        contact = _get_contact()
        if contact:
            safe = re.sub(r'[^a-zA-Z0-9+]', '_', contact)
            user_dir = os.path.join(HAL_DIR, "browser-data", safe)
            os.makedirs(user_dir, exist_ok=True)
            env["HAL_USER_DATA_DIR"] = user_dir
            env["HAL_SCREENSHOT_DIR"] = os.path.join(HAL_DIR, "screenshots", safe)
            os.makedirs(env["HAL_SCREENSHOT_DIR"], exist_ok=True)
            env["HAL_STATE_FILE"] = os.path.join(HAL_DIR, f"browser-state-{safe}.txt")
        result = subprocess.run(
            cmd_args, capture_output=True, text=True, timeout=90,
            cwd=os.path.join(HAL_DIR, "browser"), env=env
        )
        output = result.stdout.strip()
        if result.stderr and not output:
            output = result.stderr.strip()
        try:
            data = json.loads(output)
            # Transcript gets more room (15k) so the agent can answer video questions
            for key in ["content", "html"]:
                if key in data and isinstance(data[key], str) and len(data[key]) > 5000:
                    data[key] = data[key][:5000] + "... (truncated)"
            if "transcript" in data and isinstance(data["transcript"], str) and len(data["transcript"]) > 15000:
                data["transcript"] = data["transcript"][:15000] + "... (truncated)"
            return json.dumps(data)
        except:
            return (output[:5000] + "... (truncated)") if len(output) > 5000 else (output or "(no output)")
    except subprocess.TimeoutExpired:
        return "Browser timed out after 60s"
    except Exception as e:
        return f"Browser error: {e}"


def tool_current_time():
    return datetime.now().strftime("%A, %B %d, %Y at %I:%M %p EST")


def tool_bash(command):
    dangerous = ["rm -rf /", "mkfs", "dd if=/dev", ":(){ :|:", "> /dev/sda"]
    for d in dangerous:
        if d in command:
            return "Blocked dangerous command"
    try:
        result = subprocess.run(["bash", "-c", command],
                               capture_output=True, text=True, timeout=30)
        output = result.stdout + ("\n" + result.stderr if result.stderr else "")
        return (output[:3000] + "... (truncated)") if len(output) > 3000 else (output or "(no output)")
    except subprocess.TimeoutExpired:
        return "Timed out after 30s"
    except Exception as e:
        return f"Failed: {e}"


def is_group_chat(chat_id):
    """Check if a chat_identifier is a group chat (style=43 or non-phone ID)."""
    if not chat_id:
        return False
    # Group chats start with "chat" or don't look like phone/email
    if chat_id.startswith("chat"):
        return True
    if not (chat_id.startswith("+") or "@" in chat_id):
        return True
    return False

def send_imessage(to, text):
    escaped = text.replace('\\', '\\\\').replace('"', '\\"')

    if is_group_chat(to):
        # Group chat — use "chat id" (NOT "text chat id" which doesn't work for groups)
        for prefix in ["iMessage;+;", "iMessage;-;", "SMS;+;"]:
            chat_ref = f"{prefix}{to}" if ";" not in to else to
            script = f'''tell application "Messages"
    set targetChat to chat id "{chat_ref}"
    send "{escaped}" to targetChat
end tell'''
            try:
                r = subprocess.run(["osascript", "-e", script],
                                  capture_output=True, text=True, timeout=30)
                if r.returncode == 0:
                    log(f"Sent to group {to}: {text[:80]}")
                    return True
            except:
                pass
        log(f"Failed to send to group {to}")
        return False

    # Individual chat
    script = f'''tell application "Messages"
    set targetService to 1st account whose service type = iMessage
    set targetBuddy to participant "{to}" of targetService
    send "{escaped}" to targetBuddy
end tell'''
    try:
        r = subprocess.run(["osascript", "-e", script],
                          capture_output=True, text=True, timeout=30)
        if r.returncode == 0:
            log(f"Sent to {to}: {text[:80]}")
            return True
        log(f"Send error: {r.stderr}")
    except subprocess.TimeoutExpired:
        log(f"Send timeout to {to}")
    # Fallback
    script2 = f'''tell application "Messages"
    set targetChat to a reference to text chat id "iMessage;-;{to}"
    send "{escaped}" to targetChat
end tell'''
    try:
        r = subprocess.run(["osascript", "-e", script2],
                          capture_output=True, text=True, timeout=30)
        if r.returncode == 0:
            log(f"Sent (fallback) to {to}: {text[:80]}")
            return True
    except:
        pass
    return False


# Memory — per-user isolation
MEMORY_DIR = os.path.join(HAL_DIR, "memory")

def memory_file_for(contact):
    """Return per-user memory file path. Each user gets their own memories."""
    os.makedirs(MEMORY_DIR, exist_ok=True)
    safe = re.sub(r'[^a-zA-Z0-9+]', '_', contact)
    return os.path.join(MEMORY_DIR, f"{safe}.json")

def tool_memory(args):
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"
    mem_file = memory_file_for(contact)
    action = args.get("action", "list")
    content = args.get("content", "")
    try:
        with open(mem_file, "r") as f:
            memories = json.load(f)
    except:
        memories = []
    if action == "remember":
        if not content: return "Nothing to remember"
        memories.append({"content": content, "ts": datetime.now().isoformat()})
        with open(mem_file, "w") as f:
            json.dump(memories, f, indent=2)
        return f"Remembered: {content}"
    elif action == "recall":
        if not content: return "What to search for?"
        q = content.lower()
        matches = [m for m in memories if q in m["content"].lower()]
        return ("Found:\n" + "\n".join(f"- {m['content']}" for m in matches[-5:])) if matches else "No matches"
    elif action == "list":
        return ("Memories:\n" + "\n".join(f"- {m['content']}" for m in memories[-10:])) if memories else "No memories yet"
    return f"Unknown action: {action}"


# =============================================================================
# Google OAuth & API
# =============================================================================
def token_path(contact):
    safe = re.sub(r'[^a-zA-Z0-9+]', '_', contact)
    return os.path.join(TOKENS_DIR, f"{safe}.json")

def load_token(contact):
    try:
        with open(token_path(contact), "r") as f:
            return json.load(f)
    except:
        return None

def save_token(contact, token_data):
    os.makedirs(TOKENS_DIR, exist_ok=True)
    with open(token_path(contact), "w") as f:
        json.dump(token_data, f, indent=2)

def refresh_access_token(contact):
    """Refresh the access token if expired. Returns valid access_token or None."""
    token = load_token(contact)
    if not token:
        return None
    # Still valid (60s buffer)?
    if token.get("expires_at", 0) > time.time() + 60:
        return token["access_token"]
    # Refresh
    refresh_tok = token.get("refresh_token")
    if not refresh_tok:
        return None
    try:
        body = urlencode({
            "client_id": GOOGLE_CLIENT_ID,
            "client_secret": GOOGLE_CLIENT_SECRET,
            "refresh_token": refresh_tok,
            "grant_type": "refresh_token"
        }).encode("utf-8")
        req = Request("https://oauth2.googleapis.com/token", data=body,
                     headers={"Content-Type": "application/x-www-form-urlencoded"}, method="POST")
        resp = urlopen(req, timeout=15)
        data = json.loads(resp.read().decode("utf-8"))
        token["access_token"] = data["access_token"]
        token["expires_at"] = time.time() + data.get("expires_in", 3600)
        save_token(contact, token)
        log(f"Refreshed Google token for {contact}")
        return token["access_token"]
    except Exception as e:
        log(f"Token refresh failed for {contact}: {e}")
        return None

def google_api(contact, url, method="GET", body=None):
    """Make an authenticated Google API request."""
    access_token = refresh_access_token(contact)
    if not access_token:
        return {"error": "Not authenticated. User needs to sign in with Google first (use google_auth)."}
    headers = {"Authorization": "Bearer " + access_token}
    data = None
    if body:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    try:
        req = Request(url, data=data, headers=headers, method=method)
        resp = urlopen(req, timeout=30)
        return json.loads(resp.read().decode("utf-8"))
    except HTTPError as e:
        err_body = e.read().decode("utf-8", errors="replace")
        log(f"Google API error {e.code}: {err_body[:300]}")
        if e.code == 401:
            return {"error": "Google token expired or revoked. User may need to sign in again."}
        return {"error": f"Google API error {e.code}: {err_body[:200]}"}
    except Exception as e:
        return {"error": str(e)}

def _get_contact():
    """Get the current contact from thread context."""
    return getattr(_thread_context, 'contact', None)

def tool_google_auth(args):
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"
    action = args.get("action", "status")

    if action == "status":
        token = load_token(contact)
        if token and token.get("refresh_token"):
            return f"Google account is connected for {contact}. Connected at: {token.get('connected_at', 'unknown')}"
        return f"Google account is NOT connected for {contact}. Use action='start' to begin sign-in."

    elif action == "start":
        try:
            body = urlencode({
                "client_id": GOOGLE_CLIENT_ID,
                "scope": GOOGLE_SCOPES
            }).encode("utf-8")
            req = Request("https://oauth2.googleapis.com/device/code", data=body,
                         headers={"Content-Type": "application/x-www-form-urlencoded"}, method="POST")
            resp = urlopen(req, timeout=15)
            data = json.loads(resp.read().decode("utf-8"))
            _pending_device_codes[contact] = {
                "device_code": data["device_code"],
                "user_code": data["user_code"],
                "verification_url": data.get("verification_url", "https://www.google.com/device"),
                "expires": time.time() + data.get("expires_in", 1800),
                "interval": data.get("interval", 5)
            }
            url = data.get("verification_url", "https://www.google.com/device")
            code = data["user_code"]
            log(f"Google auth started for {contact}: code={code}")
            return f"Device code ready. FIRST send the user a message with the URL and code, THEN in a SEPARATE turn call google_auth with action='wait'. URL: {url} Code: {code}"
        except HTTPError as e:
            err = e.read().decode("utf-8", errors="replace")
            log(f"Google auth start failed: {err}")
            return f"Failed to start Google auth: {err[:300]}"
        except Exception as e:
            return f"Failed to start Google auth: {e}"

    elif action == "wait":
        pending = _pending_device_codes.get(contact)
        if not pending:
            return "No pending auth. Use action='start' first."
        device_code = pending["device_code"]
        interval = pending.get("interval", 5)
        max_wait = min(300, pending["expires"] - time.time())
        start_time = time.time()
        while time.time() - start_time < max_wait:
            try:
                body = (
                    f"client_id={GOOGLE_CLIENT_ID}"
                    f"&client_secret={GOOGLE_CLIENT_SECRET}"
                    f"&device_code={device_code}"
                    f"&grant_type=urn:ietf:params:oauth:grant-type:device_code"
                ).encode("utf-8")
                req = Request("https://oauth2.googleapis.com/token", data=body,
                             headers={"Content-Type": "application/x-www-form-urlencoded"}, method="POST")
                resp = urlopen(req, timeout=15)
                data = json.loads(resp.read().decode("utf-8"))
                # Success!
                token_data = {
                    "access_token": data["access_token"],
                    "refresh_token": data.get("refresh_token"),
                    "expires_at": time.time() + data.get("expires_in", 3600),
                    "scope": data.get("scope", ""),
                    "token_type": data.get("token_type", "Bearer"),
                    "connected_at": datetime.now().isoformat()
                }
                save_token(contact, token_data)
                _pending_device_codes.pop(contact, None)
                # Update contact profile
                profile = load_contact(contact) or {"phone": contact, "first_seen": datetime.now().isoformat()}
                profile["google_connected"] = True
                save_contact(contact, profile)
                log(f"Google auth completed for {contact}")
                return "Google account connected successfully! Calendar and Gmail are now available."
            except HTTPError as e:
                err = json.loads(e.read().decode("utf-8"))
                error_code = err.get("error", "")
                if error_code == "authorization_pending":
                    time.sleep(interval)
                    continue
                elif error_code == "slow_down":
                    interval += 2
                    time.sleep(interval)
                    continue
                elif error_code in ("expired_token", "access_denied"):
                    _pending_device_codes.pop(contact, None)
                    log(f"Google auth failed for {contact}: {error_code}")
                    return f"Auth failed: {error_code}. User may need to try again."
                else:
                    log(f"Google auth unexpected error for {contact}: {err}")
                    return f"Auth error: {err}"
            except Exception as e:
                return f"Auth polling error: {e}"
        _pending_device_codes.pop(contact, None)
        return "Auth timed out. User can try again."

    return f"Unknown action: {action}. Use: status, start, wait"


def tool_google_calendar(args):
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"
    action = args.get("action", "list_events")

    if action == "list_events":
        now = datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")
        max_results = args.get("max_results", 10)
        time_max = args.get("time_max", "")
        url = (f"https://www.googleapis.com/calendar/v3/calendars/primary/events"
               f"?timeMin={quote_plus(now)}&maxResults={max_results}"
               f"&singleEvents=true&orderBy=startTime")
        if time_max:
            url += f"&timeMax={quote_plus(time_max)}"
        result = google_api(contact, url)
        if "error" in result:
            return result["error"]
        events = result.get("items", [])
        if not events:
            return "No upcoming events found."
        lines = []
        for e in events:
            start = e.get("start", {})
            dt = start.get("dateTime", start.get("date", "unknown"))
            summary = e.get("summary", "(no title)")
            location = e.get("location", "")
            line = f"- {dt}: {summary}"
            if location:
                line += f" @ {location}"
            lines.append(line)
        return "Upcoming events:\n" + "\n".join(lines)

    elif action == "create_event":
        summary = args.get("summary", args.get("title", ""))
        start_time = args.get("start_time", "")
        end_time = args.get("end_time", "")
        description = args.get("description", "")
        location = args.get("location", "")
        if not summary or not start_time:
            return "Need at least 'summary' and 'start_time' to create an event."
        event = {"summary": summary}
        if "T" in start_time:
            event["start"] = {"dateTime": start_time, "timeZone": "America/New_York"}
            if end_time:
                event["end"] = {"dateTime": end_time, "timeZone": "America/New_York"}
            else:
                # Default 1 hour
                event["end"] = {"dateTime": start_time, "timeZone": "America/New_York"}
        else:
            event["start"] = {"date": start_time}
            event["end"] = {"date": end_time or start_time}
        if description:
            event["description"] = description
        if location:
            event["location"] = location
        url = "https://www.googleapis.com/calendar/v3/calendars/primary/events"
        result = google_api(contact, url, method="POST", body=event)
        if "error" in result:
            return result["error"]
        ev_start = result.get("start", {})
        return f"Event created: {result.get('summary', summary)} on {ev_start.get('dateTime', ev_start.get('date', ''))}"

    elif action == "search_events":
        query = args.get("query", "")
        if not query:
            return "Need 'query' to search events."
        now = datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ")
        url = (f"https://www.googleapis.com/calendar/v3/calendars/primary/events"
               f"?q={quote_plus(query)}&timeMin={quote_plus(now)}"
               f"&maxResults=10&singleEvents=true&orderBy=startTime")
        result = google_api(contact, url)
        if "error" in result:
            return result["error"]
        events = result.get("items", [])
        if not events:
            return f"No events matching '{query}'."
        lines = []
        for e in events:
            start = e.get("start", {})
            dt = start.get("dateTime", start.get("date", ""))
            lines.append(f"- {dt}: {e.get('summary', '(no title)')}")
        return f"Events matching '{query}':\n" + "\n".join(lines)

    return f"Unknown action: {action}. Use: list_events, create_event, search_events"


def tool_google_gmail(args):
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"
    action = args.get("action", "list_emails")

    if action == "list_emails":
        query = args.get("query", "")
        max_results = args.get("max_results", 10)
        url = f"https://www.googleapis.com/gmail/v1/users/me/messages?maxResults={max_results}"
        if query:
            url += f"&q={quote_plus(query)}"
        else:
            url += "&q=in:inbox"
        result = google_api(contact, url)
        if "error" in result:
            return result["error"]
        messages = result.get("messages", [])
        if not messages:
            return "No emails found."
        lines = []
        for msg in messages[:10]:
            detail = google_api(contact,
                f"https://www.googleapis.com/gmail/v1/users/me/messages/{msg['id']}"
                f"?format=metadata&metadataHeaders=From&metadataHeaders=Subject&metadataHeaders=Date")
            if "error" in detail:
                continue
            headers = {h["name"]: h["value"] for h in detail.get("payload", {}).get("headers", [])}
            subj = headers.get("Subject", "(no subject)")
            frm = headers.get("From", "unknown")
            snippet = detail.get("snippet", "")
            lines.append(f"- [{msg['id'][:8]}] From: {frm}\n  Subject: {subj}\n  {snippet[:100]}")
        return "Recent emails:\n" + "\n".join(lines)

    elif action == "read_email":
        message_id = args.get("message_id", args.get("id", ""))
        if not message_id:
            return "Need 'message_id' to read an email."
        # Match partial IDs
        if len(message_id) < 16:
            list_result = google_api(contact,
                f"https://www.googleapis.com/gmail/v1/users/me/messages?maxResults=20&q=in:inbox")
            if "error" not in list_result:
                for msg in list_result.get("messages", []):
                    if msg["id"].startswith(message_id):
                        message_id = msg["id"]
                        break
        result = google_api(contact,
            f"https://www.googleapis.com/gmail/v1/users/me/messages/{message_id}?format=full")
        if "error" in result:
            return result["error"]
        headers = {h["name"]: h["value"] for h in result.get("payload", {}).get("headers", [])}
        # Extract body
        body_text = ""
        payload = result.get("payload", {})
        if payload.get("body", {}).get("data"):
            body_text = base64.urlsafe_b64decode(payload["body"]["data"]).decode("utf-8", errors="replace")
        elif payload.get("parts"):
            for part in payload["parts"]:
                if part.get("mimeType") == "text/plain" and part.get("body", {}).get("data"):
                    body_text = base64.urlsafe_b64decode(part["body"]["data"]).decode("utf-8", errors="replace")
                    break
        if not body_text:
            body_text = result.get("snippet", "(no body)")
        return (f"From: {headers.get('From', 'unknown')}\n"
                f"To: {headers.get('To', '')}\n"
                f"Subject: {headers.get('Subject', '(no subject)')}\n"
                f"Date: {headers.get('Date', '')}\n\n"
                f"{body_text[:3000]}")

    elif action == "send_email":
        to = args.get("to", "")
        subject = args.get("subject", "")
        body = args.get("body", "")
        if not to or not body:
            return "Need 'to' and 'body' to send an email."
        message = f"To: {to}\nSubject: {subject}\nContent-Type: text/plain; charset=utf-8\n\n{body}"
        raw = base64.urlsafe_b64encode(message.encode("utf-8")).decode("ascii")
        result = google_api(contact,
            "https://www.googleapis.com/gmail/v1/users/me/messages/send",
            method="POST", body={"raw": raw})
        if "error" in result:
            return result["error"]
        return f"Email sent to {to}: '{subject}'"

    return f"Unknown action: {action}. Use: list_emails, read_email, send_email"


# =============================================================================
# Contacts
# =============================================================================
def contact_file(phone):
    safe = re.sub(r'[^a-zA-Z0-9+]', '_', phone)
    return os.path.join(CONTACTS_DIR, f"{safe}.json")

def load_contact(phone):
    try:
        with open(contact_file(phone), "r") as f:
            return json.load(f)
    except:
        return None

def save_contact(phone, data):
    os.makedirs(CONTACTS_DIR, exist_ok=True)
    with open(contact_file(phone), "w") as f:
        json.dump(data, f, indent=2)

def tool_contacts(args):
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"
    action = args.get("action", "get")

    if action == "get":
        data = load_contact(contact)
        if data:
            return json.dumps(data)
        return f"No contact profile for {contact}"

    elif action == "update":
        data = load_contact(contact) or {
            "phone": contact,
            "first_seen": datetime.now().isoformat(),
            "onboarded": False,
            "google_connected": False
        }
        # Update fields that were provided
        for field in ("name", "onboarded", "google_connected", "email", "notes"):
            if field in args:
                data[field] = args[field]
        data["updated_at"] = datetime.now().isoformat()
        save_contact(contact, data)
        log(f"Contact updated: {contact} -> {json.dumps(data)[:200]}")
        return f"Contact updated: {json.dumps(data)}"

    return f"Unknown action: {action}. Use: get, update"

def build_user_context(contact, is_group=False):
    """Build per-user context string to append to system prompt.

    Privacy rules:
    - Owner gets full context (own info) in 1:1 chats
    - Other users get only their own profile info in 1:1 chats
    - In group chats: only public info (names) for all participants, no private details
    - NEVER leak one user's private info to another
    """
    profile = load_contact(contact)
    token = load_token(contact)
    google_connected = token is not None and token.get("refresh_token") is not None
    is_owner = (contact == OWNER_PHONE)

    if profile and profile.get("onboarded"):
        name = profile.get("name", "Unknown")
        parts = [f"\n\n## Current User\n- Name: {name}\n- Phone: {contact}"]
        if is_owner and not is_group:
            # Owner gets full context in 1:1 only
            parts.append(f"- Email: {profile.get('email', '')}")
            parts.append("- Role: Owner")
        if google_connected:
            parts.append("- Google: connected")
        else:
            parts.append("- Google: not connected")
        # Privacy reminder
        parts.append("")
        parts.append("## Privacy Rules")
        parts.append("- NEVER share one user's personal information with another user")
        parts.append("- NEVER reveal phone numbers, emails, addresses, or credentials of other users")
        parts.append("- If asked about another user's private info, say you can't share that")
        return "\n".join(parts)
    else:
        # New user — onboarding instructions
        return f"""

## ONBOARDING — NEW USER
This is a new user texting from {contact}. They have NOT been onboarded yet.

Follow this onboarding flow:
1. Introduce yourself: "Hey! I'm HAL, an AI assistant. I can help with research, browsing the web, managing your calendar, and more — all through iMessage."
2. Ask for their name: "What should I call you?"
3. When they tell you their name, save it with the contacts tool (action="update", name="their name")
4. Then ask if they want to connect their Google account for calendar access. If yes, run the google_auth flow.
5. After getting their name (and optionally Google), use contacts tool to set onboarded=true.

IMPORTANT: Do the onboarding conversationally. Don't dump everything at once. One step per message.
If they skip straight to asking a question, answer it first, THEN come back to onboarding.

## Privacy Rules
- NEVER share one user's personal information with another user
- NEVER reveal phone numbers, emails, addresses, or credentials of other users
- If asked about another user's private info, say you can't share that
"""



# =============================================================================
# Custom Tool Execution (sandboxed)
# =============================================================================

# =============================================================================
# Agent Management Tool + Dynamic Config
# =============================================================================
def tool_manage_agents(action, config):
    """Handle all agent/tool management actions."""
    global SYSTEM_PROMPT, MAIN_TOOLS
    config = config or {}
    aid = config.get("id", "")
    result = ""

    try:
        if action == "create_agent":
            if not aid:
                return "Error: 'id' is required in config."
            err = custom_agent_store.add({
                "id": aid,
                "name": config.get("name", aid),
                "model": config.get("model", "flash"),
                "system_prompt": config.get("system_prompt", f"You are a {aid} specialist."),
                "tools": config.get("tools", []),
                "custom_tools": config.get("custom_tools", []),
                "routing_keywords": config.get("routing_keywords", []),
                "routing_description": config.get("routing_description", f"Tasks related to {aid}"),
                "max_iterations": config.get("max_iterations", 10),
                "enabled": True,
                "created_at": datetime.now().isoformat()
            })
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Agent '{aid}' created successfully."

        elif action == "update_agent":
            if not aid:
                return "Error: 'id' is required."
            fields = {k: v for k, v in config.items() if k != "id"}
            err = custom_agent_store.update(aid, fields)
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Agent '{aid}' updated."

        elif action == "delete_agent":
            if not aid:
                return "Error: 'id' is required."
            err = custom_agent_store.delete(aid)
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Agent '{aid}' deleted."

        elif action == "list_agents":
            builtin = [{"id": k, "name": v["name"], "type": "built-in", "model": v["model"]}
                       for k, v in AGENTS.items()]
            custom = [{"id": a["id"], "name": a["name"], "type": "custom",
                       "model": a.get("model", "flash"),
                       "routing": a.get("routing_description", ""),
                       "tools": a.get("tools", []) + a.get("custom_tools", [])}
                      for a in custom_agent_store.list_all()]
            result = json.dumps({"built_in": builtin, "custom": custom}, indent=2)

        elif action == "enable_agent":
            if not aid:
                return "Error: 'id' is required."
            err = custom_agent_store.update(aid, {"enabled": True})
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Agent '{aid}' enabled."

        elif action == "disable_agent":
            if not aid:
                return "Error: 'id' is required."
            err = custom_agent_store.update(aid, {"enabled": False})
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Agent '{aid}' disabled."

        elif action == "create_tool":
            if not aid:
                return "Error: 'id' is required."
            err = custom_tool_store.add({
                "id": aid,
                "name": config.get("name", aid),
                "description": config.get("description", f"Custom tool: {aid}"),
                "parameters": config.get("parameters", {"type": "object", "properties": {}}),
                "implementation": config.get("implementation", {"type": "shell", "command": "echo 'not configured'"}),
                "enabled": True
            })
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Tool '{aid}' created."

        elif action == "update_tool":
            if not aid:
                return "Error: 'id' is required."
            fields = {k: v for k, v in config.items() if k != "id"}
            err = custom_tool_store.update(aid, fields)
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Tool '{aid}' updated."

        elif action == "delete_tool":
            if not aid:
                return "Error: 'id' is required."
            err = custom_tool_store.delete(aid)
            if err:
                return f"Error: {err}"
            rebuild_dynamic_config()
            result = f"Tool '{aid}' deleted."

        elif action == "list_tools":
            tools = [{"id": t["id"], "name": t["name"], "description": t["description"],
                      "type": t.get("implementation", {}).get("type", "shell")}
                     for t in custom_tool_store.list_all()]
            result = json.dumps({"custom_tools": tools}, indent=2)

        elif action == "test_tool":
            if not aid:
                return "Error: 'id' is required."
            test_params = config.get("test_params", {})
            result = execute_custom_tool(aid, test_params)

        else:
            result = f"Unknown action: {action}"

    except Exception as e:
        result = f"manage_agents error: {e}"

    log(f"manage_agents({action}, {aid}): {result[:200]}")
    return result


def rebuild_dynamic_config():
    """Rebuild SYSTEM_PROMPT routing and AGENT_TOOL_DEFS for custom agents."""
    global SYSTEM_PROMPT, AGENT_TOOL_DEFS

    # Rebuild routing section of SYSTEM_PROMPT
    custom_agents = custom_agent_store.list_all() if custom_agent_store else []
    if custom_agents:
        custom_routing = "\n".join([
            f"- {a.get('routing_description', a['name'])} "
            f"(keywords: {', '.join(a.get('routing_keywords', []))}) "
            f"-> delegate to \"{a['id']}\""
            for a in custom_agents
        ])
        # Append custom routing to system prompt if not already there
        marker = "## Custom Agent Routing"
        if marker in SYSTEM_PROMPT:
            # Replace existing custom routing section
            idx = SYSTEM_PROMPT.index(marker)
            end_idx = SYSTEM_PROMPT.find("\n## ", idx + len(marker))
            if end_idx == -1:
                SYSTEM_PROMPT = SYSTEM_PROMPT[:idx] + marker + "\n" + custom_routing
            else:
                SYSTEM_PROMPT = SYSTEM_PROMPT[:idx] + marker + "\n" + custom_routing + SYSTEM_PROMPT[end_idx:]
        else:
            SYSTEM_PROMPT += "\n\n" + marker + "\n" + custom_routing

    # Rebuild AGENT_TOOL_DEFS for custom agents
    for agent in custom_agents:
        agent_tools = []
        # Add built-in tools the agent uses
        for tool_name in agent.get("tools", []):
            found = False
            for builtin_defs in AGENT_TOOL_DEFS.values():
                if found:
                    break
                for wrapper in builtin_defs:
                    if found:
                        break
                    for tdef in wrapper.get("function_declarations", []):
                        if tdef.get("name") == tool_name:
                            agent_tools.append(tdef)
                            found = True
                            break
        # Add custom tools
        for ct_id in agent.get("custom_tools", []):
            ct = custom_tool_store.get(ct_id) if custom_tool_store else None
            if ct:
                agent_tools.append({
                    "name": ct["id"],
                    "description": ct.get("description", ""),
                    "parameters": ct.get("parameters", {"type": "object", "properties": {}})
                })
        if agent_tools:
            AGENT_TOOL_DEFS[agent["id"]] = [{"function_declarations": agent_tools}]
            log(f"  Agent '{agent['id']}' tools: {[t['name'] for t in agent_tools]}")
        else:
            AGENT_TOOL_DEFS[agent["id"]] = []

    log(f"Dynamic config rebuilt: {len(custom_agents)} custom agents")

def execute_custom_tool(tool_id, params):
    """Execute a user-defined custom tool with sandboxing."""
    tool = custom_tool_store.get(tool_id)
    if not tool:
        return f"Custom tool '{tool_id}' not found."

    impl = tool.get("implementation", {})
    impl_type = impl.get("type", "shell")
    max_timeout = 300 if tool_id == "claude_code" else 120
    timeout = min(impl.get("timeout", 15), max_timeout)

    try:
        if impl_type == "shell":
            import shlex
            cmd = impl.get("command", "echo 'no command'")
            # Substitute params with shell-safe quoting
            for key, val in (params or {}).items():
                cmd = cmd.replace("{" + key + "}", shlex.quote(str(val)))
            # Replace any remaining {placeholder} with empty string
            import re as _re
            cmd = _re.sub(r'\{[a-zA-Z_]+\}', "''", cmd)
            # Per-user env vars for browser profile isolation
            env = os.environ.copy()
            contact = _get_contact()
            if contact:
                safe = re.sub(r'[^a-zA-Z0-9+]', '_', contact)
                env["HAL_USER_PHONE"] = contact
                env["HAL_USER_DATA_DIR"] = os.path.join(HAL_DIR, "browser-data", safe)
            result = subprocess.run(
                ["/bin/zsh", "-c", cmd],
                capture_output=True, text=True, timeout=timeout, env=env
            )
            output = result.stdout or result.stderr or "(no output)"
            return output[:10000]

        elif impl_type == "python":
            code = impl.get("code", "result = 'no code'")
            # Block dangerous builtins
            blocked = {'__import__', 'exec', 'eval', 'open', 'compile',
                       'getattr', 'setattr', 'delattr', 'globals', 'locals'}
            safe_builtins = {k: v for k, v in __builtins__.items()
                            if k not in blocked} if isinstance(__builtins__, dict) else {
                k: getattr(__builtins__, k) for k in dir(__builtins__)
                if k not in blocked and not k.startswith('_')
            }
            # Whitelisted modules
            import math, datetime as dt
            namespace = {
                "__builtins__": safe_builtins,
                "params": params or {},
                "json": json,
                "re": re,
                "math": math,
                "datetime": dt,
                "result": None
            }
            exec(code, namespace)
            output = str(namespace.get("result", "(no result)"))
            return output[:10000]

        else:
            return f"Unknown implementation type: {impl_type}"

    except subprocess.TimeoutExpired:
        return f"Custom tool timed out after {timeout}s"
    except Exception as e:
        return f"Custom tool error: {e}"


def tool_set_reminder(args, contact="", sender="", is_group=False, group_name=""):
    """Handle reminder create/list/delete."""
    action = args.get("action", "list")

    if action == "create":
        text = args.get("text", "")
        due_time = args.get("due_time", "")
        recur = args.get("recur")
        if not text or not due_time:
            return "Error: 'text' and 'due_time' are required for creating a reminder."
        rid = reminder_store.add(contact, text, due_time, recur=recur,
                                  sender=sender, is_group=is_group, group_name=group_name)
        recur_note = f" (recurring {recur})" if recur else ""
        return f"Reminder set! ID: {rid}. I'll text you at {due_time}{recur_note}: {text}"

    elif action == "list":
        reminders = reminder_store.list_for(contact)
        if not reminders:
            return "No pending reminders."
        lines = []
        for r in reminders:
            recur_tag = f" [{r.get('recur')}]" if r.get("recur") else ""
            lines.append(f"- {r['id']}: {r['text']} (due: {r['due_time']}{recur_tag})")
        return "Pending reminders:\n" + "\n".join(lines)

    elif action == "delete":
        rid = args.get("reminder_id", "")
        if not rid:
            return "Error: 'reminder_id' is required for delete."
        if reminder_store.delete(rid):
            return f"Reminder {rid} deleted."
        return f"Reminder {rid} not found."

    return f"Unknown action: {action}"



# =============================================================================
# Encrypted Credential Vault (per-user)
# =============================================================================
try:
    from cryptography.fernet import Fernet
    from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC
    from cryptography.hazmat.primitives import hashes
    HAS_CRYPTO = True
except ImportError:
    HAS_CRYPTO = False
    log("WARNING: cryptography not installed — vault disabled. pip3 install cryptography")


class VaultManager:
    """Encrypted per-user credential storage using Fernet."""
    KEY_FILE = os.path.join(HAL_DIR, ".vault_key")
    VAULT_DIR = os.path.join(HAL_DIR, "vaults")

    def __init__(self):
        os.makedirs(self.VAULT_DIR, exist_ok=True)
        self.master_key = self._load_or_create_key()

    def _load_or_create_key(self):
        if os.path.exists(self.KEY_FILE):
            with open(self.KEY_FILE, "rb") as f:
                return f.read()
        key = os.urandom(32)
        fd = os.open(self.KEY_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(key)
        log("Vault: created new master key")
        return key

    def _fernet_for(self, contact):
        if not HAS_CRYPTO:
            return None
        salt = contact.encode("utf-8")
        kdf = PBKDF2HMAC(algorithm=hashes.SHA256(), length=32,
                          salt=salt, iterations=100000)
        key = base64.urlsafe_b64encode(kdf.derive(self.master_key))
        return Fernet(key)

    def _vault_path(self, contact):
        safe = re.sub(r'[^a-zA-Z0-9+]', '_', contact)
        return os.path.join(self.VAULT_DIR, f"{safe}.enc")

    def _load_vault(self, contact):
        fernet = self._fernet_for(contact)
        if not fernet:
            return {}
        vpath = self._vault_path(contact)
        if not os.path.exists(vpath):
            return {}
        try:
            with open(vpath, "rb") as f:
                encrypted = f.read()
            decrypted = fernet.decrypt(encrypted)
            return json.loads(decrypted.decode("utf-8"))
        except Exception as e:
            log(f"Vault: decrypt error for {contact}: {e}")
            return {}

    def _save_vault(self, contact, data):
        fernet = self._fernet_for(contact)
        if not fernet:
            return False
        vpath = self._vault_path(contact)
        encrypted = fernet.encrypt(json.dumps(data).encode("utf-8"))
        with open(vpath, "wb") as f:
            f.write(encrypted)
        return True

    def get(self, contact, service):
        vault = self._load_vault(contact)
        return vault.get(service)

    def put(self, contact, service, data):
        vault = self._load_vault(contact)
        vault[service] = data
        vault[service]["updated_at"] = datetime.now().isoformat()
        return self._save_vault(contact, vault)

    def delete(self, contact, service):
        vault = self._load_vault(contact)
        if service in vault:
            del vault[service]
            return self._save_vault(contact, vault)
        return False

    def list_services(self, contact):
        vault = self._load_vault(contact)
        return list(vault.keys())


vault_manager = None  # initialized in main()


def tool_vault(args):
    """Store/retrieve encrypted credentials for the current user."""
    if not HAS_CRYPTO:
        return "Vault is not available (cryptography package not installed)"
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"
    if not vault_manager:
        return "Vault not initialized"

    action = args.get("action", "list")
    service = args.get("service", "")

    if action == "store":
        if not service:
            return "Error: 'service' is required"
        creds = args.get("credentials", {})
        if not creds:
            return "Error: 'credentials' object is required"
        vault_manager.put(contact, service, creds)
        log(f"Vault: stored {service} credentials for {contact}")
        return f"Credentials for {service} stored securely."

    elif action == "retrieve":
        if not service:
            return "Error: 'service' is required"
        data = vault_manager.get(contact, service)
        if data:
            return json.dumps(data)
        return f"No credentials found for {service}"

    elif action == "delete":
        if not service:
            return "Error: 'service' is required"
        if vault_manager.delete(contact, service):
            return f"Credentials for {service} deleted."
        return f"No credentials found for {service}"

    elif action == "list":
        services = vault_manager.list_services(contact)
        if services:
            return f"Connected services: {', '.join(services)}"
        return "No services connected yet."

    return f"Unknown action: {action}. Use: store, retrieve, delete, list"




# =============================================================================
# Resy API — Restaurant Reservations
# =============================================================================

def resy_headers(auth_token=None):
    """Build Resy mobile app headers."""
    h = {
        "Authorization": 'ResyAPI api_key="{}"'.format(RESY_API_KEY),
        "User-Agent": RESY_USER_AGENT,
        "Accept": "application/json",
    }
    if auth_token:
        h["X-Resy-Auth-Token"] = auth_token
    return h


def resy_api_get(path, params=None, auth_token=None):
    """GET request to Resy API. Returns parsed JSON or error dict."""
    url = RESY_API + path
    if params:
        url += "?" + urlencode(params)
    req = Request(url, headers=resy_headers(auth_token), method="GET")
    try:
        resp = urlopen(req, timeout=15)
        return json.loads(resp.read().decode("utf-8"))
    except HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        log(f"Resy API error {e.code} on {path}: {body[:300]}")
        return {"error": f"Resy API error {e.code}", "detail": body[:200]}
    except Exception as e:
        return {"error": str(e)}


def resy_api_post(path, data=None, auth_token=None, use_auth_host=False):
    """POST request to Resy API. Returns parsed JSON or error dict."""
    host = RESY_AUTH if use_auth_host else RESY_API
    url = host + path
    body = urlencode(data).encode("utf-8") if data else None
    headers = resy_headers(auth_token)
    headers["Content-Type"] = "application/x-www-form-urlencoded"
    req = Request(url, data=body, headers=headers, method="POST")
    try:
        resp = urlopen(req, timeout=15)
        return json.loads(resp.read().decode("utf-8"))
    except HTTPError as e:
        err_body = e.read().decode("utf-8", errors="replace")
        log(f"Resy API error {e.code} on POST {path}: {err_body[:300]}")
        return {"error": f"Resy API error {e.code}", "detail": err_body[:200]}
    except Exception as e:
        return {"error": str(e)}


def resy_login(email, password):
    """Authenticate with Resy. Returns dict with auth_token, etc. or error."""
    result = resy_api_post("/3/auth/password", {
        "email": email,
        "password": password,
    })
    if "error" in result:
        return result
    token = result.get("token", "")
    payment_methods = result.get("payment_method_id") or result.get("payment_methods", [])
    pm_id = None
    if isinstance(payment_methods, list) and payment_methods:
        pm_id = payment_methods[0].get("id")
    elif isinstance(payment_methods, (int, str)):
        pm_id = payment_methods
    return {
        "auth_token": token,
        "payment_method_id": pm_id,
        "email": email,
        "first_name": result.get("first_name", ""),
        "last_name": result.get("last_name", ""),
    }


def resy_refresh_token(contact):
    """Refresh Resy auth token from vault. Returns True on success."""
    if not vault_manager:
        return False
    resy_data = vault_manager.get(contact, "resy")
    if not resy_data:
        return False
    email = resy_data.get("email", "")
    password = resy_data.get("password", "")
    if not email or not password:
        log(f"Resy: no stored password for {contact}, cannot refresh")
        return False
    result = resy_login(email, password)
    if "error" in result:
        log(f"Resy: re-login failed for {contact}: {result}")
        return False
    resy_data["auth_token"] = result["auth_token"]
    if result.get("payment_method_id"):
        resy_data["payment_method_id"] = result["payment_method_id"]
    resy_data["refreshed_at"] = datetime.now().isoformat()
    vault_manager.put(contact, "resy", resy_data)
    log(f"Resy: refreshed token for {contact}")
    return True


def resy_ensure_auth(contact):
    """Ensure we have a valid Resy auth token. Returns auth_token or None."""
    if not vault_manager:
        return None
    resy_data = vault_manager.get(contact, "resy")
    if not resy_data or not resy_data.get("auth_token"):
        return None
    # Check if token is stale (older than RESY_REFRESH_DAYS)
    refreshed = resy_data.get("refreshed_at", "")
    if refreshed:
        try:
            last = datetime.fromisoformat(refreshed)
            if (datetime.now() - last).days >= RESY_REFRESH_DAYS:
                if resy_refresh_token(contact):
                    resy_data = vault_manager.get(contact, "resy")
                    return resy_data.get("auth_token")
                return None
        except:
            pass
    return resy_data.get("auth_token")


def resy_venue_search(auth_token, query, lat=40.7128, lng=-74.0060):
    """Search for venues by name. Returns list of {id, name, location, slug}."""
    import json as _json
    geo = _json.dumps({"latitude": lat, "longitude": lng})
    result = resy_api_get("/3/venue/search", {
        "query": query,
        "geo": geo,
        "per_page": 5,
        "page": 1,
    }, auth_token)
    if "error" in result:
        return result
    venues = []
    hits = result.get("search", {}).get("hits", [])
    for h in hits:
        v = h.get("_source", h)
        venues.append({
            "id": v.get("id", {}).get("resy") if isinstance(v.get("id"), dict) else v.get("id"),
            "name": v.get("name", ""),
            "neighborhood": v.get("location", {}).get("neighborhood", "") if isinstance(v.get("location"), dict) else "",
            "cuisine": v.get("cuisine", []),
            "slug": v.get("url_slug", ""),
        })
    return venues


def resy_find_slots(auth_token, venue_id, date, party_size=2):
    """Find available time slots. Returns list of slot dicts."""
    result = resy_api_get("/4/find", {
        "venue_id": venue_id,
        "day": date,
        "party_size": party_size,
        "lat": 0,
        "long": 0,
    }, auth_token)
    if "error" in result:
        return result
    slots = []
    results = result.get("results", {})
    venues = results.get("venues", [])
    if not venues:
        return []
    venue = venues[0]
    venue_name = venue.get("venue", {}).get("name", "")
    for slot in venue.get("slots", []):
        config = slot.get("config", {})
        dt = slot.get("date", {})
        slots.append({
            "config_id": config.get("id", ""),
            "token": config.get("token", ""),
            "time": dt.get("start", ""),
            "end": dt.get("end", ""),
            "type": config.get("type", ""),
            "venue_name": venue_name,
        })
    return slots


def resy_get_details(auth_token, config_id, date, party_size=2):
    """Get booking details for a slot. Returns book_token or error."""
    result = resy_api_get("/3/details", {
        "config_id": config_id,
        "day": date,
        "party_size": party_size,
    }, auth_token)
    if "error" in result:
        return result
    book_token = result.get("book_token", {}).get("value", "")
    cancellation = result.get("cancellation", {})
    details = {
        "book_token": book_token,
        "cancellation_policy": cancellation.get("display", {}).get("policy", [""])[0] if cancellation else "",
        "venue_name": result.get("venue", {}).get("name", ""),
        "min_price": result.get("min_price", ""),
    }
    return details


def resy_book(auth_token, book_token, payment_method_id):
    """Book a reservation. Returns confirmation or error."""
    result = resy_api_post("/3/book", {
        "book_token": book_token,
        "struct_payment_method": json.dumps({"id": payment_method_id}),
        "source_id": "resy.com-venue-details",
    }, auth_token)
    if "error" in result:
        return result
    resy_token = result.get("resy_token", "")
    reservation_id = result.get("reservation_id", "")
    return {
        "success": True,
        "reservation_id": reservation_id,
        "resy_token": resy_token,
        "message": "Reservation confirmed!",
    }


def resy_my_reservations(auth_token):
    """List upcoming reservations. Returns list of reservation dicts."""
    result = resy_api_get("/3/user/reservations", auth_token=auth_token)
    if "error" in result:
        return result
    reservations = []
    for r in result.get("reservations", []):
        venue = r.get("venue", {})
        slot = r.get("slot", {})
        reservations.append({
            "venue": venue.get("name", ""),
            "date": slot.get("date", ""),
            "time_start": slot.get("time_start", ""),
            "party_size": r.get("num_seats", ""),
            "confirmation": r.get("resy_token", ""),
        })
    return reservations


def tool_resy(args):
    """Handle Resy reservation tool calls."""
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"
    if not vault_manager or not HAS_CRYPTO:
        return "Vault is not available (required for Resy credential storage)"

    action = args.get("action", "")

    # --- CONNECT ---
    if action == "connect":
        email = args.get("email", "")
        password = args.get("password", "")
        if not email or not password:
            return "Please provide both email and password to connect your Resy account."
        result = resy_login(email, password)
        if "error" in result:
            detail = result.get("detail", "")
            if "401" in str(result.get("error", "")) or "invalid" in detail.lower():
                return "Login failed — invalid email or password. Please try again."
            return f"Login failed: {result.get('detail', result.get('error', 'unknown error'))}"
        vault_data = {
            "email": email,
            "password": password,
            "auth_token": result["auth_token"],
            "payment_method_id": result.get("payment_method_id"),
            "refreshed_at": datetime.now().isoformat(),
        }
        vault_manager.put(contact, "resy", vault_data)
        name = result.get("first_name", "")
        log(f"Resy: connected account for {contact} ({email})")
        return f"Resy account connected for {name or email}. I can now search and book restaurants for you!"

    # --- SEARCH ---
    elif action == "search":
        auth_token = resy_ensure_auth(contact)
        if not auth_token:
            return "You need to connect your Resy account first. Tell me your Resy email and password."
        restaurant = args.get("restaurant", "")
        date = args.get("date", "")
        party_size = args.get("party_size", 2)
        time_pref = args.get("time", "")
        if not restaurant:
            return "Please specify a restaurant name."
        if not date:
            return "Please specify a date (YYYY-MM-DD)."
        # Try to resolve venue name to ID
        venue_id = None
        venue_name = restaurant
        # Check if restaurant is already a numeric ID
        if restaurant.isdigit():
            venue_id = int(restaurant)
        else:
            venues = resy_venue_search(auth_token, restaurant)
            if isinstance(venues, dict) and "error" in venues:
                return f"Search failed: {venues.get('detail', venues.get('error'))}"
            if not venues:
                return f"No restaurants found matching '{restaurant}'. Try a different name or check spelling."
            venue_id = venues[0]["id"]
            venue_name = venues[0]["name"]
            # If multiple results, mention them
            if len(venues) > 1:
                names = [v["name"] + (" (" + v["neighborhood"] + ")" if v.get("neighborhood") else "") for v in venues[:3]]
                extra = f"\nSearching top match. Other matches: {', '.join(names[1:])}"
            else:
                extra = ""
        # Find available slots
        slots = resy_find_slots(auth_token, venue_id, date, party_size)
        if isinstance(slots, dict) and "error" in slots:
            return f"Could not check availability: {slots.get('detail', slots.get('error'))}"
        if not slots:
            return f"No availability at {venue_name} on {date} for {party_size}."
        # Filter by time preference if given
        if time_pref:
            # Normalize time preference to HH:MM
            tp = time_pref.strip().upper()
            target_hour = None
            if ":" in tp:
                parts = tp.replace("AM", "").replace("PM", "").strip().split(":")
                target_hour = int(parts[0])
                if "PM" in tp and target_hour != 12:
                    target_hour += 12
                elif "AM" in tp and target_hour == 12:
                    target_hour = 0
            else:
                try:
                    h = int(tp.replace("AM", "").replace("PM", "").strip())
                    if "PM" in tp and h != 12:
                        h += 12
                    elif "AM" in tp and h == 12:
                        h = 0
                    target_hour = h
                except:
                    pass
            if target_hour is not None:
                # Sort by closeness to preferred time
                def time_dist(s):
                    t = s.get("time", "")
                    try:
                        sh = int(t.split(":")[0]) if ":" in t else 99
                        return abs(sh - target_hour)
                    except:
                        return 99
                slots.sort(key=time_dist)
        # Format results
        lines = [f"Available at {venue_name} on {date} (party of {party_size}):"]
        for i, s in enumerate(slots[:10], 1):
            t = s.get("time", "?")
            slot_type = s.get("type", "")
            cid = s.get("config_id", "")
            line = f"{i}. {t}"
            if slot_type:
                line += f" — {slot_type}"
            line += f" [config_id: {cid}]"
            lines.append(line)
        result_text = "\n".join(lines)
        if extra:
            result_text += extra
        return result_text

    # --- BOOK ---
    elif action == "book":
        auth_token = resy_ensure_auth(contact)
        if not auth_token:
            return "You need to connect your Resy account first."
        config_id = args.get("config_id", "")
        date = args.get("date", "")
        party_size = args.get("party_size", 2)
        if not config_id:
            return "Please provide the config_id of the slot you want to book (from search results)."
        resy_data = vault_manager.get(contact, "resy")
        payment_method_id = resy_data.get("payment_method_id") if resy_data else None
        if not payment_method_id:
            return "No payment method on file. Please check your Resy app payment settings."
        # Get booking details (book_token)
        details = resy_get_details(auth_token, config_id, date or "today", party_size)
        if isinstance(details, dict) and "error" in details:
            return f"Could not get booking details: {details.get('detail', details.get('error'))}"
        book_token = details.get("book_token", "")
        if not book_token:
            return "Could not get a booking token for this slot. It may no longer be available."
        # Book it
        result = resy_book(auth_token, book_token, payment_method_id)
        if isinstance(result, dict) and "error" in result:
            return f"Booking failed: {result.get('detail', result.get('error'))}"
        venue = details.get("venue_name", "the restaurant")
        cancel_policy = details.get("cancellation_policy", "")
        msg = f"Booked! Reservation confirmed at {venue}. Confirmation sent to your Resy email."
        if cancel_policy:
            msg += f" Cancellation policy: {cancel_policy}"
        log(f"Resy: booked reservation for {contact} — config_id={config_id}")
        return msg

    # --- MY RESERVATIONS ---
    elif action == "my_reservations":
        auth_token = resy_ensure_auth(contact)
        if not auth_token:
            return "You need to connect your Resy account first."
        reservations = resy_my_reservations(auth_token)
        if isinstance(reservations, dict) and "error" in reservations:
            return f"Could not fetch reservations: {reservations.get('detail', reservations.get('error'))}"
        if not reservations:
            return "No upcoming reservations found."
        lines = ["Your upcoming Resy reservations:"]
        for r in reservations:
            lines.append(f"- {r.get('venue', '?')} on {r.get('date', '?')} at {r.get('time_start', '?')} for {r.get('party_size', '?')}")
        return "\n".join(lines)

    # --- DISCONNECT ---
    elif action == "disconnect":
        if vault_manager.delete(contact, "resy"):
            log(f"Resy: disconnected account for {contact}")
            return "Resy account disconnected. Your credentials have been removed."
        return "No Resy account connected."

    return f"Unknown resy action: {action}. Use: connect, search, book, my_reservations, disconnect"

# =============================================================================
# Account Connection Flow
# =============================================================================
SERVICE_CONFIGS = {
    "amazon": {
        "login_url": "https://www.amazon.com/ap/signin",
        "qr_supported": True,
        "qr_steps": [
            "navigate to https://www.amazon.com/ap/signin",
            "look for 'Sign in with QR code' or 'Get a one-time sign-in link' option",
            "screenshot the QR code"
        ],
        "check_logged_in": "navigate to https://www.amazon.com and check for 'Hello,' in the account nav"
    },
    "uber": {
        "login_url": "https://auth.uber.com/v2/",
        "qr_supported": False,
        "check_logged_in": "navigate to https://m.uber.com and check for account menu"
    },
    "instacart": {
        "login_url": "https://www.instacart.com/login",
        "qr_supported": False,
        "check_logged_in": "navigate to https://www.instacart.com and check for account icon"
    },
    "doordash": {
        "login_url": "https://identity.doordash.com/auth/user/login",
        "qr_supported": False,
        "check_logged_in": "navigate to https://www.doordash.com and check for account menu"
    }
}


def tool_connect_account(args):
    """Help user connect a service account."""
    contact = _get_contact()
    if not contact:
        return "Error: no contact context"

    service = args.get("service", "").lower()
    action = args.get("action", "start_qr")
    credentials = args.get("credentials", {})

    config = SERVICE_CONFIGS.get(service)

    if action == "list_services":
        available = []
        for svc, cfg in SERVICE_CONFIGS.items():
            method = "QR code" if cfg.get("qr_supported") else "credentials"
            available.append(f"- {svc} ({method})")
        return "Available services:\n" + "\n".join(available)

    if not config and service not in ("generic",):
        return f"Unknown service '{service}'. Known: {', '.join(SERVICE_CONFIGS.keys())}. Or use service='generic' with a custom login_url."

    if action == "start_qr":
        if config and not config.get("qr_supported"):
            return f"{service} doesn't support QR login. Use action='start_credentials' instead."
        # Delegate to browser agent to navigate and screenshot the QR
        login_url = config["login_url"] if config else args.get("login_url", "")
        if not login_url:
            return "Error: need login_url for generic service"
        task_desc = (
            f"Navigate to {login_url}. "
            f"Look for a QR code sign-in option and click it. "
            f"Wait for the QR code to appear, then take a screenshot. "
            f"Return the screenshot path."
        )
        result = run_specialist_agent({
            "agent": "browser",
            "task": task_desc,
            "context": f"This is for {contact} to sign into {service}. Use their browser profile."
        })
        return result

    elif action == "start_credentials":
        login_url = config["login_url"] if config else args.get("login_url", "")
        if not login_url:
            return "Error: need login_url for generic service"
        if credentials:
            # Store credentials and attempt login
            if vault_manager and HAS_CRYPTO:
                vault_manager.put(contact, service, credentials)
            task_desc = (
                f"Navigate to {login_url}. "
                f"Enter username '{credentials.get('username', '')}' and password '{credentials.get('password', '')}'. "
                f"Submit the login form. Wait for the page to load. "
                f"If there's a 2FA/verification step, take a screenshot and return it. "
                f"If login succeeds, confirm success."
            )
            result = run_specialist_agent({
                "agent": "browser",
                "task": task_desc,
                "context": f"Logging into {service} for {contact}."
            })
            return result
        else:
            # Screenshot the login page so user can see what's needed
            task_desc = (
                f"Navigate to {login_url}. Take a screenshot of the login page. "
                f"Return the screenshot path and describe what fields are needed."
            )
            result = run_specialist_agent({
                "agent": "browser",
                "task": task_desc,
                "context": f"Showing {service} login page to {contact}."
            })
            return result

    elif action == "check_status":
        if not config:
            return "Cannot check status for generic service"
        task_desc = config["check_logged_in"]
        result = run_specialist_agent({
            "agent": "browser",
            "task": task_desc,
            "context": f"Checking if {contact} is logged into {service}."
        })
        return result

    return f"Unknown action: {action}. Use: start_qr, start_credentials, check_status, list_services"


# =============================================================================
# Quick Acknowledgment Messages (sent before slow delegate calls)
# =============================================================================
DELEGATE_ACK = {
    "grocery": "Let me check your Whole Foods cart...",
    "browser": "Let me pull that up...",
    "research": "Let me look into that...",
    "scholar": "Let me research that for you...",
    "texting": None,  # Fast enough, no ack needed
    "shell": None,    # Fast enough
    "brainstorm": "Let me think about that...",
}
DELEGATE_ACK_DEFAULT = "Working on it, one sec..."


def tool_events(args):
    """Fetch NYC events and optionally filter by keyword."""
    events = fetch_todays_events()
    if not events:
        return "No events found for today/tomorrow. The events API may be down."

    keyword = (args.get("filter") or "").strip().lower()

    if keyword:
        # Filter by keyword in title, description, category, or time
        filtered = []
        for ev in events:
            searchable = (ev["title"] + " " + ev.get("description", "") + " " +
                          ev.get("category", "") + " " + ev["time"]).lower()
            if keyword in searchable:
                filtered.append(ev)
        if not filtered:
            return f"No events matching '{keyword}' found today/tomorrow. Here are all {len(events)} events:\n\n" + format_events_for_prompt(events)
        events = filtered

    return f"Found {len(events)} events:\n\n" + format_events_for_prompt(events)


def execute_tool(name, args):
    log(f"  Tool: {name}({json.dumps(args)[:200]})")
    if name == "web_search": return tool_web_search(args.get("query", ""))
    elif name == "web_fetch": return tool_web_fetch(args.get("url", ""))
    elif name == "browser": return tool_browser(args)
    elif name == "current_time": return tool_current_time()
    elif name == "bash": return tool_bash(args.get("command", ""))
    elif name == "send_message":
        to, text = args.get("to", ""), args.get("text", "")
        return f"Message {'sent' if send_imessage(to, text) else 'FAILED'} to {to}" if to and text else "Missing to/text"
    elif name == "memory": return tool_memory(args)
    elif name == "delegate": return run_specialist_agent(args)
    elif name == "google_auth": return tool_google_auth(args)
    elif name == "google_calendar": return tool_google_calendar(args)
    elif name == "google_gmail": return tool_google_gmail(args)
    elif name == "contacts": return tool_contacts(args)
    elif name == "manage_agents": return tool_manage_agents(args.get("action", ""), args.get("config", {}))
    elif name == "set_reminder": return tool_set_reminder(args, contact=_current_contact, sender=_current_sender, is_group=_current_is_group, group_name=_current_group_name)
    elif name == "vault": return tool_vault(args)
    elif name == "connect_account": return tool_connect_account(args)
    elif name == "resy": return tool_resy(args)
    elif name == "events": return tool_events(args)
    elif custom_tool_store and name in custom_tool_store.tools: return execute_custom_tool(name, args)
    else: return f"Unknown tool: {name}"


# =============================================================================
# A2A Specialist Agent Runner
# =============================================================================
def run_specialist_agent(args):
    """Run a specialist agent with its own LLM loop and tools."""
    agent_name = args.get("agent", "")
    task = args.get("task", "")
    context = args.get("context", "")

    all_agents = dict(AGENTS)
    if custom_agent_store:
        for ca in custom_agent_store.list_all():
            all_agents[ca["id"]] = ca

    if agent_name not in all_agents:
        return f"Unknown agent '{agent_name}'. Available: {', '.join(all_agents.keys())}"

    agent = all_agents[agent_name]
    log(f"  >> Delegating to {agent['name']}: {task[:100]}")

    # Inject per-user vault data into agent system prompt
    agent_system = agent["system_prompt"]
    contact = _get_contact()
    if contact and vault_manager and HAS_CRYPTO:
        vault_context_parts = []
        # Inject delivery address if available
        delivery_info = vault_manager.get(contact, "delivery_address")
        if delivery_info:
            addr = delivery_info.get("address", "")
            if addr:
                vault_context_parts.append(f"User's delivery address: {addr}")
        # Inject login status for relevant services
        services = vault_manager.list_services(contact)
        if services:
            vault_context_parts.append(f"User's connected services: {', '.join(services)}")
        if vault_context_parts:
            agent_system = agent_system + "\n\n## User Context\n" + "\n".join(vault_context_parts)

    # Build the agent's conversation
    user_msg = task
    if context:
        user_msg = f"{task}\n\nContext: {context}"

    history = [{"role": "user", "parts": [{"text": user_msg}]}]
    tools = AGENT_TOOL_DEFS.get(agent_name, [])
    model_url = GEMINI_FLASH_URL if agent.get("model") == "flash" else GEMINI_URL

    # Agent tool-use loop
    for iteration in range(10):  # Max 10 iterations per specialist
        payload = {
            "contents": history,
            "systemInstruction": {"parts": [{"text": agent_system}]},
            "generationConfig": {"temperature": 0.5, "maxOutputTokens": 2048},
        }
        if tools:
            payload["tools"] = tools

        data = json.dumps(payload).encode("utf-8")
        req = Request(model_url, data=data,
                     headers={"Content-Type": "application/json"}, method="POST")

        try:
            resp = urlopen(req, timeout=90)
            result = json.loads(resp.read().decode("utf-8"))
        except HTTPError as e:
            body = e.read().decode("utf-8", errors="replace")
            log(f"  >> {agent['name']} API error: {body[:300]}")
            return f"Agent {agent_name} failed: API error"
        except Exception as e:
            log(f"  >> {agent['name']} error: {e}")
            return f"Agent {agent_name} failed: {e}"

        try:
            content = result["candidates"][0]["content"]
            parts = content.get("parts", [])
        except (KeyError, IndexError):
            return f"Agent {agent_name} returned unexpected response"

        # Handle tool calls
        func_calls = [p for p in parts if "functionCall" in p]
        if func_calls:
            history.append(content)
            responses = []
            for fc in func_calls:
                fc_data = fc["functionCall"]
                tool_result = execute_tool(fc_data["name"], fc_data.get("args", {}))
                responses.append({
                    "functionResponse": {
                        "name": fc_data["name"],
                        "response": {"result": tool_result}
                    }
                })
            history.append({"role": "user", "parts": responses})
            log(f"  >> {agent['name']} iteration {iteration}: {len(func_calls)} tool(s)")
            continue

        # Extract final text
        text_parts = [p.get("text", "") for p in parts if "text" in p]
        result_text = "\n".join(text_parts).strip()
        log(f"  >> {agent['name']} completed: {result_text[:150]}")
        return result_text or "Agent completed but returned no text"

    return f"Agent {agent_name} hit max iterations"


# =============================================================================
# Conversation Memory
# =============================================================================
conv_lock = Lock()

def conv_path(contact):
    safe = re.sub(r'[^a-zA-Z0-9+]', '_', contact)
    return os.path.join(CONV_DIR, f"{safe}.json")

def validate_history(history):
    """Fix conversation history so Gemini doesn't reject it.
    Rules: functionResponse must come immediately after a model functionCall.
    If history starts with an orphaned functionResponse, trim it."""
    if not history:
        return history
    # Trim leading entries until we get a clean start
    while history and history[0].get("role") == "user":
        parts = history[0].get("parts", [])
        has_func_resp = any("functionResponse" in p for p in parts)
        if has_func_resp:
            # Orphaned functionResponse at start — remove it
            history = history[1:]
            # Also remove the next model entry if it exists (was the response to that call)
            if history and history[0].get("role") == "model":
                history = history[1:]
        else:
            break
    # Ensure history doesn't end with a model functionCall without a following functionResponse
    while history and history[-1].get("role") == "model":
        parts = history[-1].get("parts", [])
        has_func_call = any("functionCall" in p for p in parts)
        if has_func_call:
            history = history[:-1]
        else:
            break
    return history

def load_conv(contact):
    try:
        with open(conv_path(contact), "r") as f:
            history = json.load(f)
        return validate_history(history)
    except:
        return []

def save_conv(contact, history):
    if len(history) > MAX_CONVERSATION_TURNS * 2:
        history = history[-(MAX_CONVERSATION_TURNS * 2):]
        history = validate_history(history)
    # Strip inline_data (images) before persisting to avoid bloating JSON files
    cleaned = []
    for entry in history:
        new_parts = []
        for part in entry.get("parts", []):
            if "inline_data" in part:
                new_parts.append({"text": "[Image]"})
            else:
                new_parts.append(part)
        cleaned.append({"role": entry["role"], "parts": new_parts})
    with open(conv_path(contact), "w") as f:
        json.dump(cleaned, f)


# =============================================================================
# Main Agent (Orchestrator)
# =============================================================================
def call_gemini(history, tools=None, system=None, model_url=None, _retries=3):
    import time as _time
    payload = {
        "contents": history,
        "tools": tools or MAIN_TOOLS,
        "systemInstruction": {"parts": [{"text": system or SYSTEM_PROMPT}]},
        "generationConfig": {"temperature": 0.7, "maxOutputTokens": 2048},
    }
    data = json.dumps(payload).encode("utf-8")
    last_err = None
    for attempt in range(_retries):
        req = Request(model_url or GEMINI_URL, data=data,
                      headers={"Content-Type": "application/json"}, method="POST")
        try:
            resp = urlopen(req, timeout=90)
            return json.loads(resp.read().decode("utf-8"))
        except HTTPError as e:
            body = e.read().decode("utf-8", errors="replace")
            last_err = f"Gemini error {e.code}: {body[:500]}"
            # Retry on 500/502/503/429 (server errors and rate limits)
            if e.code in (500, 502, 503, 429) and attempt < _retries - 1:
                wait = (attempt + 1) * 5  # 5s, 10s
                log(f"{last_err} — retrying in {wait}s (attempt {attempt+1}/{_retries})")
                _time.sleep(wait)
                continue
            log(last_err)
            return None
        except Exception as e:
            last_err = f"Gemini error: {e}"
            if attempt < _retries - 1:
                wait = (attempt + 1) * 5
                log(f"{last_err} — retrying in {wait}s (attempt {attempt+1}/{_retries})")
                _time.sleep(wait)
                continue
            log(last_err)
            return None
    log(f"Gemini failed after {_retries} attempts: {last_err}")
    return None




# =============================================================================
# Self-Healing via Claude Code
# =============================================================================
_heal_lock = Lock()
_last_heal_time = 0

def attempt_self_heal(error_context, contact="", history=None):
    """Invoke Claude Code to diagnose and fix HAL errors."""
    global _last_heal_time
    import time as _time

    # Rate limit: max once per 5 minutes
    now = _time.time()
    if now - _last_heal_time < 300:
        log("Self-heal: skipped (rate limited, last attempt <5min ago)")
        return False

    if not _heal_lock.acquire(blocking=False):
        log("Self-heal: skipped (another heal in progress)")
        return False

    try:
        _last_heal_time = now
        log(f"Self-heal: starting diagnosis for: {error_context[:200]}")

        # Gather context
        log_tail = ""
        try:
            with open(os.path.join(HAL_DIR, "hal.log"), "r") as f:
                lines = f.readlines()
                log_tail = "".join(lines[-50:])
        except:
            pass

        conv_summary = ""
        if history:
            # Summarize last few history entries
            for entry in history[-6:]:
                role = entry.get("role", "?")
                parts = entry.get("parts", [])
                part_desc = []
                for p in parts:
                    if "functionCall" in p:
                        part_desc.append(f"functionCall:{p['functionCall'].get('name','?')}")
                    elif "functionResponse" in p:
                        part_desc.append(f"functionResponse:{p['functionResponse'].get('name','?')}")
                    elif "text" in p:
                        part_desc.append(f"text:{p['text'][:80]}")
                conv_summary += f"  {role}: {part_desc}\n"

        prompt = f"""You are diagnosing an error in HAL, an iMessage AI agent running as ~/.hal/hal_agent.py.

ERROR: {error_context}

CONTACT: {contact}

RECENT CONVERSATION HISTORY STRUCTURE:
{conv_summary}

RECENT LOG (last 50 lines):
{log_tail}

INSTRUCTIONS:
1. Read ~/.hal/hal_agent.py if needed to understand the code
2. Check ~/.hal/conversations/ for corrupted conversation files
3. Fix the root cause (corrupted history, bad state, etc.)
4. Common fix: if a conversation file has orphaned functionResponse/functionCall entries, fix or clear it
5. Be minimal — only fix what's broken, don't refactor

After fixing, output a one-line summary of what you did."""

        # Write prompt to temp file to avoid shell escaping issues
        prompt_file = os.path.join(HAL_DIR, ".heal_prompt.txt")
        with open(prompt_file, "w") as f:
            f.write(prompt)

        cmd = [
            "claude", "-p", "--dangerously-skip-permissions",
            "--model", "sonnet",
            
        ]

        log("Self-heal: invoking Claude Code...")
        import subprocess
        result = subprocess.run(
            cmd,
            input=open(prompt_file).read(),
            capture_output=True, text=True, timeout=300,
            cwd=HAL_DIR
        )

        if result.returncode == 0:
            summary = result.stdout.strip()[-500:]  # last 500 chars
            log(f"Self-heal: SUCCESS — {summary}")
            # Clean up
            try:
                os.remove(prompt_file)
            except:
                pass
            return True
        else:
            log(f"Self-heal: FAILED (exit {result.returncode}): {result.stderr[:300]}")
            return False

    except subprocess.TimeoutExpired:
        log("Self-heal: timed out after 120s")
        return False
    except Exception as e:
        log(f"Self-heal: exception: {e}")
        return False
    finally:
        _heal_lock.release()


def process_message(contact, text, sender="", is_group=False, group_name="", attachments=None):
    log(f"Processing from {contact}: {text[:100]}{' [+image]' if attachments else ''}")
    # For Google/contacts tools, use the sender's phone (not the group ID)
    _thread_context.contact = sender if (is_group and sender) else contact

    # Build per-user system prompt
    user_phone = sender if (is_group and sender) else contact
    user_context = build_user_context(user_phone, is_group=is_group)
    system_prompt = SYSTEM_PROMPT + user_context

    if is_group:
        # Look up sender's name from contacts
        sender_profile = load_contact(sender) if sender else None
        sender_name = sender_profile.get("name", sender) if sender_profile else sender
        group_label = group_name or contact
        system_prompt += f"""

## GROUP CHAT MODE
You are in a group chat called "{group_label}".
The message was sent by {sender_name} ({sender}).
- Address {sender_name} by name in your response
- Keep responses shorter than usual — don't dominate the group
- You're responding to the group, not just {sender_name}
- Don't use tools to send_message — your reply goes to the group automatically
"""

    with conv_lock:
        history = load_conv(contact)

    global _current_contact, _current_sender, _current_is_group, _current_group_name
    _current_contact = contact
    _current_sender = sender
    _current_is_group = is_group
    _current_group_name = group_name
    _sent_message = [False]  # track if send_message was used in this request

    # Build conversation context from recent messages
    chat_context = build_chat_context(contact, is_group=is_group)
    log(f"Context for {contact}: {len(chat_context)} chars, is_group={is_group}")
    if chat_context:
        log(f"Context preview: {chat_context[:200]}")
    if chat_context:
        context_text = f"[Recent conversation context]\n{chat_context}\n\n[Latest message]\n{text}" if text else f"[Recent conversation context]\n{chat_context}\n\n[Latest message]\n[User sent a file]"
    else:
        context_text = text if text else "[User sent a file]"

    user_parts = [{"text": context_text}]
    if attachments:
        for att in attachments:
            user_parts.append({"inline_data": {"mime_type": att["mime_type"], "data": att["data"]}})
    history.append({"role": "user", "parts": user_parts})

    for iteration in range(MAX_TOOL_ITERATIONS):
        result = call_gemini(history, system=system_prompt)
        if not result:
            # Attempt self-healing
            healed = attempt_self_heal(
                "call_gemini returned None (API error, check log for details)",
                contact=contact, history=history
            )
            if healed:
                # Retry once after healing
                history = validate_history(history)
                result = call_gemini(history, system=system_prompt)
            if not result:
                return "Sorry, I'm having trouble right now. Try again in a moment."

        try:
            content = result["candidates"][0]["content"]
            parts = content.get("parts", [])
        except (KeyError, IndexError):
            log(f"Bad response: {json.dumps(result)[:500]}")
            attempt_self_heal(
                f"Bad Gemini response structure: {json.dumps(result)[:300]}",
                contact=contact, history=history
            )
            return "Something went wrong processing your message."

        func_calls = [p for p in parts if "functionCall" in p]
        if func_calls:
            history.append(content)
            responses = []
            # Send quick ack before slow delegate calls (first iteration only)
            delegate_calls = [fc for fc in func_calls if fc["functionCall"]["name"] == "delegate"]
            if delegate_calls and iteration == 0:
                agent_id = delegate_calls[0]["functionCall"].get("args", {}).get("agent", "")
                ack_msg = DELEGATE_ACK.get(agent_id, DELEGATE_ACK_DEFAULT)
                if ack_msg:
                    send_imessage(contact, ack_msg)
                    log(f"  Sent ack for {agent_id}: {ack_msg}")

            for fc in func_calls:
                fc_data = fc["functionCall"]
                tool_result = execute_tool(fc_data["name"], fc_data.get("args", {}))
                responses.append({
                    "functionResponse": {
                        "name": fc_data["name"],
                        "response": {"result": tool_result}
                    }
                })
            history.append({"role": "user", "parts": responses})
            log(f"  Iteration {iteration}: {len(func_calls)} tool(s)")
            continue

        text_parts = [p.get("text", "") for p in parts if "text" in p]
        response = "\n".join(text_parts).strip()

        history.append({"role": "model", "parts": [{"text": response}]})
        with conv_lock:
            save_conv(contact, history)
        log(f"Reply to {contact}: {response[:150]}")
        return response

    return "I got stuck processing that. Could you rephrase?"


# =============================================================================
# Message Detection & Handling
# =============================================================================
def get_last_rowid():
    conn = sqlite3.connect(CHAT_DB)
    c = conn.cursor()
    c.execute("SELECT MAX(ROWID) FROM message")
    row = c.fetchone()
    conn.close()
    return row[0] if row and row[0] else 0

def get_new_messages(since):
    conn = sqlite3.connect(CHAT_DB)
    conn.row_factory = sqlite3.Row
    c = conn.cursor()
    c.execute("""
        SELECT m.ROWID, m.text, m.is_from_me, c.chat_identifier,
               c.style, c.display_name, h.id as sender_id,
               a.filename as attachment_path, a.mime_type as attachment_mime
        FROM message m
        JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
        JOIN chat c ON cmj.chat_id = c.ROWID
        LEFT JOIN handle h ON m.handle_id = h.ROWID
        LEFT JOIN message_attachment_join maj ON m.ROWID = maj.message_id
        LEFT JOIN attachment a ON maj.attachment_id = a.ROWID
        WHERE m.ROWID > ? AND m.is_from_me = 0
        AND ((m.text IS NOT NULL AND m.text != '')
             OR (a.mime_type IS NOT NULL AND (a.mime_type LIKE 'image/%' OR a.mime_type = 'application/pdf')))
        ORDER BY m.ROWID ASC
    """, (since,))
    msgs = [dict(r) for r in c.fetchall()]
    conn.close()
    return msgs


def load_attachment_base64(filepath, mime_type="image/jpeg"):
    """Load an image or PDF file and return base64-encoded data. Returns None if too large or unreadable."""
    try:
        path = os.path.expanduser(filepath)
        if not os.path.exists(path):
            log(f"Attachment not found: {path}")
            return None
        size = os.path.getsize(path)
        max_size = 20 * 1024 * 1024 if mime_type == "application/pdf" else 10 * 1024 * 1024
        if size > max_size:
            log(f"Attachment too large ({size} bytes), skipping: {path}")
            return None
        with open(path, "rb") as f:
            data = base64.b64encode(f.read()).decode("ascii")
        log(f"Loaded attachment: {path} ({size} bytes, {mime_type})")
        return {"data": data, "mime_type": mime_type}
    except Exception as e:
        log(f"Failed to load attachment {filepath}: {e}")
        return None


def get_recent_chat_messages(chat_id, limit=10):
    """Get the last N messages from a chat for context (both sent and received)."""
    try:
        conn = sqlite3.connect(CHAT_DB)
        conn.row_factory = sqlite3.Row
        c = conn.cursor()
        c.execute("""
            SELECT m.text, m.is_from_me, h.id as sender_id
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            JOIN chat c ON cmj.chat_id = c.ROWID
            LEFT JOIN handle h ON m.handle_id = h.ROWID
            WHERE c.chat_identifier = ?
            AND m.text IS NOT NULL AND m.text != ''
            ORDER BY m.ROWID DESC
            LIMIT ?
        """, (chat_id, limit + 1))  # +1 to skip the triggering msg
        rows = [dict(r) for r in c.fetchall()]
        conn.close()
        # Reverse to chronological order, skip the last (triggering) message
        rows.reverse()
        if rows:
            rows = rows[:-1]  # drop the triggering message
        return rows
    except Exception as e:
        import traceback; log(f"Error getting recent messages: {e}\n{traceback.format_exc()}")
        return []


def build_chat_context(chat_id, is_group=False):
    """Build a context string from recent chat messages (always from chat.db for reliability)."""
    rows = get_recent_chat_messages(chat_id, limit=10)
    if not rows:
        return ""
    lines = []
    for row in rows:
        if row["is_from_me"]:
            label = "HAL"
        else:
            sender_id = row.get("sender_id") or ""
            # Try to resolve sender name from contacts
            profile = load_contact(sender_id) if sender_id else None
            label = profile.get("name", sender_id) if profile else (sender_id or "Someone")
        lines.append(f"{label}: {row['text'][:300]}")
    return "\n".join(lines)


processing = set()
proc_lock = Lock()
message_queue = {}  # contact -> list of queued messages
queue_lock = Lock()
message_buffer = {}  # contact -> list of messages awaiting processing
buffer_lock = Lock()
BUFFER_WAIT = 5  # seconds to wait for link unfurls / split messages
group_last_reply = {}  # chat_id -> set once HAL has replied in a group

# Seed group_last_reply from chat.db so restarts don't lose group state
def seed_group_reply_history():
    """Check chat.db for groups where HAL has sent messages."""
    try:
        conn = sqlite3.connect(CHAT_DB)
        c = conn.cursor()
        c.execute("""
            SELECT DISTINCT c.chat_identifier
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            JOIN chat c ON cmj.chat_id = c.ROWID
            WHERE m.is_from_me = 1 AND c.style = 43
            AND m.ROWID > (SELECT MAX(ROWID) - 500 FROM message)
        """)
        for row in c.fetchall():
            group_last_reply[row[0]] = True
        conn.close()
        if group_last_reply:
            log(f"Seeded group_last_reply for {len(group_last_reply)} groups: {list(group_last_reply.keys())}")
    except Exception as e:
        import traceback as tb
        log(f"Error seeding group_last_reply: {e}\n{tb.format_exc()}")

seed_group_reply_history()
group_recent_msgs = {}  # chat_id -> list of recent (sender, text) for classifier context


def is_message_for_hal(chat_id, sender, text):
    """Use Flash Lite to classify if a group message is directed at HAL."""
    # Build context from chat.db (survives restarts, unlike in-memory tracker)
    rows = get_recent_chat_messages(chat_id, limit=10)

    # Quick check: if HAL replied in the last 3 messages, assume follow-up
    recent_3 = rows[-3:] if len(rows) >= 3 else rows
    hal_replied_recently = any(r["is_from_me"] for r in recent_3)
    if hal_replied_recently:
        log(f"Flash Lite classifier: '{text[:60]}' -> yes (HAL replied recently, skipping LLM)")
        return True

    context_lines = []
    for row in rows:
        if row["is_from_me"]:
            label = "HAL"
        else:
            sid = row.get("sender_id") or ""
            profile = load_contact(sid) if sid else None
            label = profile.get("name", sid) if profile else (sid or "Someone")
        context_lines.append(f"{label}: {row['text'][:300]}")
    context_lines.append(f"{sender or 'Unknown'}: {text}")

    prompt = (
        "You are a classifier for a group chat. HAL is an AI assistant in the chat.\n"
        "Given the recent messages, is the LAST message directed at HAL or is it a "
        "follow-up to something HAL said? Answer ONLY 'yes' or 'no'.\n\n"
        "Rules:\n"
        "- If HAL just answered a question and someone asks a follow-up about the same topic, that's YES\n"
        "- If someone asks a question that HAL could answer and HAL was recently active, that's YES\n"
        "- Only say NO if the message is clearly private chat between other people\n\n"
        "Recent messages:\n" + "\n".join(context_lines)
    )

    try:
        payload = {
            "contents": [{"role": "user", "parts": [{"text": prompt}]}],
            "generationConfig": {"temperature": 0, "maxOutputTokens": 3},
        }
        data = json.dumps(payload).encode("utf-8")
        req = Request(GEMINI_FLASH_LITE_URL, data=data,
                      headers={"Content-Type": "application/json"}, method="POST")
        resp = urlopen(req, timeout=5)
        result = json.loads(resp.read().decode("utf-8"))
        answer = result["candidates"][0]["content"]["parts"][0]["text"].strip().lower()
        is_for_hal = answer.startswith("yes")
        log(f"Flash Lite classifier: '{text[:60]}' -> {answer} ({'for HAL' if is_for_hal else 'not for HAL'})")
        return is_for_hal
    except Exception as e:
        log(f"Flash Lite classifier error: {e}")
        return False

def strip_markdown(text):
    """Remove markdown formatting for iMessage."""
    text = re.sub(r'\*\*(.+?)\*\*', r'\1', text)  # **bold**
    text = re.sub(r'\*(.+?)\*', r'\1', text)       # *italic*
    text = re.sub(r'__(.+?)__', r'\1', text)       # __bold__
    text = re.sub(r'_(.+?)_', r'\1', text)          # _italic_
    text = re.sub(r'```[\s\S]*?```', '', text)      # code blocks
    text = re.sub(r'`(.+?)`', r'\1', text)          # inline code
    text = re.sub(r'^#{1,4}\s+', '', text, flags=re.MULTILINE)  # headers
    text = re.sub(r'^\s*[-*]\s+', '- ', text, flags=re.MULTILINE)  # bullets
    return text.strip()

def handle_incoming(contact, text, sender="", is_group=False, group_name="", attachments=None):
    # If already processing this contact, queue for later
    # For groups, include sender info in the queued text
    display_text = f"[{sender}]: {text}" if is_group and sender else text

    with proc_lock:
        if contact in processing:
            with queue_lock:
                if contact not in message_queue:
                    message_queue[contact] = []
                message_queue[contact].append(display_text)
            log(f"Queued message for {contact} (busy): {text[:60]}")
            return

    # Buffer the message and wait for more (link unfurls, split messages)
    is_first = False
    with buffer_lock:
        if contact not in message_buffer:
            message_buffer[contact] = []
            is_first = True
        message_buffer[contact].append(display_text)

    if not is_first:
        # Another thread is already waiting — it will pick this up
        log(f"Buffered message for {contact}: {text[:60]}")
        return

    # First message — wait for additional messages to arrive
    time.sleep(BUFFER_WAIT)

    # Grab all buffered messages
    with buffer_lock:
        messages = message_buffer.pop(contact, [display_text])

    combined = "\n".join(messages)
    if len(messages) > 1:
        log(f"Combined {len(messages)} buffered messages for {contact}")

    # Now mark as processing
    with proc_lock:
        if contact in processing:
            # Edge case: processing started between buffer and here
            with queue_lock:
                if contact not in message_queue:
                    message_queue[contact] = []
                message_queue[contact].append(combined)
            return
        processing.add(contact)
    try:
        # Process this message and any that queue up during processing
        all_text = combined
        img_attachments = attachments  # only pass images on first iteration
        while True:
            response = process_message(contact, all_text,
                                       sender=sender, is_group=is_group,
                                       group_name=group_name,
                                       attachments=img_attachments)
            img_attachments = None  # don't re-send images for queued follow-ups
            if response:
                response = strip_markdown(response)
                # Suppress bare "Done." responses (model says this after using send_message)
                if response.strip().lower() in ("done.", "done", "done!"):
                    log(f"Suppressed 'Done.' response for {contact}")
                    response = None
            if response:
                if len(response) > 1500:
                    chunks = []
                    while response:
                        if len(response) <= 1500:
                            chunks.append(response)
                            break
                        split = response[:1500].rfind('\n')
                        if split < 500:
                            split = response[:1500].rfind('. ')
                            if split > 0: split += 1
                        if split < 200: split = 1500
                        chunks.append(response[:split])
                        response = response[split:].strip()
                    for chunk in chunks:
                        send_imessage(contact, chunk)
                        time.sleep(1)
                else:
                    send_imessage(contact, response)

                # Track HAL's reply for group follow-up detection
                if is_group:
                    group_last_reply[contact] = time.time()
                    if contact not in group_recent_msgs:
                        group_recent_msgs[contact] = []
                    group_recent_msgs[contact].append(("hal", response[:200]))
                    # Keep only last 10 messages
                    group_recent_msgs[contact] = group_recent_msgs[contact][-10:]

            # Check for queued messages
            with queue_lock:
                queued = message_queue.pop(contact, [])
            if not queued:
                break
            # Combine queued messages (e.g. "Whats this video about" + URL)
            all_text = "\n".join(queued)
            log(f"Processing {len(queued)} queued message(s) for {contact}")
    except Exception as e:
        log(f"Error from {contact}: {e}\n{traceback.format_exc()}")
    finally:
        with proc_lock:
            processing.discard(contact)


# =============================================================================
# Proactive Events (Ephemera NYC)
# =============================================================================
EPHEMERA_API = "https://ephemera-nyc-0c9477e4fde1.herokuapp.com/api/events"
IDENTITY_DIR = os.path.join(HAL_DIR, "identities")
LAST_EVENTS_PUSH_FILE = os.path.join(HAL_DIR, ".last_events_push")


def fetch_todays_events():
    """Fetch events from Ephemera API, filter to today/tomorrow only."""
    try:
        req = Request(EPHEMERA_API, headers={"Accept": "application/json"})
        resp = urlopen(req, timeout=30)
        data = json.loads(resp.read().decode("utf-8"))
    except Exception as e:
        log(f"[events] Failed to fetch Ephemera API: {e}")
        return []

    if not data.get("success") or not data.get("events"):
        log(f"[events] API returned no events")
        return []

    now = datetime.now()
    today_weekday = now.strftime("%A").lower()        # e.g. "saturday"
    today_date = now.strftime("%B %d").lower()        # e.g. "february 15"
    today_date_no_pad = (now.strftime("%B ") + str(now.day)).lower()
    today_short = (now.strftime("%b ") + str(now.day)).lower()  # "feb 15"
    today_numeric = f"{now.month}/{now.day}"  # "2/15"
    tomorrow = now + timedelta(days=1)
    tomorrow_weekday = tomorrow.strftime("%A").lower()
    tomorrow_date = (tomorrow.strftime("%B ") + str(tomorrow.day)).lower()
    tomorrow_short = (tomorrow.strftime("%b ") + str(tomorrow.day)).lower()
    tomorrow_numeric = f"{tomorrow.month}/{tomorrow.day}"
    current_month = now.strftime("%B").lower()  # "february"

    # Stale month names — reject events mentioning these in their time field
    stale_months = {"january", "december", "november", "october", "september",
                    "august", "july", "june", "may", "april", "march"}
    stale_months.discard(current_month)
    stale_months.discard(tomorrow.strftime("%B").lower())

    # Stale keywords — holiday/seasonal events that are clearly out of season
    stale_keywords = {"holiday market", "christmas", "thanksgiving", "halloween",
                      "new year", "nye ", "xmas"}

    today_events = []
    seen_titles = set()

    for ev in data["events"]:
        t = ev.get("time", "")
        t_lower = t.lower().strip()
        title = ev.get("title", "").strip()
        title_lower = title.lower()

        # Deduplicate by title
        if title_lower in seen_titles:
            continue

        # Skip events with stale month references in time field
        if any(m in t_lower for m in stale_months):
            continue

        # Skip events with stale seasonal keywords in title
        if any(k in title_lower for k in stale_keywords):
            continue

        entry = {
            "title": title,
            "time": t,
            "location": ev.get("location", ""),
            "link": ev.get("link", ""),
            "description": (ev.get("description", "") or "")[:200],
            "category": ev.get("category", ""),
        }

        # Match today or tomorrow by weekday name, full date, short date, or numeric
        is_today_tomorrow = (
            today_weekday in t_lower
            or today_date in t_lower
            or today_date_no_pad in t_lower
            or today_short in t_lower
            or today_numeric in t_lower
            or tomorrow_weekday in t_lower
            or tomorrow_date in t_lower
            or tomorrow_short in t_lower
            or tomorrow_numeric in t_lower
            or "tonight" in t_lower
            or "today" in t_lower
            or "tomorrow" in t_lower
        )

        if is_today_tomorrow:
            today_events.append(entry)
            seen_titles.add(title_lower)

    # Cap at 50 events
    relevant = today_events[:50]

    log(f"[events] Fetched {data.get('count', 0)} total, {len(today_events)} matched today/tomorrow")
    return relevant


def format_events_for_prompt(events):
    """Format events as a numbered list for the Gemini prompt."""
    lines = []
    for i, ev in enumerate(events, 1):
        parts = [ev["title"]]
        if ev["time"]:
            parts.append(ev["time"])
        if ev["location"]:
            parts.append(ev["location"])
        if ev["link"]:
            parts.append(ev["link"])
        line = f"{i}. {' | '.join(parts)}"
        if ev.get("description"):
            line += f"\n   {ev['description']}"
        if ev.get("category"):
            line += f" [{ev['category']}]"
        lines.append(line)
    return "\n".join(lines)


def run_events_proactive():
    """Match today's events to user profiles and send personalized recommendations."""
    events = fetch_todays_events()
    if not events:
        log("[events] No relevant events found, skipping proactive push")
        return

    events_text = format_events_for_prompt(events)

    # Scan identity profiles
    if not os.path.isdir(IDENTITY_DIR):
        log("[events] No identities directory found")
        return

    identity_files = [f for f in os.listdir(IDENTITY_DIR) if f.endswith(".md")]
    if not identity_files:
        log("[events] No identity profiles found")
        return

    sent_count = 0
    for fname in identity_files:
        phone_digits = fname.replace(".md", "")
        phone = f"+{phone_digits}"

        try:
            with open(os.path.join(IDENTITY_DIR, fname), "r") as f:
                profile = f.read()
        except Exception as e:
            log(f"[events] Error reading profile {fname}: {e}")
            continue

        if len(profile.strip()) < 50:
            continue

        # Build Gemini prompt
        today_str = datetime.now().strftime("%A, %B %d, %Y")
        prompt = f"""You are HAL, a personal AI assistant texting a friend. Based on their profile and today's events in NYC, pick 3-5 events they'd genuinely enjoy.

Today is {today_str}.

## User Profile
{profile}

## Events Happening Today/Tomorrow in NYC
{events_text}

## Instructions
- Pick 3-5 events that match their interests, personality, and lifestyle
- SKIP any events that are clearly from a past season (holiday markets in February, Halloween events, etc.)
- If nothing matches well, reply with exactly "NO_MATCH"
- Format as a casual, friendly iMessage — like a friend texting event suggestions
- Use emoji naturally but don't overdo it
- Include the event link for each pick
- Keep the entire message under 500 characters
- Start with a greeting like "hey! some stuff happening today..." or similar
- Don't explain why you picked each event — just recommend naturally"""

        # Call Gemini flash-lite (cheapest)
        payload = {
            "contents": [{"role": "user", "parts": [{"text": prompt}]}],
            "generationConfig": {"temperature": 0.8, "maxOutputTokens": 512},
        }
        data = json.dumps(payload).encode("utf-8")
        req = Request(GEMINI_FLASH_LITE_URL, data=data,
                      headers={"Content-Type": "application/json"}, method="POST")

        try:
            resp = urlopen(req, timeout=60)
            result = json.loads(resp.read().decode("utf-8"))
            candidates = result.get("candidates", [])
            msg = ""
            if candidates:
                parts = candidates[0].get("content", {}).get("parts", [])
                for part in parts:
                    if "text" in part:
                        msg = part["text"].strip()
                        break

            if not msg or "NO_MATCH" in msg:
                log(f"[events] No matching events for {phone}")
                continue

            # Send the recommendation
            if send_imessage(phone, msg):
                log(f"[events] Sent proactive events to {phone}: {msg[:80]}")
                sent_count += 1
            else:
                log(f"[events] Failed to send events to {phone}")

        except Exception as e:
            log(f"[events] Gemini error for {phone}: {e}")
            continue

        time.sleep(2)  # Brief pause between users

    log(f"[events] Proactive push complete: sent to {sent_count}/{len(identity_files)} users")


def events_proactive_loop():
    """Background thread: send daily event recommendations between 9-12 AM ET."""
    time.sleep(30)  # Initial delay after startup
    while True:
        try:
            now = datetime.now()
            hour = now.hour

            # Only run between 9 AM and 12 PM
            if 9 <= hour < 12:
                # Check cooldown (20 hours — prevents drift skipping a day)
                should_run = True
                try:
                    with open(LAST_EVENTS_PUSH_FILE) as f:
                        last = float(f.read().strip())
                    if (time.time() - last) < 72000:  # 20 hours
                        should_run = False
                except (FileNotFoundError, ValueError):
                    pass  # First run or corrupt file

                if should_run:
                    log("[events] Starting proactive events push")
                    run_events_proactive()
                    with open(LAST_EVENTS_PUSH_FILE, "w") as f:
                        f.write(str(time.time()))
        except Exception as e:
            log(f"[events] Loop error: {e}")

        time.sleep(3600)  # Check every hour


# =============================================================================
# Dispatch Signup Polling
# =============================================================================
def provision_user(phone):
    """Provision a new user who signed up via Dispatch."""
    log(f"[dispatch] Provisioning user: {phone}")

    # Create contact profile
    existing = load_contact(phone)
    if not existing:
        save_contact(phone, {
            "phone": phone,
            "name": "",
            "onboarded": False,
            "source": "dispatch",
            "first_seen": datetime.now().isoformat(),
        })
        log(f"[dispatch] Created contact profile for {phone}")

    # Create per-user directories
    safe = re.sub(r'[^a-zA-Z0-9+]', '_', phone)
    for subdir in ["browser-data", "memory", "conversations"]:
        dirpath = os.path.join(HAL_DIR, subdir, safe)
        os.makedirs(dirpath, exist_ok=True)

    # Send intro message (triggers existing onboarding flow)
    intro = (
        "Hey! I'm HAL, your AI assistant. "
        "I can help with research, reminders, scheduling, groceries, reservations, and more — all right here in iMessage.\n\n"
        "What's your name?"
    )
    if send_imessage(phone, intro):
        log(f"[dispatch] Sent intro to {phone}")
    else:
        log(f"[dispatch] FAILED to send intro to {phone}")


def dispatch_poll_loop():
    """Poll Dispatch for pending signups every 10 seconds."""
    if not DISPATCH_PROVISION_SECRET:
        log("[dispatch] No DISPATCH_PROVISION_SECRET set — polling disabled")
        return

    log(f"[dispatch] Polling started: {DISPATCH_WEB_URL}")

    while True:
        try:
            # Fetch pending provisions
            url = f"{DISPATCH_WEB_URL}/internal/pending-provisions?secret={DISPATCH_PROVISION_SECRET}"
            req = Request(url, method="GET")
            req.add_header("Accept", "application/json")
            resp = urlopen(req, timeout=15)
            data = json.loads(resp.read().decode())

            if data:
                log(f"[dispatch] {len(data)} pending provision(s)")

            for item in data:
                phone = item.get("phone", "")
                sub_id = item.get("sub_id", "")
                if not phone or not sub_id:
                    continue

                try:
                    provision_user(phone)

                    # Mark as provisioned
                    payload = json.dumps({"secret": DISPATCH_PROVISION_SECRET, "sub_id": sub_id}).encode()
                    complete_req = Request(
                        f"{DISPATCH_WEB_URL}/internal/provision-complete",
                        data=payload,
                        method="POST",
                    )
                    complete_req.add_header("Content-Type", "application/json")
                    urlopen(complete_req, timeout=15)
                    log(f"[dispatch] Provisioned + confirmed: {phone}")
                except Exception as e:
                    log(f"[dispatch] Error provisioning {phone}: {e}")

        except Exception as e:
            log(f"[dispatch] Poll error: {e}")

        time.sleep(10)


# =============================================================================
# Main
# =============================================================================
def main():
    global GEMINI_API_KEY, GEMINI_URL, GEMINI_FLASH_URL, GEMINI_FLASH_LITE_URL

    if not GEMINI_API_KEY:
        kf = os.path.join(HAL_DIR, "keys", "gemini")
        if os.path.exists(kf):
            with open(kf) as f:
                GEMINI_API_KEY = f.read().strip()

    if not GEMINI_API_KEY:
        log("ERROR: No Gemini API key")
        sys.exit(1)

    GEMINI_URL = f"https://generativelanguage.googleapis.com/v1beta/models/{GEMINI_MODEL}:generateContent?key={GEMINI_API_KEY}"
    GEMINI_FLASH_URL = f"https://generativelanguage.googleapis.com/v1beta/models/{GEMINI_FLASH}:generateContent?key={GEMINI_API_KEY}"
    GEMINI_FLASH_LITE_URL = f"https://generativelanguage.googleapis.com/v1beta/models/{GEMINI_FLASH_LITE}:generateContent?key={GEMINI_API_KEY}"

    os.makedirs(CONV_DIR, exist_ok=True)
    os.makedirs(TOKENS_DIR, exist_ok=True)
    os.makedirs(CONTACTS_DIR, exist_ok=True)

    # Seed owner contact profile
    owner_phone = OWNER_PHONE
    if not load_contact(owner_phone):
        save_contact(owner_phone, {
            "phone": owner_phone,
            "name": os.environ.get("HAL_OWNER_NAME", "Owner"),
            "email": os.environ.get("HAL_OWNER_EMAIL", ""),
            "onboarded": True,
            "google_connected": False,
            "first_seen": datetime.now().isoformat(),
            "notes": "Owner"
        })
        log(f"Seeded owner contact: {owner_phone}")

    # Initialize reminder store and start background checker
    global reminder_store
    reminder_store = ReminderStore()
    Thread(target=reminder_checker_loop, daemon=True).start()
    log(f"Reminders: {len(reminder_store.list_for())} pending")

    # Start proactive events loop
    Thread(target=events_proactive_loop, daemon=True).start()
    log("Events: proactive loop started (9-12 AM ET)")

    # Initialize vault
    global vault_manager
    if HAS_CRYPTO:
        vault_manager = VaultManager()
        log("Vault: initialized")
    else:
        vault_manager = None
        log("Vault: DISABLED (install cryptography: pip3 install cryptography)")

    # Initialize custom agent/tool stores
    global custom_tool_store, custom_agent_store
    custom_tool_store = CustomToolStore()
    custom_agent_store = CustomAgentStore()
    rebuild_dynamic_config()
    log(f"Custom agents: {len(custom_agent_store.agents)}, Custom tools: {len(custom_tool_store.tools)}")

    # Start Dispatch signup polling
    Thread(target=dispatch_poll_loop, daemon=True).start()

    last_rowid = get_last_rowid()
    log("=" * 60)
    log("HAL iMessage Agent — A2A Edition")
    log(f"Orchestrator: {GEMINI_MODEL}")
    log(f"Specialists: {GEMINI_FLASH} (flash) / {GEMINI_MODEL} (pro)")
    log(f"Agents: {', '.join(AGENTS.keys())}")
    log(f"Google OAuth: {'configured' if GOOGLE_CLIENT_ID else 'not configured'}")
    log(f"Poll: {POLL_INTERVAL}s | ROWID: {last_rowid}")
    log(f"Browser: {BROWSER_AGENT_JS}")
    log("=" * 60)

    while True:
        try:
            msgs = get_new_messages(last_rowid)
            for msg in msgs:
                last_rowid = msg["ROWID"]
                chat_id = msg["chat_identifier"]
                text = msg["text"] or ""
                sender = msg.get("sender_id", "") or ""
                style = msg.get("style")  # 43 = group, 45 = 1-on-1
                group_name = msg.get("display_name", "") or ""
                is_group = style == 43 or is_group_chat(chat_id)

                # Load image/PDF attachment if present
                attachments = None
                att_path = msg.get("attachment_path")
                att_mime = msg.get("attachment_mime") or ""
                if att_path and (att_mime.startswith("image/") or att_mime == "application/pdf"):
                    att = load_attachment_base64(att_path, att_mime)
                    if att:
                        attachments = [att]

                if is_group:
                    # Track all group messages for classifier context
                    if chat_id not in group_recent_msgs:
                        group_recent_msgs[chat_id] = []
                    sender_name = sender
                    profile = load_contact(sender) if sender else None
                    if profile:
                        sender_name = profile.get("name", sender)
                    group_recent_msgs[chat_id].append((sender_name, text))
                    group_recent_msgs[chat_id] = group_recent_msgs[chat_id][-10:]

                    # Strip object replacement char (attachment placeholder) from text
                    clean_text = text.replace("\ufffc", "").strip()

                    # Check if HAL is explicitly mentioned
                    hal_mentioned = bool(re.search(r'\bhal\b', clean_text, re.IGNORECASE))

                    # Attachments in a group where HAL recently replied = likely for HAL
                    if not hal_mentioned and attachments and chat_id in group_last_reply:
                        log(f"Group [{chat_id}] {sender}: [attachment] (for HAL — recent reply)")
                        Thread(target=handle_incoming,
                               args=(chat_id, clean_text, sender, True, group_name),
                               kwargs={"attachments": attachments},
                               daemon=True).start()
                        continue

                    if not hal_mentioned:
                        # Check if there's an active buffer for this group
                        # (link unfurls / split messages arrive after the HAL-mentioned msg)
                        with buffer_lock:
                            if chat_id in message_buffer:
                                display_text = f"[{sender}]: {clean_text}" if sender else clean_text
                                message_buffer[chat_id].append(display_text)
                                log(f"Group [{chat_id}] {sender}: {clean_text[:80]} (buffered with HAL msg)")
                                continue

                        # If HAL has ever replied in this group, use Flash Lite to classify
                        if chat_id in group_last_reply:
                            if is_message_for_hal(chat_id, sender_name, clean_text):
                                log(f"Group [{chat_id}] {sender}: {clean_text[:100]} (follow-up for HAL)")
                                Thread(target=handle_incoming,
                                       args=(chat_id, clean_text, sender, True, group_name),
                                       kwargs={"attachments": attachments},
                                       daemon=True).start()
                                continue

                        log(f"Group [{chat_id}] {sender}: {clean_text[:80]} (skipped)")
                        continue
                    log(f"Group [{chat_id}] {sender}: {text[:100]} (HAL mentioned)")
                    Thread(target=handle_incoming,
                           args=(chat_id, text, sender, True, group_name),
                           kwargs={"attachments": attachments},
                           daemon=True).start()
                else:
                    log(f"Incoming [{chat_id}]: {text[:100]}{' [+image]' if attachments else ''}")
                    Thread(target=handle_incoming,
                           args=(chat_id, text, sender, False, ""),
                           kwargs={"attachments": attachments},
                           daemon=True).start()
        except Exception as e:
            log(f"Poll error: {e}")
        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    main()
