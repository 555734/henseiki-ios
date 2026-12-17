"""Read-only: print what App Store Connect has for iOS 1.0, to find why it cannot be submitted."""
import json, os, time, urllib.error, urllib.request
import jwt
API = "https://api.appstoreconnect.apple.com"
APP_ID = "6833313915"
def token():
    now = int(time.time())
    return jwt.encode({"iss": os.environ["ASC_ISSUER_ID"], "iat": now - 10, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      os.environ["ASC_KEY_P8"], algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})
def get(path):
    req = urllib.request.Request(API + path, headers={"Authorization": "Bearer " + token()})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.loads(r.read())
    except urllib.error.HTTPError as e:
        return {"error": e.code, "body": e.read().decode()[:600]}
def show(title, path, keys=None):
    d = get(path)
    print("==", title)
    data = d.get("data", d)
    for x in (data if isinstance(data, list) else [data]):
        if not isinstance(x, dict) or "attributes" not in x:
            print(json.dumps(x, ensure_ascii=False)[:800]); continue
        a = x["attributes"]
        a = {k: v for k, v in a.items() if keys is None or k in keys}
        rel = {k: (v.get("data") or {}).get("id") if isinstance(v.get("data"), dict) else None for k, v in (x.get("relationships") or {}).items() if "data" in v}
        print(x["type"], x["id"], json.dumps(a, ensure_ascii=False)[:1500], json.dumps(rel)[:300])
    return d
app = show("app", f"/v1/apps/{APP_ID}", ["name", "bundleId", "primaryLocale", "contentRightsDeclaration", "isOrEverWasMadeForKids", "subscriptionStatusUrl"])
vers = get(f"/v1/apps/{APP_ID}/appStoreVersions?filter[platform]=IOS")["data"]
ver = [v for v in vers if v["attributes"]["versionString"] == "1.0"][0]
show("version", f"/v1/appStoreVersions/{ver['id']}")
for s in get(f"/v1/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&limit=20")["data"]:
    print("== submission", s["id"], json.dumps(s["attributes"]))
    show("items", f"/v1/reviewSubmissions/{s['id']}/items?include=appStoreVersion")
infos = show("appInfos", f"/v1/apps/{APP_ID}/appInfos")
for i in infos.get("data", []):
    show("appInfo localizations", f"/v1/appInfos/{i['id']}/appInfoLocalizations")
    show("ageRating", f"/v1/appInfos/{i['id']}/ageRatingDeclaration")
    show("primaryCategory", f"/v1/appInfos/{i['id']}/primaryCategory")
show("version localizations", f"/v1/appStoreVersions/{ver['id']}/appStoreVersionLocalizations")
show("review detail", f"/v1/appStoreVersions/{ver['id']}/appStoreReviewDetail", ["contactFirstName", "demoAccountRequired"])
show("phased release", f"/v1/appStoreVersions/{ver['id']}/appStoreVersionPhasedRelease")
show("price schedule", f"/v1/apps/{APP_ID}/appPriceSchedule")
show("availability", f"/v1/apps/{APP_ID}/appAvailabilityV2")
show("build", f"/v1/appStoreVersions/{ver['id']}/build", ["version", "processingState", "usesNonExemptEncryption", "expired", "minOsVersion"])
show("availability v2", f"/v2/appAvailabilities/{APP_ID}")
d = get(f"/v2/appAvailabilities/{APP_ID}/territoryAvailabilities?limit=200")
items = d.get("data", [])
print("== territory availabilities", len(items), "available:", sum(1 for t in items if t["attributes"].get("available")),
      "states:", sorted({t["attributes"].get("contentStatuses", [None])[0] if t["attributes"].get("contentStatuses") else None for t in items}, key=str)[:10])
show("manual prices", f"/v1/appPriceSchedules/{APP_ID}/manualPrices?include=appPricePoint,territory&limit=5")
show("base territory", f"/v1/appPriceSchedules/{APP_ID}/baseTerritory")
show("legacy available territories", f"/v1/apps/{APP_ID}/availableTerritories?limit=5")
