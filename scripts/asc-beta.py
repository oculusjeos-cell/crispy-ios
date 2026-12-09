"""TestFlight check and setup for one app via the App Store Connect API (runs on Codemagic with the key integration).
Reports build processing and encryption state, sets missing export compliance to 'no non-exempt encryption',
makes sure an internal beta group with access to all builds exists, and adds team Admins / Account Holder to it.
Prints states and counts only, no names or emails."""
import json, os, sys, time, urllib.error, urllib.parse, urllib.request
import jwt

API = "https://api.appstoreconnect.apple.com"
BUNDLE = os.environ["APP_BUNDLE_ID"]
key = open(os.environ["KEY_PATH"]).read()


def token():
    now = int(time.time())
    return jwt.encode({"iss": os.environ["APP_STORE_CONNECT_ISSUER_ID"], "iat": now, "exp": now + 900,
                       "aud": "appstoreconnect-v1"}, key, algorithm="ES256",
                      headers={"kid": os.environ["APP_STORE_CONNECT_KEY_IDENTIFIER"], "typ": "JWT"})


def call(method, path, body=None, params=None):
    url = API + path + ("?" + urllib.parse.urlencode(params) if params else "")
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        data = json.loads(e.read() or b"{}")
        detail = "; ".join(f"{x.get('code')}: {x.get('detail')}" for x in data.get("errors", []))
        print(f"{method} {path} -> {e.code} {detail}")
        return e.code, data


_, apps = call("GET", "/v1/apps", params={"filter[bundleId]": BUNDLE})
if not apps.get("data"):
    print("App record not found for bundle id"); sys.exit(1)
app = apps["data"][0]
print(f"App: {app['attributes'].get('name')} id={app['id']}")

_, builds = call("GET", "/v1/builds", params={"filter[app]": app["id"], "limit": 20, "sort": "-uploadedDate",
                                               "include": "buildBetaDetail"})
details = {d["id"]: d["attributes"] for d in builds.get("included", []) if d["type"] == "buildBetaDetails"}
print(f"Builds: {len(builds.get('data', []))}")
for b in builds.get("data", []):
    a = b["attributes"]
    bd = (b.get("relationships", {}).get("buildBetaDetail", {}).get("data") or {}).get("id")
    beta = details.get(bd, {})
    print(f"- build {a.get('version')} uploaded={a.get('uploadedDate')} processing={a.get('processingState')} "
          f"encryption={a.get('usesNonExemptEncryption')} expired={a.get('expired')} "
          f"internal={beta.get('internalBuildState')} external={beta.get('externalBuildState')}")
    if a.get("processingState") == "VALID" and a.get("usesNonExemptEncryption") is None:
        s, _ = call("PATCH", f"/v1/builds/{b['id']}", {"data": {"type": "builds", "id": b["id"],
                                                               "attributes": {"usesNonExemptEncryption": False}}})
        print(f"  export compliance set to no non-exempt encryption: {'ok' if s < 300 else 'failed'}")

_, groups = call("GET", f"/v1/apps/{app['id']}/betaGroups", params={"limit": 50})
internal = next((g for g in groups.get("data", []) if g["attributes"].get("isInternalGroup")), None)
for g in groups.get("data", []):
    print(f"Group {g['attributes']['name']}: internal={g['attributes'].get('isInternalGroup')} "
          f"allBuilds={g['attributes'].get('hasAccessToAllBuilds')}")
if not internal:
    s, made = call("POST", "/v1/betaGroups", {"data": {"type": "betaGroups", "attributes": {
        "name": "Me", "isInternalGroup": True, "hasAccessToAllBuilds": True},
        "relationships": {"app": {"data": {"type": "apps", "id": app["id"]}}}}})
    if s >= 300:
        sys.exit(1)
    internal = made["data"]
    print("Created internal group 'Me' with access to all builds")
elif not internal["attributes"].get("hasAccessToAllBuilds"):
    s, _ = call("PATCH", f"/v1/betaGroups/{internal['id']}", {"data": {"type": "betaGroups", "id": internal["id"],
                                                                       "attributes": {"hasAccessToAllBuilds": True}}})
    print(f"Internal group set to all builds: {'ok' if s < 300 else 'failed'}")

_, members = call("GET", f"/v1/betaGroups/{internal['id']}/betaTesters", params={"limit": 200})
have = {m["attributes"].get("email", "").lower() for m in members.get("data", [])}
_, users = call("GET", "/v1/users", params={"limit": 100})
for u in users.get("data", []):
    a = u["attributes"]
    roles = a.get("roles", [])
    if not ({"ACCOUNT_HOLDER", "ADMIN"} & set(roles)):
        continue
    email = a.get("username") or a.get("email")
    if not email or email.lower() in have:
        print(f"Team user ({','.join(roles)}): already an internal tester"); continue
    s, _ = call("POST", "/v1/betaTesters", {"data": {"type": "betaTesters", "attributes": {
        "email": email, "firstName": a.get("firstName", ""), "lastName": a.get("lastName", "")},
        "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": internal["id"]}]}}}})
    print(f"Team user ({','.join(roles)}): added to internal testers: {'ok' if s < 300 else 'failed'}")

_, members = call("GET", f"/v1/betaGroups/{internal['id']}/betaTesters", params={"limit": 200})
print(f"Internal testers now: {len(members.get('data', []))}, states={[m['attributes'].get('state') for m in members.get('data', [])]}")
