#!/usr/bin/env bash
# Archive, sign in the cloud with the App Store Connect API key, and upload to TestFlight.
# Runs on Codemagic after the full test run passed. The key comes from the Codemagic Developer Portal
# integration, which injects APP_STORE_CONNECT_ISSUER_ID, APP_STORE_CONNECT_KEY_IDENTIFIER and
# APP_STORE_CONNECT_PRIVATE_KEY. Nothing secret is printed.
#
# Inputs (environment): APP_SCHEME, APP_BUNDLE_ID, BUNDLE_ID_SETTING (build setting that carries the bundle id,
# optional), APP_ENTITLEMENTS (path or empty), EXTRA_SETTINGS (optional), BUILD_PREFIX, DRY_RUN (true/false).
set -euo pipefail

: "${APP_SCHEME:?}" "${APP_BUNDLE_ID:?}" "${BUILD_PREFIX:?}"
DRY_RUN="${DRY_RUN:-false}"
work="${CM_BUILD_DIR:-$PWD}/.testflight"
rm -rf "$work"; mkdir -p "$work"; chmod 700 "$work"

for name in APP_STORE_CONNECT_ISSUER_ID APP_STORE_CONNECT_KEY_IDENTIFIER APP_STORE_CONNECT_PRIVATE_KEY; do
  if [ -z "${!name:-}" ]; then
    echo "error: $name is missing. Add the App Store Connect key in Codemagic (Teams > Integrations > Developer Portal) named codemagic."
    exit 1
  fi
done
cleanup() { rm -rf "$work"; }
trap cleanup EXIT

umask 077
key="$work/AuthKey_${APP_STORE_CONNECT_KEY_IDENTIFIER}.p8"
# Accept the key as PEM text, PEM with literal \n, bare base64 body, or a path to a .p8 file.
KEY_OUT="$key" python3 - <<'PY'
import base64, os, re, sys
raw = os.environ["APP_STORE_CONNECT_PRIVATE_KEY"].strip()
# Codemagic CLI style references: @env:NAME and @file:PATH (the integration can inject these).
for _ in range(3):
    if raw.startswith("@env:"):
        raw = os.environ.get(raw[5:], "").strip()
    elif raw.startswith("@file:"):
        path = os.path.expanduser(os.path.expandvars(raw[6:]))
        raw = open(path).read().strip() if os.path.isfile(path) else raw
        if raw.startswith("@file:"):
            break
raw = os.path.expanduser(os.path.expandvars(raw)) if raw.startswith(("~", "$", "/")) and "\n" not in raw and len(raw) < 400 else raw
if os.path.isfile(raw):
    raw = open(raw).read().strip()
raw = raw.replace("\\n", "\n").strip().strip('"')
if "PRIVATE KEY-----" not in raw:
    body = re.sub(r"\s+", "", raw)
    try:
        decoded = base64.b64decode(body, validate=True)
        text = decoded.decode("ascii", "ignore")
        if "PRIVATE KEY-----" in text:
            raw = text.strip()
        else:
            raw = "-----BEGIN PRIVATE KEY-----\n" + "\n".join(body[i:i+64] for i in range(0, len(body), 64)) + "\n-----END PRIVATE KEY-----"
    except Exception:
        # Shape only, never content.
        print(f"error: private key has an unknown format (length {len(raw)}, lines {raw.count(chr(10))+1}, starts {raw[:6]!r}, has_slash {'/' in raw})")
        sys.exit(1)
open(os.environ["KEY_OUT"], "w").write(raw + "\n")
PY
grep -q "PRIVATE KEY-----" "$key" || { echo "error: the integration's private key is not a .p8 key"; exit 1; }
auth=(-allowProvisioningUpdates -authenticationKeyPath "$key" -authenticationKeyID "$APP_STORE_CONNECT_KEY_IDENTIFIER"
      -authenticationKeyIssuerID "$APP_STORE_CONNECT_ISSUER_ID")

