"""Attach a build (ASC_BUILD, default 111) to iOS 1.0 and replace its screenshots unless SKIP_SHOTS=1. Never submits."""
import glob, hashlib, json, os, sys, time, urllib.error, urllib.request
import jwt

API = "https://api.appstoreconnect.apple.com"
APP_ID, VERSION, BUILD = "6833313915", "1.0", os.environ.get("ASC_BUILD", "111")
SETS = {"APP_IPHONE_67": "store/ios-111/67", "APP_IPHONE_61": "store/ios-111/61"}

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
        print("HTTP", e.code, method, path.split("?")[0], e.read().decode()[:1500])
        raise

def main():
    vers = [v for v in api("GET", f"/v1/apps/{APP_ID}/appStoreVersions?filter[platform]=IOS")["data"]
            if v["attributes"]["versionString"] == VERSION]
    assert len(vers) == 1, "expected one iOS 1.0 version"
    ver = vers[0]
    state = ver["attributes"]["appStoreState"]
    print("version", VERSION, state)
    assert state in {"REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED", "PREPARE_FOR_SUBMISSION"}, "not editable"

    # wait for the build to finish processing
    for _ in range(60):
        builds = api("GET", f"/v1/builds?filter[app]={APP_ID}&filter[version]={BUILD}&filter[preReleaseVersion.version]={VERSION}")["data"]
        if builds and builds[0]["attributes"]["processingState"] == "VALID":
            break
        print("build state", builds[0]["attributes"]["processingState"] if builds else "not yet visible")
        time.sleep(60)
    else:
        sys.exit(f"build {BUILD} did not become VALID")
    build = builds[0]
    print("build", BUILD, build["id"], "encryption", build["attributes"].get("usesNonExemptEncryption"))
    api("PATCH", f"/v1/appStoreVersions/{ver['id']}/relationships/build", {"data": {"type": "builds", "id": build["id"]}})
    cur = api("GET", f"/v1/appStoreVersions/{ver['id']}/build")["data"]
    assert cur and cur["id"] == build["id"], "build not attached"
    print("attached build", cur["attributes"]["version"])

    if os.environ.get("SKIP_SHOTS") == "1":
        print("screenshots kept as they are")
        print("done: not submitted")
        return
    locs = api("GET", f"/v1/appStoreVersions/{ver['id']}/appStoreVersionLocalizations")["data"]
    for loc in locs:
        print("localization", loc["attributes"]["locale"])
        sets = {s["attributes"]["screenshotDisplayType"]: s for s in
                api("GET", f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")["data"]}
        for kind, folder in SETS.items():
            s = sets.get(kind) or api("POST", "/v1/appScreenshotSets", {"data": {"type": "appScreenshotSets",
                "attributes": {"screenshotDisplayType": kind},
                "relationships": {"appStoreVersionLocalization": {"data": {"type": "appStoreVersionLocalizations", "id": loc["id"]}}}}})["data"]
            for old in api("GET", f"/v1/appScreenshotSets/{s['id']}/appScreenshots")["data"]:
                api("DELETE", f"/v1/appScreenshots/{old['id']}")
            for path in sorted(glob.glob(folder + "/*.png")):
                blob = open(path, "rb").read()
                shot = api("POST", "/v1/appScreenshots", {"data": {"type": "appScreenshots",
                    "attributes": {"fileName": os.path.basename(path), "fileSize": len(blob)},
                    "relationships": {"appScreenshotSet": {"data": {"type": "appScreenshotSets", "id": s["id"]}}}}})["data"]
                for op in shot["attributes"]["uploadOperations"]:
                    part = blob[op["offset"]:op["offset"] + op["length"]]
                    hdrs = {h["name"]: h["value"] for h in op.get("requestHeaders", [])}
                    urllib.request.urlopen(urllib.request.Request(op["url"], data=part, method=op["method"], headers=hdrs), timeout=120).read()
                api("PATCH", f"/v1/appScreenshots/{shot['id']}", {"data": {"type": "appScreenshots", "id": shot["id"],
                    "attributes": {"uploaded": True, "sourceFileChecksum": hashlib.md5(blob).hexdigest()}}})
                print("uploaded", kind, os.path.basename(path))
            time.sleep(20)
            for sh in api("GET", f"/v1/appScreenshotSets/{s['id']}/appScreenshots")["data"]:
                st = sh["attributes"].get("assetDeliveryState") or {}
                print("check", kind, sh["attributes"]["fileName"], st.get("state"), st.get("errors"))
    print("done: not submitted")

main()
