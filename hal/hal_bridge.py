#!/usr/bin/env python3
"""
HAL iMessage Bridge — thin relay between chat.db and the cloud orchestrator.

Polls chat.db for new messages, POSTs them to the cloud orchestrator,
and sends replies via AppleScript. Also exposes a /send endpoint so the
orchestrator can send messages (for send_message tool and reminders).
"""

import base64
import json
import os
import re
import signal
import sqlite3
import subprocess
import sys
import threading
import time
import traceback
from datetime import datetime
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.request import Request, urlopen
from urllib.error import HTTPError

# =============================================================================
# Config
# =============================================================================
CHAT_DB = os.path.expanduser("~/Library/Messages/chat.db")
LOG_FILE = "/tmp/hal_bridge.log"
POLL_INTERVAL = 2
BUFFER_WAIT = 5  # seconds to wait for link unfurls / split messages

ORCHESTRATOR_URL = os.environ.get(
    "HAL_ORCHESTRATOR_URL",
    "http://localhost:8000",
)
BRIDGE_SECRET = os.environ.get(
    "HAL_BRIDGE_SECRET",
    "",
)
SEND_PORT = int(os.environ.get("HAL_SEND_PORT", "9100"))

# =============================================================================
# Logging
# =============================================================================
def log(msg):
    ts = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] {msg}"
    try:
        with open(LOG_FILE, "a") as f:
            f.write(line + "\n")
    except Exception:
        pass


