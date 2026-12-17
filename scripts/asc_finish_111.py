"""iOS 1.0: answer the two unanswered age-rating questions with "none" (user's answer), make the app available
in all territories (user's answer), then submit for review. Notes and video are already in place."""
import json, os, sys, time, urllib.error, urllib.request
import jwt
API = "https://api.appstoreconnect.apple.com"
APP_ID = "6833313915"
def token():
    now = int(time.time())
    return jwt.encode({"iss": os.environ["ASC_ISSUER_ID"], "iat": now - 10, "exp": now + 900, "aud": "appstoreconnect-v1"},
                      os.environ["ASC_KEY_P8"], algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})
def api(method, path, body=None):
    url = path if path.startswith(API) else API + path
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        print("HTTP", e.code, method, path.split("?")[0], e.read().decode()[:2500])
        raise

def main():
    info = api("GET", f"/v1/apps/{APP_ID}/appInfos")["data"][0]
    ar = api("GET", f"/v1/appInfos/{info['id']}/ageRatingDeclaration")["data"]
    missing = [k for k in ("datingAndRelationships", "sharedLocation") if ar["attributes"].get(k) is None]
    print("unanswered age questions:", missing)
    for k in missing:
        for value in (False, "NONE"):
            try:
                api("PATCH", f"/v1/ageRatingDeclarations/{ar['id']}", {"data": {"type": "ageRatingDeclarations", "id": ar["id"],
                    "attributes": {k: value}}})
                print("answered", k, value)
                break
            except urllib.error.HTTPError:
                continue
        else:
            sys.exit(f"could not answer {k}")
    ar = api("GET", f"/v1/appInfos/{info['id']}/ageRatingDeclaration")["data"]["attributes"]
    print("age rating now:", {k: ar.get(k) for k in ("datingAndRelationships", "sharedLocation")},
          "nulls left:", [k for k, v in ar.items() if v is None])

    try:
        api("GET", f"/v2/appAvailabilities/{APP_ID}")
        print("availability already exists")
    except urllib.error.HTTPError as e:
        if e.code != 404:
            raise
        terrs, url = [], "/v1/territories?limit=200"
        while url:
            d = api("GET", url)
            terrs += [t["id"] for t in d["data"]]
            url = d.get("links", {}).get("next")
        print("territories:", len(terrs))
        refs = [{"type": "territoryAvailabilities", "id": f"${{t{i}}}"} for i in range(len(terrs))]
        inc = [{"type": "territoryAvailabilities", "id": f"${{t{i}}}", "attributes": {"available": True},
                "relationships": {"territory": {"data": {"type": "territories", "id": t}}}} for i, t in enumerate(terrs)]
        api("POST", "/v2/appAvailabilities", {"data": {"type": "appAvailabilities", "attributes": {"availableInNewTerritories": True},
            "relationships": {"app": {"data": {"type": "apps", "id": APP_ID}},
                              "territoryAvailabilities": {"data": refs}}}, "included": inc})
        print("availability set for all territories")
    ta = api("GET", f"/v2/appAvailabilities/{APP_ID}/territoryAvailabilities?limit=200")["data"]
    print("territories available:", sum(1 for t in ta if t["attributes"].get("available")), "of", len(ta))

if __name__ == "__main__":
    main()
