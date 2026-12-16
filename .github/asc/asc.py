import os, time, json, sys, urllib.request, urllib.parse
import jwt
KID=os.environ["ASC_KEY_ID"]; ISS=os.environ["ASC_ISSUER_ID"]; KEY=os.environ["ASC_KEY_P8"]
def tok():
    now=int(time.time())
    return jwt.encode({"iss":ISS,"iat":now,"exp":now+1000,"aud":"appstoreconnect-v1"},KEY,algorithm="ES256",headers={"kid":KID})
def api(path, method="GET", body=None):
    url=path if path.startswith("http") else "https://api.appstoreconnect.apple.com"+path
    data=json.dumps(body).encode() if body is not None else None
    r=urllib.request.Request(url,data=data,method=method,headers={"Authorization":"Bearer "+tok(),"Content-Type":"application/json"})
    try:
        with urllib.request.urlopen(r) as f:
            t=f.read(); return json.loads(t) if t else {}
    except urllib.error.HTTPError as e:
        print("HTTP",e.code,path,e.read().decode()[:2000]); raise