# Team id: the App ID prefix of the app's bundle id, read from App Store Connect (not secret).
team="${APPLE_TEAM_ID:-}"
if [ -z "$team" ]; then
  python3 -m pip install --quiet --disable-pip-version-check --user 'pyjwt[crypto]' >/dev/null 2>&1 || true
  team=$(KEY_PATH="$key" BUNDLE="$APP_BUNDLE_ID" python3 - <<'PY'
import json, os, time, urllib.parse, urllib.request
import jwt
token = jwt.encode({"iss": os.environ["APP_STORE_CONNECT_ISSUER_ID"], "iat": int(time.time()),
                    "exp": int(time.time()) + 600, "aud": "appstoreconnect-v1"},
                   open(os.environ["KEY_PATH"]).read(), algorithm="ES256",
                   headers={"kid": os.environ["APP_STORE_CONNECT_KEY_IDENTIFIER"], "typ": "JWT"})
url = "https://api.appstoreconnect.apple.com/v1/bundleIds?" + urllib.parse.urlencode(
    {"filter[identifier]": os.environ["BUNDLE"], "limit": 20})
req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token})
data = json.load(urllib.request.urlopen(req, timeout=60))["data"]
match = [d for d in data if d["attributes"]["identifier"] == os.environ["BUNDLE"]]
print(match[0]["attributes"]["seedId"] if match else "")
PY
)
fi
[ -n "$team" ] || { echo "error: could not read the team id for $APP_BUNDLE_ID from App Store Connect"; exit 1; }
echo "Team id found."

# Minutes since 2026-01-01 UTC: always rising, whichever Codemagic workflow uploads.
# (Each workflow has its own BUILD_NUMBER counter, so 1.$BUILD_NUMBER collided and new builds sorted below old ones.)
build_number="${BUILD_PREFIX}.$(( ($(date -u +%s) - 1767225600) / 60 ))"
archive="$work/App.xcarchive"
project=$(ls -d *.xcodeproj | head -1)
bundle_setting=()
[ -n "${BUNDLE_ID_SETTING:-}" ] && bundle_setting=("${BUNDLE_ID_SETTING}=${APP_BUNDLE_ID}")
read -r -a extra <<< "${EXTRA_SETTINGS:-}"

do_archive() {
  rm -rf "$archive"
  xcodebuild -project "$project" -scheme "$APP_SCHEME" -configuration Release -destination 'generic/platform=iOS' \
    -archivePath "$archive" "${auth[@]}" ${bundle_setting[@]+"${bundle_setting[@]}"} ${extra[@]+"${extra[@]}"} \
    DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Automatic CURRENT_PROJECT_VERSION="$build_number" "$@" \
    archive > "$work/archive.log" 2>&1
  local status=$?
  grep -E 'error:|\*\* ARCHIVE' "$work/archive.log" | tail -30 || true
  return $status
}

set +e
do_archive
status=$?
set -e
if [ $status -ne 0 ]; then
  # Development signing of the archive can be refused for a cloud key. Archive unsigned and let the export sign
  # every bundle for distribution. An unsigned archive carries no entitlements, so sign ad hoc with them first.
  echo "Signed archive failed; archiving unsigned for cloud signing at export."
  do_archive CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO || { tail -60 "$work/archive.log"; exit 1; }
  app=$(ls -d "$archive"/Products/Applications/*.app | head -1)
  for ext in "$app"/PlugIns/*.appex; do
    [ -e "$ext" ] && codesign --force --sign - --timestamp=none "$ext"
  done
  if [ -n "${APP_ENTITLEMENTS:-}" ]; then
    sed -e "s/\$(${BUNDLE_ID_SETTING:-PRODUCT_BUNDLE_IDENTIFIER})/${APP_BUNDLE_ID}/g" \
        -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/${APP_BUNDLE_ID}/g" "$APP_ENTITLEMENTS" > "$work/app.entitlements"
    codesign --force --sign - --timestamp=none --generate-entitlement-der --entitlements "$work/app.entitlements" "$app"
  else
    codesign --force --sign - --timestamp=none "$app"
  fi
fi
app=$(ls -d "$archive"/Products/Applications/*.app | head -1)
# Fail if the archived app lost the capabilities its entitlements file asks for (an export would drop them silently).
if [ -n "${APP_ENTITLEMENTS:-}" ]; then
  for want in applesignin ubiquity; do
    if grep -q "$want" "$APP_ENTITLEMENTS" && ! codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -p - | grep -q "$want"; then
      echo "error: the archived app lost its $want entitlement"; exit 1
    fi
  done
fi
/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' -c 'Print :CFBundleShortVersionString' -c 'Print :CFBundleVersion' "$app/Info.plist"

destination=upload
[ "$DRY_RUN" = true ] && destination=export
cat > "$work/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>${destination}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>${team}</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>testFlightInternalTestingOnly</key><false/>
</dict></plist>
PLIST

set +e
xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/ExportOptions.plist" \
  -exportPath "$work/export" "${auth[@]}" > "$work/export.log" 2>&1
status=$?
set -e
tail -40 "$work/export.log"
[ $status -eq 0 ] || exit $status
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Info.plist")
if [ "$DRY_RUN" = true ]; then
  echo "Dry run: $APP_SCHEME $version ($build_number) signed and exported. Nothing was uploaded."
else
  echo "Uploaded $APP_SCHEME $version ($build_number) to App Store Connect."
fi
