#!/usr/bin/env python3
"""Search for nearby places using Google Places API (New)."""
import sys, os, json, ssl

try:
    import certifi
    _ssl_ctx = ssl.create_default_context(cafile=certifi.where())
except ImportError:
    _ssl_ctx = ssl.create_default_context()

from urllib.request import Request, urlopen as _urlopen
def urlopen(req, **kw):
    return _urlopen(req, context=_ssl_ctx, **kw)

HAL_DIR = os.path.expanduser("~/.hal")
API_KEY = ""

def get_api_key():
    global API_KEY
    if API_KEY:
        return API_KEY
    k = os.environ.get("GEMINI_API_KEY", "")
    if not k:
        try:
            with open(os.path.join(HAL_DIR, "keys", "gemini")) as f:
                k = f.read().strip()
        except:
            pass
    API_KEY = k
    return k

FIELD_MASK = ",".join([
    "places.displayName",
    "places.formattedAddress",
    "places.rating",
    "places.userRatingCount",
    "places.priceLevel",
    "places.currentOpeningHours",
    "places.types",
    "places.googleMapsUri",
    "places.primaryType",
    "places.websiteUri",
])

def search_nearby(lat, lng, radius, types, max_results=10):
    """Search for places near a location by type."""
    url = "https://places.googleapis.com/v1/places:searchNearby"
    payload = {
        "maxResultCount": min(max_results, 20),
        "locationRestriction": {
            "circle": {
                "center": {"latitude": lat, "longitude": lng},
                "radius": float(radius)
            }
        }
    }
    if types:
        payload["includedTypes"] = types if isinstance(types, list) else [types]

    req = Request(url, json.dumps(payload).encode(), headers={
        "Content-Type": "application/json",
        "X-Goog-Api-Key": get_api_key(),
        "X-Goog-FieldMask": FIELD_MASK,
    })
    resp = urlopen(req, timeout=15)
    return json.loads(resp.read())

def text_search(query, lat=None, lng=None, radius=None, max_results=10):
    """Search for places by text query."""
    url = "https://places.googleapis.com/v1/places:searchText"
    payload = {
        "textQuery": query,
        "maxResultCount": min(max_results, 20),
    }
    if lat is not None and lng is not None:
        payload["locationBias"] = {
            "circle": {
                "center": {"latitude": lat, "longitude": lng},
                "radius": float(radius or 2000)
            }
        }

    req = Request(url, json.dumps(payload).encode(), headers={
        "Content-Type": "application/json",
        "X-Goog-Api-Key": get_api_key(),
        "X-Goog-FieldMask": FIELD_MASK,
    })
    resp = urlopen(req, timeout=15)
    return json.loads(resp.read())

def format_places(data):
    """Format places into a clean list."""
    places = data.get("places", [])
    if not places:
        return {"results": [], "count": 0, "message": "No places found."}

    results = []
    for p in places:
        price_map = {
            "PRICE_LEVEL_FREE": "Free",
            "PRICE_LEVEL_INEXPENSIVE": "$",
            "PRICE_LEVEL_MODERATE": "$$",
            "PRICE_LEVEL_EXPENSIVE": "$$$",
            "PRICE_LEVEL_VERY_EXPENSIVE": "$$$$",
        }
        entry = {
            "name": p.get("displayName", {}).get("text", "Unknown"),
            "address": p.get("formattedAddress", ""),
            "rating": p.get("rating"),
            "reviews": p.get("userRatingCount", 0),
            "price": price_map.get(p.get("priceLevel", ""), ""),
            "type": (p.get("primaryType") or "").replace("_", " "),
            "maps_url": p.get("googleMapsUri", ""),
            "website": p.get("websiteUri", ""),
        }

        hours = p.get("currentOpeningHours", {})
        if hours:
            entry["open_now"] = hours.get("openNow")
            descs = hours.get("weekdayDescriptions", [])
            if descs:
                from datetime import datetime
                today_name = datetime.now().strftime("%A")
                for desc in descs:
                    if today_name.lower() in desc.lower():
                        entry["hours_today"] = desc
                        break

        results.append(entry)

    return {"results": results, "count": len(results)}

def main():
    # Args: mode query [lat] [lng] [radius]
    args = sys.argv[1:]
    mode = args[0] if args else "text"
    query = args[1] if len(args) > 1 else ""
    lat = float(args[2]) if len(args) > 2 and args[2] else None
    lng = float(args[3]) if len(args) > 3 and args[3] else None
    radius = float(args[4]) if len(args) > 4 and args[4] else 1000

    if not get_api_key():
        print(json.dumps({"error": "No API key found"}))
        return

    try:
        if mode == "nearby":
            if lat is None or lng is None:
                print(json.dumps({"error": "nearby requires lat and lng"}))
                return
            types = [t.strip() for t in query.split(",")] if query else []
            data = search_nearby(lat, lng, radius, types)
        else:
            data = text_search(query, lat, lng, radius)

        print(json.dumps(format_places(data)))
    except Exception as e:
        print(json.dumps({"error": str(e)}))

if __name__ == "__main__":
    main()
