#!/usr/bin/env python3
"""
Extract user identities and preferences from HAL conversation history.
Runs daily. Reads all conversations, calls Gemini to build a profile,
and saves to ~/.hal/identities/{phone}.md
"""
import os, sys, json, time, ssl, glob
from datetime import datetime

try:
    import certifi
    _ssl_ctx = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    _ssl_ctx = ssl.create_default_context()

from urllib.request import Request, urlopen as _urlopen
from urllib.error import HTTPError

def urlopen(req, **kw):
    return _urlopen(req, context=_ssl_ctx, **kw)

HAL_DIR = os.path.expanduser("~/.hal")
CONV_DIR = os.path.join(HAL_DIR, "conversations")
IDENTITY_DIR = os.path.join(HAL_DIR, "identities")
TIMESTAMP_FILE = os.path.join(HAL_DIR, ".last_identity_extract")
CONTACTS_DIR = os.path.join(HAL_DIR, "contacts")

LOG_FILE = "/tmp/hal_agent.log"

def log(msg):
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] [identity] {msg}"
    try:
        with open(LOG_FILE, "a") as f:
            f.write(line + "\n")
    except:
        pass

def get_api_key():
    k = os.environ.get("GEMINI_API_KEY", "")
    if not k:
        try:
            with open(os.path.join(HAL_DIR, "keys", "gemini")) as f:
                k = f.read().strip()
        except:
            pass
    return k

def should_run():
    """Check if 24h have passed since last run."""
    try:
        with open(TIMESTAMP_FILE) as f:
            last = float(f.read().strip())
        return (time.time() - last) > 86400  # 24 hours
    except:
        return True

def mark_done():
    """Record that extraction was completed."""
    with open(TIMESTAMP_FILE, "w") as f:
        f.write(str(time.time()))

def load_contact(phone):
    """Load contact profile if it exists."""
    safe = phone.replace("+", "").replace(" ", "")
    path = os.path.join(CONTACTS_DIR, f"{safe}.json")
    try:
        with open(path) as f:
            return json.load(f)
    except:
        return {}

def collect_user_messages(phone):
    """Collect all messages from a specific user across all conversations."""
    messages = []

    # 1. Direct conversation
    safe = phone.replace("+", "").replace(" ", "")
    direct_file = os.path.join(CONV_DIR, f"{phone}.json")
    if not os.path.exists(direct_file):
        direct_file = os.path.join(CONV_DIR, f"{safe}.json")

    if os.path.exists(direct_file):
        try:
            with open(direct_file) as f:
                history = json.load(f)
            for entry in history:
                if entry.get("role") == "user":
                    text = entry.get("parts", [{}])[0].get("text", "")
                    # Strip context prefixes
                    if "[Recent conversation context]" in text:
                        text = text.split("[Recent conversation context]")[0].strip()
                    if text:
                        messages.append(("direct", text))
        except:
            pass

    # 2. Group conversations — find messages prefixed with their phone
    for conv_file in glob.glob(os.path.join(CONV_DIR, "chat*.json")):
        try:
            with open(conv_file) as f:
                history = json.load(f)
            chat_id = os.path.basename(conv_file).replace(".json", "")
            for entry in history:
                if entry.get("role") == "user":
                    text = entry.get("parts", [{}])[0].get("text", "")
                    # Group messages are prefixed with [+1234567890]:
                    if text.startswith(f"[{phone}]:"):
                        msg = text[len(f"[{phone}]:"):].strip()
                        if msg:
                            messages.append(("group", msg))
        except:
            pass

    return messages

def get_all_users():
    """Get all user phone numbers from conversation files."""
    users = set()

    # Direct conversations (phone number files)
    for f in glob.glob(os.path.join(CONV_DIR, "+*.json")):
        phone = os.path.basename(f).replace(".json", "").replace(".backup", "")
        if phone.startswith("+"):
            users.add(phone)

    # Group conversations — scan for phone prefixes
    for f in glob.glob(os.path.join(CONV_DIR, "chat*.json")):
        try:
            with open(f) as fh:
                history = json.load(fh)
            for entry in history:
                if entry.get("role") == "user":
                    text = entry.get("parts", [{}])[0].get("text", "")
                    if text.startswith("[+") and "]:" in text:
                        phone = text[1:text.index("]:")]
                        if phone.startswith("+"):
                            users.add(phone)
        except:
            pass

    return users

def call_gemini(prompt, max_tokens=4096):
    """Call Gemini to extract identity from messages."""
    api_key = get_api_key()
    if not api_key:
        return None

    url = f"https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key={api_key}"
    payload = {
        "contents": [{"role": "user", "parts": [{"text": prompt}]}],
        "generationConfig": {"temperature": 0.3, "maxOutputTokens": max_tokens},
    }

    req = Request(url, json.dumps(payload).encode(),
                  headers={"Content-Type": "application/json"})

    for attempt in range(3):
        try:
            resp = urlopen(req, timeout=60)
            data = json.loads(resp.read())
            candidates = data.get("candidates", [])
            if candidates:
                parts = candidates[0].get("content", {}).get("parts", [])
                for part in parts:
                    if "text" in part:
                        return part["text"]
            return None
        except HTTPError as e:
            if e.code in (500, 502, 503, 429) and attempt < 2:
                time.sleep((attempt + 1) * 5)
                continue
            log(f"Gemini error {e.code}: {e.read().decode('utf-8', errors='replace')[:200]}")
            return None
        except Exception as e:
            if attempt < 2:
                time.sleep((attempt + 1) * 5)
                continue
            log(f"Gemini error: {e}")
            return None

