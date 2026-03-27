#!/usr/bin/env python3
"""HAL Pages tool — create, update, list, delete shareable pages."""

import sys
import os
import json
import re

# Python 3.8 compat
try:
    from urllib.request import urlopen, Request
    from urllib.error import HTTPError
except ImportError:
    pass

HAL_DIR = os.path.expanduser("~/.hal")
SECRET_FILE = os.path.join(HAL_DIR, "keys", "pages_secret")
BASE_URL = os.environ.get("HAL_PAGES_URL", "https://www.halnotes.xyz")


def get_secret():
    try:
        with open(SECRET_FILE) as f:
            return f.read().strip()
    except FileNotFoundError:
        print(json.dumps({"error": f"Secret file not found: {SECRET_FILE}"}))
        sys.exit(1)


def api_request(method, path, body=None, query=None):
    url = BASE_URL + path
    if query:
        url += "?" + "&".join(f"{k}={v}" for k, v in query.items())

    data = json.dumps(body).encode() if body else None
    req = Request(url, data=data, method=method)
    req.add_header("Content-Type", "application/json")

    try:
        # SSL context for macOS Python 3.8
        import ssl
        import certifi
        ctx = ssl.create_default_context(cafile=certifi.where())
        resp = urlopen(req, context=ctx, timeout=15)
    except ImportError:
        resp = urlopen(req, timeout=15)

    return json.loads(resp.read().decode())


def main():
    if len(sys.argv) < 2:
        print(json.dumps({"error": "Usage: pages_tool.py <action> [args...]"}))
        sys.exit(1)

    action = sys.argv[1]
    phone = os.environ.get("HAL_USER_PHONE", "")
    secret = get_secret()

    # Parse optional positional args (filter out unsubstituted {placeholder} values)
    def clean_arg(i):
        if len(sys.argv) <= i:
            return ""
        v = sys.argv[i]
        if v == "''" or re.match(r'^\{[a-zA-Z_]+\}$', v):
            return ""
        return v

    title = clean_arg(2)
    content = clean_arg(3)
    page_id = clean_arg(4)
    allowed = clean_arg(5)

    allowed_phones = [p.strip() for p in allowed.split(",") if p.strip() and not re.match(r'^\{', p.strip())] if allowed else []

    try:
        if action == "create":
            if not title or not content:
                print(json.dumps({"error": "title and content are required for create"}))
                sys.exit(1)
            result = api_request("POST", "/api/pages", {
                "title": title,
                "content": content,
                "author_phone": phone,
                "allowed_phones": allowed_phones,
                "secret": secret,
            })
            print(json.dumps(result))

        elif action == "update":
            if not page_id:
                print(json.dumps({"error": "page_id is required for update"}))
                sys.exit(1)
            body = {"secret": secret}
            if title:
                body["title"] = title
            if content:
                body["content"] = content
            if allowed:
                body["allowed_phones"] = allowed_phones
            result = api_request("PATCH", f"/api/pages/{page_id}", body)
            print(json.dumps(result))

        elif action == "list":
            result = api_request("GET", "/api/pages", query={
                "phone": phone,
                "secret": secret,
            })
            print(json.dumps(result))

        elif action == "delete":
            if not page_id:
                print(json.dumps({"error": "page_id is required for delete"}))
                sys.exit(1)
            result = api_request("DELETE", f"/api/pages/{page_id}", {"secret": secret})
            print(json.dumps(result))

        else:
            print(json.dumps({"error": f"Unknown action: {action}"}))

    except HTTPError as e:
        err_body = e.read().decode() if e.fp else str(e)
        print(json.dumps({"error": f"HTTP {e.code}: {err_body}"}))
    except Exception as e:
        print(json.dumps({"error": str(e)}))


if __name__ == "__main__":
    main()
