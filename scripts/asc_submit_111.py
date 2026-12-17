"""Put the review notes and the demo video on iOS 1.0 (build 112) and submit it for App Review.

Reads notes.txt and the video from $BUNDLE (decrypted on the runner; never committed in clear)."""
import hashlib, json, os, sys, time, urllib.error, urllib.request
import jwt

API = "https://api.appstoreconnect.apple.com"
APP_ID, VERSION, BUILD = "6833313915", "1.0", "112"
VIDEO = "ios-1.0-112-simulator-walkthrough.mp4"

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
        print("HTTP", e.code, method, path.split("?")[0], e.read().decode()[:2000])
        raise

def main():
    submit_only = os.environ.get("SUBMIT_ONLY") == "1"
    if not submit_only:
        bundle = os.environ["BUNDLE"]
        notes = open(os.path.join(bundle, "notes.txt"), encoding="utf-8").read().strip()
        assert 0 < len(notes) <= 4000, f"notes length {len(notes)}"
        blob = open(os.path.join(bundle, VIDEO), "rb").read()

    vers = [v for v in api("GET", f"/v1/apps/{APP_ID}/appStoreVersions?filter[platform]=IOS")["data"]
            if v["attributes"]["versionString"] == VERSION]
    assert len(vers) == 1, "expected one iOS 1.0 version"
    ver = vers[0]
    state = ver["attributes"]["appStoreState"]
    print("version", VERSION, state)
    assert state in {"REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED", "PREPARE_FOR_SUBMISSION"}, "not submittable"
    build = api("GET", f"/v1/appStoreVersions/{ver['id']}/build")["data"]
    assert build and build["attributes"]["version"] == BUILD, "build 112 is not attached"
    print("build", build["attributes"]["version"], build["attributes"]["processingState"],
          "encryption", build["attributes"].get("usesNonExemptEncryption"))

    rd = api("GET", f"/v1/appStoreVersions/{ver['id']}/appStoreReviewDetail")["data"]
    if submit_only:
        print("notes length", len(rd["attributes"].get("notes") or ""))
        for x in api("GET", f"/v1/appStoreReviewDetails/{rd['id']}/appStoreReviewAttachments")["data"]:
            print("attachment", x["attributes"].get("fileName"), (x["attributes"].get("assetDeliveryState") or {}).get("state"))
        for loc in api("GET", f"/v1/appStoreVersions/{ver['id']}/appStoreVersionLocalizations")["data"]:
            la = loc["attributes"]
            print("localization", la["locale"], "description", bool(la.get("description")), "keywords", bool(la.get("keywords")),
                  "supportUrl", bool(la.get("supportUrl")))
            for st in api("GET", f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")["data"]:
                shots = api("GET", f"/v1/appScreenshotSets/{st['id']}/appScreenshots")["data"]
                print(" ", st["attributes"]["screenshotDisplayType"], [(sh["attributes"].get("assetDeliveryState") or {}).get("state") for sh in shots])
    if not submit_only:
        # Review notes
        rd = api("GET", f"/v1/appStoreVersions/{ver['id']}/appStoreReviewDetail")["data"]
        assert rd, "no review detail on the version"
        a = rd["attributes"]
        print("review contact set:", all(a.get(k) for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail")),
              "demo account required:", a.get("demoAccountRequired"))
        api("PATCH", f"/v1/appStoreReviewDetails/{rd['id']}", {"data": {"type": "appStoreReviewDetails", "id": rd["id"],
            "attributes": {"notes": notes}}})
        got = api("GET", f"/v1/appStoreReviewDetails/{rd['id']}")["data"]["attributes"]["notes"]
        assert got.strip() == notes, "notes not saved"
        print("notes saved,", len(notes), "characters")

        # Video attachment (replaces older attachments)
        for old in api("GET", f"/v1/appStoreReviewDetails/{rd['id']}/appStoreReviewAttachments")["data"]:
            print("removing old attachment", old["attributes"].get("fileName"))
            api("DELETE", f"/v1/appStoreReviewAttachments/{old['id']}")
        att = api("POST", "/v1/appStoreReviewAttachments", {"data": {"type": "appStoreReviewAttachments",
            "attributes": {"fileName": VIDEO, "fileSize": len(blob)},
            "relationships": {"appStoreReviewDetail": {"data": {"type": "appStoreReviewDetails", "id": rd["id"]}}}}})["data"]
        for op in att["attributes"]["uploadOperations"]:
            part = blob[op["offset"]:op["offset"] + op["length"]]
            hdrs = {h["name"]: h["value"] for h in op.get("requestHeaders", [])}
            urllib.request.urlopen(urllib.request.Request(op["url"], data=part, method=op["method"], headers=hdrs), timeout=300).read()
        api("PATCH", f"/v1/appStoreReviewAttachments/{att['id']}", {"data": {"type": "appStoreReviewAttachments", "id": att["id"],
            "attributes": {"uploaded": True, "sourceFileChecksum": hashlib.md5(blob).hexdigest()}}})
        for _ in range(40):
            ds = api("GET", f"/v1/appStoreReviewAttachments/{att['id']}")["data"]["attributes"].get("assetDeliveryState") or {}
            print("attachment", ds.get("state"))
            if ds.get("state") == "COMPLETE":
                break
            if ds.get("state") == "FAILED":
                sys.exit(f"attachment failed: {ds.get('errors')}")
            time.sleep(15)
        else:
            sys.exit("attachment did not finish processing")

    # Submit
    subs = api("GET", f"/v1/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&limit=20")["data"]
    for s in subs:
        print("submission", s["id"], s["attributes"].get("state"))
    busy = [s for s in subs if s["attributes"].get("state") in {"WAITING_FOR_REVIEW", "IN_REVIEW"}]
    assert not busy, "a submission is already waiting for or in review"
    sub = next((s for s in subs if s["attributes"].get("state") in {"READY_FOR_REVIEW", "UNRESOLVED_ISSUES"}), None)
    if sub is None:
        sub = api("POST", "/v1/reviewSubmissions", {"data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"},
            "relationships": {"app": {"data": {"type": "apps", "id": APP_ID}}}}})["data"]
        print("created submission", sub["id"])
    items = api("GET", f"/v1/reviewSubmissions/{sub['id']}/items?include=appStoreVersion")["data"]
    has = any((i["relationships"].get("appStoreVersion", {}).get("data") or {}).get("id") == ver["id"] for i in items)
    print("items", len(items), "has 1.0:", has)
    if not has:
        api("POST", "/v1/reviewSubmissionItems", {"data": {"type": "reviewSubmissionItems",
            "relationships": {"reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sub["id"]}},
                              "appStoreVersion": {"data": {"type": "appStoreVersions", "id": ver["id"]}}}}})
        print("added 1.0 to the submission")
    for attempt in range(int(os.environ.get("SUBMIT_TRIES", "5"))):
        try:
            api("PATCH", f"/v1/reviewSubmissions/{sub['id']}", {"data": {"type": "reviewSubmissions", "id": sub["id"],
                "attributes": {"submitted": True}}})
            print("submitted")
            break
        except urllib.error.HTTPError as e:
            if e.code != 409:
                raise
            print("not ready yet, retry", attempt + 1)
            time.sleep(60)
    else:
        sys.exit("App Store Connect kept saying the version is not ready")
    time.sleep(10)
    print("submission state", api("GET", f"/v1/reviewSubmissions/{sub['id']}")["data"]["attributes"].get("state"))
    print("version state", api("GET", f"/v1/appStoreVersions/{ver['id']}")["data"]["attributes"]["appStoreState"])

if __name__ == "__main__":
    main()
