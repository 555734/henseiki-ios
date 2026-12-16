from asc import api
apps=api("/v1/apps?filter[bundleId]=com.fusena.henseiki")["data"]
for a in apps: print("APP",a["id"],a["attributes"]["name"],a["attributes"]["primaryLocale"])
aid=apps[0]["id"]
for v in api(f"/v1/apps/{aid}/appStoreVersions?limit=10")["data"]:
    at=v["attributes"]; print("VER",v["id"],at["platform"],at["versionString"],at.get("appStoreState"),at.get("appVersionState"),at.get("releaseType"),at.get("createdDate"))
    for l in api(f"/v1/appStoreVersions/{v['id']}/appStoreVersionLocalizations")["data"]:
        la=l["attributes"]; print("  LOC",l["id"],la["locale"],"whatsNew=",repr(la.get("whatsNew"))[:200])
        for s in api(f"/v1/appStoreVersionLocalizations/{l['id']}/appScreenshotSets")["data"]:
            n=len(api(f"/v1/appScreenshotSets/{s['id']}/appScreenshots")["data"])
            print("    SET",s["id"],s["attributes"]["screenshotDisplayType"],n)
for b in api(f"/v1/builds?filter[app]={aid}&sort=-uploadedDate&limit=5")["data"]:
    at=b["attributes"]; print("BUILD",b["id"],at["version"],at.get("processingState"),at.get("uploadedDate"),at.get("usesNonExemptEncryption"))
for p in api(f"/v1/apps/{aid}/preReleaseVersions?limit=5")["data"]:
    print("PRE",p["attributes"]["version"])