# =============================================================================
# Chat.db queries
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
               a.filename as attach_path, a.mime_type as attach_mime,
               a.transfer_name as attach_name, a.total_bytes as attach_size
        FROM message m
        JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
        JOIN chat c ON cmj.chat_id = c.ROWID
        LEFT JOIN handle h ON m.handle_id = h.ROWID
        LEFT JOIN message_attachment_join maj ON m.ROWID = maj.message_id
        LEFT JOIN attachment a ON maj.attachment_id = a.ROWID
        WHERE m.ROWID > ? AND m.is_from_me = 0
        AND (m.text IS NOT NULL OR a.filename IS NOT NULL)
        ORDER BY m.ROWID ASC
    """, (since,))
    msgs = [dict(r) for r in c.fetchall()]
    conn.close()
    return msgs


def is_group_chat(chat_id):
    if not chat_id:
        return False
    if chat_id.startswith("chat"):
        return True
    if not (chat_id.startswith("+") or "@" in chat_id):
        return True
    return False


def get_sender_name(sender_id):
    """Try to get a display name for a sender from chat.db contacts."""
    if not sender_id:
        return None
    # The orchestrator tracks profiles — just pass the raw sender_id
    return None


# =============================================================================
# Image attachment helpers
# =============================================================================
IMAGE_MIMES = {"image/jpeg", "image/png", "image/heic", "image/webp", "image/gif", "image/tiff"}
MAX_IMAGE_BYTES = 10 * 1024 * 1024  # 10 MB


def read_image_attachment(attach_path, attach_mime):
    """Read an image attachment, convert HEIC→JPEG if needed, return (mime, b64) or None."""
    if not attach_path or not attach_mime:
        return None
    if attach_mime.lower() not in IMAGE_MIMES:
        return None

    path = os.path.expanduser(attach_path)
    if not os.path.exists(path):
        log(f"Attachment file not found: {path}")
        return None

    if os.path.getsize(path) > MAX_IMAGE_BYTES:
        log(f"Attachment too large ({os.path.getsize(path)} bytes): {path}")
        return None

    mime = attach_mime.lower()

    # Convert HEIC to JPEG using macOS sips
    if mime in ("image/heic", "image/tiff"):
        try:
            jpg_path = path + ".jpg"
            subprocess.run(
                ["sips", "--setProperty", "format", "jpeg", path, "--out", jpg_path],
                capture_output=True, timeout=15,
            )
            if os.path.exists(jpg_path):
                path = jpg_path
                mime = "image/jpeg"
            else:
                log(f"HEIC conversion failed for {path}")
                return None
        except Exception as e:
            log(f"HEIC conversion error: {e}")
            return None

    try:
        with open(path, "rb") as f:
            data = base64.b64encode(f.read()).decode("ascii")
        return {"mime_type": mime, "data": data}
    except Exception as e:
        log(f"Error reading attachment {path}: {e}")
        return None


# =============================================================================
# Seed group reply history (so restarts detect group follow-ups)
# =============================================================================
group_last_reply = {}
watched_groups = set()
WATCHED_GROUPS_POLL_INTERVAL = 30


def seed_group_reply_history():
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
            log(f"Seeded group_last_reply for {len(group_last_reply)} groups")
    except Exception as e:
        log(f"Error seeding group_last_reply: {e}")


# =============================================================================
# AppleScript send
# =============================================================================
def send_imessage(to, text):
    escaped = text.replace("\\", "\\\\").replace('"', '\\"')

    if is_group_chat(to):
        for prefix in ["iMessage;+;", "iMessage;-;", "SMS;+;"]:
            chat_ref = f"{prefix}{to}" if ";" not in to else to
            script = f'''tell application "Messages"
    set targetChat to chat id "{chat_ref}"
    send "{escaped}" to targetChat
end tell'''
            try:
                r = subprocess.run(
                    ["osascript", "-e", script],
                    capture_output=True, text=True, timeout=30,
                )
                if r.returncode == 0:
                    log(f"Sent to group {to}: {text[:80]}")
                    return True
            except Exception:
                pass
        log(f"Failed to send to group {to}")
        return False

    script = f'''tell application "Messages"
    set targetService to 1st account whose service type = iMessage
    set targetBuddy to participant "{to}" of targetService
    send "{escaped}" to targetBuddy
end tell'''
    try:
        r = subprocess.run(
            ["osascript", "-e", script],
            capture_output=True, text=True, timeout=30,
        )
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
        r = subprocess.run(
            ["osascript", "-e", script2],
            capture_output=True, text=True, timeout=30,
        )
        if r.returncode == 0:
            log(f"Sent (fallback) to {to}: {text[:80]}")
            return True
    except Exception:
        pass
    return False


def send_imessage_file(to, file_path):
    """Send a file as an iMessage attachment via AppleScript.

    Big Sur quirk: Messages can't access /tmp/ for attachments.
    Files must be in a user-accessible location (~/Downloads, ~/Desktop, etc.)
    and sent using 'as alias' to trigger proper attachment handling.
    """
    script = f'''tell application "Messages"
    set theFile to (POSIX file "{file_path}") as alias
    set targetService to 1st account whose service type = iMessage
    set targetBuddy to participant "{to}" of targetService
    send theFile to targetBuddy
end tell'''
    try:
        r = subprocess.run(
            ["osascript", "-e", script],
            capture_output=True, text=True, timeout=30,
        )
        if r.returncode == 0:
            log(f"Sent file to {to}: {file_path}")
            return True
        log(f"Send file error: {r.stderr}")
    except subprocess.TimeoutExpired:
        log(f"Send file timeout to {to}")
    except Exception as e:
        log(f"Send file exception: {e}")
    return False


def download_image(url):
    """Download an image URL to /tmp/ and return the local path, or None."""
    try:
        import ssl
        try:
            import certifi
            ctx = ssl.create_default_context(cafile=certifi.where())
        except ImportError:
            ctx = None

        req = Request(url, headers={"User-Agent": "Mozilla/5.0"})
        resp = urlopen(req, timeout=30, context=ctx) if ctx else urlopen(req, timeout=30)
        data = resp.read()

        # Determine extension from URL or content-type
        ext = "png"
        if ".jpg" in url or ".jpeg" in url:
            ext = "jpg"
        elif ".png" in url:
            ext = "png"
        elif ".webp" in url:
            ext = "webp"

        dl_dir = os.path.expanduser("~/Downloads")
        path = f"{dl_dir}/hal_image_{int(time.time())}.{ext}"
        with open(path, "wb") as f:
            f.write(data)
        log(f"Downloaded image to {path} ({len(data)} bytes)")
        return path
    except Exception as e:
        log(f"Failed to download image {url}: {e}")
        return None


def strip_markdown(text):
    """Remove markdown formatting that iMessage can't render."""
    text = re.sub(r"\*\*(.+?)\*\*", r"\1", text)
    text = re.sub(r"__(.+?)__", r"\1", text)
    text = re.sub(r"\*(.+?)\*", r"\1", text)
    text = re.sub(r"_(.+?)_", r"\1", text)
    text = re.sub(r"```[\s\S]*?```", lambda m: m.group().strip("`").strip(), text)
    text = re.sub(r"`(.+?)`", r"\1", text)
    text = re.sub(r"^#{1,6}\s+", "", text, flags=re.MULTILINE)
    return text


