"""iOS 1.1 (build 113): make the version, attach the build, write the release notes, carry over the review contact, submit.

The user asked for it on 2026-12-24 (「審査に出して」) after build 113 reached TestFlight."""
import json, os, sys, time, urllib.error, urllib.request
import jwt

API = "https://api.appstoreconnect.apple.com"
APP_ID, VERSION, BUILD, PREVIOUS = "6833313915", "1.1", "113", "1.0"

WHATS_NEW = """・読み上げた音声をライブラリに自動で保存。検索・絞り込み・名前の変更・「あとで聞く」・WAVでの共有と保存ができます
・再生画面に全文を表示し、いま読んでいる文を強調。文をタップするとそこから再生します
・前の文／次の文への移動、再生速度（0.75〜2倍）、スリープタイマー、しおりを追加
・入力欄の高さを固定し、長い文章は欄の中でスクロールするように
・はじめての方向けの使い方案内を追加（設定からいつでも見られます）
・速さ優先に新しいエンジン（v5）を追加。設定から準備すると、より速く自然に読み上げます（約1.76 GBのダウンロードと、声の登録し直しが必要です）
・長い録音で声を登録すると落ちることがある問題を修正"""

NOTE_11 = """

[Version 1.1]
New: a library of past readings, player tools (sentence skip, speed, sleep timer, bookmarks), an onboarding guide, and an
optional faster engine for speed-first mode. The engine's model (about 1.76 GB, MIT license) is downloaded only when the
user taps 「新しいエンジンを準備する」 in Settings and confirms; it comes directly from Hugging Face
(sakasegawa/Irodori-TTS-v5-Small-PDD-2step-GGUF) and is checked against its SHA-256. No account, no data is sent anywhere;
all synthesis still runs on the device. The app works fully without it."""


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


def versions():
    return api("GET", f"/v1/apps/{APP_ID}/appStoreVersions?filter[platform]=IOS&limit=20")["data"]


