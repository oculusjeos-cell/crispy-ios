#!/usr/bin/env bash
# TestFlight check and setup (export compliance, internal testers) on Codemagic. Prints no secrets.
# The step exits 1 on purpose at the end so the GitHub bridge's log action (failed steps only) shows the report.
set -euo pipefail
work="$(mktemp -d)"; chmod 700 "$work"; trap 'rm -rf "$work"' EXIT
umask 077
KEY_OUT="$work/key.p8" python3 scripts/resolve-asc-key.py
python3 -m pip install --quiet --disable-pip-version-check --user 'pyjwt[crypto]' >/dev/null 2>&1 || true
KEY_PATH="$work/key.p8" python3 scripts/asc-beta.py || echo "report script exited $?"
echo "End of report (exiting 1 so the log is shown)."
exit 1