# =============================================================================
# Cloud orchestrator call
# =============================================================================
def call_orchestrator(phone, text, sender_name=None, is_group=False, group_name="", images=None):
    """POST message to the cloud orchestrator, return the reply text.
    Also sends any side_messages (from the send_message tool)."""
    url = f"{ORCHESTRATOR_URL}/api/message"
    payload = {
        "phone": phone,
        "text": text,
        "is_group": is_group,
    }
    if sender_name:
        payload["sender_name"] = sender_name
    if group_name:
        payload["group_name"] = group_name
    if images:
        payload["images"] = images

    data = json.dumps(payload).encode()
    req = Request(url, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    req.add_header("Authorization", f"Bearer {BRIDGE_SECRET}")

    try:
        resp = urlopen(req, timeout=300)
        body = json.loads(resp.read())

        # Send any side messages (from the send_message tool)
        for msg in body.get("side_messages", []):
            to = msg.get("to", "")
            msg_text = strip_markdown(msg.get("text", ""))
            if to and msg_text:
                log(f"Side message to {to}: {msg_text[:60]}")
                send_imessage(to, msg_text)
                time.sleep(0.5)

        result_images = body.get("result_images", [])
        return {"reply": body.get("reply", ""), "result_images": result_images}
    except HTTPError as e:
        err_body = e.read().decode()[:500]
        log(f"Orchestrator HTTP {e.code}: {err_body}")
        return None
    except Exception as e:
        log(f"Orchestrator error: {e}")
        return None


# =============================================================================
# Message processing (concurrency + buffering)
# =============================================================================
processing = set()
proc_lock = threading.Lock()
message_queue = {}
queue_lock = threading.Lock()
message_buffer = {}
buffer_lock = threading.Lock()


def handle_incoming(contact, text, sender="", is_group=False, group_name="", images=None):
    display_text = f"[{sender}]: {text}" if is_group and sender else text

    with proc_lock:
        if contact in processing:
            with queue_lock:
                message_queue.setdefault(contact, []).append(display_text)
            log(f"Queued message for {contact} (busy): {text[:60]}")
            return

    # Buffer and wait for split messages / link unfurls
    is_first = False
    with buffer_lock:
        if contact not in message_buffer:
            message_buffer[contact] = []
            is_first = True
        message_buffer[contact].append(display_text)

    if not is_first:
        log(f"Buffered message for {contact}: {text[:60]}")
        return

    time.sleep(BUFFER_WAIT)

    with buffer_lock:
        messages = message_buffer.pop(contact, [display_text])

    combined = "\n".join(messages)
    if len(messages) > 1:
        log(f"Combined {len(messages)} buffered messages for {contact}")

    with proc_lock:
        if contact in processing:
            with queue_lock:
                message_queue.setdefault(contact, []).append(combined)
            return
        processing.add(contact)

    try:
        all_text = combined
        while True:
            result = call_orchestrator(
                phone=contact,
                text=all_text,
                sender_name=sender if is_group else None,
                is_group=is_group,
                group_name=group_name,
                images=images,
            )
            # Only send images on the first iteration (they belong to the original message)
            images = None

            # Unpack response
            response = None
            result_images = []
            if result:
                response = result.get("reply", "")
                result_images = result.get("result_images", [])

            if response:
                response = strip_markdown(response)
                # Suppress bare "Done." responses
                if response.strip().lower() in ("done.", "done", "done!"):
                    log(f"Suppressed 'Done.' response for {contact}")
                    response = None

            if response or result_images:
                # Send text reply
                if response:
                    if len(response) > 1500:
                        chunks = []
                        while response:
                            if len(response) <= 1500:
                                chunks.append(response)
                                break
                            split = response[:1500].rfind("\n")
                            if split < 500:
                                split = response[:1500].rfind(". ")
                                if split > 0:
                                    split += 1
                            if split < 200:
                                split = 1500
                            chunks.append(response[:split])
                            response = response[split:].strip()
                        for chunk in chunks:
                            send_imessage(contact, chunk)
                            time.sleep(1)
                    else:
                        send_imessage(contact, response)

                # Send result images as file attachments
                for img in result_images:
                    time.sleep(0.5)
                    try:
                        dl_dir = os.path.expanduser("~/Downloads")
                        ext = img.get("ext", "png")
                        local_path = f"{dl_dir}/hal_edit_{int(time.time())}.{ext}"
                        raw = base64.b64decode(img["data"])
                        with open(local_path, "wb") as f:
                            f.write(raw)
                        log(f"Saved result image to {local_path} ({len(raw)} bytes)")
                        ok = send_imessage_file(contact, local_path)
                        if not ok:
                            log(f"File send failed for {local_path}")
                        # Clean up after a delay (Messages needs time to read it)
                        time.sleep(3)
                        try:
                            os.remove(local_path)
                        except Exception:
                            pass
                    except Exception as e:
                        log(f"Error saving/sending result image: {e}")

                if is_group:
                    group_last_reply[contact] = time.time()

            # Process queued messages
            with queue_lock:
                queued = message_queue.pop(contact, [])
            if not queued:
                break
            all_text = "\n".join(queued)
            log(f"Processing {len(queued)} queued message(s) for {contact}")
    except Exception as e:
        log(f"Error from {contact}: {e}\n{traceback.format_exc()}")
    finally:
        with proc_lock:
            processing.discard(contact)


# =============================================================================
# HTTP server for /send endpoint (orchestrator callback)
# =============================================================================
class SendHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/send":
            self.send_response(404)
            self.end_headers()
            return

        # Verify auth
        auth = self.headers.get("Authorization", "")
        if auth != f"Bearer {BRIDGE_SECRET}":
            self.send_response(401)
            self.end_headers()
            return

        length = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(length)) if length else {}

        to = body.get("to", "")
        text = body.get("text", "")

        if not to or not text:
            self.send_response(400)
            self.end_headers()
            self.wfile.write(b'{"error": "to and text required"}')
            return

        text = strip_markdown(text)
        ok = send_imessage(to, text)

        self.send_response(200 if ok else 500)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"sent": ok}).encode())

    def log_message(self, format, *args):
        log(f"HTTP: {format % args}")


