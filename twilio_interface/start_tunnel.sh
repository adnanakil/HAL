#!/bin/bash
# Start a cloudflared tunnel to expose HAL's daemon server to Twilio
# Usage: ./start_tunnel.sh [port]

set -e

PORT="${1:-9999}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Check for cloudflared
if ! command -v cloudflared &> /dev/null; then
    echo "cloudflared not found. Installing via Homebrew..."
    brew install cloudflared
fi

echo "Starting cloudflared tunnel to localhost:$PORT..."

# Start cloudflared and capture the public URL
TUNNEL_LOG=$(mktemp)
cloudflared tunnel --url "http://localhost:$PORT" 2>"$TUNNEL_LOG" &
TUNNEL_PID=$!

# Wait for the tunnel URL to appear in the logs
echo "Waiting for tunnel URL..."
TUNNEL_URL=""
for i in $(seq 1 30); do
    TUNNEL_URL=$(grep -o 'https://[a-zA-Z0-9-]*\.trycloudflare\.com' "$TUNNEL_LOG" 2>/dev/null | head -1)
    if [ -n "$TUNNEL_URL" ]; then
        break
    fi
    sleep 1
done

if [ -z "$TUNNEL_URL" ]; then
    echo "ERROR: Could not get tunnel URL after 30 seconds."
    echo "Tunnel log:"
    cat "$TUNNEL_LOG"
    kill $TUNNEL_PID 2>/dev/null
    rm -f "$TUNNEL_LOG"
    exit 1
fi

WEBHOOK_URL="${TUNNEL_URL}/sms"
echo ""
echo "========================================="
echo "  Tunnel URL: $TUNNEL_URL"
echo "  Webhook URL: $WEBHOOK_URL"
echo "  Tunnel PID: $TUNNEL_PID"
echo "========================================="
echo ""

# Update Twilio webhook
echo "Updating Twilio webhook..."
cd "$SCRIPT_DIR"
python3 update_webhook_v2.py "$WEBHOOK_URL"

echo ""
echo "Ready! Text your Twilio number to talk to HAL."
echo "Press Ctrl+C to stop the tunnel."

# Clean up on exit
cleanup() {
    echo ""
    echo "Stopping tunnel (PID $TUNNEL_PID)..."
    kill $TUNNEL_PID 2>/dev/null
    rm -f "$TUNNEL_LOG"
    echo "Done."
}
trap cleanup EXIT

# Wait for tunnel process
wait $TUNNEL_PID
