"""Writes the App Store Connect key (PEM, base64, path, @file: or @env: reference) to $KEY_OUT."""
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