def start_send_server():
    server = HTTPServer(("0.0.0.0", SEND_PORT), SendHandler)
    log(f"Send server listening on port {SEND_PORT}")
    server.serve_forever()


# =============================================================================
# Outbox polling — pick up reminders & async messages from orchestrator
# =============================================================================
def poll_watched_groups():
    """Poll the orchestrator for group chats with active trips."""
    global watched_groups
    try:
        req = Request(
            f"{ORCHESTRATOR_URL}/api/watched-groups",
            method="GET",
            headers={"Authorization": f"Bearer {BRIDGE_SECRET}"},
        )
        import ssl
        try:
            import certifi
            ctx = ssl.create_default_context(cafile=certifi.where())
        except ImportError:
            ctx = None
        resp = urlopen(req, timeout=10, context=ctx) if ctx else urlopen(req, timeout=10)
        data = json.loads(resp.read())
        new_watched = set(data.get("chat_ids", []))
        if new_watched != watched_groups:
            log(f"Watched groups updated: {new_watched}")
        watched_groups = new_watched
    except Exception as e:
        if "404" not in str(e) and "Connection refused" not in str(e):
            log(f"Watched groups poll error: {e}")


def poll_watched_groups_loop():
    """Background thread to poll watched groups every 30s."""
    while True:
        poll_watched_groups()
        time.sleep(WATCHED_GROUPS_POLL_INTERVAL)


