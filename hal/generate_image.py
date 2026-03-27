#!/usr/bin/env python3
"""Generate an image using Gemini and return a shareable URL."""
import sys, os, json, base64, subprocess, ssl

# SSL fix for macOS Python 3.8
try:
    import certifi
    _ssl_ctx = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    _ssl_ctx = ssl.create_default_context()

from urllib.request import Request, urlopen as _urlopen
def urlopen(req, **kw):
    return _urlopen(req, context=_ssl_ctx, **kw)

HAL_DIR = os.path.expanduser("~/.hal")

def get_api_key():
    k = os.environ.get("GEMINI_API_KEY", "")
    if not k:
        try:
            with open(os.path.join(HAL_DIR, "keys", "gemini")) as f:
                k = f.read().strip()
        except:
            pass
    return k

def upload_image(filepath):
    """Upload image to 0x0.st via curl and return the URL."""
    try:
        r = subprocess.run(
            ["curl", "-s", "-F", f"file=@{filepath}", "https://0x0.st"],
            capture_output=True, text=True, timeout=30
        )
        url = r.stdout.strip()
        if url.startswith("http"):
            return url
        return None
    except Exception as e:
        return None

def main():
    prompt = sys.argv[1] if len(sys.argv) > 1 else "a beautiful sunset"
    api_key = get_api_key()

    if not api_key:
        print(json.dumps({"error": "No Gemini API key found"}))
        return

    # Call Gemini image generation
    url = f"https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash-image:generateContent?key={api_key}"
    payload = {
        "contents": [{"parts": [{"text": f"Generate an image: {prompt}"}]}],
        "generationConfig": {"responseModalities": ["IMAGE", "TEXT"]}
    }
    req = Request(url, json.dumps(payload).encode(),
                  headers={"Content-Type": "application/json"})

    try:
        resp = urlopen(req, timeout=60)
        data = json.loads(resp.read())
    except Exception as e:
        print(json.dumps({"error": f"API call failed: {e}"}))
        return

    # Extract image from response
    candidates = data.get("candidates", [])
    if not candidates:
        print(json.dumps({"error": "No candidates in response", "raw": str(data)[:500]}))
        return

    parts = candidates[0].get("content", {}).get("parts", [])
    text_response = ""

    for part in parts:
        if "inlineData" in part:
            img_data = base64.b64decode(part["inlineData"]["data"])
            mime = part["inlineData"].get("mimeType", "image/png")
            ext = "png" if "png" in mime else "jpg"
            filepath = f"/tmp/hal_image_{os.getpid()}.{ext}"
            with open(filepath, "wb") as f:
                f.write(img_data)

            # Upload to get a shareable URL
            image_url = upload_image(filepath)

            print(json.dumps({
                "success": True,
                "file": filepath,
                "url": image_url or "",
                "description": text_response or prompt
            }))
            return
        elif "text" in part:
            text_response = part["text"]

    print(json.dumps({
        "error": "No image in response",
        "text": text_response[:500] if text_response else "No text either"
    }))

if __name__ == "__main__":
    main()
