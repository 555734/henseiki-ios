"""Read-only: whether review contact fields are filled (yes/no only), what Apple lists on the version."""
import json, os, time, urllib.error, urllib.request
import jwt
API = "https://api.appstoreconnect.apple.com"
APP_ID = "6833313915"
VER = "244df6c2-fbca-4c2a-9253-a8c97cb21713"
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
rd = get(f"/v1/appStoreVersions/{VER}/appStoreReviewDetail")["data"]["attributes"]
print("review detail filled:", {k: bool(v) for k, v in rd.items() if k != "notes"})
v = get(f"/v1/appStoreVersions/{VER}?include=build,appStoreVersionSubmission,appStoreReviewDetail,ageRatingDeclaration")
print("version relationships:", sorted((v.get("data") or {}).get("relationships", {}).keys()))
for inc in v.get("included", []):
    print("included", inc["type"], inc["id"])
for path in [f"/v1/appStoreVersions/{VER}/appStoreVersionSubmission", f"/v1/apps/{APP_ID}/appStoreVersionExperimentsV2",
             f"/v1/apps/{APP_ID}/inAppPurchasesV2", f"/v1/apps/{APP_ID}/subscriptionGroups", f"/v1/apps/{APP_ID}/appClips",
             f"/v1/apps/{APP_ID}/gameCenterDetail", f"/v1/apps/{APP_ID}/appEncryptionDeclarations",
             f"/v1/apps/{APP_ID}/reviewSubmissions?filter[platform]=IOS"]:
    d = get(path)
    print("==", path.split("/")[-1], json.dumps(d, ensure_ascii=False)[:700])