def poll_outbox():
    """Poll the orchestrator's /api/outbox for pending messages and send them."""
    try:
        req = Request(
            f"{ORCHESTRATOR_URL}/api/outbox",
            method="GET",
            headers={"Authorization": f"Bearer {BRIDGE_SECRET}"},
        )
        import ssl
        try:
            import certifi
            ctx = ssl.create_default_context(cafile=certifi.where())
        except ImportError:
            ctx = None
        resp = urlopen(req, timeout=10, context=ctx) if ctx else urlopen(req, timeout=10)
        data = json.loads(resp.read())
        messages = data.get("messages", [])
        for msg in messages:
            to = msg.get("to", "")
            text = strip_markdown(msg.get("text", ""))
            if to and text:
                log(f"Outbox message to {to}: {text[:60]}")
                send_imessage(to, text)
                time.sleep(0.5)
    except Exception as e:
        # Silently ignore — outbox poll is best-effort, runs every cycle
        if "404" not in str(e) and "Connection refused" not in str(e):
            log(f"Outbox poll error: {e}")


# =============================================================================
# Main polling loop
# =============================================================================
def main():
    if not BRIDGE_SECRET:
        log("ERROR: HAL_BRIDGE_SECRET not set")
        sys.exit(1)

    seed_group_reply_history()

    # Start /send HTTP server in background
    threading.Thread(target=start_send_server, daemon=True).start()

    # Start watched-groups poller (for trip coordination)
    threading.Thread(target=poll_watched_groups_loop, daemon=True).start()

    last_rowid = get_last_rowid()
    log("=" * 60)
    log("HAL iMessage Bridge")
    log(f"Orchestrator: {ORCHESTRATOR_URL}")
    log(f"Send port: {SEND_PORT}")
    log(f"Poll: {POLL_INTERVAL}s | ROWID: {last_rowid}")
    log("=" * 60)

    while True:
        try:
            msgs = get_new_messages(last_rowid)
            for msg in msgs:
                last_rowid = msg["ROWID"]
                chat_id = msg["chat_identifier"]
                text = msg["text"] or ""
                sender = msg.get("sender_id", "") or ""
                style = msg.get("style")
                group_name = msg.get("display_name", "") or ""
                is_group = style == 43 or is_group_chat(chat_id)

                # Detect image attachments
                images = []
                attach_path = msg.get("attach_path")
                attach_mime = msg.get("attach_mime")
                if attach_path and attach_mime:
                    img = read_image_attachment(attach_path, attach_mime)
                    if img:
                        images.append(img)
                        log(f"Image attachment: {attach_mime} from {attach_path}")

                # Skip messages with no text AND no image
                if not text.strip() and not images:
                    continue

                # Default text for image-only messages
                if not text.strip() and images:
                    text = "What's in this image?"

                if is_group:
                    clean_text = text.replace("\ufffc", "").strip()
                    hal_mentioned = bool(
                        re.search(r"\bhal\b", clean_text, re.IGNORECASE)
                    )
                    in_watched = chat_id in watched_groups
                    if not hal_mentioned and not images and not in_watched:
                        log(f"Group [{chat_id}] {sender}: {clean_text[:80]} (skipped)")
                        continue
                    reason = "HAL mentioned" if hal_mentioned else ("watched/trip" if in_watched else "image")
                    log(f"Group [{chat_id}] {sender}: {text[:100]} ({reason})")
                    threading.Thread(
                        target=handle_incoming,
                        args=(chat_id, text, sender, True, group_name),
                        kwargs={"images": images or None},
                        daemon=True,
                    ).start()
                else:
                    log(f"Incoming [{chat_id}]: {text[:100]}{' [+image]' if images else ''}")
                    threading.Thread(
                        target=handle_incoming,
                        args=(chat_id, text, sender, False, ""),
                        kwargs={"images": images or None},
                        daemon=True,
                    ).start()
        except Exception as e:
            log(f"Poll error: {e}")

        # Check orchestrator outbox for pending messages (reminders, etc.)
        poll_outbox()

        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    main()