def main():
    assert len(WHATS_NEW) <= 4000
    for v in versions():
        print("version", v["attributes"]["versionString"], v["attributes"]["appStoreState"])
    ver = next((v for v in versions() if v["attributes"]["versionString"] == VERSION), None)
    if ver is None:
        ver = api("POST", "/v1/appStoreVersions", {"data": {"type": "appStoreVersions",
            "attributes": {"platform": "IOS", "versionString": VERSION, "releaseType": "AFTER_APPROVAL"},
            "relationships": {"app": {"data": {"type": "apps", "id": APP_ID}}}}})["data"]
        print("created version", VERSION)
    state = ver["attributes"]["appStoreState"]
    print("version", VERSION, state)
    assert state in {"PREPARE_FOR_SUBMISSION", "REJECTED", "METADATA_REJECTED", "DEVELOPER_REJECTED"}, "not editable"

    # the build, once processed
    for _ in range(60):
        builds = api("GET", f"/v1/builds?filter[app]={APP_ID}&filter[version]={BUILD}&filter[preReleaseVersion.version]={VERSION}")["data"]
        if builds and builds[0]["attributes"]["processingState"] == "VALID":
            break
        print("build state", builds[0]["attributes"]["processingState"] if builds else "not yet visible")
        time.sleep(60)
    else:
        sys.exit(f"build {BUILD} did not become VALID")
    build = builds[0]
    print("build", BUILD, "encryption", build["attributes"].get("usesNonExemptEncryption"))
    if build["attributes"].get("usesNonExemptEncryption") is None:
        api("PATCH", f"/v1/builds/{build['id']}", {"data": {"type": "builds", "id": build["id"],
            "attributes": {"usesNonExemptEncryption": False}}})
    api("PATCH", f"/v1/appStoreVersions/{ver['id']}/relationships/build", {"data": {"type": "builds", "id": build["id"]}})
    assert api("GET", f"/v1/appStoreVersions/{ver['id']}/build")["data"]["id"] == build["id"], "build not attached"
    print("attached build", BUILD)

    # release notes on every localization (ja-JP is the store's)
    for loc in api("GET", f"/v1/appStoreVersions/{ver['id']}/appStoreVersionLocalizations")["data"]:
        api("PATCH", f"/v1/appStoreVersionLocalizations/{loc['id']}", {"data": {"type": "appStoreVersionLocalizations",
            "id": loc["id"], "attributes": {"whatsNew": WHATS_NEW}}})
        la = api("GET", f"/v1/appStoreVersionLocalizations/{loc['id']}")["data"]["attributes"]
        print("localization", la["locale"], "whatsNew saved:", la.get("whatsNew") == WHATS_NEW,
              "description", bool(la.get("description")), "supportUrl", bool(la.get("supportUrl")))
        for st in api("GET", f"/v1/appStoreVersionLocalizations/{loc['id']}/appScreenshotSets")["data"]:
            shots = api("GET", f"/v1/appScreenshotSets/{st['id']}/appScreenshots")["data"]
            print("  screenshots", st["attributes"]["screenshotDisplayType"], len(shots))

    # review contact and notes from 1.0, with a note on what 1.1 adds
    prev = next(v for v in versions() if v["attributes"]["versionString"] == PREVIOUS)
    old = api("GET", f"/v1/appStoreVersions/{prev['id']}/appStoreReviewDetail")["data"]["attributes"]
    keys = ("contactFirstName", "contactLastName", "contactPhone", "contactEmail", "demoAccountRequired")
    notes = (old.get("notes") or "").split("\n\n[Version 1.1]")[0] + NOTE_11
    attrs = {k: old.get(k) for k in keys}
    attrs["notes"] = notes[:4000]
    rd = api("GET", f"/v1/appStoreVersions/{ver['id']}/appStoreReviewDetail").get("data")
    if rd:
        api("PATCH", f"/v1/appStoreReviewDetails/{rd['id']}", {"data": {"type": "appStoreReviewDetails", "id": rd["id"], "attributes": attrs}})
    else:
        api("POST", "/v1/appStoreReviewDetails", {"data": {"type": "appStoreReviewDetails", "attributes": attrs,
            "relationships": {"appStoreVersion": {"data": {"type": "appStoreVersions", "id": ver["id"]}}}}})
    print("review contact carried over:", all(old.get(k) for k in keys[:4]), "notes", len(attrs["notes"]))

    # submit
    subs = api("GET", f"/v1/reviewSubmissions?filter[app]={APP_ID}&filter[platform]=IOS&limit=20")["data"]
    for s in subs:
        print("submission", s["id"], s["attributes"].get("state"))
    assert not [s for s in subs if s["attributes"].get("state") in {"WAITING_FOR_REVIEW", "IN_REVIEW"}], "already in review"
    sub = next((s for s in subs if s["attributes"].get("state") in {"READY_FOR_REVIEW", "UNRESOLVED_ISSUES"}), None)
    if sub is None:
        sub = api("POST", "/v1/reviewSubmissions", {"data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"},
            "relationships": {"app": {"data": {"type": "apps", "id": APP_ID}}}}})["data"]
        print("created submission", sub["id"])
    items = api("GET", f"/v1/reviewSubmissions/{sub['id']}/items?include=appStoreVersion")["data"]
    if not any((i["relationships"].get("appStoreVersion", {}).get("data") or {}).get("id") == ver["id"] for i in items):
        api("POST", "/v1/reviewSubmissionItems", {"data": {"type": "reviewSubmissionItems",
            "relationships": {"reviewSubmission": {"data": {"type": "reviewSubmissions", "id": sub["id"]}},
                              "appStoreVersion": {"data": {"type": "appStoreVersions", "id": ver["id"]}}}}})
        print("added", VERSION, "to the submission")
    for attempt in range(8):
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