EXTRACTION_PROMPT = """You are analyzing conversation history between a user and an AI assistant called HAL. Your job is to extract a comprehensive identity profile of the user based on what they've said.

Below are the user's messages. Analyze them and create a detailed profile in Markdown format.

## Instructions
- Only include information you can confidently infer from the messages
- Mark uncertain inferences with "(likely)" or "(possibly)"
- If there's not enough data for a section, omit it entirely
- Be specific — use exact names, places, preferences mentioned
- Include direct quotes where they reveal personality or strong preferences

## Profile Sections to Extract

### Basic Info
- Name, nicknames, how they refer to themselves
- Location (city, neighborhood, address hints)
- Age range or generation markers
- Professional role or industry
- Relationship/family mentions

### Personality & Communication Style
- How they talk (casual, formal, emoji usage, humor style)
- Temperament (patient, impatient, curious, decisive)
- How they interact with AI (commands vs conversation, gratitude patterns)

### Interests & Hobbies
- Topics they frequently ask about
- Entertainment preferences (shows, music, games, sports)
- Intellectual interests (science, politics, tech, etc.)

### Food & Drink Preferences
- Favorite cuisines or restaurants
- Dietary restrictions or preferences
- Favorite drinks, coffee/tea preferences
- Ordering patterns

### Lifestyle
- Schedule patterns (night owl, early riser, weekend routines)
- Transportation preferences
- Shopping habits
- Health/fitness mentions

### Social Circle
- Friends, family, or contacts mentioned by name
- Group dynamics and social patterns
- How they plan outings or gatherings

### Technology & Tools
- Apps and services they use
- Tech savviness level
- What they use HAL for most

### Strong Opinions & Values
- Topics they feel strongly about
- Recurring complaints or praises
- Decision-making style

---

## User Messages ({message_count} messages):

{messages}

---

Now create the identity profile in Markdown. Start with `# Identity Profile` and the user's name if known."""

def extract_identity(phone):
    """Extract identity for a single user."""
    messages = collect_user_messages(phone)
    if len(messages) < 3:
        log(f"Skipping {phone}: only {len(messages)} messages")
        return None

    contact = load_contact(phone)
    name = contact.get("name", "Unknown")

    # Format messages for the prompt, capping at ~50k chars
    formatted = []
    total_chars = 0
    for source, text in messages:
        if total_chars > 50000:
            break
        prefix = "[group] " if source == "group" else ""
        line = f"- {prefix}{text}"
        formatted.append(line)
        total_chars += len(line)

    messages_text = "\n".join(formatted)

    prompt = EXTRACTION_PROMPT.format(
        message_count=len(messages),
        messages=messages_text,
    )

    # Prepend known contact info
    if name != "Unknown":
        prompt += f"\n\nNote: This user's registered name is {name}, phone: {phone}"

    log(f"Extracting identity for {phone} ({name}): {len(messages)} messages")
    result = call_gemini(prompt)

    if result:
        os.makedirs(IDENTITY_DIR, exist_ok=True)
        safe = phone.replace("+", "")
        filepath = os.path.join(IDENTITY_DIR, f"{safe}.md")

        # Add metadata header
        header = f"<!-- Last updated: {datetime.now().isoformat()} -->\n"
        header += f"<!-- Phone: {phone} | Messages analyzed: {len(messages)} -->\n\n"

        with open(filepath, "w") as f:
            f.write(header + result)

        log(f"Saved identity for {phone} -> {filepath}")
        return filepath

    log(f"Failed to extract identity for {phone}")
    return None

def main():
    if not should_run() and "--force" not in sys.argv:
        log("Skipping: less than 24h since last extraction")
        print(json.dumps({"skipped": True, "reason": "less than 24h since last run"}))
        return

    log("Starting identity extraction for all users")
    users = get_all_users()
    log(f"Found {len(users)} users: {', '.join(users)}")

    results = {}
    for phone in sorted(users):
        try:
            path = extract_identity(phone)
            results[phone] = {"success": bool(path), "path": path}
        except Exception as e:
            log(f"Error extracting {phone}: {e}")
            results[phone] = {"success": False, "error": str(e)}
        # Brief pause between users to avoid rate limits
        time.sleep(2)

    mark_done()
    log(f"Identity extraction complete: {len(results)} users processed")
    print(json.dumps({"completed": True, "users": len(results), "results": results}))

if __name__ == "__main__":
    main()
