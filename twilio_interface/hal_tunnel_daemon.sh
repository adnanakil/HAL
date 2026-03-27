#!/bin/bash
# HAL Tunnel Daemon — runs as a launchd service
# Starts cloudflared quick tunnel, updates Twilio webhook, keeps alive
# Logs to ~/.hal/tunnel.log

LOG_DIR="$HOME/.hal"
LOG_FILE="$LOG_DIR/tunnel.log"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PORT=9999

mkdir -p "$LOG_DIR"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

log "HAL Tunnel Daemon starting..."

# Start cloudflared and capture the public URL
TUNNEL_LOG=$(mktemp)
/opt/homebrew/bin/cloudflared tunnel --url "http://localhost:$PORT" 2>"$TUNNEL_LOG" &
TUNNEL_PID=$!

log "cloudflared started (PID $TUNNEL_PID), waiting for URL..."

# Wait for the tunnel URL
TUNNEL_URL=""
for i in $(seq 1 30); do
    TUNNEL_URL=$(grep -o 'https://[a-zA-Z0-9-]*\.trycloudflare\.com' "$TUNNEL_LOG" 2>/dev/null | head -1)
    if [ -n "$TUNNEL_URL" ]; then
        break
    fi
    sleep 1
done

if [ -z "$TUNNEL_URL" ]; then
    log "ERROR: Could not get tunnel URL after 30 seconds"
    cat "$TUNNEL_LOG" >> "$LOG_FILE"
    kill $TUNNEL_PID 2>/dev/null
    rm -f "$TUNNEL_LOG"
    exit 1
fi

WEBHOOK_URL="${TUNNEL_URL}/sms"
log "Tunnel URL: $TUNNEL_URL"
log "Webhook URL: $WEBHOOK_URL"

# Save current URL for reference
echo "$TUNNEL_URL" > "$LOG_DIR/tunnel_url.txt"
echo "$WEBHOOK_URL" > "$LOG_DIR/webhook_url.txt"

# Update Twilio webhook
log "Updating Twilio webhook..."
cd "$SCRIPT_DIR"
/usr/bin/python3 update_webhook_v2.py "$WEBHOOK_URL" >> "$LOG_FILE" 2>&1

if [ $? -eq 0 ]; then
    log "Twilio webhook updated successfully"
else
    log "WARNING: Failed to update Twilio webhook"
fi

log "HAL Tunnel Daemon ready — SMS active"

# Clean up on exit
cleanup() {
    log "Stopping tunnel (PID $TUNNEL_PID)..."
    kill $TUNNEL_PID 2>/dev/null
    rm -f "$TUNNEL_LOG"
    log "HAL Tunnel Daemon stopped"
}
trap cleanup EXIT TERM INT

# Wait for tunnel process
wait $TUNNEL_PID
