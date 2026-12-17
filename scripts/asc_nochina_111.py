"""iOS 1.0: make the app unavailable in mainland China (user's choice, 12-17 10:35Z), keep every other territory."""
import json, os, time, urllib.error, urllib.request
import jwt
API = "https://api.appstoreconnect.apple.com"
APP_ID = "6833313915"
def token():
    now = int(time.time())
    return jwt.encode({"iss": os.environ["ASC_ISSUER_ID"], "iat": now - 10, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      os.environ["ASC_KEY_P8"], algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})
def api(method, path, body=None):
    url = path if path.startswith(API) else API + path
    req = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(), method=method,
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        print("HTTP", e.code, method, path.split("?")[0], e.read().decode()[:1500])
        raise
def territories():
    out, url = {}, f"/v2/appAvailabilities/{APP_ID}/territoryAvailabilities?include=territory&limit=200"
    while url:
        d = api("GET", url)
        for t in d["data"]:
            out[t["relationships"]["territory"]["data"]["id"]] = (t["id"], t["attributes"].get("available"))
        url = d.get("links", {}).get("next")
    return out
ta = territories()
tid, avail = ta["CHN"]
print("CHN before:", avail)
if avail:
    api("PATCH", f"/v1/territoryAvailabilities/{tid}", {"data": {"type": "territoryAvailabilities", "id": tid, "attributes": {"available": False}}})
ta = territories()
print("CHN after:", ta["CHN"][1], "available:", sum(1 for v in ta.values() if v[1]), "of", len(ta))
assert ta["CHN"][1] is False
