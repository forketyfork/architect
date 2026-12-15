#!/usr/bin/env bash
set -euo pipefail

app="${1:?Usage: notarize-macos.sh <path-to-App.app>}"
: "${APPLE_API_KEY_ID:?APPLE_API_KEY_ID is required}"
: "${APPLE_API_ISSUER_ID:?APPLE_API_ISSUER_ID is required}"
: "${APPLE_API_KEY_P8:?APPLE_API_KEY_P8 is required}"

umask 077
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
printf '%s' "$APPLE_API_KEY_P8" > "$work_dir/key.p8"
unset APPLE_API_KEY_P8

ditto -c -k --keepParent "$app" "$work_dir/app.zip"
echo "Submitting to Apple for notarization..."
if ! xcrun notarytool submit "$work_dir/app.zip" \
    --key "$work_dir/key.p8" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER_ID" \
    --wait --timeout 20m --output-format json > "$work_dir/submission.json" 2>/dev/null; then
    echo "notarytool submit failed. Check API credentials and run xcrun notarytool history with the team key." >&2
    exit 1
fi
rm "$work_dir/key.p8"

# Print only the submission identifier for log lookup, never the raw service response.
python3 - "$work_dir/submission.json" <<'PY'
import json
import sys
from uuid import UUID

with open(sys.argv[1]) as response:
    result = json.load(response)
print("Apple submission", UUID(result["id"]))
if result.get("status") != "Accepted":
    sys.exit("Apple did not accept the app. Inspect the submission with notarytool log.")
PY

xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute "$app"
